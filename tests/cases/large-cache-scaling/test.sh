#!/usr/bin/env bash
set -euo pipefail

if [[ $(uname -s) != Linux || ${HOLBUILD_TEST_REQUIRE_THEORY_MODULES:-0} != 1 ]]; then
  echo 'SKIP large-cache-scaling (needs Linux strace and theory modules)'
  exit 0
fi
command -v strace > /dev/null || { echo "strace is required" >&2; exit 1; }

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
source "$SCRIPT_DIR/../../lib.sh"
source "$SCRIPT_DIR/../../lib/exec_action.sh"

tmpdir=$(make_temp_dir)
control=$tmpdir/control
worker_pid=
server_pid=
cleanup() {
  if [[ -n $worker_pid ]]; then
    touch "$control/action-get-release"
    wait "$worker_pid" 2>/dev/null || true
  fi
  cleanup_pids TERM ${server_pid:+"$server_pid"}
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT

use_case_cache "$tmpdir/cache"
worker=$tmpdir/worker
link_hol_toolchain_cache "$worker"
checkpoint_store=$worker/checkpoint-store
project=$tmpdir/project
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$control"
write_simple_project "$project" scaling
write_action_theorem "$project" A bool a 'simp[]'

write_b() {
  write_action_theorem "$project" B A b "$1 (* $2 *)"
  cat >> "$project/src/BScript.sml" <<'SML'
val _ = Option.app (fn dir => TextIO.closeOut
  (TextIO.openOut (OS.Path.concat (dir, "marker"))))
  (OS.Process.getEnv "HOLBUILD_TOOL_CACHE_DIR");
SML
}

export HOLBUILD_TEST_MODULE_MIN_MISSING=1
export_action() {
  local theory=$1
  shift
  exec_action_client action-spec --upload "$@" "${theory}Theory" > "$tmpdir/batch"
  spec=$(action_field "$tmpdir/batch" "scaling:${theory}Theory" 4)
  [[ -n $spec ]] || { cat "$tmpdir/batch" >&2; return 1; }
}

run_action() {
  local name=$1
  shift
  exec_action_worker "$name" "$worker" "$spec" "$@" ||
    { cat "$tmpdir/$name.log" "$tmpdir/$name.result" >&2; return 1; }
}

trace_action() {
  local name=$1 status=0
  shift
  # The primer can reuse a stamp even if its roots have changed.
  rm -f "$worker/locks/worker-cache-cap-v3.state"
  HOLBUILD_CACHE=$worker "$HOLBUILD_BIN" exec-action --sweep-only --cache-limit-gb 1000 \
    > "$tmpdir/primer.log" 2>&1 || { cat "$tmpdir/primer.log" >&2; return 2; }
  HOLBUILD_CACHE=$worker strace -f -ff -qq -ttt -s 0 -y \
    -e trace=open,openat,openat2,getdents64,rename,renameat,renameat2 -o "$tmpdir/$name.trace" \
    "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$remote_url" exec-action "$spec" \
    --cache-limit-gb 1000 --result "$tmpdir/$name.result" "$@" > "$tmpdir/$name.log" 2>&1 || status=$?
  if grep -Fq 'holbuild: worker cache sweep (ms):' "$tmpdir/$name.log"; then
    echo "$name swept the cache during tracing (cache cap stamp aged past 30 s)" >&2
    cat "$tmpdir/$name.log" >&2
    return 2
  fi
  return "$status"
}

phase() {
  grep -qE "^phase-ms=(.*,)?$2(,|\$)" "$tmpdir/$1.result" ||
    { echo "$1 lacks $2" >&2; cat "$tmpdir/$1.result" "$tmpdir/$1.log" >&2; return 1; }
}

# A cold B publishes a short heap without A's module, then publishes A's
# module. The next B declines that heap and writes a heap that loads A's module.
export_action A
run_action base
write_b 'simp[]' short
export_action B
run_action short --share-heaps
phase short 'depsmissn:1'
heap_entry=$(grep -lx 'holbuild-shared-heap-v1' "$tmpdir"/remote/ac/*)
heap_index=$(grep -lx 'holbuild-shared-checkpoint-index-v1' "$tmpdir"/remote/ac/*)
cp "$heap_entry" "$tmpdir/short.entry"
cp "$heap_index" "$tmpdir/short.index"
module=$(find "$worker/theory-modules" -name '*-A-*.pmo' -print)
require_file "$module"
store=${module%/*}
cp -p "$module" "$tmpdir/A.pmo"
write_b 'simp[]' module
export_action B --tool-cache pause
run_action module --share-heaps
phase module 'rstheapdeclinen:1'
require_grep ' module ' "$heap_entry"
cp "$heap_entry" "$tmpdir/module.entry"
tool_entry=$(grep -lx 'holbuild-tool-cache-v1' "$tmpdir"/remote/ac/*)

seed() {
  python3 - "$store" "$checkpoint_store" "$1" <<'PYSEED'
from pathlib import Path
import sys

store, checkpoints = map(Path, sys.argv[1:3])
for n in range(int(sys.argv[3])):
    (store / f"ba5e-Seed{n}-{n:040x}.pmo").touch()
    family = checkpoints / f"seed-{n}"
    family.mkdir()
    family.with_suffix(".lease").touch()
PYSEED
}

restore_failure() {
  local name=$1 restored stored inode links
  cp "$tmpdir/module.entry" "$heap_entry"
  cp -p "$tmpdir/A.pmo" "$module"
  write_b 'simp[]' "$name"
  export_action B --tool-cache pause
  echo "${tool_entry##*/}" > "$control/action-get-key"
  touch "$control/action-get-enable"
  trace_action "$name" --share-heaps &
  worker_pid=$!
  wait_for_exec_action_marker "$control/action-get-count" "$worker_pid" ||
    { echo "$name did not reach the post-restore pause" >&2; cat "$tmpdir/$name.log" >&2; return 1; }
  restored=$(find "$worker/checkpoints" -name deps_loaded.save -print)
  read -r links inode < <(stat -c '%h %i' "$restored")
  (( links >= 2 )) || { echo "$restored is not linked to the checkpoint store" >&2; return 1; }
  stored=$(find "$checkpoint_store" -mindepth 2 -maxdepth 2 -inum "$inode" -print)
  require_file "$stored"
  printf '%s\n' 'changed module' > "$tmpdir/replacement.pmo"
  mv "$tmpdir/replacement.pmo" "$module"
  touch "$control/action-get-release"
  wait "$worker_pid" || { cat "$tmpdir/$name.log" "$tmpdir/$name.result" >&2; return 1; }
  worker_pid=
  rm "$control/action-get-"{enable,key,release,count}
  require_file "$stored"
  require_grep 'Required module missing or changed' "$tmpdir/$name.log"
  phase "$name" 'rstdropn:1'
  require_grep '^status=built$' "$tmpdir/$name.result"
}

for size in 2000 20; do
  seed "$size"
  restore_failure "reload-$size"

  # Restore from the short heap again with the decline record still present.
  # Reset resident files and the index so neither size sees the other run's prefix.
  name=short-$size
  cp "$tmpdir/short.entry" "$heap_entry"
  cp "$tmpdir/short.index" "$heap_index"
  cp -p "$tmpdir/A.pmo" "$module"
  rm -rf "$worker/action"
  write_b 'FAIL_TAC "scaling fixture"' "$name"
  export_action B
  status=0
  trace_action "$name" --share-heaps || status=$?
  [[ $status == 1 ]] || { cat "$tmpdir/$name.log" "$tmpdir/$name.result" >&2; exit 1; }
  phase "$name" 'hydlightn:1'
  phase "$name" 'rsthitn:[1-9][0-9]*'
  phase "$name" 'resdepsn:1'
  require_grep '^failure=proof$' "$tmpdir/$name.result"
  require_grep 'modules_writer=none:unscheduled' "$tmpdir/$name.log"

  name=prefetch-$size
  rm -f "$module" "$store/.probed-missing"
  write_b 'simp[]' "$name"
  export_action B
  trace_action "$name" || { cat "$tmpdir/$name.log" "$tmpdir/$name.result" >&2; exit 1; }
  phase "$name" 'holmodhitn:1'
  require_grep '^status=built$' "$tmpdir/$name.result"
  require_grep 'modules_writer=none:covered' "$tmpdir/$name.log"

  python3 "$SCRIPT_DIR/check-trace.py" "$tmpdir" "$size" "$store" "$checkpoint_store"
  find "$store" -maxdepth 1 -name 'ba5e-Seed*.pmo' -delete
  find "$checkpoint_store" -maxdepth 1 -name 'seed-*' -delete
done

#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
tmpdir=$(make_temp_dir)
cleanup() {
  cleanup_pids TERM "${server_pid:-}"
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT

export HOLBUILD_CACHE=$tmpdir/cache
mkdir -p "$HOLBUILD_CACHE/hol-toolchains" "$tmpdir/group/child"
entry=$(dirname "$HOLDIR")
if [[ -f "$entry/build.ok" ]]; then
  cp -a --reflink=auto "$entry" "$HOLBUILD_CACHE/hol-toolchains/"
fi
cp -R "$HOLBUILD_ROOT/sml" "$tmpdir/sml"
export HOLBUILD_ANALYSER_SRC=$tmpdir/sml/analyser HOLBUILD_POLYC=$tmpdir/polyc
printf '\n(* analyser supervision fixture *)\n' >> "$HOLBUILD_ANALYSER_SRC/analysis_protocol.sml"

cat > "$HOLBUILD_POLYC" <<'HELPER'
#!/usr/bin/env sh
set -eu
[ "$1" = -o ]
cp "$(dirname "$0")/analyser" "$2"
chmod +x "$2"
HELPER
chmod +x "$HOLBUILD_POLYC"

{
  printf '#!/usr/bin/env bash\nset -euo pipefail\nstate=%q\n' "$tmpdir"
  cat <<'HELPER'
request= response= minheap= maxheap=
while (( $# )); do
  case "$1" in
    --request) request=$2; shift 2 ;;
    --response) response=$2; shift 2 ;;
    --minheap) minheap=$2; shift 2 ;;
    --maxheap) maxheap=$2; shift 2 ;;
    --gcpercent) shift 2 ;;
    --version) echo 'holbuild-hol-analyser holbuild-hol-analyser-v2'; exit 0 ;;
    *) exit 79 ;;
  esac
done
[[ "$minheap" = 128 && "$maxheap" = 4096 && -f "$request" ]]
[[ ! -e "$response" ]] || exit 78
mode=$(cat "$state/mode")
if [[ "$mode" == spans-* ]] && ! grep -q 'boundaries-recovering' "$request"; then
  mode=deps
fi
printf '%s\n' "$(dirname "$request")" >> "$state/$mode.attempts"
case "$mode" in
  success|transient|killed|child-signal|signal|failure|pressure)
    printf 'helper stdout\n'
    printf 'helper stderr\n' >&2
    ;;
esac
case "$mode" in
  transient)
    if [[ $(wc -l < "$state/$mode.attempts") -eq 1 ]]; then
      printf 'stale response\n' > "$response"
      exit 137
    fi ;;
  killed)
    printf 'version 1\nok\nbegin-file 1\nend-file 1\nend\n' > "$response"
    exit 137 ;;
  spans-killed) exit 137 ;;
  child-signal) sh -c 'kill -KILL $$'; exit $? ;;
  signal) kill -KILL $$ ;;
  failure|spans-failure) exit 2 ;;
  pressure)
    printf 'oom 8\noom_kill 5\n' > "$state/group/memory.events"
    exit 2 ;;
  spans-cancel)
    if grep -q '/BScript.sml ' "$request"; then
      touch "$state/ready"
      while :; do sleep 1; done
    fi
    for _ in {1..100}; do
      [[ ! -e "$state/ready" ]] || break
      sleep 0.02
    done
    [[ -e "$state/ready" ]]
    ;;
  env)
    if [[ -v HOLBUILD_ACTION_ROOT ]]; then
      printf '%s %s %s %s\n' "$HOLBUILD_ACTION_ROOT" "$HOME" "$TMPDIR" \
        "${REMOTE_EXEC_WORKER_TOKEN-unset}" > "$state/env"
    fi ;;
esac
{
  printf 'version 1\nok\n'
  while IFS=' ' read -r record id _; do
    if [[ "$record" = file ]]; then
      printf 'begin-file %s\n' "$id"
      case "$mode" in
        parser) printf 'parse-error bad-source\n' ;;
        spans-recovered) printf 'parse-error bad-source\nterminations-error bad-termination\n' ;;
      esac
      printf 'end-file %s\n' "$id"
    fi
  done < "$request"
  printf 'end\n'
} > "$response"
HELPER
} > "$tmpdir/analyser"

project=$tmpdir/project
write_simple_project "$project" analyser-failure
export HOLBUILD_TEST_CGROUP=
log=$tmpdir/build.log

select_mode() {
  local mode=$1
  printf '%s\n' "$mode" > "$tmpdir/mode"
  printf '(* fixture: %s *)\nopen HolKernel Parse boolLib bossLib;\nval _ = new_theory "A";\nval _ = export_theory ();\n' \
    "$mode" > "$project/src/AScript.sml"
}

check_attempts() {
  local attempts=$tmpdir/$1.attempts
  local expected=$2
  [[ $(wc -l < "$attempts") -eq $expected ]]
  [[ $(sort -u "$attempts" | wc -l) -eq $expected ]]
  while IFS= read -r dir; do
    [[ ! -e "$dir" ]] || { echo "analyser attempt directory remains: $dir" >&2; exit 1; }
  done < "$attempts"
}

run_fails() {
  if (cd "$project" && "$HOLBUILD_BIN" "$@") > "$log" 2>&1; then
    echo "expected analyser failure for $(cat "$tmpdir/mode")" >&2
    cat "$log" >&2
    exit 1
  fi
}

for mode in success transient; do
  select_mode "$mode"
  (cd "$project" && "$HOLBUILD_BIN" build --dry-run ATheory) > "$log" 2>&1
  if [[ "$mode" = transient ]]; then
    check_attempts "$mode" 2
    [[ $(grep -c '^helper stdout$' "$log") -eq 2 ]]
    require_grep 'retrying analyser (1/2)' "$log"
    [[ $(grep -c '^helper stderr$' "$log") -eq 2 ]]
  else
    check_attempts "$mode" 1
    [[ $(grep -c '^helper stderr$' "$log") -eq 1 ]]
  fi
done

for mode in killed child-signal signal; do
  select_mode "$mode"
  run_fails build --dry-run ATheory
  check_attempts "$mode" 3
  require_grep 'helper stderr' "$log"
  require_grep 'kill cause unknown' "$log"
  if [[ "$mode" = signal ]]; then
    require_grep 'signal 9 (SIGKILL)' "$log"
  else
    require_grep 'exit status 137' "$log"
  fi
done

select_mode failure
run_fails build --dry-run ATheory
check_attempts failure 1
require_grep 'exit status 2' "$log"
require_grep 'helper stderr' "$log"
require_grep 'cgroup memory.events unavailable' "$log"

select_mode pressure
export HOLBUILD_TEST_CGROUP=$tmpdir/group/child
printf 'oom 7\noom_kill 3\n' > "$tmpdir/group/memory.events"
run_fails build --dry-run ATheory
check_attempts pressure 1
require_grep 'shared cgroup pressure (not victim attribution)' "$log"
require_grep 'oom=7->8 (delta 1), oom_kill=3->5 (delta 2)' "$log"
printf 'oom invalid\noom_kill -3\n' > "$tmpdir/group/memory.events"
run_fails build --dry-run ATheory
check_attempts pressure 2
require_grep 'cgroup memory.events unavailable' "$log"
export HOLBUILD_TEST_CGROUP=

select_mode parser
run_fails build --dry-run ATheory
require_grep 'parse-error' "$log"
check_attempts parser 1

for mode in spans-killed spans-failure; do
  select_mode "$mode"
  run_fails build --tactic-timeout 1 ATheory
  require_grep 'cannot enforce requested tactic timeout' "$log"
  if [[ "$mode" = spans-killed ]]; then
    check_attempts "$mode" 3
  else
    check_attempts "$mode" 1
    require_grep 'exit status 2' "$log"
  fi
done

select_mode spans-recovered
(cd "$project" && "$HOLBUILD_BIN" build ATheory) > "$log" 2>&1
check_attempts spans-recovered 1
require_grep 'using recovered theorem boundaries' "$log"
require_grep 'bad-source' "$log"
require_grep 'building without termination goal diagnostics' "$log"
require_grep 'bad-termination' "$log"
require_grep 'ATheory built' "$log"

select_mode spans-cancel
printf 'val _ = raise Fail "stop other analyser";\n' >> "$project/src/AScript.sml"
printf 'open HolKernel Parse boolLib bossLib;\nval _ = new_theory "B";\nval _ = export_theory ();\n' > "$project/src/BScript.sml"
status=0
(cd "$project" && timeout 15 "$HOLBUILD_BIN" -j2 build --fail-fast ATheory BTheory) > "$log" 2>&1 || status=$?
[[ "$status" -eq 1 && -e "$tmpdir/ready" ]] || { cat "$log" >&2; exit 1; }
check_attempts spans-cancel 2
require_grep 'stop other analyser' "$log"

rm "$project/src/BScript.sml"
select_mode env
start_remote_cache_server "$tmpdir/remote" "$tmpdir/cache-server"
batch=$tmpdir/batch
(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" action-spec --upload ATheory) > "$batch"
digest=$(awk '$1 == "action" {print $4}' "$batch")
[[ -n "$digest" ]]
worker=$tmpdir/worker
mkdir "$worker"
(cd "$worker" && HOLBUILD_EXEC_TRUSTED_HOL_REPOSITORIES='*' REMOTE_EXEC_WORKER_TOKEN=worker-sentinel \
  "$HOLBUILD_BIN" --remote-cache "$remote_url" exec-action "$digest" --cache-limit-gb 1000) > "$log" 2>&1
action=$HOLBUILD_CACHE/action
home=$action/.holbuild/sandbox-home
expected="$action $home $home/tmp unset"
if [[ $(cat "$tmpdir/env") != "$expected" ]]; then
  echo "unexpected analyser environment:" >&2
  cat "$tmpdir/env" >&2
  exit 1
fi

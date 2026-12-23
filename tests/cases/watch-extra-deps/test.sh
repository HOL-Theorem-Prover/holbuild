#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "$0")/../../lib.sh"

HOLBUILD_BIN=$1
WATCH_HOLBUILD_BIN=${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}

tmpdir=$(make_temp_dir)
watch_pid=""

cleanup() {
  cleanup_pids TERM "$watch_pid"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

command -v inotifywait >/dev/null || {
  echo "watch-extra-deps test requires inotifywait" >&2
  exit 1
}

# Extra inputs outside the members: ones named by globs in the manifest, one
# declared in the source.  Changing any must trigger a rebuild, including
# creating the missing directory of a glob whose parent exists.
project=$tmpdir/project
mkdir -p "$project/data" "$project/extra" "$project/more"
write_simple_project "$project" watch-extra-deps
cat >> "$project/holproject.toml" <<'TOML'

[actions.ATheory]
extra_deps = ["data/*.txt", "more/tables/*.txt"]
TOML
cat > "$project/src/AScript.sml" <<'SML'
open HolKernel boolLib bossLib;
fun holbuild_extra_deps (_ : string list) = ()
val _ = holbuild_extra_deps ["../extra/table.txt"]
val _ = new_theory "A";
val trivial = Q.store_thm ("trivial", `T`, rw []);
val _ = export_theory ();
SML
echo v1 > "$project/data/table.txt"

watch_log=$tmpdir/watch.log
(cd "$project" && exec "$WATCH_HOLBUILD_BIN" build --watch ATheory) >"$watch_log" 2>&1 &
watch_pid=$!

wait_for_log_count "waiting for changes" "$watch_log" 1 90 "$watch_pid"
require_grep "build failed: extra dependency not found: .*extra/table.txt" "$watch_log"
sleep 1

echo v1 > "$project/extra/table.txt"
wait_for_log_count "waiting for changes" "$watch_log" 2 45 "$watch_pid"
require_grep "ATheory built" "$watch_log"
sleep 1

echo v2 > "$project/data/table.txt"
wait_for_log_count "waiting for changes" "$watch_log" 3 45 "$watch_pid"
sleep 1

echo v2 > "$project/extra/table.txt"
wait_for_log_count "waiting for changes" "$watch_log" 4 45 "$watch_pid"
sleep 1

mkdir "$project/more/tables"
echo v1 > "$project/more/tables/table.txt"
wait_for_log_count "waiting for changes" "$watch_log" 5 45 "$watch_pid"

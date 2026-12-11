#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "$0")/../../lib.sh"
WATCH_HOLBUILD_BIN=${REAL_HOLBUILD_BIN:-$1}

tmpdir=$(make_temp_dir)
watch_pid=
cleanup() {
  cleanup_pids TERM "$watch_pid"
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" watch-plain
source_file=$project/src/A.sml
echo 'structure A = struct val n = 1 end' > "$source_file"
log=$tmpdir/watch.log
(trap - INT; cd "$project" && exec "$WATCH_HOLBUILD_BIN" build --watch A) >"$log" 2>&1 &
watch_pid=$!

wait_for_log_count "waiting for changes" "$log" 1 60 "$watch_pid"
require_file "$project/.holbuild/obj/src/A.uo"
echo 'structure A = struct val n = 2 end' > "$source_file"
wait_for_log_count "A built" "$log" 2 45 "$watch_pid"
wait_for_log_count "waiting for changes" "$log" 2 45 "$watch_pid"

# A member directory is watched as well as its buildable sources.
echo 'notes' > "$project/src/notes.txt"
wait_for_log_count "waiting for changes" "$log" 3 45 "$watch_pid"

kill -INT "$watch_pid"
code=0
wait "$watch_pid" || code=$?
watch_pid=
[[ $code -eq 1 ]]
require_grep '^holbuild: interrupted$' "$log"

python3 - "$project" <<'PY'
import json
import pathlib
import sys

records = list((pathlib.Path(sys.argv[1]) / ".holbuild/commands").glob("*.json"))
record, = [json.loads(path.read_text()) for path in records]
first, second, third = record["plans"]
assert first["cold_worktree"] and not second["cold_worktree"], record
assert [source["name"] for source in second["changed_sources"]] == ["A"], record
assert not third["changed_sources"], record
assert record["exit_code"] == 1, record
PY

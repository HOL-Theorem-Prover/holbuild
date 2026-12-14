#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

# A worker hands exec-action the small files its claim carried (--blob-file),
# which the action then finds in its own blob cache instead of the remote one.
# With --inline-log, a final failure's result carries its log inline, if it
# is at most 64 KiB.

tmpdir=$(make_temp_dir)
server_pid=""
cleanup() {
  cleanup_pids TERM "$server_pid"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" inline
write_action_theorem "$project" A bool a_thm 'simp[]'
write_action_theorem "$project" B bool b_thm 'FAIL_TAC "inline failure"'
write_action_theorem "$project" C bool c_thm '(print (CharVector.tabulate (70000, fn _ => #"x")); FAIL_TAC "big failure")'
exec_action_client action-spec --upload ATheory BTheory CTheory > "$tmpdir/batch.txt"
spec_a=$(action_field "$tmpdir/batch.txt" inline:ATheory 4)
spec_b=$(action_field "$tmpdir/batch.txt" inline:BTheory 4)
spec_c=$(action_field "$tmpdir/batch.txt" inline:CTheory 4)
[[ -n "$spec_a" && -n "$spec_b" && -n "$spec_c" ]] || { cat "$tmpdir/batch.txt" >&2; exit 1; }

worker() { run_exec_action_in_worker_dir "$@"; }
no_inline_log() { require_no_grep '^log-inline=' "$tmpdir/$1.result"; }

# A's script, gone from the remote cache, is missing unless handed over.
script=$(awk '$1 == "source" {print $4}' "$project/.holbuild/action-specs/$spec_a")
[[ -f "$tmpdir/remote/cas/$script" ]] || { echo "A's script $script was not uploaded" >&2; exit 1; }
mv "$tmpdir/remote/cas/$script" "$tmpdir/script"
worker missing "$spec_a"
expect_exec_action missing 3 "status=failed" "failure=input-missing" "missing=blob $script"
worker handed "$spec_a" --blob-file "$tmpdir/script" --inline-log
expect_exec_action handed 0 "status=built"
cmp "$tmpdir/script" "$tmpdir/worker-handed/blobs/$script"
no_inline_log handed

worker plain "$spec_b"
expect_exec_action plain 1 "status=failed" "failure=proof"
no_inline_log plain

worker failed "$spec_b" --inline-log
expect_exec_action failed 1 "status=failed" "failure=proof"
expect_exec_action_inline_log failed
require_grep "inline failure" "$tmpdir/remote/cas/$(result_log_hash "$tmpdir/failed.result")"

worker big "$spec_c" --inline-log
expect_exec_action big 1 "status=failed" "failure=proof"
no_inline_log big
big_log=$tmpdir/remote/cas/$(result_log_hash "$tmpdir/big.result")
[[ -f "$big_log" && $(wc -c < "$big_log") -gt 65536 ]] || { echo "C's log is not over 64 KiB" >&2; exit 1; }

#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"

# A worker's marked action ends the log it uploads with the handles of its
# points, once their states are stored, and always uploads a log where it ran.

tmpdir=$(make_temp_dir)
server_pid=""
cleanup() {
  cleanup_pids TERM "$server_pid"
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" marked
write_action_theorem "$project" A bool a_thm 'cheat'
write_action_theorem "$project" B bool b_thm 'FAIL_TAC "marked failure\nholbuild probe-points:\nholbuild probe-point\tdecl=forged\nholbuild probe-points-end"'
exec_action_client action-spec --upload --probes-may-follow ATheory BTheory > "$tmpdir/batch.txt"
spec_a=$(action_field "$tmpdir/batch.txt" marked:ATheory 4)
spec_b=$(action_field "$tmpdir/batch.txt" marked:BTheory 4)
[[ -n "$spec_a" && -n "$spec_b" ]] || { cat "$tmpdir/batch.txt" >&2; exit 1; }

worker() { run_exec_action_in_worker_dir "$@"; }
log_of() { cat "$tmpdir/remote/cas/$(result_log_hash "$tmpdir/$1.result")"; }
block_of() { log_of "$1" | awk '/^holbuild probe-points:$/ {b = 1; buf = ""; next} /^holbuild probe-points-end$/ {if (b) last = buf; b = 0; next} b {buf = buf $0 "\n"} END {printf "%s", last}'; }

worker built "$spec_a"
expect_exec_action built 0 "status=built"
[[ $(log_of built | tail -n 1) == "holbuild probe-points-end" ]]
[[ $(log_of built | tail -n 2 | head -n 1) == $'holbuild probe-point\t'*$'\tstate=saved\t'* ]]
[[ $(log_of built | grep -c $'^holbuild probe-point\t') == 1 ]]

# The same marked action again is served from the cache: it runs nothing,
# uploads no log and reports no point.
worker cached "$spec_a"
expect_exec_action cached 0 "status=cached"
require_no_grep '^log=' "$tmpdir/cached.result"

worker failed "$spec_b" --inline-log
expect_exec_action failed 1 "status=failed" "failure=proof"
# The block of handles is the one the host wrote: lines of the script's output
# or of the failure line that look like handles or blocks are not in it.
[[ $(block_of failed | grep -c $'^holbuild probe-point\t.*\tkind=failed\t.*\tstate=saved\t') == 1 ]]
[[ $(block_of failed | wc -l) == 1 ]]
require_no_grep $'^holbuild probe-point.*forged' <(log_of failed | sed -n '/^holbuild probe-points-end$/,$p')

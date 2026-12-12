#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/exec_action.sh
source "$SCRIPT_DIR/../../lib/exec_action.sh"
# shellcheck source=../../lib/remote_exec.sh
source "$SCRIPT_DIR/../../lib/remote_exec.sh"

# A worker's marked action ends the log it uploads with the handles of its
# points, once their states are stored, and always uploads a log where it ran.

tmpdir=$(make_temp_dir)
server_pid=""
coordinator_pid=""
cleanup() {
  cleanup_pids TERM "$server_pid" "$coordinator_pid"
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" marked
write_action_theorem "$project" A bool a_thm 'cheat'
printf '%s\n' 'val _ = print "holbuild proof-execution user message\n";' >> "$project/src/AScript.sml"
write_action_theorem "$project" B bool b_thm "$(printf 'ALL_TAC >> %.0s' {1..86})"'(
  print "holbuild proof-execution failed unexpectedly\nholbuild probe-points-end warning\n";
  FAIL_TAC "marked failure")'
write_action_theorem "$project" C bool c_thm \
  'ALL_TAC >> (fn goal => (Posix.Process.kill (Posix.Process.K_PROC (Posix.ProcEnv.getpid ()), Posix.Signal.kill); ALL_TAC goal))'
exec_action_client action-spec --upload --probes-may-follow ATheory BTheory CTheory > "$tmpdir/batch.txt"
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
[[ $(log_of failed | tail -n 1) == "holbuild probe-points-end" ]]
[[ $(block_of failed | grep -c $'^holbuild probe-point\t.*\tkind=failed\t.*\tstate=saved\t') == 1 ]]
[[ $(block_of failed | wc -l) == 1 ]]
log_of failed > "$tmpdir/marked-failure.log"
[[ $(grep -c $'^holbuild proof-execution\t' "$tmpdir/marked-failure.log") == 87 ]]

# A non-proof batch verdict prints the retained worker log through the bounded
# diagnostic tail. Attaching is done by a client that did not mark the build.
state=$tmpdir/coordinator
mkdir -p "$state"
cp "$tmpdir/batch.txt" "$state/marked.batch"
key_b=$(action_field "$tmpdir/batch.txt" marked:BTheory 2)
log_b=$(result_log_hash "$tmpdir/failed.result")
cat > "$state/marked.events" <<EVENTS
{"type":"action","input_key":"$key_b","theory":"marked:BTheory","state":"failed","last_failure":"internal","log_sha256":"$log_b"}
{"type":"batch","state":"failed"}
EVENTS
start_stub_coordinator "$state" /bin/false
status=0
exec_action_client build --remote-exec "$coordinator" --remote-only --attach marked BTheory \
  > "$tmpdir/attach.log" 2>&1 || status=$?
[[ $status == 75 ]] || { cat "$tmpdir/attach.log" >&2; exit 1; }
require_grep '^--- child log tail ---$' "$tmpdir/attach.log"
require_grep '^holbuild failed tactic top input goal:$' "$tmpdir/attach.log"
require_grep '^marked failure$' "$tmpdir/attach.log"
require_grep '^holbuild proof-execution failed unexpectedly$' "$tmpdir/attach.log"
require_grep '^holbuild probe-points-end warning$' "$tmpdir/attach.log"
require_no_grep $'^holbuild proof-execution\t' "$tmpdir/attach.log"
require_no_grep '^holbuild probe-points-end$' "$tmpdir/attach.log"

# A client echoing a successful marked worker's full log keeps user output.
cp "$tmpdir/batch.txt" "$state/echoed.batch"
key_a=$(action_field "$tmpdir/batch.txt" marked:ATheory 2)
log_a=$(result_log_hash "$tmpdir/built.result")
cat > "$state/echoed.events" <<EVENTS
{"type":"action","input_key":"$key_a","theory":"marked:ATheory","state":"done","log_sha256":"$log_a"}
{"type":"batch","state":"done"}
EVENTS
HOLBUILD_ECHO_CHILD_LOGS=1 exec_action_client --json build --remote-exec "$coordinator" \
  --remote-only --force=theory --attach echoed ATheory > "$tmpdir/echoed.log" 2>&1 ||
  { cat "$tmpdir/echoed.log" >&2; exit 1; }
require_grep 'holbuild proof-execution user message' "$tmpdir/echoed.log"
require_no_grep 'holbuild proof-executions-v1' "$tmpdir/echoed.log"
require_no_grep 'holbuild proof-execution\\t\|holbuild probe-point\\t' "$tmpdir/echoed.log"
require_no_grep 'holbuild probe-points-end' "$tmpdir/echoed.log"

worker killed "$(action_field "$tmpdir/batch.txt" marked:CTheory 4)"
expect_exec_action killed 3 "status=failed" "failure=internal"
require_grep '^proof-attempt=' "$tmpdir/killed.result"
log_of killed > "$tmpdir/killed-action.log"
require_grep $'^holbuild proof-execution\t.*\tfinished$' "$tmpdir/killed-action.log"
[[ $(grep -c $'^holbuild proof-execution\t.*\tfinished$' "$tmpdir/killed-action.log") == 1 ]]

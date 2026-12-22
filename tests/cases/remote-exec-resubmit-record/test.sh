#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/remote_exec.sh
source "$SCRIPT_DIR/../../lib/remote_exec.sh"

# Every spec names its dependency lines as a blob of their own.
export HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0
export HOLBUILD_NO_BLOB_HARDLINKS=0

# check's own switch, never the caller's.
unset REMOTE_ONLY
tmpdir=$(make_temp_dir)
cleanup() {
  rm -f "${state:-$tmpdir}/hang" "${state:-$tmpdir}/hold"
  cleanup_pids TERM "${server_pid:-}" "${coordinator_pid:-}" "${held_pid:-}"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$tmpdir/control"
use_case_cache "$tmpdir/cache"

# Stand-in workers: run each action with exec-action, in order, until one
# fails; a theory named in fail-missing ("THEORY blob SHA256") is first
# reported missing that blob, once, and one named in fail-kind ("THEORY
# KIND") fails once with that kind and no log, as a worker out of memory.
# With inline-log, exec-action puts a failed action's log in its result,
# and the log then leaves the remote cache.  A batch run with
# control/overlap-gets-next arms that gate in the stub cache for the
# client's reads after the batch.
state=$tmpdir/coordinator
mkdir -p "$state" "$tmpdir/worker-cwd"
link_hol_toolchain_cache "$tmpdir/worker-cache"
cat > "$tmpdir/run-batch" <<SH
#!/usr/bin/env bash
set -eu
source "$SCRIPT_DIR/../../lib/remote_exec.sh"
mapfile -t blobs < <(inline_blob_args "\$1")
cd "$tmpdir/worker-cwd"
awk '\$1 == "action" { print \$2, \$4, \$5 }' "\$1" | while read -r key spec theory; do
  if [[ -e "$state/fail-missing" && "\$(cut -d' ' -f1 "$state/fail-missing")" == "\$theory" ]]; then
    cut -d' ' -f2- "$state/fail-missing" > "$state/missing"
    rm "$state/fail-missing"
    exit 1
  fi
  if [[ -e "$state/fail-kind" && "\$(cut -d' ' -f1 "$state/fail-kind")" == "\$theory" ]]; then
    printf 'result\nstatus=failed\nfailure=%s\n' "\$(cut -d' ' -f2 "$state/fail-kind")" > "$state/result-\$key"
    rm "$state/fail-kind"
    exit 1
  fi
  if [[ -e "$state/skip-output" && "\$(cat "$state/skip-output")" == "\$theory" ]]; then
    rm "$state/skip-output"
    continue
  fi
  status=0
  HOLBUILD_CACHE="$tmpdir/worker-cache" "$HOLBUILD_BIN" --remote-cache "$remote_url" \
    exec-action "\$spec" --cache-limit-gb 1000 --result "$tmpdir/worker.result" "\${blobs[@]}" \
    \$([[ ! -e "$state/inline-log" ]] || echo --inline-log) >> "$tmpdir/worker.log" 2>&1 || status=\$?
  cp "$tmpdir/worker.result" "$state/result-\$key"
  log=\$(sed -n 's/^log=\([0-9a-f]*\).*/\1/p' "$tmpdir/worker.result")
  if [[ -n \$log && -e "$state/inline-log" ]]; then
    echo "\$log" > "$state/inlined"
    rm "$tmpdir/remote/cas/\$log"
  fi
  if grep -q '^failure=input-missing' "$tmpdir/worker.result"; then
    sed -n 's/^missing=//p' "$tmpdir/worker.result" > "$state/missing"
  fi
  [[ \$status -eq 0 ]] || exit 1
done
echo "batch ran" >> "$request_log"
[[ ! -e "$tmpdir/control/overlap-gets-next" ]] || mv "$tmpdir/control/overlap-gets-next" "$tmpdir/control/overlap-gets"
SH
chmod +x "$tmpdir/run-batch"
start_stub_coordinator "$state" "$tmpdir/run-batch"
export HOLBUILD_TEST_RETRY_DELAYS=0,0,0,0

project=$tmpdir/project
write_simple_project "$project" rr
write_action_theorem "$project" A bool a_thm 'simp[]'

write_b() {
  write_action_theorem "$project" B "${2:-A}" b_thm "${3:-ACCEPT_TAC a_thm} (* $1 *)"
}

# check NAME EXPECTED-EXIT [BUILD-ARGS...]: a remote check of BTheory
# (--remote-only unless REMOTE_ONLY says otherwise), its
# output in NAME.log, its command summary in NAME.json and its PID in NAME.pid;
# it runs the binary itself, not the suite's timing wrapper, for its own
# PID's record.
check() {
  local name=$1 code=$2 status=0
  shift 2
  local target=${build_target-BTheory}
  local -a deadline=()
  if [[ -n ${check_deadline:-} ]]; then deadline=(timeout -k 5 "$check_deadline"); fi
  (cd "$project" && HOLBUILD_COMMAND_RECORD="$tmpdir/$name.json" exec "${deadline[@]}" bash -c '
    echo "$BASHPID" > "$1"
    shift
    HOLBUILD_COMMAND_RECORD_PID=$BASHPID exec "$@"
  ' _ "$tmpdir/$name.pid" "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$remote_url" build \
    --remote-exec "$coordinator" ${REMOTE_ONLY---remote-only} "$@" ${target:+"$target"}) \
    > "$tmpdir/$name.log" 2>&1 || status=$?
  if [[ $status -ne $code ]]; then
    echo "$name exited $status, wanted $code" >&2
    cat "$tmpdir/$name.log" >&2
    exit 1
  fi
}

resubmit() {
  python3 - "$tmpdir/$1.json" "$2" "${3:-}" <<'PY'
import json
import sys

with open(sys.argv[1]) as summary:
    resubmit = json.load(summary)["resubmit_shadow"]
assert resubmit["state"] == sys.argv[2], resubmit
assert type(resubmit["fast_ms"]) is int and resubmit["fast_ms"] >= 0, resubmit
assert resubmit.keys() <= {"state", "reason", "fast_ms"}, resubmit
if sys.argv[3]:
    assert resubmit["reason"] == sys.argv[3], resubmit
PY
}

# Rewrites one item of the newest re-submit record: on line TAG, in field
# FIELD, the item starting PREFIX gets the value VALUE.
spoil_record() {
  python3 - "$project/.holbuild/resubmit" "$@" <<'PY'
import os, sys
directory, tag, field, prefix, value = sys.argv[1:]
path = max((os.path.join(directory, name) for name in os.listdir(directory)), key=os.path.getmtime)
lines = open(path).read().split("\n")
for i, line in enumerate(lines):
    if line.startswith(tag):
        fields = line[1:].split("\x01")
        items = fields[int(field)].split("\x02")
        items = [prefix + value if item.startswith(prefix) else item for item in items]
        assert any(item == prefix + value for item in items), (line, prefix)
        fields[int(field)] = "\x02".join(items)
        lines[i] = tag + "\x01".join(fields)
open(path, "w").write("\n".join(lines))
PY
}

# The curl command cannot reuse connections across requests, so it skips warm-up.
require_one_coordinator_connection() {
  local first_line=$(($1 + 1))
  tail -n "+$first_line" "$state/connections.log" | awk -v curl="${HOLBUILD_TEST_LIBCURL:+1}" '
    { port[NR] = $1; request[NR] = $2 " " $3 }
    END { if (curl) exit !(NR == 2 && request[1] ~ /^POST \/v1\/batches\?/ &&
                           request[2] ~ /^GET \/v1\/batches\/[^\/]+\/events$/)
          exit !(NR == 3 && request[1] == "GET /v1/batches" && request[2] ~ /^POST \/v1\/batches\?/ &&
                 request[3] ~ /^GET \/v1\/batches\/[^\/]+\/events$/ && port[1] == port[2] && port[2] == port[3]) }' ||
    { echo "the fast path's coordinator requests did not share one connection:" >&2
      tail -n "+$first_line" "$state/connections.log" >&2; return 1; }
}

# The first check sends A and B, of which no record is written; the second
# sends B alone and writes the record the third uses.
write_b 0
check first 0
resubmit first declined "no re-submit record"
[[ ! -d "$project/.holbuild/resubmit" ]] || { echo "record written for a batch of two" >&2; exit 1; }
write_b 1
check second 0
resubmit second declined "no re-submit record"
[[ -n $(ls "$project/.holbuild/resubmit") ]] || { echo "no re-submit record" >&2; exit 1; }
echo "PASS record written for a batch of the target alone"

# A failure without a reportable log asks for a local build.
echo "rr:BTheory memory" > "$state/fail-kind"
write_b 3m
check memory 75
resubmit memory submitted

# The fast path sends one batch before planning and skips export.
batches_before=$(ls "$state"/*.batch | wc -l)
write_b 2u
# The next no-op must be able to trust the recorded source stat.
sleep 2
requests_before=$(wc -l < "$state/requests.log")
connections_before=$(wc -l < "$state/connections.log")
touch "$tmpdir/control/overlap-gets-next"
HOLBUILD_TIMING_LOG="$tmpdir/fast.timing" check fast 0
rm "$tmpdir/control/overlap-gets"
require_one_coordinator_connection "$connections_before"
# The submission's wait for the warm-up is timed.
require_grep "name=remote_exec.warm" "$tmpdir/fast.timing"
require_grep "name=remote_exec.hydrate" "$tmpdir/fast.timing"
# The changed outputs download once, while the logs restore: the action's
# GET and the log's were open at once.
[[ $(cat "$tmpdir/control/overlap-gets-ac-met" "$tmpdir/control/overlap-gets-cas-met") == $'yes\nyes' ]] ||
  { echo "the action was not looked up while the log downloaded:" >&2; cat "$request_log" >&2; exit 1; }
[[ $(awk '/^batch ran$/ { gets = 0 } /^GET \/ac\// { gets++ } END { print gets }' "$request_log") -eq 1 ]] ||
  { echo "the passed action's outputs were not looked up once:" >&2; cat "$request_log" >&2; exit 1; }
require_submit_probes "$state/requests.log" "$requests_before" true
resubmit fast submitted
! grep -q "name=action_spec.export" "$tmpdir/fast.timing" || { echo "the full path exported" >&2; exit 1; }
submit_at=$(grep -o 'name=[a-z_.]*' "$tmpdir/fast.timing" | grep -n -m1 -x 'name=remote_exec.submit' | cut -d: -f1 || true)
plan_at=$(grep -o 'name=[a-z_.]*' "$tmpdir/fast.timing" | grep -n -m1 -x 'name=plan.record' | cut -d: -f1 || true)
[[ -n $submit_at && -n $plan_at && $submit_at -lt $plan_at ]] ||
  { echo "the batch wasn't sent before planning: submit at ${submit_at:-none}, plan.record at ${plan_at:-none}" >&2; exit 1; }
[[ $(ls "$state"/*.batch | wc -l) -eq $((batches_before + 1)) ]] || { echo "not one batch sent" >&2; exit 1; }
# What the restore would find up to date was checked while the batch ran.
require_grep "name=remote_exec.settled" "$tmpdir/fast.timing"

sibling=$tmpdir/sibling
mkdir "$sibling"
cp -R "$project/holproject.toml" "$project/src" "$sibling/"
a_dat=$project/.holbuild/obj/src/ATheory.dat
a_mtime=$(stat -c %y "$a_dat")
project=$sibling check sibling-restore 0
require_grep 'ATheory restored from cache' "$tmpdir/sibling-restore.log"
[[ "$a_dat" -ef "$sibling/.holbuild/obj/src/ATheory.dat" && $(stat -c %y "$a_dat") > "$a_mtime" ]] || {
  echo "the sibling restore did not refresh the shared theory inode" >&2
  exit 1
}
(cd "$project" && "$HOLBUILD_BIN" gc) > "$tmpdir/gc.log" 2>&1
require_grep 'cache gc: removed' "$tmpdir/gc.log"
check after-sibling-gc 0 --verbose
require_grep 'from record (0 files rehashed, 0 keys changed)' "$tmpdir/after-sibling-gc.log"

write_b 3u A 'FAIL_TAC "edit 3u"'
# The plan, made while the batch runs, is held at a gate nobody opens: the
# failure is reported without it.
mkfifo "$tmpdir/fail-plan-gate"
cp "$project/.holbuild/command-sources" "$tmpdir/sources-before"
requests_before=$(wc -l < "$state/requests.log")
connections_before=$(wc -l < "$state/connections.log")
HOLBUILD_TEST_RESUBMIT_PLAN_GATE=$tmpdir/fail-plan-gate \
  HOLBUILD_TIMING_LOG="$tmpdir/fast-fail.timing" check fast-fail 1 --json --no-probe
require_submit_probes "$state/requests.log" "$requests_before" false
require_one_coordinator_connection "$connections_before"
# The edited script's hash is one line added to the planned sources' record.
python3 - "$tmpdir/sources-before" "$project/.holbuild/command-sources" "$(sha256sum "$project/src/BScript.sml" | cut -d' ' -f1)" <<'PY'
import sys
before, after, hash = open(sys.argv[1]).read(), open(sys.argv[2]).read(), sys.argv[3]
assert after.startswith(before) and after[len(before):].count("\n") == 1, (before, after)
assert after[len(before):].rstrip("\n").endswith(hash), after[len(before):]
PY
resubmit fast-fail submitted
require_grep 'edit 3u' "$tmpdir/fast-fail.log"
echo "PASS fast path's action is the one sent, on a pass and a failure"

# A proof failure of the fast batch's action is reported from
# the record alone: no plan, no restore.  The summary still records the
# edited script.
for phase in plan.record build.execute; do
  ! grep -q "name=$phase\b" "$tmpdir/fast-fail.timing" || { echo "fast-fail ran $phase" >&2; exit 1; }
done
# So does a plan let reach its record's write before the batch's answer.
write_b 3h A 'FAIL_TAC "edit 3h"'
touch "$state/hold"
HOLBUILD_TIMING_LOG="$tmpdir/fast-fail-ahead.timing" check fast-fail-ahead 1 &
held_pid=$!
for _ in {1..600}; do
  grep -q "name=plan.record.build" "$tmpdir/fast-fail-ahead.timing" 2>/dev/null && break
  sleep 0.1
done
rm "$state/hold"
wait "$held_pid"
require_grep "name=plan.record.build" "$tmpdir/fast-fail-ahead.timing"
require_grep 'edit 3h' "$tmpdir/fast-fail-ahead.log"
for phase in plan.record.write build.execute; do
  ! grep -q "name=$phase\b" "$tmpdir/fast-fail-ahead.timing" || { echo "fast-fail-ahead ran $phase" >&2; exit 1; }
done
python3 - "$tmpdir/fast-fail.json" "$tmpdir/fast-fail.log" "$project/src/BScript.sml" <<'PY'
import json, sys
from pathlib import Path

record = json.load(open(sys.argv[1]))
assert record["local_hol_starts"] == 0, record
assert {"resubmit.fast", "remote_exec.submit", "remote_exec.report"} <= {p["name"] for p in record["client_phases"]}, record
[plan] = record["plans"]
changed = [source["path"] for source in plan["changed_sources"]]
assert changed == ["src/BScript.sml"], plan
assert plan["source_hashes_complete"] and plan["selected_sources"] == 2, plan
events = [json.loads(line) for line in Path(sys.argv[2]).read_text().splitlines()]
failure, = [event for event in events if event["event"] == "node_failed"]
assert failure["target"] == "BTheory", failure
assert failure["source_path"] == str(Path(sys.argv[3]).resolve()), failure
PY
# An ancestor's output lost here stays lost through such a failure, and a
# passing check restores it.
require_file "$a_dat"
rm "$a_dat"
write_b 3v A 'FAIL_TAC "edit 3v"'
check fast-fail-lost 1
resubmit fast-fail-lost submitted
require_grep 'edit 3v' "$tmpdir/fast-fail-lost.log"
[[ ! -e $a_dat ]] || { echo "a failed fast check restored an ancestor" >&2; exit 1; }
write_b 3w
check fast-repair 0
resubmit fast-repair submitted
require_file "$a_dat"
# So does one whose outputs are of another build of it.
a_meta=$project/.holbuild/dep/rr/src/AScript.sml.key
a_input_key=$(sed -n 's/^input_key=//p' "$a_meta")
stale_key=${a_input_key//?/0}
sed -i "s/^input_key=.*/input_key=$stale_key/" "$a_meta"
write_b 3y A 'FAIL_TAC "edit 3y"'
check fast-fail-stale 1
resubmit fast-fail-stale submitted
require_grep 'edit 3y' "$tmpdir/fast-fail-stale.log"
require_grep "^input_key=$stale_key" "$a_meta"
write_b 3z
check fast-repair-stale 0
resubmit fast-repair-stale submitted
require_grep "^input_key=$a_input_key" "$a_meta"
# Without the earlier plan's source observations the check plans as before.
rm "$project/.holbuild/command-sources"
write_b 3x A 'FAIL_TAC "edit 3x"'
HOLBUILD_TIMING_LOG="$tmpdir/fast-fail-planned.timing" check fast-fail-planned 1
resubmit fast-fail-planned submitted
require_grep 'edit 3x' "$tmpdir/fast-fail-planned.log"
require_grep "name=plan.record" "$tmpdir/fast-fail-planned.timing"
# So does one where a source in the cone was rewritten as it was: another
# build may have seen it otherwise.
touch "$project/src/AScript.sml"
write_b 3r A 'FAIL_TAC "edit 3r"'
HOLBUILD_TIMING_LOG="$tmpdir/fast-fail-touched.timing" check fast-fail-touched 1
resubmit fast-fail-touched submitted
require_grep 'edit 3r' "$tmpdir/fast-fail-touched.log"
require_grep "name=build.execute" "$tmpdir/fast-fail-touched.timing"
# A failing check that plans writes the record the next failing check takes.
# Past the racy window of the touch above, so that record holds A's stat.
sleep 2
rm -r "$project/.holbuild/resubmit"
write_b 3f A 'FAIL_TAC "edit 3f"'
check full-fail 1
resubmit full-fail declined "no re-submit record"
[[ -n $(ls "$project/.holbuild/resubmit") ]] || { echo "a failing check wrote no re-submit record" >&2; exit 1; }
write_b 3g A 'FAIL_TAC "edit 3g"'
HOLBUILD_TIMING_LOG="$tmpdir/fast-after-full-fail.timing" check fast-after-full-fail 1
resubmit fast-after-full-fail submitted
! grep -q "name=build.execute" "$tmpdir/fast-after-full-fail.timing" || { echo "fast-after-full-fail restored" >&2; exit 1; }
echo "PASS a fast proof failure is reported without planning or restoring"

(
  project=$tmpdir/trace-project
  build_target=TraceTheory
  write_simple_project "$project" rrtrace
  write_action_theorem "$project" Trace bool traced_proof 'simp[]'
  check trace-seed 0 --trace-steps
  trace_dir=$project/.holbuild/logs/current/rrtrace/TraceTheory
  require_file "$trace_dir/proof-trace.log"
  write_action_theorem "$project" Trace bool traced_proof 'FAIL_TAC "failed traced retry"'
  HOLBUILD_TIMING_LOG=$tmpdir/trace-failure.timing check trace-failure 1 --trace-steps
  resubmit trace-failure submitted
  require_no_grep 'name=build.execute' "$tmpdir/trace-failure.timing"
  require_grep 'failed traced retry' "$trace_dir/build.log"
  require_no_file "$trace_dir/proof-trace.log"
)

# The fast path's spec and script ride inline in its batch, as well as in
# the remote cache before the submit.
last_batch() { grep -o 'remote batch b[0-9]*' "$tmpdir/$1.log" | tail -1 | cut -d' ' -f3; }
inline_shas() { awk '$1 == "inline" { print $2 }' "$state/$(last_batch "$1").batch"; }
echo "ls '$tmpdir/remote/cas' > '$state/cas-at-submit'" > "$state/on-submit"
write_b 3i
check inline 0
resubmit inline submitted
script_sha=$(sha256sum "$project/src/BScript.sml" | cut -d' ' -f1)
spec_sha=$(awk '$1 == "action" { print $4 }' "$state/$(last_batch inline).batch")
[[ $(inline_shas inline | sort) == $(printf '%s\n' "$script_sha" "$spec_sha" | sort) ]] ||
  { echo "inline files: $(inline_shas inline | tr '\n' ' '), wanted the script and the spec" >&2; exit 1; }
require_grep "^$script_sha$" "$state/cas-at-submit"
require_grep "^$spec_sha$" "$state/cas-at-submit"
# A coordinator that refuses inline files gets the batch without them.
touch "$state/refuse-inline"
submits_before=$(wc -l < "$state/submitted-ids")
write_b 3j
check inline-refused 0
rm "$state/refuse-inline"
resubmit inline-refused submitted
[[ $(wc -l < "$state/submitted-ids") -eq $((submits_before + 2)) ]] || { echo "not two submits" >&2; exit 1; }
[[ -z $(inline_shas inline-refused) ]] || { echo "the retry sent inline files" >&2; exit 1; }
# A script over 64 KiB is not inlined.
write_b "3k $(head -c 70000 /dev/zero | tr '\0' x)"
check inline-large 0
resubmit inline-large submitted
require_grep "^$(sha256sum "$project/src/BScript.sml" | cut -d' ' -f1)$" "$state/cas-at-submit"
[[ $(inline_shas inline-large) == $(awk '$1 == "action" { print $4 }' "$state/$(last_batch inline-large).batch") ]] ||
  { echo "inline files: $(inline_shas inline-large | tr '\n' ' '), wanted the spec alone" >&2; exit 1; }
rm "$state/on-submit"
echo "PASS small files ride inline in the fast path's batch"

# A proof failure whose final event carries its log is reported from that
# log, which the remote cache no longer holds, and the log stays in the
# local blob store.
touch "$state/inline-log"
write_b 3d A 'FAIL_TAC "edit 3d"'
check inline-log-fast 1
resubmit inline-log-fast submitted
require_grep 'edit 3d' "$tmpdir/inline-log-fast.log"
[[ -f $HOLBUILD_CACHE/blobs/$(< "$state/inlined") ]] || { echo "the inline log is not in the local blob store" >&2; exit 1; }
# Attached where the log can't be kept, the follow still ends and reports
# the failure; the log is then nowhere to fetch.
: > "$tmpdir/not-a-dir"
TMPDIR=$tmpdir/not-a-dir check inline-log-no-tmp 75 --attach "$(last_batch inline-log-fast)"
require_grep 'remote failure summary: 1 failed' "$tmpdir/inline-log-no-tmp.log"
require_no_grep 'SysErr' "$tmpdir/inline-log-no-tmp.log"
rm "$state/inline-log"
echo "PASS a proof failure is reported from the log its final event carried"

# The full path replaces a fast action whose input key differs.
spoil_record a 0 kind= other
write_b 5k
check plan-key 0
# The fast batch, sent first and followed to its end before planning, isn't
# cancelled; the full path's, which decides, carries the plan's key.
mapfile -t sent < <(grep -o 'remote batch b[0-9]*' "$tmpdir/plan-key.log" | cut -d' ' -f3)
[[ ${#sent[@]} -eq 2 ]] || { echo "wanted the fast and the full batch: ${sent[*]}" >&2; exit 1; }
fast_key=$(awk '$1 == "action" { print $2 }' "$state/${sent[0]}.batch")
plan_key=$(awk '$1 == "action" { print $2 }' "$state/${sent[1]}.batch")
[[ $fast_key != "$plan_key" ]] || { echo "the two batches sent the same input key" >&2; exit 1; }
resubmit plan-key declined "the plan's input key differs"
require_grep 'could not fetch the remote build log for rr:BTheory.*could not match the action to the build plan' "$tmpdir/plan-key.log"
! grep -q "/cancel" "$state/requests.log" || { echo "a batch was cancelled" >&2; exit 1; }
echo "PASS a differing input key replaces the fast batch"

# Declines, each with its reason.
spoil_record I 0 action-toolchain= other
write_b 6
check toolchain-key 0
resubmit toolchain-key declined "the action toolchain key changed"
spoil_record I 0 runtime= other
write_b 7
check runtime 0
resubmit runtime declined "the runtime identity changed"
# Each set of options keeps its own record, so switching back finds the
# old one.
write_b 8
check option 0 -j1
resubmit option declined "the execution options changed"
write_b 9
check reset 0
resubmit reset submitted
write_b 10
check option-again 0 -j1
resubmit option-again submitted
write_b 11
HOLBUILD_TIMING_SOURCE_LOADS=1 check timing 0
resubmit timing declined "the execution options changed"
write_b 12
check timing-reset 0
resubmit timing-reset submitted
# HOLBUILD_PIPELINE, like other HOLBUILD_* settings that decide the build,
# is in the plan record's fingerprint, which names the record.
write_b 12p
HOLBUILD_PIPELINE=off check pipeline 0
resubmit pipeline declined "no re-submit record"
write_b 12q
check pipeline-reset 0
resubmit pipeline-reset submitted

sed -i 's/simp\[\]/simp[] (* A edited *)/' "$project/src/AScript.sml"
write_b 13
check cone-stat 0
resubmit cone-stat declined "file changed: $project/src/AScript.sml"
cat > "$project/src/CScript.sml" <<'SML'
Theory C
Ancestors bool
SML
# Past the racy window, so the next record holds src's stat, not its listing.
sleep 2
write_b 14
check new-file 0
resubmit new-file declined "files added, removed or renamed in $project/src"
# A change of mode leaves the directory's stat alone.
chmod 000 "$project/src/CScript.sml"
write_b 14u
check unreadable 0
resubmit unreadable declined "a source became unreadable in $project/src"
chmod 644 "$project/src/CScript.sml"
write_b 14r
check readable 0
resubmit readable declined "an unreadable entry became readable in $project/src"
write_b 15 'A bool'
check deps 0
key_b15=$(sed -n 's/^input_key=//p' "$project/.holbuild/dep/rr/src/BScript.sml.key")
resubmit deps declined "the script's dependency facts changed"
write_b 16 'A bool'
check deps-done 0
resubmit deps-done submitted

echo "rr:BTheory blob $(printf 'f%.0s' {1..64})" > "$state/fail-missing"
write_b 17 'A bool'
requests_before=$(wc -l < "$state/requests.log")
check missing 0
require_submit_probes "$state/requests.log" "$requests_before" "true true"
resubmit missing declined "the batch came back for missing inputs"
require_grep "resubmitting" "$tmpdir/missing.log"
# The fast batch sends no dependencies: an ancestor it finds missing goes to
# the full path's export, which republishes it from the local cache, and
# nothing is rebuilt or dropped from the local cache.
key_a=$(sed -n 's/^input_key=//p' "$project/.holbuild/dep/rr/src/AScript.sml.key")
[[ -d "$HOLBUILD_CACHE/actions/$key_a" ]] || { echo "A has no local cache entry" >&2; exit 1; }
remote_a=$tmpdir/remote/ac/$(exec_action_cache_key "$key_a")
[[ -f "$remote_a" ]] || { echo "A has no remote cache entry" >&2; exit 1; }
rm "$remote_a"
echo "rr:BTheory theory $key_a" > "$state/fail-missing"
write_b 17a 'A bool'
check missing-ancestor 0
resubmit missing-ancestor declined "the batch came back for missing inputs"
require_grep "resubmitting" "$tmpdir/missing-ancestor.log"
if grep -q "rebuilt or rechecked" "$tmpdir/missing-ancestor.log"; then cat "$tmpdir/missing-ancestor.log" >&2; exit 1; fi
[[ -d "$HOLBUILD_CACHE/actions/$key_a" ]] || { echo "A's local cache entry was dropped" >&2; exit 1; }
[[ -f "$remote_a" ]] || { echo "A was not republished" >&2; exit 1; }

# B's dependency lines go up once: a check sending B again uploads its spec
# alone.  A dependency blob the cache lost is reported missing by the worker,
# uploaded again and the check resubmitted.
bundle=$(grep -aoE 'deps-bundle [0-9a-f]{64}' "$(ls -td "$project"/.holbuild/resubmit/* | head -1)" | head -1 | cut -d' ' -f2)
[[ -n "$bundle" && -f "$tmpdir/remote/cas/$bundle" ]] || { echo "B's spec names no uploaded dependency blob" >&2; exit 1; }
: > "$request_log"
write_b 17b 'A bool'
check bundle-kept 0
resubmit bundle-kept submitted
if grep -Fq "PUT /cas/$bundle" "$request_log"; then echo "B's dependency blob was uploaded again" >&2; exit 1; fi
rm "$tmpdir/remote/cas/$bundle" "$tmpdir/worker-cache/blobs/$bundle"
write_b 17c 'A bool'
check missing-bundle 0
resubmit missing-bundle declined "the batch came back for missing inputs"
require_grep "resubmitting" "$tmpdir/missing-bundle.log"
require_file "$tmpdir/remote/cas/$bundle"
echo "PASS a lost dependency blob is uploaded again"

echo "PASS fast path declines on changes outside the recorded action"

# A script back to a version the cache holds: the full path restores it
# and sends nothing.
write_b 16 'A bool'
check cached 0
resubmit cached declined "a cache holds the action"
# One only the remote cache holds: found while the fast path uploads.
write_b 15 'A bool'
rm -rf "${HOLBUILD_CACHE:?}/actions/$key_b15"
batches_before=$(ls "$state"/*.batch | wc -l)
ledger_file=$HOLBUILD_CACHE/remote-ledger/$(printf '%s' "$remote_url" | sha256sum | cut -d' ' -f1)
cached_script=$(sha256sum "$project/src/BScript.sml" | cut -d' ' -f1)
sed -i "/^blob $cached_script$/d" "$ledger_file"
printf '%s\n' "$(exec_action_cache_key "$key_b15")" > "$tmpdir/control/action-get-key"
touch "$tmpdir/control/action-get-enable"
echo 503 > "$tmpdir/control/cas-put-status"
: > "$request_log"
check cached-remote 0 &
held_pid=$!
wait_for_log_count "^PUT /cas/$cached_script$" "$request_log" 1 30 "$held_pid"
touch "$tmpdir/control/action-get-release"
wait "$held_pid"
held_pid=
rm "$tmpdir/control/"{action-get-key,action-get-enable,action-get-release,cas-put-status}
require_no_grep "^blob $cached_script$" "$ledger_file"
resubmit cached-remote declined "a cache holds the action"
[[ $(ls "$state"/*.batch | wc -l) -eq $batches_before ]] || { echo "a batch was sent for a remote hit" >&2; exit 1; }
python3 - "$tmpdir/cached-remote.json" <<'PY'
import json, sys
record = json.load(open(sys.argv[1]))
assert "remote_exec.lookup" in {p["name"] for p in record["client_phases"]}, record
PY
echo "PASS fast path declines on an action a cache holds"

# Learn a previously unseen scratch blob on the early proof-failure path,
# even when the ledger has to prune theories.
scratch=$tmpdir/large-scratch
head -c 65537 /dev/zero > "$scratch"
scratch_hash=$(sha256sum "$scratch" | cut -d' ' -f1)
write_b scratch-seed 'A bool'
check scratch-seed 0 --scratch-input "$scratch"
seq -f 'blob f%063g' 1 8 > "$tmpdir/other-blobs"
{
  printf '#started %s\n' "$(date +%s)"
  cat "$tmpdir/other-blobs"
  seq -f 'theory f%063g' 1 100001
} > "$ledger_file"
: > "$request_log"
write_b scratch-fail-one 'A bool' 'FAIL_TAC "scratch first failure"'
printf '! grep -Fxq %q %q\n' "blob $scratch_hash" "$ledger_file" > "$state/on-submit"
HOLBUILD_TIMING_LOG="$tmpdir/scratch-fail-one.timing" check scratch-fail-one 1 --scratch-input "$scratch"
rm "$state/on-submit"
resubmit scratch-fail-one submitted
require_grep 'scratch first failure' "$tmpdir/scratch-fail-one.log"
require_no_grep 'name=build.execute' "$tmpdir/scratch-fail-one.timing"
require_grep "^PUT /cas/$scratch_hash$" "$request_log"
require_grep "^blob $scratch_hash$" "$ledger_file"
require_no_grep '^theory f' "$ledger_file"
diff -u "$tmpdir/other-blobs" <(grep '^blob f' "$ledger_file")
: > "$request_log"
write_b scratch-fail-two 'A bool' 'FAIL_TAC "scratch second failure"'
check scratch-fail-two 1 --scratch-input "$scratch"
resubmit scratch-fail-two submitted
require_no_grep "^PUT /cas/$scratch_hash$" "$request_log"

rm -f "$tmpdir/remote/cas/$scratch_hash" "$tmpdir/worker-cache/blobs/$scratch_hash"
: > "$request_log"
write_b scratch-recovered 'A bool'
check scratch-recovered 0 --scratch-input "$scratch"
resubmit scratch-recovered declined "the batch came back for missing inputs"
require_grep "missing blob $scratch_hash.*; resubmitting$" "$tmpdir/scratch-recovered.log"
require_grep "^PUT /cas/$scratch_hash$" "$request_log"
require_file "$tmpdir/remote/cas/$scratch_hash"
echo "PASS fast resubmit preserves shared blobs and recovers a lost scratch input"

# With --json or a batch priority, as without them: neither changes the
# action, so the record of a plain check serves.
write_b 21 'A bool'
HOLBUILD_BATCH_DEADLINE_SECONDS=80 check json 0 --json
resubmit json submitted
require_grep '"event"' "$tmpdir/json.log"
require_grep '^POST /v1/batches?deadline_s=80&probe=' "$state/requests.log"
write_b 21p 'A bool'
check priority 0 --priority 3 --batch-deadline 75
resubmit priority submitted
require_grep '^POST /v1/batches?priority=3&deadline_s=75&probe=' "$state/requests.log"
echo "PASS fast path accepts --json and --priority"

write_b cap-default 'A bool'
check cap-default 0 --speculative-loading
resubmit cap-default submitted
write_b cap-explicit 'A bool'
check cap-explicit 0 --speculative-loading=5
resubmit cap-explicit submitted

write_b generated 'A bool'
touch "$project/src/ScratchTheory.sml" "$project/src/ScratchTheory.sig"
check generated 0
resubmit generated submitted
rm "$project/src/ScratchTheory.sml" "$project/src/ScratchTheory.sig"
write_b generated-removed 'A bool'
check generated-removed 0
resubmit generated-removed submitted
echo "PASS speculative loading and generated theory files preserve fast-path eligibility"

# The script unchanged since a passing check: its outputs are current, and
# the full path sends nothing.
batches_before=$(ls "$state"/*.batch | wc -l)
check current 0 --json
resubmit current declined "the theory's outputs are current"
[[ $(ls "$state"/*.batch | wc -l) -eq $batches_before ]] || { echo "a batch was sent" >&2; exit 1; }
echo "PASS fast path declines on current outputs"

write_b timeout-changed 'A bool'
check timeout-changed 0 --tactic-timeout 4
resubmit timeout-changed declined "the execution options changed"

# Interrupting a check while the fast batch runs cancels the batch.
touch "$state/hang"
write_b 23u 'A bool'
check held-fast 1 --json &
held_pid=$!
for _ in {1..600}; do
  grep -q "remote rr:BTheory: running" "$tmpdir/held-fast.log" 2>/dev/null && break
  sleep 0.1
done
require_grep "remote rr:BTheory: running" "$tmpdir/held-fast.log"
kill -TERM "$(< "$tmpdir/held-fast.pid")"
wait "$held_pid"
rm "$state/hang"
resubmit held-fast submitted
require_grep "POST /v1/batches/$(last_batch held-fast)/cancel" "$state/requests.log"
echo "PASS interrupting a fast check cancels its batch"

# A cancelled batch falls back to a local build without --remote-only.
write_b 24 'A bool'
REMOTE_ONLY= check local-record 0
touch "$state/cancelled"
write_b 25 'A bool'
REMOTE_ONLY= check cancelled 0
rm "$state/cancelled"
require_grep "building locally" "$tmpdir/cancelled.log"
resubmit cancelled submitted
echo "PASS a cancelled batch falls back to a local build"

ln -s -- "$HOLBUILD_CACHE" "$project/--priority"
write_b operand-prime 'A bool'
check operand-prime 0 --cache-dir --priority --speculative-loading --tactic-timeout=2
write_b operand-seed 'A bool'
check operand-seed 0 --cache-dir --priority --speculative-loading --tactic-timeout=2
write_b operand-cap 'A bool'
check operand-cap 0 --cache-dir --priority --speculative-loading=5 --tactic-timeout=2
resubmit operand-cap submitted
write_b operand-timeout 'A bool'
check operand-timeout 0 --cache-dir --priority --speculative-loading=5 --tactic-timeout=4
resubmit operand-timeout declined "the execution options changed"
write_b operand-timeout-seed 'A bool'
check operand-timeout-seed 0 --cache-dir --priority --cache-dir "$HOLBUILD_CACHE" --speculative-loading=5 --tactic-timeout=4
write_b operand-changed 'A bool'
check operand-changed 0 --cache-dir --speculative-loading --cache-dir "$HOLBUILD_CACHE" --speculative-loading=5 --tactic-timeout=4
resubmit operand-changed declined "the execution options changed"
write_b operand-cap-again 'A bool'
check operand-cap-again 0 --cache-dir --speculative-loading --cache-dir "$HOLBUILD_CACHE" --speculative-loading --tactic-timeout=4
resubmit operand-cap-again submitted

# With a generator whose output B loads: once the generator has run and
# the plan settled, an edit check takes the fast path; a change to the
# generator's input or output declines before anything is sent.
mkdir -p "$project/data" "$project/gen"
echo 'structure G = struct val g = 1 end' > "$project/data/G.sml"
sed -i 's/^members = \["src"\]/members = ["src", "gen"]/' "$project/holproject.toml"
cat >> "$project/holproject.toml" <<'TOML'

[[generate]]
name = "copy"
command = ["cp", "data/G.sml", "gen/G.sml"]
inputs = ["data/G.sml"]
outputs = ["gen/G.sml"]
TOML
write_bg() {
  cat > "$project/src/BScript.sml" <<SML
Theory B
Ancestors A
Libs G

Theorem b_thm:
  T
Proof
  ACCEPT_TAC a_thm (* $1 *)
QED
SML
}
write_bg 30
check gen-ran 0
require_file "$project/gen/G.sml"
write_bg 31
check gen-settled 0
resubmit gen-settled declined
write_bg 32
check gen-fast 0
resubmit gen-fast submitted
echo 'structure G = struct val g = 2 end' > "$project/data/G.sml"
write_bg 33
check gen-input 0
resubmit gen-input declined "file changed: $project/data/G.sml"
write_bg 34
check gen-resettled 0
write_bg 35
check gen-fast-again 0
resubmit gen-fast-again submitted
echo 'structure G = struct val g = 3 end' > "$project/gen/G.sml"
write_bg 36
check gen-output 0
resubmit gen-output declined "file changed: $project/gen/G.sml"
require_grep "val g = 2" "$project/gen/G.sml"
echo "PASS fast path with a generator, declining on its files' changes"

# A failed statement has no failed tactic fragment. Use the worker's HOL
# diagnostic even in a build without checkpoints or proof instrumentation.
cat > "$project/src/BScript.sml" <<'SML'
Theory B
Ancestors A

Triviality submitted_statement:
  0
Proof
  simp[]
QED
SML
check_statement_failure() {
  local name=$1
  shift
  check "$name" 1 --json --skip-proof-steps --skip-checkpoints
  python3 - "$tmpdir/$name.log" "$@" <<'PY'
import json
import sys
from pathlib import Path

events = [json.loads(line) for line in Path(sys.argv[1]).read_text().splitlines() if line.startswith("{")]
event, = [event for event in events if event["event"] == "node_failed"]
assert event["target"] == "BTheory", event
failure = event["failure"]
assert failure["kind"] == "type_error", event
if len(sys.argv) > 2:
    assert (failure["theorem"], failure["source_line"]) == (sys.argv[2], 4), event
else:
    assert "theorem" not in failure and "source_line" not in failure, event
message, = [event["message"] for event in events if event["event"] == "error"]
assert "on a remote worker" in message and "Preterm.type-analysis" in message, message
PY
}

# This is the first build with these options, so it submits after planning.
echo "sed -i 's/submitted_statement/replaced_statement/' '$project/src/BScript.sml'" > "$state/on-submit"
check_statement_failure statement-source-changed
require_grep '^Triviality replaced_statement:' "$project/src/BScript.sml"
rm "$state/on-submit"
sed -i 's/replaced_statement/invalid_statement/' "$project/src/BScript.sml"
check_statement_failure statement-type invalid_statement

# A marked verdict supplies the same checkout record to the quick route and
# to a caller that cannot launch holbuild. Start with a two-action failure.
project=$tmpdir/marked
write_simple_project "$project" marked
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors integer
Libs intLib

Theorem arithmetic:
  (1 : int) + 1 = 2
Proof
  intLib.ARITH_TAC
QED

Theorem a_thm:
  T
Proof
  simp[]
QED
SML
mkdir "$project/src/lib"
echo 'structure CheckoutLib = struct end' > "$project/src/lib/CheckoutLib.sml"
echo original > "$project/src/input.txt"
python3 - "$project/src/input.txt" <<'PY'
import os
import sys

os.utime(sys.argv[1], ns=(1500000000000000000, 1500000000000000499))
PY
mkdir -p "$tmpdir/script-target/sub"
printf '(* not the checked script *)\n' > "$tmpdir/script-target/BScript.sml"
ln -s "$tmpdir/script-target/sub" "$project/src/script-link"
write_marked() {
  write_b "$1" A "$2"
  sed -i '/^Ancestors /a Libs CheckoutLib\n\nfun holbuild_extra_deps (_ : string list) = ()\nval _ = holbuild_extra_deps ["input.txt"]' "$project/src/BScript.sml"
}
validate_marked() {
  PYTHONPATH="$HOLBUILD_ROOT/python" timeout 30 python3 - "$project" "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" "$@" <<'PY'
import os
import shutil
import sys
from contextlib import nullcontext
from dataclasses import replace
from hashlib import sha256
from pathlib import Path
from unittest.mock import patch

from holbuild_checkout import EditCheckResult, validate_checkout, validate_edit_check_result

project, executable, expected, *argv = sys.argv[1:]
build_environment = dict(os.environ)
os.environ["PATH"] = ""
assert shutil.which("holbuild") is None
alternate = os.environ.get("MARKED_OPEN_INPUT")
stat_only = os.environ.get("MARKED_STAT_INPUT") == "1"
watched = Path(project).resolve() / "src/input.txt"
real_open = os.open
redirected = False

def open_input(path: str, flags: int) -> int:
    global redirected
    if Path(path) == watched:
        assert not stat_only, "unchanged input should validate from its recorded stamp"
        if alternate is not None:
            redirected = True
            path = alternate
    return real_open(path, flags)

with patch("os.open", side_effect=open_input) if alternate or stat_only else nullcontext():
    record = validate_checkout(
        Path(project), cwd=Path(project),
        script=Path(os.environ.get("MARKED_SCRIPT", "src/BScript.sml")),
        executable=Path(executable), argv=argv, environment=build_environment,
    )
assert not alternate or redirected, "extra-input open was not exercised"
assert (record is not None) == (expected == "accept"), record
if record:
    assert record.theory == "marked:BTheory", record
    if action := os.environ.get("MARKED_EDIT_VERDICT"):
        verdict = EditCheckResult(
            "failed", sha256(record.script.read_bytes()).hexdigest(), record.identity,
            "holbuild proof-execution\t0\t5\t10\t23\t0\treported-failure\n",
            action=action,
        )
        assert validate_edit_check_result(record, verdict)
        assert len(verdict.proof_executions(record)) == 1
        assert not replace(verdict, verdict="declined").proof_executions(record)
        assert not validate_edit_check_result(record, replace(verdict, action="0" * 64))

        original_input = watched.read_bytes()
        old = watched.stat()
        os.utime(watched, ns=(old.st_atime_ns, old.st_mtime_ns - 2_000_000_000))
        live = watched.stat()
        boundary = max(live.st_mtime_ns, live.st_ctime_ns) + 1_000_000_000
        with patch("os.open", wraps=real_open) as opened:
            with patch("time.time_ns", return_value=boundary + 1):
                assert validate_edit_check_result(record, verdict)
                assert any(Path(call.args[0]) == watched for call in opened.call_args_list)
                opened.reset_mock()
                assert validate_edit_check_result(record, verdict)
                assert not any(Path(call.args[0]) == watched for call in opened.call_args_list)
            with patch("time.time_ns", return_value=boundary):
                assert validate_edit_check_result(record, verdict)
                assert any(Path(call.args[0]) == watched for call in opened.call_args_list)

        try:
            watched.write_bytes(original_input + b"changed")
            assert not validate_edit_check_result(record, verdict)
            assert not validate_edit_check_result(record, verdict)
        finally:
            watched.write_bytes(original_input)
        assert validate_edit_check_result(record, verdict)

        original_record = record.path.read_bytes()
        try:
            record.path.write_bytes(original_record.replace(b"\nE\n", b"\n"))
            assert not validate_edit_check_result(record, verdict)
        finally:
            record.path.write_bytes(original_record)
        assert validate_edit_check_result(record, verdict)

        ancestor = Path(project) / "src/AScript.sml"
        previous = ancestor.read_bytes()
        try:
            ancestor.write_bytes(previous + b"\n(* changed while the edit request ran *)\n")
            assert not validate_edit_check_result(record, verdict)
            assert not verdict.proof_executions(record)
        finally:
            ancestor.write_bytes(previous)
PY
}
marked_options=(--probes-may-follow)
python_marked() {
  local expected=$1
  shift
  validate_marked "$expected" --remote-cache "$remote_url" build --remote-exec "$coordinator" --remote-only \
    "${marked_options[@]}" "$@" "${build_target:-BTheory}"
}

check_unverifiable_runtime() {
  local name=$1
  write_marked "$name" 'FAIL_TAC "unverifiable runtime verdict"'
  check "$name-first" 1 "${marked_options[@]}"
  require_grep 'unverifiable runtime verdict' "$tmpdir/$name-first.log"
  local records=("$project/.holbuild/resubmit/"*)
  [[ ${#records[@]} -eq 1 ]]
  awk -F '\001' '/^C/ && NF == 9 && $9 == "" { found = 1 } END { exit !found }' "${records[0]}"
  python_marked decline
  check "$name-repeat" 1 "${marked_options[@]}"
  resubmit "$name-repeat" declined "cannot confirm the Poly/ML runtime"
}

configured_poly=$(realpath "$(command -v "${HOLBUILD_POLY:-poly}")")
(
  cp -a "$project" "$tmpdir/opaque-checkout"
  project=$tmpdir/opaque-checkout
  export HOLBUILD_POLY=$tmpdir/opaque-poly HOLBUILD_CACHE=$tmpdir/opaque-cache
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$configured_poly" > "$HOLBUILD_POLY"
  chmod +x "$HOLBUILD_POLY"
  check marked-opaque-unseeded 75 "${marked_options[@]}"
  key=$(sed -nE 's/.*toolchain key ([[:xdigit:]]{64}).*/\1/p' "$tmpdir/marked-opaque-unseeded.log")
  [[ $key =~ ^[[:xdigit:]]{64}$ ]]
  entry=$HOLBUILD_CACHE/hol-toolchains/$key
  mkdir -p "$entry"
  # The wrapper delegates to the original runtime. Reuse its prebuilt HOL
  # images from a separate cache entry, leaving the shared cache untouched.
  for file in hol build.ok theory-toolchain hol-source.manifest.toml hol-source.members analysers; do
    ln -s "${HOLDIR%/*}/$file" "$entry/$file"
  done
  check_unverifiable_runtime marked-opaque
)

can_trace_poly() {
  local loader_env loader
  loader_env=$(compgen -e | awk '$0 == "GLIBC_TUNABLES" || ($0 ~ /^LD_/ && $0 != "LD_LIBRARY_PATH")')
  [[ -z $loader_env && ! -e /etc/ld.so.preload && ! -L /etc/ld.so.preload ]] || return 1
  [[ $(head -c 4 "$configured_poly") == $'\x7fELF' ]] || return 1
  LD_DEBUG=libs "$configured_poly" -v >/dev/null 2>"$tmpdir/poly-loader.log" || return 1
  awk '
    /^[ \t]*[0-9]+:\t[ \t]*search path=/ {
      sub(/^[ \t]*[0-9]+:\t[ \t]*search path=/, "")
      sub(/\t.*/, "")
      count = split($0, directories, ":")
      if (!count) bad = 1
      for (i = 1; i <= count; i++) if (directories[i] !~ /^\//) bad = 1
    }
    /^[ \t]*[0-9]+:\t[ \t]*(calling init: |trying file=|search cache=)/ {
      sub(/^[ \t]*[0-9]+:\t[ \t]*(calling init: |trying file=|search cache=)/, "")
      if ($0 !~ /^\//) bad = 1
    }
    END { exit bad }
  ' "$tmpdir/poly-loader.log" || return 1
  grep -Eq 'calling init: .*/libpolyml[.]so[.]' "$tmpdir/poly-loader.log" || return 1
  loader=$(LC_ALL=C readelf -W -l -- "$HOLDIR/bin/hol" |
    sed -n 's/^ *\[Requesting program interpreter: \([^]]*\)\]$/\1/p')
  [[ $loader = /*/ld-linux* ]] &&
    grep -Fq "calling init: $loader" "$tmpdir/poly-loader.log" &&
    "$loader" --list "$HOLDIR/bin/hol" >"$tmpdir/hol-loader.log" 2>&1 &&
    grep -Eq 'libpolyml[.]so[.][^ ]* => /' "$tmpdir/hol-loader.log"
}

if ! can_trace_poly; then
  check_unverifiable_runtime marked-configured-poly
  exit 0
fi

# A native executable with no interpreter must never run to obtain a trace.
(
  cp -a "$project" "$tmpdir/static-hol-project"
  project=$tmpdir/static-hol-project
  export HOLBUILD_CACHE=$tmpdir/static-hol-cache
  built_entry=${HOLDIR%/*}
  entry=$HOLBUILD_CACHE/hol-toolchains/${built_entry##*/}
  mkdir -p "$entry/hol/bin"
  shopt -s dotglob
  for file in "$HOLDIR/"*; do
    [[ ${file##*/} == bin ]] || ln -s "$file" "$entry/hol/"
  done
  for file in "$HOLDIR/bin/"*; do
    [[ ${file##*/} == hol ]] || ln -s "$file" "$entry/hol/bin/"
  done
  for file in build.ok theory-toolchain hol-source.manifest.toml hol-source.members analysers; do
    ln -s "$built_entry/$file" "$entry/$file"
  done
  cc -static -x c - -o "$entry/hol/bin/hol" \
    "-DREAL_HOL=\"$HOLDIR/bin/hol\"" "-DTRACE_CALL=\"$tmpdir/static-hol-executed\"" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>

int main(int argc, char **argv) {
    (void)argc;
    if (getenv("LD_TRACE_LOADED_OBJECTS") != NULL || getenv("LD_DEBUG") != NULL) {
        FILE *marker = fopen(TRACE_CALL, "w");
        if (marker != NULL) fclose(marker);
        return 1;
    }
    execv(REAL_HOL, argv);
    return 1;
}
C
  check_unverifiable_runtime marked-static-hol
  [[ ! -e "$tmpdir/static-hol-executed" ]]
)

# A prebuilt toolchain with no source manifest needs explicit seeding.
(
  cp -a "$project" "$tmpdir/cold-manifest-project"
  project=$tmpdir/cold-manifest-project
  export HOLBUILD_CACHE=$tmpdir/cold-manifest-cache
  built_entry=${HOLDIR%/*}
  entry=$HOLBUILD_CACHE/hol-toolchains/${built_entry##*/}
  mkdir -p "$entry"
  for file in hol build.ok theory-toolchain; do
    ln -s "$built_entry/$file" "$entry/$file"
  done
  cp -a "$built_entry/analysers" "$entry/"
  write_marked cold-manifest 'FAIL_TAC "first verdict with provisioned manifest"'
  check marked-cold-manifest-unseeded 75 "${marked_options[@]}"
  require_grep 'seed this cache with holbuild buildhol' "$tmpdir/marked-cold-manifest-unseeded.log"
  require_grep '"local_hol_starts":[[:space:]]*0,' "$tmpdir/marked-cold-manifest-unseeded.json"
  require_no_file "$entry/hol-source.manifest.toml"
  (cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" buildhol)
  require_file "$entry/hol-source.manifest.toml"
  check marked-cold-manifest 1 "${marked_options[@]}"
  require_grep 'first verdict with provisioned manifest' "$tmpdir/marked-cold-manifest.log"
  python_marked accept
  check marked-cold-manifest-repeat 1 "${marked_options[@]}"
  resubmit marked-cold-manifest-repeat submitted
)

write_marked first 'FAIL_TAC "marked first"'
check marked-first 1 "${marked_options[@]}"
resubmit marked-first declined "no re-submit record"
MARKED_STAT_INPUT=1 python_marked accept
MARKED_SCRIPT=src/script-link/../BScript.sml python_marked decline
record_dir=$project/.holbuild/resubmit
record=("$record_dir"/*)
[[ ${#record[@]} -eq 1 ]]
cp "${record[0]}" "$tmpdir/marked-original"
marked_spec=$(cd "$project" && "$HOLBUILD_BIN" --remote-cache "$remote_url" action-spec --probes-may-follow BTheory)
marked_key=$(awk '$1 == "action" && $5 == "marked:BTheory" {print $2}' <<< "$marked_spec")
[[ $marked_key =~ ^[a-f0-9]{64}$ ]]
MARKED_EDIT_VERDICT=$marked_key python_marked accept

mv "${record[0]}" "$tmpdir/marked-saved-record"
mkfifo "${record[0]}"
python_marked decline
check_deadline=60 check marked-fifo-record 1 "${marked_options[@]}"
resubmit marked-fifo-record declined "no matching re-submit record"
mv "$tmpdir/marked-saved-record" "${record[0]}"

mkfifo "$project/.holconfig.toml"
python_marked decline
check_deadline=60 check marked-fifo-config 1 "${marked_options[@]}"
require_grep 'not a regular file' "$tmpdir/marked-fifo-config.log"
rm "$project/.holconfig.toml"

write_marked edit 'FAIL_TAC "marked edit"'
ln -s missing-record "$record_dir/dangling-record"
python_marked accept
check marked-edit 1 "${marked_options[@]}"
resubmit marked-edit submitted
rm "$record_dir/dangling-record"
marked_batch=$(awk '/^holbuild: remote batch / {print $NF; exit}' "$tmpdir/marked-edit.log")
marked_spec=$(awk '$1 == "action" {print $4; exit}' "$state/$marked_batch.batch")
require_grep '^deps-bundle ' "$tmpdir/remote/cas/$marked_spec"
marked_bundle=$(awk '$1 == "deps-bundle" {print $2; exit}' "$tmpdir/remote/cas/$marked_spec")
require_file "$tmpdir/remote/cas/$marked_bundle"
: > "$request_log"
write_marked bundle-kept 'FAIL_TAC "marked bundle kept"'
check marked-bundle-kept 1 "${marked_options[@]}"
resubmit marked-bundle-kept submitted
require_grep 'marked bundle kept' "$tmpdir/marked-bundle-kept.log"
require_no_grep "^PUT /cas/$marked_bundle$" "$request_log"

rm -f "$tmpdir/remote/cas/$marked_bundle" "$tmpdir/worker-cache/blobs/$marked_bundle"
: > "$request_log"
write_marked bundle-recovered 'ACCEPT_TAC a_thm'
check marked-bundle-recovered 0 "${marked_options[@]}"
resubmit marked-bundle-recovered declined "the batch came back for missing inputs"
require_grep "missing blob $marked_bundle.*; resubmitting$" "$tmpdir/marked-bundle-recovered.log"
require_grep "^PUT /cas/$marked_bundle$" "$request_log"
require_file "$tmpdir/remote/cas/$marked_bundle"
write_marked edit 'FAIL_TAC "marked edit"'

reset_marked_record() {
  rm -f "$record_dir"/*
  cp "$tmpdir/marked-original" "${record[0]}"
}
reject_marked() {
  local name=$1
  shift
  python_marked decline "$@"
  check "marked-$name" 1 "${marked_options[@]}" "$@"
  resubmit "marked-$name" declined
}

reset_marked_record
python3 - "${record[0]}" <<'PYTHON'
import sys
from pathlib import Path

path = Path(sys.argv[1])
path.write_bytes(path.read_bytes()[:-1])
PYTHON
reject_marked invalid-record-truncated
resubmit marked-invalid-record-truncated declined "no matching re-submit record"
reset_marked_record

python3 - "${record[0]}" <<'PY'
import sys
from pathlib import Path

path = Path(sys.argv[1])
rows = path.read_bytes().split(b"\n")
index, = (i for i, row in enumerate(rows) if row.startswith(b"C"))
rows[index] = rows[index].rsplit(b"\x01", 1)[0] + b"\x01"
path.write_bytes(b"\n".join(rows))
PY
reject_marked no-runtime
resubmit marked-no-runtime declined "cannot confirm the Poly/ML runtime"
reset_marked_record

# Exercise a tenth size digit in a stored stamp without allocating a GB file.
python3 - "${record[0]}" "$project/src/input.txt" <<'PY'
import os
import sys
from pathlib import Path

path, watched = Path(sys.argv[1]), os.fsencode(sys.argv[2])
lines = path.read_bytes().split(b"\n")
index, = (i for i, line in enumerate(lines) if line.startswith(b"f" + watched + b"\x01"))
entry = lines[index].split(b"\x01")
stamp = entry[1].split(b"\x03")
stamp[2] = b"1000000000"
entry[1] = b"\x03".join(stamp)
lines[index] = b"\x01".join(entry)
path.write_bytes(b"\n".join(lines))
PY
python_marked accept
check marked-large-stamp 1 "${marked_options[@]}"
resubmit marked-large-stamp submitted
reset_marked_record

cp "$project/src/AScript.sml" "$tmpdir/marked-A"
echo '(* changed ancestor *)' >> "$project/src/AScript.sml"
reject_marked ancestor
cp "$tmpdir/marked-A" "$project/src/AScript.sml"
reset_marked_record

cp "$project/holproject.toml" "$tmpdir/marked-config"
printf '\n# changed project configuration\n' >> "$project/holproject.toml"
python_marked decline
cp "$tmpdir/marked-config" "$project/holproject.toml"
python_marked accept

cp "$project/src/lib/CheckoutLib.sml" "$project/src/CheckoutLib.sml"
reject_marked shadow
rm "$project/src/CheckoutLib.sml"
reset_marked_record

mv "$project/src/lib/CheckoutLib.sml" "$tmpdir/marked-lib"
reject_marked removed
mv "$tmpdir/marked-lib" "$project/src/lib/CheckoutLib.sml"
reset_marked_record

cp "$project/src/input.txt" "$tmpdir/original-input"
echo changed > "$project/src/input.txt"
# Python observes the changed input on stat but opens the original bytes
# from another regular file. Both readers must decline this checkout.
MARKED_OPEN_INPUT=$tmpdir/original-input reject_marked extra-input
echo original > "$project/src/input.txt"
reset_marked_record

mv "$project/src/input.txt" "$tmpdir/marked-input"
mkfifo "$project/src/input.txt"
check_deadline=60 reject_marked fifo-input
resubmit marked-fifo-input declined "not a regular file: $project/src/input.txt"
require_grep "not a regular file: $project/src/input.txt" "$tmpdir/marked-fifo-input.log"
rm "$project/src/input.txt"
mv "$tmpdir/marked-input" "$project/src/input.txt"
write_marked edit 'FAIL_TAC "marked edit"'
reset_marked_record

reject_marked option --tactic-timeout=4
reset_marked_record

chmod 000 "$project/src/BScript.sml"
reject_marked unreadable-script
chmod 644 "$project/src/BScript.sml"
reset_marked_record

# The worker read the staging inputs uploaded at submit, not the live file
# present when the client wrote its verdict record.
rm -f "$record_dir"/*
write_marked input-race 'FAIL_TAC "marked input during submit"'
printf 'printf "changed input of a different size\\n" > %q\n' "$project/src/input.txt" > "$state/on-submit"
check marked-input-race 1 "${marked_options[@]}"
rm "$state/on-submit"
printf 'original\n' > "$project/src/input.txt"
python_marked accept
write_marked input-after-race 'FAIL_TAC "marked input restored"'
check marked-input-after-race 1 "${marked_options[@]}"
resubmit marked-input-after-race submitted
reset_marked_record

# Simulate a same-stat write during the scan's timestamp tick. Only the
# digest disagrees, so accepting the racy stamp would miss the change.
python3 - "${record[0]}" "$project/src/AScript.sml" <<'PY'
import os
import sys
from pathlib import Path

record, ancestor = Path(sys.argv[1]), Path(sys.argv[2])
st = ancestor.stat()
times = tuple((ns + 500) // 1000 * 1000 for ns in (st.st_mtime_ns, st.st_ctime_ns))
stamp = "\x03".join(map(str, (f"{st.st_dev:X}", f"{st.st_ino:X}", st.st_size, *times)))
lines = os.fsdecode(record.read_bytes()).split("\n")
for i, line in enumerate(lines):
    if line.startswith(f"f{ancestor}\x01"):
        lines[i] = "\x01".join((f"f{ancestor}", stamp, "1", "0" * 64))
        break
else:
    raise AssertionError("no ancestor stamp")
record.write_bytes(os.fsencode("\n".join(lines)))
PY
reject_marked racy
resubmit marked-racy declined "file changed: $project/src/AScript.sml"

# A first passing build (even without a usable previous record) leaves one.
rm -f "$record_dir"/*
write_marked pass 'ACCEPT_TAC a_thm'
check marked-pass 0 "${marked_options[@]}"
python_marked accept
echo "PASS marked verdict records and the in-process validator agree"

(
  rm -f "$record_dir"/*
  wrapper=$tmpdir/caller-holbuild
  export WRAPPER_REAL=${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}
  mkdir "$tmpdir/caller-path"
  ln -s "$configured_poly" "$tmpdir/caller-path/poly"
  ln -s "$WRAPPER_REAL" "$tmpdir/wrapper-release"
  export WRAPPER_RELEASE=$tmpdir/wrapper-release WRAPPER_ABSENT=$tmpdir/wrapper-absent
  export WRAPPER_FILE=$tmpdir/wrapper-config
  echo first > "$WRAPPER_FILE"
  export WRAPPER_ROUTE=first WRAPPER_MANIFEST_DIR=$tmpdir HOLBUILD_REMOTE_EXEC_TOKEN=unused-test-token
  printf '[overrides.unused]\npath = "$WRAPPER_MANIFEST_DIR"\n' > "$project/.holconfig.toml"
  export PATH="$tmpdir/caller-path:$PATH"
  unset HOLBUILD_POLY
  cat > "$wrapper" <<'PYTHON'
#!/usr/bin/env python3
import hashlib
import os
import sys
from pathlib import Path

argv = sys.argv[1:]
entry = Path(sys.argv[0])
release = Path(os.environ["WRAPPER_RELEASE"])
digest = hashlib.sha256(os.fsencode("\0".join(argv))).hexdigest()

def file_hash(path):
    return hashlib.sha256(Path(path).read_bytes()).hexdigest()

watch = os.environ["WRAPPER_FILE"]
rows = [
    ("A", str(entry), digest, file_hash(entry)),
    ("N", "WRAPPER_ROUTE"),
    ("S", "WRAPPER_ROUTE", os.fsencode(os.environ["WRAPPER_ROUTE"]).hex()),
    ("B", str(release), str(release.resolve(strict=True))),
    ("X", os.environ["WRAPPER_ABSENT"]),
    ("F", watch, file_hash(watch)),
]
if not os.environ.get("WRAPPER_KEEP_POLY"):
    rows.append(("U", "HOLBUILD_POLY"))
    os.environ["HOLBUILD_POLY"] = os.environ["WRAPPER_POLY"]
os.environ["WRAPPER_ROUTE"] = "inner"
os.environ.pop("HOLBUILD_REMOTE_EXEC_TOKEN", None)
if os.environ.get("WRAPPER_REWRITE_FILE"):
    Path(watch).write_text("changed after routing\n")
os.environ["HOLBUILD_CALLER_INVOCATION"] = "v1\n" + "\n".join(
    "\x01".join(row) for row in rows
)
os.environ["HOLBUILD_CALLER_INVOCATION_PID"] = str(
    os.getppid() if os.environ.get("WRAPPER_WRONG_PID") else os.getpid()
)
os.execv(release, [str(release), "-j1", *argv])
PYTHON
  chmod +x "$wrapper"
  export WRAPPER_POLY=$configured_poly
  ln -sfn /bin/false "$tmpdir/caller-path/poly"
  REAL_HOLBUILD_BIN=$wrapper check wrapped-pass 0 "${marked_options[@]}"
  REAL_HOLBUILD_BIN=$wrapper python_marked accept
  HOLBUILD_POLY=$configured_poly WRAPPER_ROUTE=inner validate_marked accept -j1 --remote-cache "$remote_url" build \
    --remote-exec "$coordinator" --remote-only "${marked_options[@]}" BTheory
  REAL_HOLBUILD_BIN=$wrapper python_marked decline --verbose
  REAL_HOLBUILD_BIN=$wrapper WRAPPER_ROUTE=second python_marked decline
  REAL_HOLBUILD_BIN=$wrapper WRAPPER_MANIFEST_DIR=$project python_marked decline
  REAL_HOLBUILD_BIN=$wrapper HOLBUILD_POLY=/bin/false python_marked decline
  printf '\n# changed\n' >> "$wrapper"
  REAL_HOLBUILD_BIN=$wrapper python_marked decline
  REAL_HOLBUILD_BIN=$wrapper check wrapped-refreshed 0 "${marked_options[@]}"
  touch "$WRAPPER_ABSENT"
  REAL_HOLBUILD_BIN=$wrapper python_marked decline
  rm "$WRAPPER_ABSENT"
  ln -sfn /bin/false "$WRAPPER_RELEASE"
  REAL_HOLBUILD_BIN=$wrapper python_marked decline
  ln -sfn "$WRAPPER_REAL" "$WRAPPER_RELEASE"
  echo second > "$WRAPPER_FILE"
  REAL_HOLBUILD_BIN=$wrapper python_marked decline
  rm -f "$record_dir"/*
  WRAPPER_REWRITE_FILE=1 REAL_HOLBUILD_BIN=$wrapper check wrapped-routed-before-change 0 "${marked_options[@]}"
  REAL_HOLBUILD_BIN=$wrapper python_marked decline
  HOLBUILD_POLY=$configured_poly WRAPPER_ROUTE=inner validate_marked accept -j1 --remote-cache "$remote_url" build \
    --remote-exec "$coordinator" --remote-only "${marked_options[@]}" BTheory
  rm -f "$record_dir"/*
  WRAPPER_WRONG_PID=1 REAL_HOLBUILD_BIN=$wrapper check wrapped-wrong-pid 0 "${marked_options[@]}"
  REAL_HOLBUILD_BIN=$wrapper python_marked decline
  HOLBUILD_POLY=$configured_poly WRAPPER_ROUTE=inner validate_marked accept -j1 --remote-cache "$remote_url" build \
    --remote-exec "$coordinator" --remote-only "${marked_options[@]}" BTheory
  rm -f "$record_dir"/*
  ln -sfn "$configured_poly" "$tmpdir/caller-path/poly"
  WRAPPER_KEEP_POLY=1 REAL_HOLBUILD_BIN=$wrapper check wrapped-same-poly 0 "${marked_options[@]}"
  REAL_HOLBUILD_BIN=$wrapper python_marked accept
  ln -sfn /bin/false "$tmpdir/caller-path/poly"
  REAL_HOLBUILD_BIN=$wrapper python_marked decline
  rm "$project/.holconfig.toml"
)

rm -f "$record_dir"/*
check marked-cached-pass 0 "${marked_options[@]}"
python_marked accept

rm -f "$record_dir"/*
write_marked uncached 'FAIL_TAC "marked uncached local fallback"'
REMOTE_ONLY= check marked-uncached 1 "${marked_options[@]}" --no-cache
require_grep 'marked uncached local fallback' "$tmpdir/marked-uncached.log"
[[ -z $(ls -A "$record_dir") ]]
validate_marked decline --remote-cache "$remote_url" build --remote-exec "$coordinator" \
  "${marked_options[@]}" --no-cache BTheory

rm -f "$record_dir"/*
write_marked local-failure 'FAIL_TAC "marked local failure"'
local_code=0
(cd "$project" && "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" build "${marked_options[@]}" BTheory) \
  > "$tmpdir/marked-local.log" 2>&1 || local_code=$?
[[ $local_code -eq 1 ]] || { cat "$tmpdir/marked-local.log" >&2; exit 1; }
require_grep 'marked local failure' "$tmpdir/marked-local.log"
validate_marked accept build "${marked_options[@]}" BTheory

rm -f "$record_dir"/*
sed -i '/^Theorem /,$d' "$project/src/BScript.sml"
printf 'val _ = print "holbuild: could not record a probe point: script output\\n"\n' >> "$project/src/BScript.sml"
printf 'val _ = raise Fail "marked local top-level failure"\n' >> "$project/src/BScript.sml"
local_code=0
(cd "$project" && "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" build "${marked_options[@]}" BTheory) \
  > "$tmpdir/marked-local-top-level.log" 2>&1 || local_code=$?
[[ $local_code -eq 1 ]] || { cat "$tmpdir/marked-local-top-level.log" >&2; exit 1; }
require_grep 'marked local top-level failure' "$tmpdir/marked-local-top-level.log"
validate_marked accept build "${marked_options[@]}" BTheory

rm -f "$record_dir"/*
sed -i '/^val _ = raise Fail /,$d' "$project/src/BScript.sml"
cat >> "$project/src/BScript.sml" <<'SML'
val _ = (print "marked nonzero exit\n"; TextIO.flushOut TextIO.stdOut; Posix.Process.exit 0w2)
SML
local_code=0
(cd "$project" && "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" build "${marked_options[@]}" BTheory) \
  > "$tmpdir/marked-local-exit.log" 2>&1 || local_code=$?
[[ $local_code -eq 1 ]] || { cat "$tmpdir/marked-local-exit.log" >&2; exit 1; }
require_grep 'marked nonzero exit' "$tmpdir/marked-local-exit.log"
validate_marked accept build "${marked_options[@]}" BTheory
write_marked scratch 'FAIL_TAC "marked scratch failure"'

# The option spelling and the previous target's bytes can both stay the same
# while another file becomes the one --scratch-input selects.
rm -f "$record_dir"/*
printf 'old scratch\n' > "$tmpdir/scratch-old"
printf 'new scratch\n' > "$tmpdir/scratch-new"
ln -s "$tmpdir/scratch-old" "$tmpdir/scratch-link"
check marked-scratch 1 "${marked_options[@]}" --scratch-input "$tmpdir/scratch-link"
python_marked accept --scratch-input "$tmpdir/scratch-link"
ln -sfn "$tmpdir/scratch-new" "$tmpdir/scratch-link"
reject_marked scratch-retarget --scratch-input "$tmpdir/scratch-link"
resubmit marked-scratch-retarget declined "a checkout path changed"

rm -f "$record_dir/"*
ln -s "$project/src/BScript.sml" "$tmpdir/scratch-script"
check marked-scratch-script 1 "${marked_options[@]}" --scratch-input "$tmpdir/scratch-script"
python_marked accept --scratch-input "$tmpdir/scratch-script"
write_marked scratch-script-edit 'FAIL_TAC "marked scratch script edit"'
reject_marked scratch-script-edit --scratch-input "$tmpdir/scratch-script"
resubmit marked-scratch-script-edit declined "file changed: $project/src/BScript.sml"

# Replace the scratch file after its option was parsed, before capture.
rm -f "$record_dir/"* "$project/.holbuild/plan/"*
scratch_gate=$tmpdir/scratch-record-gate
mkfifo "$scratch_gate"
HOLBUILD_TEST_PLAN_RECORD_GENERATOR_GATE=$scratch_gate check marked-scratch-fifo 75 \
  "${marked_options[@]}" --scratch-input "$tmpdir/scratch-new" &
gated=$!
timeout 120 bash -c 'exec 3>"$1"; mv "$2" "$2.saved"; mkfifo "$2"' _ "$scratch_gate" "$tmpdir/scratch-new"
wait "$gated"
require_grep "not a regular file: $tmpdir/scratch-new" "$tmpdir/marked-scratch-fifo.log"
rm "$tmpdir/scratch-new"
mv "$tmpdir/scratch-new.saved" "$tmpdir/scratch-new"
python_marked decline --scratch-input "$tmpdir/scratch-new"

# Turning off plan-cache writes still leaves a checkout record at a verdict.
rm -f "$record_dir"/*
rm -rf "$project/.holbuild/plan"
HOLBUILD_PLAN_RECORD=off check marked-no-plan 1 "${marked_options[@]}"
HOLBUILD_PLAN_RECORD=off python_marked accept
[[ ! -e "$project/.holbuild/plan" ]]

rm -f "$record_dir"/*
cp "$project/src/input.txt" "$tmpdir/planned-input"
gate=$tmpdir/checkout-file-record-gate
mkfifo "$gate"
(
  cd "$project"
  status=0
  HOLBUILD_TEST_PLAN_RECORD_GENERATOR_GATE=$gate "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" \
    build "${marked_options[@]}" --verbose BTheory || status=$?
  [[ $status -eq 1 ]]
) > "$tmpdir/marked-file-raced.log" 2>&1 &
gated=$!
timeout 120 bash -ec 'exec 3>"$1"; printf "edited after planning\n" > "$2"' _ "$gate" "$project/src/input.txt"
wait "$gated"
require_grep 'plan record not written: a planned input changed before recording:' "$tmpdir/marked-file-raced.log"
[[ -z $(ls -A "$record_dir") ]]
cp "$tmpdir/planned-input" "$project/src/input.txt"

(
  cp -a "$project" "$tmpdir/glob-race-project"
  project=$tmpdir/glob-race-project
  mkdir "$tmpdir/glob-before" "$tmpdir/glob-after"
  printf 'first\n' > "$tmpdir/glob-before/a.txt"
  cp "$tmpdir/glob-before/a.txt" "$tmpdir/glob-after/a.txt"
  printf 'new match\n' > "$tmpdir/glob-after/b.txt"
  ln -s "$tmpdir/glob-before" "$project/src/glob-input"
  sed -i 's/"input.txt"/"input.txt", "glob-input\/*.txt"/' "$project/src/BScript.sml"
  gate=$tmpdir/checkout-glob-record-gate
  mkfifo "$gate"
  HOLBUILD_TEST_PLAN_RECORD_GENERATOR_GATE=$gate REMOTE_ONLY= \
    check marked-glob-race 1 "${marked_options[@]}" --verbose &
  held_pid=$!
  timeout 120 bash -ec 'exec 3>"$1"; ln -sfn "$2" "$3"' _ "$gate" "$tmpdir/glob-after" "$project/src/glob-input"
  wait "$held_pid"
  held_pid=
  require_grep 'plan record not written: extra-input path changed after planning:' "$tmpdir/marked-glob-race.log"
  [[ -z $(ls -A "$project/.holbuild/resubmit" 2>/dev/null) ]]
)

# Select a runtime through an installed path. Redirecting it must decline
# even when the new root has an identical runtime marker and source files.
rm -f "$record_dir"/*
(
  installed=$tmpdir/installed
  mkdir -p "$installed/bin" "$installed/share" "$installed/sml" "$tmpdir/runtime-alt"
  cp "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" "$installed/bin/holbuild"
  export REAL_HOLBUILD_BIN=$installed/bin/holbuild
  ln -s "$HOLBUILD_ROOT" "$installed/share/holbuild"
  ln -s "$HOLBUILD_ROOT/sml" "$tmpdir/runtime-alt/sml"
  ln -s "$tmpdir/absent-runtime-marker" "$installed/sml/holbuild_runtime.sml"
  check marked-runtime 1 "${marked_options[@]}"
  python_marked accept
  ln -sfn "$tmpdir/runtime-alt" "$installed/share/holbuild"
  reject_marked runtime-retarget
  resubmit marked-runtime-retarget declined "a checkout path changed"
)

rm -f "$record_dir"/*
(
  mkdir "$tmpdir/targets" "$tmpdir/alternate"
  build_target=$tmpdir/targets/BScript
  cp "$project/src/BScript.sml" "$tmpdir/alternate/BScript.sml"
  ln -s "$project/src/BScript.sml" "$build_target.sml"
  check marked-path-target 1 "${marked_options[@]}"
  python_marked accept
  ln -sfn "$tmpdir/alternate/BScript.sml" "$build_target.sml"
  reject_marked path-retarget
  resubmit marked-path-retarget declined "a checkout path changed"
  require_grep 'build target path is not a known source' "$tmpdir/marked-path-retarget.log"

  rm -f "$record_dir/"* "$project/.holbuild/plan/"*
  ln -sfn "$project/src/BScript.sml" "$build_target.sml"
  gate=$tmpdir/target-record-gate
  mkfifo "$gate"
  HOLBUILD_TEST_PLAN_RECORD_GENERATOR_GATE=$gate check marked-path-raced 1 "${marked_options[@]}" &
  gated=$!
  timeout 120 bash -c 'exec 3>"$1"; ln -sfn "$2" "$3"' _ "$gate" "$tmpdir/alternate/BScript.sml" "$build_target.sml"
  wait "$gated"
  ln -sfn "$project/src/BScript.sml" "$build_target.sml"
  python_marked decline
)

rm -f "$record_dir"/*
(
  poly=$(command -v "${HOLBUILD_POLY:-poly}")
  export HOLBUILD_POLY=$tmpdir/poly-link
  ln -s "$(realpath "$poly")" "$HOLBUILD_POLY"
  check marked-poly 1 "${marked_options[@]}"
  python_marked accept
  printf '#!/bin/sh\nexec "%s" "$@"\n' "$(realpath "$poly")" > "$tmpdir/poly-other"
  chmod +x "$tmpdir/poly-other"
  ln -sfn "$tmpdir/poly-other" "$HOLBUILD_POLY"
  python_marked decline
  check marked-poly-retarget 75 "${marked_options[@]}"
  require_grep 'toolchain' "$tmpdir/marked-poly-retarget.log"
)

# A library change can leave both the executable and its version output
# unchanged. Keep this install private to the test.
rm -f "$record_dir"/*
(
  library=$(awk -F '\001' '/^C/ { print $9 }' "$tmpdir/marked-original")
  soname=${library##*/}
  mkdir "$tmpdir/selected-lib" "$tmpdir/earlier-lib"
  cp "$library" "$tmpdir/selected-lib/$soname"
  export LD_LIBRARY_PATH="$tmpdir/earlier-lib:$tmpdir/selected-lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
  # Give the version launcher its own rpath so it keeps loading a different
  # library when the HOL executable's loader search changes.
  mkdir "$tmpdir/version-lib"
  cp "$library" "$tmpdir/version-lib/$soname"
  export HOLBUILD_POLY=$tmpdir/version-poly HOLBUILD_CACHE=$tmpdir/version-cache
  printf '%s\n' "$("$configured_poly" -v)" > "$tmpdir/version-text"
  cc -x c - -x none -o "$HOLBUILD_POLY" -Wl,--disable-new-dtags,--no-as-needed \
    "-Wl,-rpath,$tmpdir/version-lib" "$tmpdir/version-lib/$soname" \
    "-DVERSION_TEXT=\"$tmpdir/version-text\"" "-DPOLY=\"$configured_poly\"" <<'C'
#include <stdio.h>
#include <string.h>
#include <unistd.h>

int main(int argc, char **argv) {
    if (argc == 2 && strcmp(argv[1], "-v") == 0) {
        FILE *input = fopen(VERSION_TEXT, "r");
        char version[256];
        if (input == NULL || fgets(version, sizeof version, input) == NULL) return 1;
        fclose(input);
        fputs(version, stdout);
        return 0;
    }
    execv(POLY, argv);
    return 1;
}
C
  check marked-version-unseeded 75 "${marked_options[@]}"
  key=$(sed -nE 's/.*toolchain key ([[:xdigit:]]{64}).*/\1/p' "$tmpdir/marked-version-unseeded.log")
  [[ $key =~ ^[[:xdigit:]]{64}$ ]]
  entry=$HOLBUILD_CACHE/hol-toolchains/$key
  mkdir -p "$entry"
  for file in hol build.ok theory-toolchain hol-source.manifest.toml hol-source.members analysers; do
    ln -s "${HOLDIR%/*}/$file" "$entry/$file"
  done
  check marked-shared-runtime 1 "${marked_options[@]}"
  python_marked accept
  runtime_record=("$record_dir"/*)
  awk -F '\001' -v hol="$tmpdir/selected-lib/$soname" -v poly="$tmpdir/version-lib/$soname" '
    /^C/ && $9 == hol { hol_found = 1 }
    $1 == ("u" poly) { poly_found = 1 }
    END { exit !(hol_found && poly_found) }
  ' "${runtime_record[0]}"
  cp "${runtime_record[0]}" "$tmpdir/runtime-record"
  cp "$library" "$tmpdir/earlier-lib/$soname"
  reject_marked runtime-shadowed
  rm "$tmpdir/earlier-lib/$soname"
  cp "$tmpdir/runtime-record" "${runtime_record[0]}"
  python_marked accept
  cp "$library" "$tmpdir/new-runtime"
  printf '\0' >> "$tmpdir/new-runtime"
  mv "$tmpdir/new-runtime" "$tmpdir/selected-lib/$soname"
  reject_marked runtime-replaced
)

# A cold generator must not prevent a record for the theory that loaded it.
rm -f "$record_dir"/*
[[ ! -e "$project/gen" ]]
printf 'structure CheckoutGenerated = struct end\n' > "$project/generated.in"
sed -i 's/^members = \["src"\]/members = ["src", "gen"]/' "$project/holproject.toml"
cat >> "$project/holproject.toml" <<'TOML'

[[generate]]
name = "copy"
command = ["cp", "generated.in", "gen/CheckoutGenerated.sml"]
inputs = ["generated.in"]
outputs = ["gen/CheckoutGenerated.sml"]
TOML
write_marked gen 'FAIL_TAC "marked generator"'
sed -i 's/^Libs CheckoutLib$/Libs CheckoutLib CheckoutGenerated/' "$project/src/BScript.sml"
check marked-generator 1 "${marked_options[@]}"
require_file "$project/gen/CheckoutGenerated.sml"
python_marked accept
sed -i 's/marked generator/marked generator edit/' "$project/src/BScript.sml"
check marked-generator-edit 1 "${marked_options[@]}"
resubmit marked-generator-edit submitted

cp "$project/holproject.toml" "$tmpdir/marked-before-extra-dep"
cat >> "$project/holproject.toml" <<'TOML'

[actions.BTheory]
extra_deps = ["gen/CheckoutGenerated.sml"]
TOML
cp "$project/src/BScript.sml" "$tmpdir/marked-before-generator-race"
sed -i 's/marked generator edit/marked verdict with changing generator/' "$project/src/BScript.sml"
touch "$state/hold"
check marked-generator-race 1 "${marked_options[@]}" &
held_pid=$!
for _ in {1..600}; do
  grep -q '^holbuild: remote marked:BTheory: running' "$tmpdir/marked-generator-race.log" 2>/dev/null && break
  sleep 0.1
done
require_grep '^holbuild: remote marked:BTheory: running' "$tmpdir/marked-generator-race.log"
cp "$project/generated.in" "$tmpdir/marked-generator-input"
printf '(* generator input changed while following the batch *)\n' >> "$project/generated.in"
rm "$state/hold"
wait "$held_pid"
held_pid=
require_grep 'marked verdict with changing generator' "$tmpdir/marked-generator-race.log"
cmp "$tmpdir/marked-generator-input" "$project/gen/CheckoutGenerated.sml"
python_marked decline
cp "$tmpdir/marked-generator-input" "$project/generated.in"
mv "$tmpdir/marked-before-extra-dep" "$project/holproject.toml"
mv "$tmpdir/marked-before-generator-race" "$project/src/BScript.sml"

rm -f "$record_dir"/*
(
  cp -a "$project" "$tmpdir/repeated-extra-input"
  project=$tmpdir/repeated-extra-input
  cat >> "$project/holproject.toml" <<'TOML'

[actions.ATheory]
extra_deps = ["src/input.txt"]
TOML
  rm -rf "$project/.holbuild"
  export REPEATED_INPUT=$project/src/input.txt
  truncate -s 65536 "$REPEATED_INPUT"
  real_sha256sum=$(command -v sha256sum)
  mkdir "$tmpdir/repeated-input-tools"
  cat > "$tmpdir/repeated-input-tools/sha256sum" <<SH
#!/usr/bin/env bash
set -euo pipefail
if [[ \$# -eq 0 && /proc/self/fd/0 -ef "\$REPEATED_INPUT" ]]; then
  "$real_sha256sum"
  if [[ ! -e "$tmpdir/repeated-input-edited" ]]; then
    printf 'edited between input hashes\n' >> "\$REPEATED_INPUT"
    touch "$tmpdir/repeated-input-edited"
  fi
else
  exec "$real_sha256sum" "\$@"
fi
SH
  chmod +x "$tmpdir/repeated-input-tools/sha256sum"
  PATH="$tmpdir/repeated-input-tools:$PATH" HOLBUILD_TEST_LIBCRYPTO=libholbuild-test-no-such-crypto.so \
    REMOTE_ONLY= check marked-repeated-input 1 "${marked_options[@]}" --verbose
  require_file "$tmpdir/repeated-input-edited"
  require_grep 'plan record not written: the plan read different versions of' "$tmpdir/marked-repeated-input.log"
  [[ -z $(ls -A "$project/.holbuild/resubmit" 2>/dev/null) ]]
)

rm -f "$record_dir"/*
mv "$project/holproject.toml" "$project/holbuild.toml"
ln -s "$tmpdir/unused-manifest" "$project/holproject.toml"
check marked-priority-one 1 "${marked_options[@]}" --priority=1
check marked-priority-two 1 "${marked_options[@]}" --priority=2
python_marked accept --priority=1
python_marked accept --priority=2

rm -f "$record_dir"/*
sed -i 's/\["input.txt"\]/["input.txt", "BScript.sml"]/' "$project/src/BScript.sml"
check marked-script-input 1 "${marked_options[@]}"
python_marked accept
sed -i 's/marked generator edit/marked script input edit/' "$project/src/BScript.sml"
reject_marked script-as-input
resubmit marked-script-as-input declined "file changed: $project/src/BScript.sml"

rm -f "$record_dir"/*
(
  cp -a "$HOLBUILD_ROOT/sml" "$tmpdir/alternate-sml"
  export HOLBUILD_ANALYSER_SRC=$tmpdir/alternate-sml/analyser
  check marked-analyser 1 "${marked_options[@]}"
  python_marked accept
  printf '\n(* analyser source edit *)\n' >> "$HOLBUILD_ANALYSER_SRC/analyser_main.sml"
  python_marked decline
)

rm -f "$record_dir"/*
leaf=$tmpdir/leaf
write_simple_project "$leaf" leaf
mkdir -p "$leaf/shim/src"
ln -s "$tmpdir/unused-shim-manifest" "$leaf/shim/holbuild.toml"
cat >> "$project/holbuild.toml" <<'TOML'

[dependencies.leaf]
git = "https://example.invalid/leaf.git"
rev = "1111111111111111111111111111111111111111"

[dependencies.shim]
from = "leaf"
path = "shim"
manifest = "named-shim.toml"
TOML
printf '[overrides.leaf]\npath = "%s"\n' "$leaf" > "$project/.holconfig.toml"
cat > "$project/named-shim.toml" <<'TOML'
[project]
name = "shim"

[build]
members = ["src"]
TOML
check marked-shim 1 "${marked_options[@]}"
python_marked accept

rm -f "$record_dir"/*
write_marked manifest-race-base 'FAIL_TAC "marked manifest race baseline"'
check marked-manifest-race-base 1 "${marked_options[@]}" --verbose
write_marked manifest-race 'ACCEPT_TAC a_thm'
cp "$leaf/holproject.toml" "$tmpdir/race-manifest"
gate=$tmpdir/manifest-plan-gate
mkfifo "$gate"
HOLBUILD_TEST_RESUBMIT_PLAN_GATE=$gate check marked-manifest-race 0 "${marked_options[@]}" --verbose &
gated=$!
timeout 120 bash -c 'exec 3>"$1"; printf "\n# edited during the quick route\n" >> "$2"; printf "new input\n" > "$3"' \
  _ "$gate" "$leaf/holproject.toml" "$project/src/input.txt"
wait "$gated"
resubmit marked-manifest-race declined "the plan's input key differs"
python_marked decline --verbose
cp "$tmpdir/race-manifest" "$leaf/holproject.toml"
python_marked decline --verbose
check marked-after-manifest-race 0 "${marked_options[@]}" --verbose
python_marked accept --verbose
printf 'original\n' > "$project/src/input.txt"

rm -f "$record_dir"/*
write_marked preferred-manifest 'FAIL_TAC "marked preferred manifest"'
check marked-before-preferred-manifest 1 "${marked_options[@]}"
cp "$leaf/holproject.toml" "$leaf/holbuild.toml"
reject_marked preferred-dependency-manifest
resubmit marked-preferred-dependency-manifest declined 'a configuration file appeared'

rm -f "$record_dir"/*
echo 'marked:BTheory proof' > "$state/fail-kind"
check marked-logless 75 "${marked_options[@]}"
python_marked decline
echo 'marked:BTheory proof' > "$state/fail-kind"
REMOTE_ONLY= check marked-logless-local 1 "${marked_options[@]}"
validate_marked accept --remote-cache "$remote_url" build --remote-exec "$coordinator" "${marked_options[@]}" BTheory

rm -f "$record_dir"/* "$project/.holbuild/obj/src/BTheory.dat"
write_marked logless-local-pass 'ACCEPT_TAC a_thm'
echo 'marked:BTheory proof' > "$state/fail-kind"
REMOTE_ONLY= check marked-logless-local-pass 1 "${marked_options[@]}"
require_file "$project/.holbuild/obj/src/BTheory.dat"
validate_marked accept --remote-cache "$remote_url" build --remote-exec "$coordinator" "${marked_options[@]}" BTheory

rm -f "$record_dir"/*
write_marked restore-miss 'FAIL_TAC "marked restore miss ran locally"'
echo 'marked:BTheory' > "$state/skip-output"
REMOTE_ONLY= check marked-restore-miss 1 "${marked_options[@]}"
[[ ! -e $state/skip-output ]]
require_grep 'marked restore miss ran locally' "$tmpdir/marked-restore-miss.log"
validate_marked accept --remote-cache "$remote_url" build --remote-exec "$coordinator" "${marked_options[@]}" BTheory

# The project supplies the only root. The record and export use its policy.
sed -i '/^members = /a roots = ["src/BScript.sml"]' "$project/holbuild.toml"
rm -f "$record_dir"/*
write_marked implicit 'FAIL_TAC "marked implicit root"'
build_target= check marked-implicit 1 "${marked_options[@]}"
batch=$(awk '/^holbuild: remote batch / {print $NF; exit}' "$tmpdir/marked-implicit.log")
spec=$(awk '$1 == "action" && $5 == "marked:BTheory" {print $4; exit}' "$state/$batch.batch")
require_grep '^option install-dependencies-first=true$' "$tmpdir/remote/cas/$spec"
python3 - "$record_dir" <<'PY'
import sys
from pathlib import Path

record, = Path(sys.argv[1]).iterdir()
spec, = [line for line in record.read_text().split("\n") if line.startswith("p")]
assert "option install-dependencies-first=true" in spec.split("\x01")[5].split("\x02"), spec
PY

#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
# shellcheck source=../../lib/remote_exec.sh
source "$SCRIPT_DIR/../../lib/remote_exec.sh"

# The re-submit record's fast path: a remote check of one named theory
# sends the action the record says it would send, before planning, unless
# it declines; a sampled check also compares that action and the outcome
# with the full path's.  The command summary says what was sent, what
# matched or why it declined.  Checks here are sampled unless they say not.
export HOLBUILD_TEST_RESUBMIT_SAMPLE=1
# Every spec names its dependency lines as a blob of their own.
export HOLBUILD_TEST_DEPS_BUNDLE_BYTES=0

# check's own switch, never the caller's.
unset REMOTE_ONLY
tmpdir=$(make_temp_dir)
cleanup() {
  rm -f "${state:-}/hang"
  cleanup_pids TERM "${server_pid:-}" "${coordinator_pid:-}" "${landed_pid:-}" "${held_pid:-}" "${gate_writer:-}"
  cleanup_temp_dir "$tmpdir"
}
trap cleanup EXIT

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server"
use_case_cache "$tmpdir/cache"

# Stand-in workers: run each action with exec-action, in order, until one
# fails; a theory named in fail-missing ("THEORY blob SHA256") is first
# reported missing that blob, once, and one named in fail-kind ("THEORY
# KIND") fails once with that kind and no log, as a worker out of memory.
# With inline-log, exec-action puts a failed action's log in its result,
# and the log then leaves the remote cache.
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
  (cd "$project" && echo "$BASHPID" > "$tmpdir/$name.pid" && HOLBUILD_COMMAND_RECORD="$tmpdir/$name.json" exec env HOLBUILD_COMMAND_RECORD_PID=$BASHPID \
     "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" --remote-cache "$remote_url" build --remote-exec "$coordinator" ${REMOTE_ONLY---remote-only} "$@" BTheory) \
    > "$tmpdir/$name.log" 2>&1 || status=$?
  if [[ $status -ne $code ]]; then
    echo "$name exited $status, wanted $code" >&2
    cat "$tmpdir/$name.log" >&2
    exit 1
  fi
}

# shadow NAME KEY=VALUE...: the summary's resubmit_shadow holds each pair;
# fields.F names a compared field, and reason~TEXT a reason starting so.
shadow() {
  python3 - "$tmpdir/$1.json" "${@:2}" <<'PY'
import json, sys
record = json.load(open(sys.argv[1]))
shadow = record.get("resubmit_shadow")
for pair in sys.argv[2:]:
    if "~" in pair:
        key, want = pair.split("~", 1)
        got = (shadow or {}).get(key)
        ok = isinstance(got, str) and got.startswith(want)
    else:
        key, want = pair.split("=", 1)
        got = shadow
        for part in key.split("."):
            got = (got or {}).get(part)
        ok = str(got) == want
    if not ok:
        sys.exit(f"{sys.argv[1]}: resubmit_shadow {key} is {got!r}, wanted {want!r}: {json.dumps(shadow)}")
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

all_fields=(fields.input_key=match fields.action_bytes=match fields.verdict=match fields.exit_status=match)

# The first check sends A and B, of which no record is written; the second
# sends B alone and writes the record the third uses.
write_b 0
check first 0
shadow first state=declined "reason=no re-submit record" matches=0
[[ ! -d "$project/.holbuild/resubmit" ]] || { echo "record written for a batch of two" >&2; exit 1; }
write_b 1
check second 0
shadow second state=declined "reason=no re-submit record"
[[ -n $(ls "$project/.holbuild/resubmit") ]] || { echo "no re-submit record" >&2; exit 1; }
echo "PASS record written for a batch of the target alone"

write_b 2
requests_before=$(wc -l < "$state/requests.log")
check match 0 --probe
require_submit_probes "$state/requests.log" "$requests_before" true
shadow match state=submitted sampled=True matches=4 mismatches=0 "${all_fields[@]}"
write_b 3 A 'FAIL_TAC "edit 3"'
requests_before=$(wc -l < "$state/requests.log")
check match-fail 1 --no-probe
require_submit_probes "$state/requests.log" "$requests_before" false
shadow match-fail state=submitted sampled=True matches=4 mismatches=0 "${all_fields[@]}"
# A failure the client can't report asks for a local build: exit 75 on
# either path.
echo "rr:BTheory memory" > "$state/fail-kind"
write_b 3m
check match-memory 75
shadow match-memory state=submitted sampled=True matches=4 mismatches=0 "${all_fields[@]}"
echo "PASS fast path matches the full path on a pass and a failure"

# Unsampled, the fast path's batch is the only one sent, before planning,
# and no export runs; the plan's input key is still checked.
batches_before=$(ls "$state"/*.batch | wc -l)
write_b 2u
requests_before=$(wc -l < "$state/requests.log")
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 HOLBUILD_TIMING_LOG="$tmpdir/fast.timing" check fast 0
require_submit_probes "$state/requests.log" "$requests_before" true
shadow fast state=submitted sampled=False matches=1 mismatches=0 fields.input_key=match
! grep -q "name=action_spec.export" "$tmpdir/fast.timing" || { echo "the full path exported" >&2; exit 1; }
submit_at=$(grep -o 'name=[a-z_.]*' "$tmpdir/fast.timing" | grep -n -m1 -x 'name=remote_exec.submit' | cut -d: -f1 || true)
plan_at=$(grep -o 'name=[a-z_.]*' "$tmpdir/fast.timing" | grep -n -m1 -x 'name=plan.record' | cut -d: -f1 || true)
[[ -n $submit_at && -n $plan_at && $submit_at -lt $plan_at ]] ||
  { echo "the batch wasn't sent before planning: submit at ${submit_at:-none}, plan.record at ${plan_at:-none}" >&2; exit 1; }
[[ $(ls "$state"/*.batch | wc -l) -eq $((batches_before + 1)) ]] || { echo "not one batch sent" >&2; exit 1; }
# What the restore would find up to date was checked while the batch ran.
require_grep "name=remote_exec.settled" "$tmpdir/fast.timing"
write_b 3u A 'FAIL_TAC "edit 3u"'
# The plan, made while the batch runs, is held at a gate nobody opens: the
# failure is reported without it.
mkfifo "$tmpdir/fail-plan-gate"
cp "$project/.holbuild/command-sources" "$tmpdir/sources-before"
HOLBUILD_TEST_RESUBMIT_PLAN_GATE=$tmpdir/fail-plan-gate HOLBUILD_TEST_RESUBMIT_SAMPLE=0 \
  HOLBUILD_TIMING_LOG="$tmpdir/fast-fail.timing" check fast-fail 1 --json
# The edited script's hash is one line added to the planned sources' record.
python3 - "$tmpdir/sources-before" "$project/.holbuild/command-sources" "$(sha256sum "$project/src/BScript.sml" | cut -d' ' -f1)" <<'PY'
import sys
before, after, hash = open(sys.argv[1]).read(), open(sys.argv[2]).read(), sys.argv[3]
assert after.startswith(before) and after[len(before):].count("\n") == 1, (before, after)
assert after[len(before):].rstrip("\n").endswith(hash), after[len(before):]
PY
shadow fast-fail state=submitted sampled=False matches=1 mismatches=0
require_grep 'edit 3u' "$tmpdir/fast-fail.log"
echo "PASS fast path's action is the one sent, on a pass and a failure"

# Unsampled, a proof failure of the fast batch's action is reported from
# the record alone: no plan, no restore.  The summary still records the
# edited script.
for phase in plan.record build.execute; do
  ! grep -q "name=$phase\b" "$tmpdir/fast-fail.timing" || { echo "fast-fail ran $phase" >&2; exit 1; }
done
# So does a plan let reach its record's write before the batch's answer.
write_b 3h A 'FAIL_TAC "edit 3h"'
touch "$state/hold"
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 HOLBUILD_TIMING_LOG="$tmpdir/fast-fail-ahead.timing" check fast-fail-ahead 1 &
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
a_dat=$project/.holbuild/obj/src/ATheory.dat
require_file "$a_dat"
rm "$a_dat"
write_b 3v A 'FAIL_TAC "edit 3v"'
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 check fast-fail-lost 1
shadow fast-fail-lost state=submitted sampled=False
require_grep 'edit 3v' "$tmpdir/fast-fail-lost.log"
[[ ! -e $a_dat ]] || { echo "a failed fast check restored an ancestor" >&2; exit 1; }
write_b 3w
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 check fast-repair 0
shadow fast-repair state=submitted sampled=False
require_file "$a_dat"
# So does one whose outputs are of another build of it.
a_meta=$project/.holbuild/dep/rr/src/AScript.sml.key
a_input_key=$(sed -n 's/^input_key=//p' "$a_meta")
stale_key=${a_input_key//?/0}
sed -i "s/^input_key=.*/input_key=$stale_key/" "$a_meta"
write_b 3y A 'FAIL_TAC "edit 3y"'
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 check fast-fail-stale 1
shadow fast-fail-stale state=submitted sampled=False
require_grep 'edit 3y' "$tmpdir/fast-fail-stale.log"
require_grep "^input_key=$stale_key" "$a_meta"
write_b 3z
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 check fast-repair-stale 0
shadow fast-repair-stale state=submitted sampled=False
require_grep "^input_key=$a_input_key" "$a_meta"
# Without the earlier plan's source observations the check plans as before.
rm "$project/.holbuild/command-sources"
write_b 3x A 'FAIL_TAC "edit 3x"'
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 HOLBUILD_TIMING_LOG="$tmpdir/fast-fail-planned.timing" check fast-fail-planned 1
shadow fast-fail-planned state=submitted sampled=False matches=1 mismatches=0
require_grep 'edit 3x' "$tmpdir/fast-fail-planned.log"
require_grep "name=plan.record" "$tmpdir/fast-fail-planned.timing"
# So does one where a source in the cone was rewritten as it was: another
# build may have seen it otherwise.
touch "$project/src/AScript.sml"
write_b 3r A 'FAIL_TAC "edit 3r"'
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 HOLBUILD_TIMING_LOG="$tmpdir/fast-fail-touched.timing" check fast-fail-touched 1
shadow fast-fail-touched state=submitted sampled=False
require_grep 'edit 3r' "$tmpdir/fast-fail-touched.log"
require_grep "name=build.execute" "$tmpdir/fast-fail-touched.timing"
# A failing check that plans writes the record the next failing check takes.
# Past the racy window of the touch above, so that record holds A's stat.
sleep 2
rm -r "$project/.holbuild/resubmit"
write_b 3f A 'FAIL_TAC "edit 3f"'
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 check full-fail 1
shadow full-fail state=declined "reason=no re-submit record"
[[ -n $(ls "$project/.holbuild/resubmit") ]] || { echo "a failing check wrote no re-submit record" >&2; exit 1; }
write_b 3g A 'FAIL_TAC "edit 3g"'
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 HOLBUILD_TIMING_LOG="$tmpdir/fast-after-full-fail.timing" check fast-after-full-fail 1
shadow fast-after-full-fail state=submitted sampled=False
! grep -q "name=build.execute" "$tmpdir/fast-after-full-fail.timing" || { echo "fast-after-full-fail restored" >&2; exit 1; }
echo "PASS a fast proof failure is reported without planning or restoring"

# The fast path's spec and script ride inline in its batch, as well as in
# the remote cache before the submit.
last_batch() { grep -o 'remote batch b[0-9]*' "$tmpdir/$1.log" | tail -1 | cut -d' ' -f3; }
inline_shas() { awk '$1 == "inline" { print $2 }' "$state/$(last_batch "$1").batch"; }
echo "ls '$tmpdir/remote/cas' > '$state/cas-at-submit'" > "$state/on-submit"
write_b 3i
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 check inline 0
shadow inline state=submitted sampled=False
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
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 check inline-refused 0
rm "$state/refuse-inline"
shadow inline-refused state=submitted sampled=False
[[ $(wc -l < "$state/submitted-ids") -eq $((submits_before + 2)) ]] || { echo "not two submits" >&2; exit 1; }
[[ -z $(inline_shas inline-refused) ]] || { echo "the retry sent inline files" >&2; exit 1; }
# A script over 64 KiB is not inlined.
write_b "3k $(head -c 70000 /dev/zero | tr '\0' x)"
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 check inline-large 0
shadow inline-large state=submitted sampled=False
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
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 check inline-log-fast 1
shadow inline-log-fast state=submitted sampled=False
require_grep 'edit 3d' "$tmpdir/inline-log-fast.log"
[[ -f $HOLBUILD_CACHE/blobs/$(< "$state/inlined") ]] || { echo "the inline log is not in the local blob store" >&2; exit 1; }
# Followed live, as a sampled check follows it, too.
write_b 3e A 'FAIL_TAC "edit 3e"'
check inline-log-live 1
require_grep 'edit 3e' "$tmpdir/inline-log-live.log"
# Attached where the log can't be kept, the follow still ends and reports
# the failure; the log is then nowhere to fetch.
: > "$tmpdir/not-a-dir"
TMPDIR=$tmpdir/not-a-dir check inline-log-no-tmp 75 --attach "$(last_batch inline-log-live)"
require_grep 'remote failure summary: 1 failed' "$tmpdir/inline-log-no-tmp.log"
require_no_grep 'SysErr' "$tmpdir/inline-log-no-tmp.log"
rm "$state/inline-log"
echo "PASS a proof failure is reported from the log its final event carried"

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

# Each outcome field, spoiled on the fast side, is counted as a mismatch.
write_b 4
HOLBUILD_TEST_RESUBMIT_SHADOW_PERTURB=verdict,exit_status check perturbed 0
shadow perturbed state=submitted matches=2 mismatches=2 fields.action_bytes=match fields.verdict=mismatch \
  fields.exit_status=mismatch
# A stale record field makes the action differ.
spoil_record p 2 '' "$(printf '0%.0s' {1..64})"
write_b 5
check stale-spec 0
shadow stale-spec state=submitted matches=1 mismatches=1 fields.action_bytes=mismatch "detail~action_bytes: spec differ"
# A fast action whose input key isn't the plan's: the full path sends its
# own, sampled or not.
spoil_record a 0 kind= other
write_b 5k
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 check plan-key 0
# The fast batch, sent first and followed to its end before planning, isn't
# cancelled; the full path's, which decides, carries the plan's key.
mapfile -t sent < <(grep -o 'remote batch b[0-9]*' "$tmpdir/plan-key.log" | cut -d' ' -f3)
[[ ${#sent[@]} -eq 2 ]] || { echo "wanted the fast and the full batch: ${sent[*]}" >&2; exit 1; }
fast_key=$(awk '$1 == "action" { print $2 }' "$state/${sent[0]}.batch")
plan_key=$(awk '$1 == "action" { print $2 }' "$state/${sent[1]}.batch")
shadow plan-key state=declined "reason=the plan's input key differs" matches=0 mismatches=1 fields.input_key=mismatch \
  "detail=input_key: plan $plan_key, fast $fast_key"
! grep -q "/cancel" "$state/requests.log" || { echo "a batch was cancelled" >&2; exit 1; }
echo "PASS each kind of mismatch is counted"

# Declines, each with its reason.
spoil_record I 0 action-toolchain= other
write_b 6
check toolchain-key 0
shadow toolchain-key state=declined "reason=the action toolchain key changed" matches=0
spoil_record I 0 runtime= other
write_b 7
check runtime 0
shadow runtime state=declined "reason=the runtime identity changed"
# Each set of options keeps its own record, so switching back finds the
# old one.
write_b 8
check option 0 -j1
shadow option state=declined "reason=the execution options changed"
write_b 9
check reset 0
shadow reset state=submitted mismatches=0
write_b 10
check option-again 0 -j1
shadow option-again state=submitted mismatches=0
write_b 11
HOLBUILD_TIMING_SOURCE_LOADS=1 check timing 0
shadow timing state=declined "reason=the execution options changed"
write_b 12
check timing-reset 0
shadow timing-reset state=submitted mismatches=0
# HOLBUILD_PIPELINE, like other HOLBUILD_* settings that decide the build,
# is in the plan record's fingerprint, which names the record.
write_b 12p
HOLBUILD_PIPELINE=off check pipeline 0
shadow pipeline state=declined "reason=no re-submit record"
write_b 12q
check pipeline-reset 0
shadow pipeline-reset state=submitted mismatches=0

sed -i 's/simp\[\]/simp[] (* A edited *)/' "$project/src/AScript.sml"
write_b 13
check cone-stat 0
shadow cone-stat state=declined "reason~file changed: " "reason~file changed: $project/src/AScript.sml"
cat > "$project/src/CScript.sml" <<'SML'
Theory C
Ancestors bool
SML
# Past the racy window, so the next record holds src's stat, not its listing.
sleep 2
write_b 14
check new-file 0
shadow new-file state=declined "reason=files added, removed or renamed in $project/src"
# A change of mode leaves the directory's stat alone.
chmod 000 "$project/src/CScript.sml"
write_b 14u
check unreadable 0
shadow unreadable state=declined "reason=a source became unreadable in $project/src"
chmod 644 "$project/src/CScript.sml"
write_b 14r
check readable 0
shadow readable state=declined "reason=an unreadable entry became readable in $project/src"
write_b 15 'A bool'
check deps 0
key_b15=$(sed -n 's/^input_key=//p' "$project/.holbuild/dep/rr/src/BScript.sml.key")
shadow deps state=declined "reason=the script's dependency facts changed"
write_b 16 'A bool'
check deps-done 0
shadow deps-done state=submitted mismatches=0

echo "rr:BTheory blob $(printf 'f%.0s' {1..64})" > "$state/fail-missing"
write_b 17 'A bool'
requests_before=$(wc -l < "$state/requests.log")
check missing 0
require_submit_probes "$state/requests.log" "$requests_before" "true true"
shadow missing state=declined "reason=the batch came back for missing inputs" fields.action_bytes=match
require_grep "resubmitting" "$tmpdir/missing.log"
# Followed before planning, as unsampled, it falls back the same way.
echo "rr:BTheory blob $(printf 'f%.0s' {1..64})" > "$state/fail-missing"
write_b 17u 'A bool'
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 check missing-unsampled 0
shadow missing-unsampled state=declined "reason=the batch came back for missing inputs" sampled=False
require_grep "resubmitting" "$tmpdir/missing-unsampled.log"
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
shadow missing-ancestor state=declined "reason=the batch came back for missing inputs"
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
shadow bundle-kept state=submitted mismatches=0
if grep -Fq "PUT /cas/$bundle" "$request_log"; then echo "B's dependency blob was uploaded again" >&2; exit 1; fi
rm "$tmpdir/remote/cas/$bundle" "$tmpdir/worker-cache/blobs/$bundle"
write_b 17c 'A bool'
check missing-bundle 0
shadow missing-bundle state=declined "reason=the batch came back for missing inputs"
require_grep "resubmitting" "$tmpdir/missing-bundle.log"
require_file "$tmpdir/remote/cas/$bundle"
echo "PASS a lost dependency blob is uploaded again"

# An edit landing after the batch ran, before the check reads its answer.
gate=$tmpdir/followed-gate
mkfifo "$gate"
write_b 18 'A bool'
HOLBUILD_TEST_RESUBMIT_FOLLOWED_GATE=$gate check landed 0 &
landed_pid=$!
for _ in {1..600}; do
  grep -q "remote rr:BTheory: done" "$tmpdir/landed.log" 2>/dev/null && break
  sleep 0.1
done
require_grep "remote rr:BTheory: done" "$tmpdir/landed.log"
write_b 19 'A bool'
# The client opens the gate only if the fast path was ready; don't hang if not.
timeout 60 bash -c 'echo go > "$1"' _ "$gate" || { echo "the check never reached the gate" >&2; exit 1; }
wait "$landed_pid"
# The batch still decides; its outcomes aren't compared.
shadow landed state=submitted matches=2 mismatches=0 fields.action_bytes=match fields.input_key=match \
  fields.verdict=None "detail~outcomes: not compared, an edit landed while the check ran"
echo "PASS fast path declines on each change it can't take"

# A script back to a version the cache holds: the full path restores it
# and sends nothing.
write_b 16 'A bool'
check cached 0
shadow cached state=declined "reason=a cache holds the action" matches=0
# One only the remote cache holds: found while the fast path uploads.
write_b 15 'A bool'
rm -rf "${HOLBUILD_CACHE:?}/actions/$key_b15"
batches_before=$(ls "$state"/*.batch | wc -l)
check cached-remote 0
shadow cached-remote state=declined "reason=a cache holds the action" matches=0
[[ $(ls "$state"/*.batch | wc -l) -eq $batches_before ]] || { echo "a batch was sent for a remote hit" >&2; exit 1; }
python3 - "$tmpdir/cached-remote.json" <<'PY'
import json, sys
record = json.load(open(sys.argv[1]))
assert "remote_exec.lookup" in {p["name"] for p in record["client_phases"]}, record
PY
echo "PASS fast path declines on an action a cache holds"

# With --json or a batch priority, as without them: neither changes the
# action, so the record of a plain check serves.
write_b 21 'A bool'
check json 0 --json
shadow json state=submitted matches=4 mismatches=0 "${all_fields[@]}"
require_grep '"event"' "$tmpdir/json.log"
write_b 21p 'A bool'
check priority 0 --priority 3
shadow priority state=submitted matches=4 mismatches=0 "${all_fields[@]}"
echo "PASS fast path matches the full path with --json and --priority"

write_b cap-default 'A bool'
check cap-default 0 --speculative-loading
shadow cap-default state=submitted matches=4 mismatches=0 "${all_fields[@]}"
write_b cap-explicit 'A bool'
check cap-explicit 0 --speculative-loading=5
shadow cap-explicit state=submitted matches=4 mismatches=0 "${all_fields[@]}"

write_b generated 'A bool'
touch "$project/src/ScratchTheory.sml" "$project/src/ScratchTheory.sig"
check generated 0
shadow generated state=submitted matches=4 mismatches=0 "${all_fields[@]}"
rm "$project/src/ScratchTheory.sml" "$project/src/ScratchTheory.sig"
write_b generated-removed 'A bool'
check generated-removed 0
shadow generated-removed state=submitted matches=4 mismatches=0 "${all_fields[@]}"
echo "PASS speculative loading and generated theory files preserve re-submit equivalence"

# The script unchanged since a passing check: its outputs are current, and
# the full path sends nothing.
batches_before=$(ls "$state"/*.batch | wc -l)
check current 0 --json
shadow current state=declined "reason=the theory's outputs are current" matches=0
[[ $(ls "$state"/*.batch | wc -l) -eq $batches_before ]] || { echo "a batch was sent" >&2; exit 1; }
echo "PASS fast path declines on current outputs"

write_b timeout-changed 'A bool'
check timeout-changed 0 --tactic-timeout 4
shadow timeout-changed state=declined "reason=the execution options changed"

# An interrupted check has no answer from its batch to compare, whether the
# client is killed before the sampled export (held at a gate) or after it,
# while it follows the batch, which stays running (hang); either way the
# batch is cancelled.
# held_check NAME STAMP: a check, in the background, to be killed.
held_check() {
  write_b "$2" 'A bool'
  check "$1" 1 --json &
  held_pid=$!
}
held_cancelled() {
  local batch
  batch=$(grep -o 'remote batch b[0-9]*' "$tmpdir/$1.log" | cut -d' ' -f3)
  [[ -n $batch ]] || { echo "$1: no batch" >&2; exit 1; }
  require_grep "POST /v1/batches/$batch/cancel" "$state/requests.log"
}
touch "$state/hang"
export_gate=$tmpdir/export-gate
mkfifo "$export_gate"
# The writer's open returns once the client opens the gate to read.
( exec 3>"$export_gate"; touch "$tmpdir/at-export-gate"; sleep 600 ) &
gate_writer=$!
HOLBUILD_TEST_RESUBMIT_EXPORT_GATE=$export_gate held_check held-before 22
for _ in {1..600}; do [[ -e $tmpdir/at-export-gate ]] && break; sleep 0.1; done
[[ -e $tmpdir/at-export-gate ]] || { echo "the check never reached the export gate" >&2; exit 1; }
kill -TERM "$(< "$tmpdir/held-before.pid")"
wait "$held_pid"
kill "$gate_writer" 2>/dev/null || true
wait "$gate_writer" 2>/dev/null || true
shadow held-before state=submitted sampled=True matches=1 mismatches=0 fields.input_key=match \
  fields.action_bytes=None "detail=outcomes: not compared, the build stopped before the full path's export"
held_cancelled held-before
held_check held-after 23
for _ in {1..600}; do
  grep -q "remote rr:BTheory: running" "$tmpdir/held-after.log" 2>/dev/null && break
  sleep 0.1
done
require_grep "remote rr:BTheory: running" "$tmpdir/held-after.log"
kill -TERM "$(< "$tmpdir/held-after.pid")"
wait "$held_pid"
# Unsampled, the check follows the fast batch before planning; an
# interrupt then cancels it too.
HOLBUILD_TEST_RESUBMIT_SAMPLE=0 held_check held-fast 23u
for _ in {1..600}; do
  grep -q "remote rr:BTheory: running" "$tmpdir/held-fast.log" 2>/dev/null && break
  sleep 0.1
done
require_grep "remote rr:BTheory: running" "$tmpdir/held-fast.log"
kill -TERM "$(< "$tmpdir/held-fast.pid")"
wait "$held_pid"
rm "$state/hang"
shadow held-after state=submitted sampled=True matches=2 mismatches=0 fields.input_key=match \
  fields.action_bytes=match "detail=outcomes: not compared, the batch didn't finish the action"
held_cancelled held-after
held_cancelled held-fast
echo "PASS an interrupted check leaves the outcomes uncompared, before or after the export"

# A batch cancelled under a check without --remote-only never finishes the
# action, and the check builds it locally: the batch gave no answer to
# compare.  The first check writes the record for this command line.
write_b 24 'A bool'
REMOTE_ONLY= check local-record 0
touch "$state/cancelled"
write_b 25 'A bool'
REMOTE_ONLY= check cancelled 0
rm "$state/cancelled"
require_grep "building locally" "$tmpdir/cancelled.log"
shadow cancelled state=submitted sampled=True matches=2 mismatches=0 fields.input_key=match \
  fields.action_bytes=match "detail=outcomes: not compared, the batch didn't finish the action"
echo "PASS a cancelled batch the check built locally leaves the outcomes uncompared"

# A check interrupted while planning, held at a gate before the plan, made
# no choice to compare; its batch is cancelled.
plan_gate=$tmpdir/plan-gate
mkfifo "$plan_gate"
# The writer's open returns once the client opens the gate to read.
( exec 3>"$plan_gate"; touch "$tmpdir/at-plan-gate"; sleep 600 ) &
gate_writer=$!
# The command line of the checks before, whose record it takes.
write_b 26 'A bool'
HOLBUILD_TEST_RESUBMIT_PLAN_GATE=$plan_gate REMOTE_ONLY= check before-plan 1 &
held_pid=$!
for _ in {1..600}; do [[ -e $tmpdir/at-plan-gate ]] && break; sleep 0.1; done
[[ -e $tmpdir/at-plan-gate ]] || { echo "the check never reached the plan gate" >&2; exit 1; }
kill -TERM "$(< "$tmpdir/before-plan.pid")"
wait "$held_pid"
kill "$gate_writer" 2>/dev/null || true
wait "$gate_writer" 2>/dev/null || true
shadow before-plan state=submitted sampled=True matches=0 mismatches=0 fields.action_bytes=None \
  "detail=outcomes: not compared, the build stopped before the full path's export"
held_cancelled before-plan
echo "PASS a check stopped while planning leaves the outcomes uncompared"

ln -s -- "$HOLBUILD_CACHE" "$project/--priority"
write_b operand-prime 'A bool'
check operand-prime 0 --cache-dir --priority --speculative-loading --tactic-timeout=2
write_b operand-seed 'A bool'
check operand-seed 0 --cache-dir --priority --speculative-loading --tactic-timeout=2
write_b operand-cap 'A bool'
check operand-cap 0 --cache-dir --priority --speculative-loading=5 --tactic-timeout=2
shadow operand-cap state=submitted matches=4 mismatches=0 "${all_fields[@]}"
write_b operand-timeout 'A bool'
check operand-timeout 0 --cache-dir --priority --speculative-loading=5 --tactic-timeout=4
shadow operand-timeout state=declined "reason=the execution options changed"
write_b operand-timeout-seed 'A bool'
check operand-timeout-seed 0 --cache-dir --priority --cache-dir "$HOLBUILD_CACHE" --speculative-loading=5 --tactic-timeout=4
write_b operand-changed 'A bool'
check operand-changed 0 --cache-dir --speculative-loading --cache-dir "$HOLBUILD_CACHE" --speculative-loading=5 --tactic-timeout=4
shadow operand-changed state=declined "reason=the execution options changed"
write_b operand-cap-again 'A bool'
check operand-cap-again 0 --cache-dir --speculative-loading --cache-dir "$HOLBUILD_CACHE" --speculative-loading --tactic-timeout=4
shadow operand-cap-again state=submitted matches=4 mismatches=0 "${all_fields[@]}"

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
shadow gen-settled state=declined
write_bg 32
check gen-fast 0
shadow gen-fast state=submitted mismatches=0
echo 'structure G = struct val g = 2 end' > "$project/data/G.sml"
write_bg 33
check gen-input 0
shadow gen-input state=declined "reason=file changed: $project/data/G.sml"
write_bg 34
check gen-resettled 0
write_bg 35
check gen-fast-again 0
shadow gen-fast-again state=submitted mismatches=0
echo 'structure G = struct val g = 3 end' > "$project/gen/G.sml"
write_bg 36
check gen-output 0
shadow gen-output state=declined "reason=file changed: $project/gen/G.sml"
require_grep "val g = 2" "$project/gen/G.sml"
echo "PASS fast path with a generator, declining on its files' changes"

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

# exec-action --pipeline: a theory publishes its outline under its own key
# before proving, a child loading ahead of it starts on that outline, and
# the child commits only once the parent's final entry passes the gate
# against the outline it loaded.

tmpdir=$(make_temp_dir)
background=()
cleanup() {
  cleanup_pids TERM ${background[@]+"${background[@]}"} "${server_pid:-}" "${revoked_pid:-}" "${coordinator_pid:-}"
  cleanup_temp_dir "$tmpdir" "$1"
}
trap 'cleanup "$?"' EXIT

use_case_cache "$tmpdir/cache"

project=$tmpdir/project
write_simple_project "$project" pipe

# A proves slowly so B can use its outline first. Each step stays below
# the tactic timeout. a_imp uses no theorem from disk, so its export lacks
# the outline stub's DISK_THM oracle.
pause='(fn g => (OS.Process.sleep (Time.fromSeconds 2); ALL_TAC g))'
write_action_theorem "$project" U bool u_thm 'ACCEPT_TAC TRUTH'
cat > "$project/src/AScript.sml" <<SML
Theory A
Ancestors U

Theorem a_thm:
  T /\ T
Proof
  $pause >> $pause >> $pause >> $pause >> CONJ_TAC >> ACCEPT_TAC TRUTH
QED

Theorem a_imp:
  p ==> p
Proof
  DISCH_TAC >> FIRST_ASSUM ACCEPT_TAC
QED
SML
write_action_theorem "$project" B 'A U' b_thm 'ACCEPT_TAC (CONJUNCT1 a_thm)'
# O's proof makes an oracle, which nothing in scope shows, so its outline
# lacks it and P's gate fails.
cat > "$project/src/OScript.sml" <<SML
Theory O
Ancestors bool

Theorem o_thm:
  T
Proof
  $pause >> $pause >> $pause >> (fn (asl, w) => ACCEPT_TAC (mk_oracle_thm "made_here" (asl, w)) (asl, w))
QED
SML
write_action_theorem "$project" P O p_thm 'ACCEPT_TAC o_thm'
# R's deferred proofs depend on each other's stubs, so its pipelined build
# fails and it builds again with its proofs in place.
cat > "$project/src/RScript.sml" <<'SML'
Theory R
Ancestors bool

val _ = print "note: an earlier tactic timed out here\n";
val r = ref TRUTH;
Theorem r_thm:
  T
Proof
  (fn g => ACCEPT_TAC (!r) g)
QED
val _ = r := r_thm;
SML
cat > "$project/src/FScript.sml" <<'SML'
Theory F
Ancestors bool

val later = ref false;
Theorem f_thm:
  T
Proof
  (fn g => if !later then raise Fail "ordinary failure mentioning tactic timed out"
           else ACCEPT_TAC TRUTH g)
QED
val _ = later := true;
SML
# S's deferred proof runs past the tactic timeout, though it ended in place:
# its tactic waits while a reference the script sets after the theorem holds.
cat > "$project/src/SScript.sml" <<'SML'
Theory S
Ancestors U

val spin = ref false;
fun wait_while_spin () =
  if !spin then (OS.Process.sleep (Time.fromMilliseconds 50); wait_while_spin ()) else ();
Theorem s_thm:
  T
Proof
  (fn g => (wait_while_spin (); ACCEPT_TAC TRUTH g))
QED
val _ = spin := true;
SML
# Q loads ahead of O and R, for a cache failure once O's outline is in.
write_action_theorem "$project" Q 'O R' q_thm 'ACCEPT_TAC o_thm'
# E declares an extra output, which a pipelined build doesn't install.
cat > "$project/src/EScript.sml" <<'SML'
Theory E
Ancestors bool

fun holbuild_extra_outputs (_ : string list) = ()
val _ = holbuild_extra_outputs ["E.nsv"]
val _ = let val out = TextIO.openOut "E.nsv" in TextIO.output (out, "E\n"); TextIO.closeOut out end

Theorem e_thm:
  T
Proof
  ACCEPT_TAC TRUTH
QED
SML
# X's proof uses an axiom that the export drops, with x_false, since the
# script then redefines a constant it mentions.
cat > "$project/src/XScript.sml" <<'SML'
Theory X
Ancestors bool

Definition x_flag_def:
  x_flag = T
End
val x_axiom = new_axiom ("x_axiom", ``x_flag ==> F``);
Theorem x_false:
  F
Proof
  MP_TAC x_axiom >> REWRITE_TAC [x_flag_def]
QED
Definition x_flag_again_def:
  x_flag = F
End
SML
# The build's target, which isn't pipelined: a target saves checkpoints.
write_action_theorem "$project" Z 'B E F P Q R S X' z_thm 'ACCEPT_TAC b_thm'

declare -A worker_pid
worker_start() {
  (
    run_exec_action_in_worker_dir "$@"
    exit "$worker_status"
  ) &
  worker_pid[$1]=$!
  background+=("$!")
}

worker_wait() {
  worker_status=0
  wait "${worker_pid[$1]}" || worker_status=$?
}

await_marker() {
  wait_for_exec_action_marker "$tmpdir/worker-$1/action/.holbuild/ahead/$2" "${worker_pid[$1]}" && return 0
  echo "worker $1 never wrote $2" >&2
  cat "$tmpdir/$1.log" "$tmpdir/$1.result" >&2 || true
  exit 1
}

expect() {
  expect_exec_action "$1" "$2" holbuild-action-result-v1 "${@:3}"
}
phase() { grep -qE "^phase-ms=(.*,)?$2:" "$tmpdir/$1.result"; }

outline_ac_of() { exec_action_cache_key "$(printf 'holbuild-outline-v1\n%s\n' "$1" | sha256sum | cut -d' ' -f1)"; }

start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$tmpdir/control"
exec_action_client action-spec --upload ZTheory > "$tmpdir/batch.txt"
for theory in A B E F O P Q R S U X Z; do
  declare "spec_$theory=$(action_field "$tmpdir/batch.txt" "pipe:${theory}Theory" 4)"
  declare "key_$theory=$(action_field "$tmpdir/batch.txt" "pipe:${theory}Theory" 2)"
done
for spec in "$spec_A" "$spec_B" "$spec_F" "$spec_O" "$spec_P" "$spec_Q" "$spec_R" "$spec_S" "$spec_X"; do
  require_grep '^option pipeline=true$' "$tmpdir/remote/cas/$spec"
done
for spec in "$spec_E" "$spec_Z"; do
  require_no_grep '^option pipeline=true$' "$tmpdir/remote/cas/$spec"
done

run_exec_action_in_worker_dir f "$spec_F" --pipeline
expect f 0 "status=built"
require_grep '^detail=pipelined attempt failed, built plain: .*ordinary failure mentioning tactic timed out' "$tmpdir/f.result"
require_no_grep '^phase-ms=\(.*,\)\?fallbacktimeout:' "$tmpdir/f.result"

# B starts on A's outline while A proves, and commits once A's final entry
# passes the gate. Its preload of A already loads U.
run_exec_action_in_worker_dir u "$spec_U"
expect u 0 "status=built"
worker_start b "$spec_B" --ahead-parent "$key_A:$spec_A" --pipeline
await_marker b waiting-ATheory
worker_start a "$spec_A" --pipeline
# The worker learns of the outline from a file beside the result, once the
# outline is in the cache under its own key, while A still proves.
for _ in {1..600}; do
  [[ -e "$tmpdir/a.result.outline" ]] && break
  kill -0 "${worker_pid[a]}" 2>/dev/null || break
  sleep 0.05
done
require_file "$tmpdir/a.result.outline"
require_file "$tmpdir/remote/ac/$(outline_ac_of "$key_A")"
[[ ! -e "$tmpdir/remote/ac/$(exec_action_cache_key "$key_A")" ]] || { echo "A published its entry before proving" >&2; exit 1; }
worker_wait a
expect a 0 "status=built"
require_grep 'pipeline: published the outline' "$tmpdir/a.log"
require_no_file "$tmpdir/a.result.outline-withdrawn"
worker_wait b
expect b 0 "status=built"
grep -qE '^phase-ms=(.*,)?outlined:1(,|$)' "$tmpdir/b.result" || {
  echo "B did not start on A's outline:" >&2; cat "$tmpdir/b.result" "$tmpdir/b.log" >&2; exit 1
}
# How long B, its run done, waited for A's final entry: some time, since
# A's proof pauses well past B's run.
grep -qE '^phase-ms=(.*,)?finalswait:[1-9][0-9]*(,|$)' "$tmpdir/b.result" || {
  echo "B's result lacks its wait for A's final entry:" >&2; cat "$tmpdir/b.result" >&2; exit 1
}

# Replay B on the same outline and revoke its worker lease during finals().
parent_ac=$(exec_action_cache_key "$key_A")
child_ac=$(exec_action_cache_key "$key_B")
mv "$tmpdir/remote/ac/$parent_ac" "$tmpdir/parent-final"
mv "$tmpdir/remote/ac/$child_ac" "$tmpdir/child-final"
worker_state="$tmpdir/coordinator"
worker_cache="$tmpdir/worker-revoked"
version=$("$HOLBUILD_BIN" --version | awk 'NR == 1 { print $2 }')
release_bin="$tmpdir/baked/v$version/bin"
mkdir -p "$release_bin" "$worker_state"
ln -s "${REAL_HOLBUILD_BIN:-$HOLBUILD_BIN}" "$release_bin/holbuild"
link_hol_toolchain_cache "$worker_cache"
cat > "$worker_state/worker-claim" <<JSON
{
  "attempt_token": "11111111-1111-1111-1111-111111111111",
  "spec_sha256": "$spec_B", "input_key": "$key_B", "theory": "pipe:BTheory",
  "lease_s": 3, "pipeline": true,
  "ahead_parents": [{"input_key": "$key_A", "spec_sha256": "$spec_A"}]
}
JSON
start_stub_coordinator "$worker_state" /bin/false
PYTHONPATH="$HOLBUILD_ROOT/remote-exec" REMOTE_EXEC_WORKER_TOKEN=test HOLBUILD_CACHE="$worker_cache" \
  env -u ECS_AGENT_URI python3 -m remote_exec.worker --coordinator "$coordinator" --remote-cache "$remote_url" \
    --load-ahead --claim-wait-seconds 1 --cache-limit-gb 1000 --cache-min-free-gb 0 \
    --max-heap 512 --baked-releases "$tmpdir/baked" --holbuild-releases-dir "$tmpdir/releases" \
    --holbuild-source-url "file://$tmpdir/{version}" \
    > "$tmpdir/worker-revoked.log" 2>&1 &
revoked_pid=$!
if ! wait_for_exec_action_marker \
    "$worker_cache/action/.holbuild/stage/$key_B/src/holbuild-outline/finalized" "$revoked_pid"; then
  echo "B never finished its HOL run" >&2
  cat "$tmpdir/worker-revoked.log" >&2
  exit 1
fi
final_get="^GET /ac/$parent_ac$"
gets=$(grep -c -- "$final_get" "$request_log" || true)
wait_for_log_count "$final_get" "$request_log" "$((gets + 1))" 10 "$revoked_pid"
touch "$worker_state/worker-revoke"
revoked_result="$worker_state/worker-complete"
wait_for_log_count '^status=failed$' "$revoked_result" 1 10 "$revoked_pid"
require_grep 'lease lost; stopping the action' "$tmpdir/worker-revoked.log"
require_grep '^failure=unavailable$' "$revoked_result"
require_grep '^phase-ms=.*finalswait:[1-9]' "$revoked_result"
require_grep 'exec-action failed: interrupted' "$tmpdir/remote/cas/$(result_log_hash "$revoked_result")"
require_no_file "$tmpdir/remote/ac/$child_ac"
cleanup_pids TERM "$revoked_pid" "$coordinator_pid"
revoked_pid= coordinator_pid=
mv "$tmpdir/parent-final" "$tmpdir/remote/ac/$parent_ac"
mv "$tmpdir/child-final" "$tmpdir/remote/ac/$child_ac"

# P starts on O's outline, which lacks the oracle O's proof makes: P is
# given up and publishes nothing.  Q, also on O's outline, is given up when
# the cache fails while it waits for R.
worker_start p "$spec_P" --ahead-parent "$key_O:$spec_O" --pipeline
worker_start q "$spec_Q" --ahead-parent "$key_O:$spec_O" --ahead-parent "$key_R:$spec_R" --pipeline
await_marker p waiting-OTheory
await_marker q waiting-OTheory
worker_start o "$spec_O" --pipeline
await_marker q arrived-OTheory
echo 500 > "$tmpdir/control/ac-get-status-$(exec_action_cache_key "$key_R")"
worker_wait q
expect q 3 "status=failed" "failure=ahead-abandoned"
require_grep 'built on an outline' "$tmpdir/q.log"
rm "$tmpdir/control/ac-get-status-$(exec_action_cache_key "$key_R")"
worker_wait o
expect o 0 "status=built"
worker_wait p
expect p 3 "status=failed" "failure=ahead-abandoned"
require_grep 'the outline of pipe:OTheory failed the gate: digest differs' "$tmpdir/p.log"
# Given up after its wait for O's final entry, P still reports the wait.
phase p finalswait || { echo "P's result lacks its wait for O's final entry:" >&2; cat "$tmpdir/p.result" >&2; exit 1; }
[[ ! -e "$tmpdir/remote/ac/$(exec_action_cache_key "$key_P")" ]] || { echo "P published on a failed gate" >&2; exit 1; }
run_exec_action_in_worker_dir plain-p "$spec_P"
expect plain-p 0 "status=built"

run_exec_action_in_worker_dir r "$spec_R" --pipeline
expect r 0 "status=built"
require_grep 'pipeline: building plain' "$tmpdir/r.log"
phase r fallback || { echo "no fallback phase:" >&2; cat "$tmpdir/r.result" >&2; exit 1; }
require_grep '^phase-ms=.*fallbackms:[1-9][0-9]*,fallbackadmit:[0-9][0-9]*' "$tmpdir/r.result"
require_grep '^phase-ms=.*fallbackhol:[1-9][0-9]*' "$tmpdir/r.result"
require_grep '^phase-ms=\(.*,\)\?fallbackchild:1\(,\|$\)' "$tmpdir/r.result"
require_grep '^detail=pipelined attempt failed, built plain: .*deferred proofs depend on each other' "$tmpdir/r.result"
r_log=$(result_log_hash "$tmpdir/r.result")
require_grep '^holbuild: pipeline: building plain: ' "$tmpdir/remote/cas/$r_log"
require_grep 'deferred proofs depend on each other' "$tmpdir/remote/cas/$r_log"
run_exec_action_in_worker_dir x "$spec_X" --pipeline
expect x 0 "status=built"
require_grep '^detail=pipelined attempt failed, built plain: .*used an axiom that the theory no longer holds' "$tmpdir/x.result"
# S loads ahead, but U arrives as a final export, so S may retry in the
# same action when its deferred proof times out.
u_action="$tmpdir/remote/ac/$(exec_action_cache_key "$key_U")"
mv "$u_action" "$tmpdir/u-final"
worker_start s "$spec_S" --pipeline --ahead-parent "$key_U:$spec_U"
await_marker s waiting-UTheory
mv "$tmpdir/u-final" "$u_action"
worker_wait s
expect s 0 "status=built"
require_grep 'pipeline: building plain: tactic timed out' "$tmpdir/s.log"
require_grep '^phase-ms=.*fallbacktimeout:1' "$tmpdir/s.result"
fallback_ms=$(exec_action_phase_ms s fallbackms)
fallback_hol=$(exec_action_phase_ms s fallbackhol)
ahead_load=$(exec_action_phase_ms s aheadload)
ahead_wait=$(exec_action_phase_ms s aheadwait)
(( ahead_load > 0 && fallback_ms > fallback_hol && fallback_ms >= ahead_load + ahead_wait )) || {
  echo "discarded attempt timing omits load-ahead:" >&2
  cat "$tmpdir/s.result" >&2
  exit 1
}
require_file "$tmpdir/s.result.outline"
require_file "$tmpdir/s.result.outline-withdrawn"

# A strict parse error can fall back before joining the load-ahead child.
write_action_theorem "$project" V bool v_thm 'ACCEPT_TAC TRUTH'
cat > "$project/src/WScript.sml" <<'SML'
Theory W
Ancestors V

Theorem missing_qed:
  T
Proof
  ACCEPT_TAC v_thm
Theorem next_thm:
  T
Proof
  ACCEPT_TAC v_thm
QED
SML
write_action_theorem "$project" Y W y_thm 'ACCEPT_TAC TRUTH'
exec_action_client action-spec --skip-proof-steps --upload YTheory > "$tmpdir/w-batch.txt"
spec_W=$(action_field "$tmpdir/w-batch.txt" pipe:WTheory 4)
spec_V=$(action_field "$tmpdir/w-batch.txt" pipe:VTheory 4)
key_V=$(action_field "$tmpdir/w-batch.txt" pipe:VTheory 2)
require_grep '^option pipeline=true$' "$tmpdir/remote/cas/$spec_W"
worker_start w "$spec_W" --pipeline --ahead-parent "$key_V:$spec_V"
await_marker w waiting-VTheory
run_exec_action_in_worker_dir v "$spec_V"
expect v 0 "status=built"
worker_wait w
expect w 1 "status=failed"
require_grep 'pipeline: building plain: cannot defer the proofs:' "$tmpdir/w.log"
require_grep "HOL source parse error: expected 'QED'" "$tmpdir/w.log"
require_grep '^phase-ms=\(.*,\)\?aheadload:[1-9][0-9]*\(,\|$\)' "$tmpdir/w.result"
require_grep '^phase-ms=\(.*,\)\?aheadwait:[0-9][0-9]*\(,\|$\)' "$tmpdir/w.result"
require_grep '^phase-ms=\(.*,\)\?fallbackhol:0\(,\|$\)' "$tmpdir/w.result"

# Deferral makes M retain more arrays than the child's heap can hold.
cat > "$project/src/MScript.sml" <<'SML'
Theory M
Ancestors bool

val later = ref false;
fun write_text path text =
  let val out = TextIO.openOut path
  in TextIO.output (out, text); TextIO.closeOut out end;
fun simulate_oom () =
  write_text (valOf (OS.Process.getEnv "HOLBUILD_TEST_MEMORY_EVENTS")) "oom_kill 1\n";
fun exhaust 0 arrays = raise Fail (Int.toString (List.foldl
      (fn (a, n) => Word8Array.length a + n) 0 arrays))
  | exhaust n arrays =
      (if n mod 4 = 0 then PolyML.fullGC () else ();
       exhaust (n - 1) (Word8Array.array (4 * 1024 * 1024, 0w1) :: arrays));
fun m_tac g =
  let val mode = OS.Process.getEnv "HOLBUILD_TEST_PIPELINE_MEMORY"
  in
    if !later then
      (if mode = SOME "both" then simulate_oom () else ();
       (* Give the failed attempt a peak that the retry must discard. *)
       write_text "holbuild-peak-rss.txt" "VmHWM: 786432 kB\n";
       exhaust 128 [])
    else if mode = SOME "plain-oom" then
      (simulate_oom (); raise Fail "plain proof failed")
    else ACCEPT_TAC TRUTH g
  end;
Theorem m_thm:
  T
Proof
  m_tac
QED
val _ = later := true;
SML
write_action_theorem "$project" X M x_thm 'ACCEPT_TAC m_thm'
# Turn off step timers for this allocation stress test.
exec_action_client action-spec --skip-proof-steps --upload XTheory > "$tmpdir/m-batch.txt"
spec_M=$(action_field "$tmpdir/m-batch.txt" pipe:MTheory 4)
key_M=$(action_field "$tmpdir/m-batch.txt" pipe:MTheory 2)
require_grep '^option pipeline=true$' "$tmpdir/remote/cas/$spec_M"
events=$tmpdir/memory.events
memory_action() {
  printf 'oom_kill 0\n' > "$events"
  HOLBUILD_TEST_MEMORY_EVENTS=$events HOLBUILD_TEST_PIPELINE_MEMORY=$2 \
    run_exec_action_in_worker_dir "$1" "$spec_M" --pipeline --max-heap 256
}

# Run the failures before any attempt can populate M's final cache entry.
memory_action both both
expect both 2 status=failed failure=memory memory-cause=both peak-rss-mb=768
require_no_grep '^phase-ms=\(.*,\)\?fallback\(memory\)\?:' "$tmpdir/both.result"
require_no_file "$tmpdir/remote/ac/$(exec_action_cache_key "$key_M")"

memory_action plain-oom plain-oom
expect plain-oom 2 status=failed failure=memory memory-cause=kernel-oom
require_grep '^phase-ms=\(.*,\)\?fallback:1\(,\|$\)' "$tmpdir/plain-oom.result"
require_grep '^phase-ms=.*fallbackmemory:1\(,\|$\)' "$tmpdir/plain-oom.result"
require_no_grep '^peak-rss-mb=' "$tmpdir/plain-oom.result"
# The fallback relaunches report again; the newest names the run the result describes.
require_grep "^[2-9] $(sed -n 's/^deps-heap=//p' "$tmpdir/plain-oom.result")\$" "$tmpdir/plain-oom.result.deps-heap"
require_grep 'plain proof failed' "$tmpdir/remote/cas/$(result_log_hash "$tmpdir/plain-oom.result")"
require_no_file "$tmpdir/remote/ac/$(exec_action_cache_key "$key_M")"

memory_action m ''
expect m 0 status=built "input-key=$key_M"
require_grep '^phase-ms=\(.*,\)\?fallback:1\(,\|$\)' "$tmpdir/m.result"
require_grep '^phase-ms=.*fallbackmemory:1\(,\|$\)' "$tmpdir/m.result"
require_grep '^peak-rss-mb=[1-9][0-9]*$' "$tmpdir/m.result"
require_grep 'Run out of store' "$tmpdir/remote/cas/$(result_log_hash "$tmpdir/m.result")"
exec_action_client check MTheory > "$tmpdir/m-check.txt"
require_grep '^MTheory restored from cache$' "$tmpdir/m-check.txt"
require_grep '^MTheory: clean (1 theorem)$' "$tmpdir/m-check.txt"

# Plain builds against a second cache publish the same entries, and a worker
# not asked to pipeline publishes no outline.
first_remote=$tmpdir/remote
kill "$server_pid"; wait "$server_pid" 2>/dev/null || true
start_remote_cache_server "$tmpdir/remote2" "$tmpdir/server2"
exec_action_client action-spec --upload ZTheory > /dev/null
for theory in U A O R; do
  name=plain-$(tr '[:upper:]' '[:lower:]' <<<"$theory")2
  spec_var=spec_$theory
  run_exec_action_in_worker_dir "$name" "${!spec_var}"
  expect "$name" 0 "status=built"
  require_no_grep 'published the outline' "$tmpdir/$name.log"
  [[ ! -e "$tmpdir/$name.result.outline" ]] || { echo "$name marked an outline" >&2; exit 1; }
done
# Compare using the same absolute preload paths as the outlined run.
mv "$tmpdir/worker-b" "$tmpdir/outlined-b-cache"
link_hol_toolchain_cache "$tmpdir/worker-b"
run_exec_action_worker plain-b2 "$tmpdir/worker-b" "$spec_B" "$tmpdir/cwd-b"
expect plain-b2 0 "status=built"
require_no_grep 'published the outline' "$tmpdir/plain-b2.log"
require_no_file "$tmpdir/plain-b2.result.outline"
expect_equal_exec_action_phases b plain-b2 heapdepsout heapskipn heaploads heapdepskey
exec_action_client action-spec --skip-proof-steps --upload XTheory > /dev/null
run_exec_action_in_worker_dir plain-m "$spec_M" --max-heap 256
expect plain-m 0 status=built "input-key=$key_M"
for key in "$key_A" "$key_B" "$key_O" "$key_R" "$key_M"; do
  cmp "$first_remote/ac/$(exec_action_cache_key "$key")" "$tmpdir/remote2/ac/$(exec_action_cache_key "$key")"
done
[[ ! -e "$tmpdir/remote2/ac/$(outline_ac_of "$key_A")" ]] || { echo "a plain build published an outline" >&2; exit 1; }

# An outline the remote cache refuses its entry is no outline: the worker
# isn't told of one.
kill "$server_pid"; wait "$server_pid" 2>/dev/null || true
start_remote_cache_server "$tmpdir/remote3" "$tmpdir/server3" "$tmpdir/control3"
exec_action_client action-spec --upload ZTheory > /dev/null
run_exec_action_in_worker_dir refused-parent "$spec_U"
expect refused-parent 0 "status=built"
echo 403 > "$tmpdir/control3/ac-put-status"
run_exec_action_in_worker_dir refused "$spec_A" --pipeline
require_grep 'not publishing the outline: .*the remote cache refused its entry' "$tmpdir/refused.log"
[[ ! -e "$tmpdir/refused.result.outline" ]] || { echo "a refused outline was marked" >&2; exit 1; }

# A spec asking to pipeline a theory it shows can't be (one with an extra
# output) builds plain, publishing no outline.
kill "$server_pid"; wait "$server_pid" 2>/dev/null || true
start_remote_cache_server "$tmpdir/remote4" "$tmpdir/server4"
exec_action_client action-spec --upload ZTheory > /dev/null
python3 - "$tmpdir/remote4/cas/$spec_E" "$tmpdir/extra-spec" <<'PY'
import sys
data = open(sys.argv[1], "rb").read()
open(sys.argv[2], "wb").write(data.replace(b"\naction-text\n", b"\noption pipeline=true\naction-text\n", 1))
PY
require_grep '^option pipeline=true$' "$tmpdir/extra-spec"
extra_spec=$(sha256sum "$tmpdir/extra-spec" | cut -d' ' -f1)
cp "$tmpdir/extra-spec" "$tmpdir/remote4/cas/$extra_spec"
run_exec_action_in_worker_dir extra "$extra_spec" --pipeline
expect extra 0 "status=built"
require_no_grep 'published the outline' "$tmpdir/extra.log"
[[ ! -e "$tmpdir/extra.result.outline" ]] || { echo "an ineligible spec marked an outline" >&2; exit 1; }
[[ ! -e "$tmpdir/remote4/ac/$(outline_ac_of "$key_E")" ]] || { echo "an ineligible spec published an outline" >&2; exit 1; }

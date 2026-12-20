#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
_HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# --work-limit stops a proof step whose worker allocated more than its word
# budget, twice that for metis steps, or whose stack grew past
# --work-stack-limit; the tactic timeout stays as a wall-clock backstop.

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"
project=$tmpdir/project
write_simple_project "$project" work-limit
key=$project/.holbuild/dep/work-limit/src/StepScript.sml.key
limit=(--work-limit 20000000)
# A slow proof in a parent lets StepTheory start before its parent is final.
cat > "$project/src/ParentScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Parent";
Theorem slow: T
Proof
  (fn g => (OS.Process.sleep (Time.fromReal 2.0); ACCEPT_TAC TRUTH g))
QED
val _ = export_theory();
SML

# write_step TACTIC: StepTheory proves T with TACTIC.
write_step() {
  cat > "$project/src/StepScript.sml" <<SML
open HolKernel Parse boolLib bossLib ParentTheory;
val _ = new_theory "Step";
(* Poly/ML drops an allocation whose result is unused. *)
val sink = ref (Array.array (0, 0));
fun burn n = if n <= 0 then () else (sink := Array.array (1000, 0); burn (n - 1001));
fun burn_large n = if n <= 0 then () else (sink := Array.array (1000000, 0); burn_large (n - 1000001));
fun deep n = if n = 0 then 0 else 1 + deep (n - 1);
fun runaway () = ((burn 1000000; runaway ()) handle _ => runaway ());
fun after f g = (f (); ACCEPT_TAC TRUTH g);
fun counted f () = let val out = TextIO.openAppend "$tmpdir/runs" in TextIO.output (out, "run\n"); TextIO.closeOut out; f () end;
structure X = struct fun metis_tac _ = after (fn () => burn 30000000); end;
Theorem step: T
Proof
  $1
QED
val _ = export_theory();
SML
}

build_step() {
  local name=$1
  shift
  (cd "$project" && "$HOLBUILD_BIN" build "$@" StepTheory) > "$tmpdir/$name.log" 2>&1
}

write_step 'ACCEPT_TAC TRUTH'
if build_step huge-stack "${limit[@]}" --work-stack-limit 4611686018427387903; then
  echo "huge-stack: a stack limit past Int.maxInt was accepted" >&2
  exit 1
fi
require_grep 'work-stack-limit must be a positive number of words' "$tmpdir/huge-stack.log"
if build_step scan "${limit[@]}" --scan-failures 5; then
  echo "scan: --scan-failures was accepted with --work-limit" >&2
  exit 1
fi
require_grep 'work-limit does not support' "$tmpdir/scan.log"

if ! build_step probe "${limit[@]}"; then
  if grep -q 'needs a Poly/ML runtime with per-thread work counters' "$tmpdir/probe.log" &&
     [[ ${HOLBUILD_TEST_REQUIRE_WORK_COUNTERS:-0} != 1 ]]; then
    exit 0
  fi
  cat "$tmpdir/probe.log" >&2
  exit 1
fi

# check_stopped NAME COUNTER TACTIC [OPTION...]: proving T with TACTIC under
# the limit fails on COUNTER, as a tactic timeout.
check_stopped() {
  local name=$1 counter=$2
  write_step "$3"
  if (cd "$project" && "$HOLBUILD_BIN" --json build "${limit[@]}" "${@:4}" StepTheory) > "$tmpdir/$name.log" 2>&1; then
    echo "$name: step escaped the work limit" >&2
    exit 1
  fi
  require_grep "tactic stopped by the work limit ($counter " "$tmpdir/$name.log"
  require_grep '"kind":"tactic_timeout"' "$tmpdir/$name.log"
}
# check_passes NAME TACTIC [OPTION...]: proving T with TACTIC builds.
check_passes() {
  local name=$1
  write_step "$2"
  build_step "$name" "${@:3}" || { echo "$name: step failed" >&2; cat "$tmpdir/$name.log" >&2; exit 1; }
}

over='after (counted (fn () => burn 30000000))'
large='after (fn () => burn_large 30000000)'
stack='after (fn () => ignore (deep 2000000))'
check_passes under 'after (fn () => burn 5000000)' "${limit[@]}"
check_stopped over words "$over"
# A count stop is final: the step ran once, and later builds still pipeline it.
[[ $(wc -l < "$tmpdir/runs") == 1 ]] || { echo "over: the stopped step ran again" >&2; exit 1; }
[[ ! -s "$project/.holbuild/plan/outline-skip" ]] || { echo "over: the stop turned off pipelining for later builds" >&2; exit 1; }
check_stopped large words "$large"
check_stopped stack stack "$stack"
check_stopped handler words 'after runaway'
check_passes heavy 'X.metis_tac []' "${limit[@]}"
# The backstop stops a step that doesn't allocate, and under the limit
# nothing is retried.
rm -f "$tmpdir/runs"
write_step 'after (counted (fn () => OS.Process.sleep (Time.fromReal 5.0)))'
if build_step sleep "${limit[@]}" --tactic-timeout 3; then
  echo "sleep: step escaped the backstop" >&2
  exit 1
fi
require_grep 'tactic timed out after 3.0s while building StepTheory' "$tmpdir/sleep.log"
[[ $(wc -l < "$tmpdir/runs") == 1 ]] || { echo "sleep: the timed-out step ran again" >&2; exit 1; }
# A step that goes over the limit within its first allocation segment, out
# of the waiter's sight, and then waits out the backstop is stopped on words.
write_step 'after (fn () => (sink := Array.array (2000, 0); OS.Process.sleep (Time.fromReal 5.0)))'
if build_step late --work-limit 1500 --tactic-timeout 3; then
  echo "late: step escaped the work limit" >&2
  exit 1
fi
require_grep 'tactic stopped by the work limit (words [0-9]*, limit 1500) while building StepTheory' "$tmpdir/late.log"

# Without the flag the over-limit steps build and record the tactic timeout,
# and a limited build reruns such a theory instead of reusing it.
for fixture in "$over" "$large" "$stack"; do
  check_passes unlimited "$fixture"
done
require_grep 'proof_timeout=2.5' "$key"
check_stopped rerun stack "$stack"
# A limited build records no tactic timeout, so a timed build reruns it.
check_passes limited 'ACCEPT_TAC TRUTH' "${limit[@]}"
require_grep 'proof_timeout=none' "$key"
check_passes timed 'ACCEPT_TAC TRUTH'
require_no_grep 'StepTheory is up to date' "$tmpdir/timed.log"
require_grep 'proof_timeout=2.5' "$key"

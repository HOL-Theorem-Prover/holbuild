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

# write_step TACTIC: StepTheory proves T with TACTIC.
write_step() {
  cat > "$project/src/StepScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Step";
(* Poly/ML drops an allocation whose result is unused. *)
val sink = ref (Array.array (0, 0));
fun burn n = if n <= 0 then () else (sink := Array.array (1000, 0); burn (n - 1001));
fun burn_large n = if n <= 0 then () else (sink := Array.array (1000000, 0); burn_large (n - 1000001));
fun deep n = if n = 0 then 0 else 1 + deep (n - 1);
fun runaway () = ((burn 1000000; runaway ()) handle _ => runaway ());
fun after f g = (f (); ACCEPT_TAC TRUTH g);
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

over='after (fn () => burn 30000000)'
large='after (fn () => burn_large 30000000)'
stack='after (fn () => ignore (deep 2000000))'
check_passes under 'after (fn () => burn 5000000)' "${limit[@]}"
check_stopped over words "$over"
check_stopped large words "$large"
check_stopped stack stack "$stack"
check_stopped handler words 'after runaway'
check_passes heavy 'X.metis_tac []' "${limit[@]}"
write_step 'after (fn () => OS.Process.sleep (Time.fromReal 5.0))'
if build_step sleep "${limit[@]}" --tactic-timeout 1; then
  echo "sleep: step escaped the backstop" >&2
  exit 1
fi
require_grep 'tactic timed out after 1.0s while building StepTheory' "$tmpdir/sleep.log"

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

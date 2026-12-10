#!/usr/bin/env bash
set -euo pipefail

HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

shared_plan_required=0
if [[ -f "$HOLDIR/tools/parsing/ProofStepPlan.sig" ]]; then
  shared_plan_required=1
fi

(
  cd "$HOLDIR"
  HOLBUILD_HOLDIR="$HOLDIR" HOLBUILD_ANALYSER_SRC="$HOLBUILD_ROOT/sml/analyser" \
    HOLBUILD_REQUIRE_SHARED_PROOF_STEP_PLAN="$shared_plan_required" \
    HOLBUILD_REQUIRE_TACTIC_LEAF_SOURCE="${HOLBUILD_TEST_REQUIRE_TACTIC_LEAF_SOURCE:-}" \
    "${HOLBUILD_POLY:-poly}" --script "$HOLBUILD_ROOT/sml/analyser/holbuild-hol-analyser-script.sml"
)

if [[ -f "$HOLDIR/tools/parsing/TacticLeafSource.sig" ]]; then
  cd "$HOLBUILD_ROOT"
  "$HOLDIR/bin/hol" run --noconfig --holstate "$HOLDIR/bin/hol.state" "$SCRIPT_DIR/compare.sml"
fi

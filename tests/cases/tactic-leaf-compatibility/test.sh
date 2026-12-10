#!/usr/bin/env bash
set -euo pipefail

HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

(
  cd "$HOLDIR"
  HOLBUILD_HOLDIR="$HOLDIR" HOLBUILD_ANALYSER_SRC="$HOLBUILD_ROOT/sml/analyser" \
    HOLBUILD_REQUIRE_SHARED_PROOF_STEP_PLAN="${HOLBUILD_TEST_REQUIRE_SHARED_PROOF_STEP_PLAN:-}" \
    HOLBUILD_REQUIRE_TACTIC_LEAF_SOURCE="${HOLBUILD_TEST_REQUIRE_TACTIC_LEAF_SOURCE:-}" \
    "${HOLBUILD_POLY:-poly}" --script "$HOLBUILD_ROOT/sml/analyser/holbuild-hol-analyser-script.sml"
)

if [[ ${HOLBUILD_TEST_REQUIRE_TACTIC_LEAF_SOURCE:-} != 0 ]]; then
  cd "$HOLBUILD_ROOT"
  "$HOLDIR/bin/hol" run --noconfig --holstate "$HOLDIR/bin/hol.state" "$SCRIPT_DIR/compare.sml"
fi

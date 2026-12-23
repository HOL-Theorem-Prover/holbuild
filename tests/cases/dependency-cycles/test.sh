#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"

expect_build_failure() {
  local project=$1
  local target=$2
  local pattern=$3
  local log=$tmpdir/$project.log
  if (cd "$tmpdir/$project" && "$HOLBUILD_BIN" build --dry-run "$target") > "$log" 2>&1; then
    echo "dependency cycle unexpectedly accepted: $project" >&2
    exit 1
  fi
  require_grep "$pattern" "$log"
}

make_project() {
  local project=$1
  write_simple_project "$tmpdir/$project" cycles
}

make_project sml_cycle
cat > "$tmpdir/sml_cycle/src/A.sml" <<'SML'
load "B";
structure A = struct val x = B.x end
SML
cat > "$tmpdir/sml_cycle/src/B.sml" <<'SML'
load "A";
structure B = struct val x = A.x end
SML
expect_build_failure sml_cycle A "dependency cycle: A -> B -> A"

make_project theory_cycle
cat > "$tmpdir/theory_cycle/src/AScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
open BTheory;
val _ = new_theory "A";
val _ = export_theory();
SML
cat > "$tmpdir/theory_cycle/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
open ATheory;
val _ = new_theory "B";
val _ = export_theory();
SML
expect_build_failure theory_cycle ATheory "dependency cycle: ATheory -> BTheory -> ATheory"

make_project mixed_cycle
cat > "$tmpdir/mixed_cycle/src/A.sml" <<'SML'
structure A = struct
  val name = BTheory.grammars
end
SML
cat > "$tmpdir/mixed_cycle/src/BScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
load "A";
val _ = new_theory "B";
val _ = export_theory();
SML
expect_build_failure mixed_cycle BTheory "dependency cycle: BTheory -> A -> BTheory"

make_project unresolved_load
cat > "$tmpdir/unresolved_load/src/A.sml" <<'SML'
load "Missing";
structure A = struct val x = 1 end
SML
expect_build_failure unresolved_load A "unresolved load Missing in cycles:src/A.sml"

make_project unknown_theory
cat > "$tmpdir/unknown_theory/src/AScript.sml" <<'SML'
Theory A
Ancestors
  arithmetic missing

Theorem a_thm = ATheory.a_def
SML
status=0
(cd "$tmpdir/unknown_theory" && "$HOLBUILD_BIN" plan --json ATheory) \
  > "$tmpdir/unknown_theory.json" 2> "$tmpdir/unknown_theory.log" || status=$?
if [[ $status != 4 || -s "$tmpdir/unknown_theory.json" ]]; then
  echo "expected plan to reject the unknown theory with exit 4, got $status" >&2
  cat "$tmpdir/unknown_theory.log" >&2
  exit 1
fi
require_grep "unknown theory missingTheory in cycles:src/AScript.sml" "$tmpdir/unknown_theory.log"

make_project unsupported_use
cat > "$tmpdir/unsupported_use/src/A.sml" <<'SML'
use "other.sml";
structure A = struct val x = 1 end
SML
expect_build_failure unsupported_use A "unsupported use other.sml in cycles:src/A.sml"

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

project=$tmpdir/project
write_simple_project "$project" headerdeps
printf 'HEADERDEPS\n' > "$project/.holpath"
cat > "$project/src/AScript.sml" <<'SML'
Theory A
Ancestors arithmetic[qualified, ignore_grammar] list
Libs numLib monadsyntax sortingLib

Type identifier = “:num”;

Datatype:
  colour = Red | Blue
End

val _ = Theory.add_ML_dependency "monadsyntax";

Theorem add_one:
  1 + 1 = 2
Proof
  numLib.REDUCE_TAC
QED

val _ = export_theory();
SML
cat > "$project/src/BScript.sml" <<'SML'
Theory B
Ancestors A

Theorem two:
  2 = 2
Proof
  simp[]
QED

val _ = export_theory();
SML

cat > "$project/src/GapScript.sml" <<'SML'
Theory Gap

val _ = "a\
  \";
val _ = load "GapLib";
val _ = load "Gap\
  \Other";

val _ = export_theory();
SML
printf 'structure GapLib = struct end\n' > "$project/src/GapLib.sml"
printf 'structure GapOther = struct end\n' > "$project/src/GapOther.sml"
(cd "$project" && HOLBUILD_PLAN_RECORD=on "$HOLBUILD_BIN" build --dry-run GapTheory) > "$tmpdir/gap.log"
require_grep 'project deps: .*GapLib.*GapOther' "$tmpdir/gap.log"
require_grep '^load=GapLib$' "$project/.holbuild/obj/src/GapScript.uo.deps"
gap_deps=$project/.holbuild/obj/src/GapScript.uo.deps
require_grep '^load=GapOther$' "$gap_deps"
sed 's/holbuild-hol-analyser-deps-v4/holbuild-hol-analyser-deps-v3/; s/^load=GapOther$/load=StaleDependency/' \
  "$gap_deps" > "$tmpdir/stale.deps"
mv "$tmpdir/stale.deps" "$gap_deps"
(cd "$project" && HOLBUILD_PLAN_RECORD=off "$HOLBUILD_BIN" build --dry-run GapTheory) > "$tmpdir/gap-reextract.log"
require_grep '^load=GapOther$' "$gap_deps"

plan_records=("$project"/.holbuild/plan/*-*)
plan_record=${plan_records[0]}
require_file "$plan_record"
sed '1s/^holbuild-plan-record-v[0-9][0-9]*$/holbuild-plan-record-v6/' \
  "$plan_record" > "$tmpdir/stale.plan"
mv "$tmpdir/stale.plan" "$plan_record"
(cd "$project" && HOLBUILD_PLAN_RECORD=on "$HOLBUILD_BIN" build --verbose --dry-run GapTheory) \
  > "$tmpdir/gap-replan.log" 2>&1
require_grep 'plan: full (.*format holbuild-plan-record-v6' "$tmpdir/gap-replan.log"
require_grep 'project deps: .*GapLib.*GapOther' "$tmpdir/gap-replan.log"

(cd "$HOLBUILD_ROOT" && "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$SCRIPT_DIR/string-gaps.sml")

(cd "$project" && "$HOLBUILD_BIN" build --dry-run ATheory) > "$tmpdir/dry.log"
require_grep "external theories: .*arithmeticTheory" "$tmpdir/dry.log"
require_grep "external theories: .*listTheory" "$tmpdir/dry.log"
if [[ ! -f "$HOLDIR/sigobj/sortingLib.uo" ]]; then
  require_grep "sortingLib (sml, package hol)" "$tmpdir/dry.log"
  require_grep "project deps: .*sortingLib" "$tmpdir/dry.log"
else
  require_grep "external libs: .*sortingLib" "$tmpdir/dry.log"
fi
require_grep "external libs: .*monadsyntax" "$tmpdir/dry.log"
require_grep "external libs: .*numLib" "$tmpdir/dry.log"
if grep -q "ignore_grammar\|qualified\|identifier" "$tmpdir/dry.log"; then
  echo "HOLSource header/body qualifier or Type declaration was misclassified" >&2
  exit 1
fi

(cd "$project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/build.log"
require_file "$project/.holbuild/obj/src/ATheory.sml"
require_file "$project/.holbuild/obj/src/ATheory.dat"
require_file "$project/.holbuild/obj/src/BTheory.dat"
require_grep "numLib" "$project/.holbuild/obj/src/AScript.uo"
require_grep "monadsyntax" "$project/.holbuild/obj/src/AScript.uo"
require_grep "sortingLib" "$project/.holbuild/obj/src/AScript.uo"
require_grep "monadsyntax" "$project/.holbuild/obj/src/ATheory.uo"
require_grep "sortingTheory" "$project/.holbuild/obj/src/ATheory.uo"
if grep -q "arithmeticTheory" "$project/.holbuild/obj/src/ATheory.uo"; then
  echo "source-header-only arithmeticTheory leaked into generated theory load manifest" >&2
  exit 1
fi
if grep -q "\.holbuild/stage" "$project/.holbuild/obj/src/ATheory.uo"; then
  echo "transient stage path leaked into generated theory load manifest" >&2
  exit 1
fi
if grep -q "\.holbuild/stage" "$project/.holbuild/obj/src/ATheory.sml"; then
  echo "transient stage dat path leaked into generated theory source" >&2
  exit 1
fi
if grep -q "numLib\|sortingLib" "$project/.holbuild/obj/src/ATheory.uo"; then
  echo "source-only Libs leaked into generated theory load manifest" >&2
  exit 1
fi
if grep -q "numLib\|sortingLib" "$project/.holbuild/obj/src/BTheory.uo"; then
  echo "dependency source-only Libs leaked into dependent theory load manifest" >&2
  exit 1
fi
require_grep "dependency_context_key=" "$project/.holbuild/dep/headerdeps/src/AScript.sml.key"

rm -rf "$project/.holbuild"
(cd "$project" && "$HOLBUILD_BIN" build BTheory) > "$tmpdir/cache.log"
# If HOL embeds transient stage/worktree strings into ATheory.dat, holbuild may
# restore from a path-scoped cache key for the same project root, but must not
# leak transient stage paths into generated sources/load manifests.
require_grep "ATheory restored from cache" "$tmpdir/cache.log"
require_file "$project/.holbuild/obj/src/ATheory.dat"
require_grep "monadsyntax" "$project/.holbuild/obj/src/ATheory.uo"
require_grep "sortingTheory" "$project/.holbuild/obj/src/ATheory.uo"
if grep -q "\.holbuild/stage" "$project/.holbuild/obj/src/ATheory.uo"; then
  echo "cache restore leaked transient stage path into generated theory load manifest" >&2
  exit 1
fi
if grep -q "\.holbuild/stage" "$project/.holbuild/obj/src/ATheory.sml"; then
  echo "cache restore leaked transient stage dat path into generated theory source" >&2
  exit 1
fi
if grep -q "numLib\|sortingLib" "$project/.holbuild/obj/src/ATheory.uo"; then
  echo "cache restore leaked source-only Libs into generated theory load manifest" >&2
  exit 1
fi

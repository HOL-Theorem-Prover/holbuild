#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
cleanup() { cleanup_temp_dir "$tmpdir"; }
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

project=$tmpdir/project
marker=$tmpdir/suffix-ready
mkdir -p "$project/src"
cat > "$project/holproject.toml" <<TOML
$(write_schema2_prelude)

[project]
name = "failed-prefix-resume-overflow"

[build]
members = ["src"]
TOML

# A failed prefix's metadata lists, for every successful leaf, the events
# before it, so it grows with leaves times events.  Here 200 goals each run
# a TRY (FIRST ...) twice before the failing step: about 600 leaves and 14 MB
# of metadata.  The resume script used to carry it as a string literal,
# whose compilation took about 7 s here and, at eight times the size,
# overflowed the compiler's stack ("Unable to increase stack").
conjuncts() {
  local i
  for ((i = 0; i < 200; i++)); do
    ((i > 0)) && printf ' /\\ '
    printf 'f x%d y%d <> 0' "$i" "$i"
  done
}

cat > "$project/src/AScript.sml" <<SML
Theory A

Datatype:
  r = RA num | RB (num option) | RC
End

Definition f_def:
  f x y = case x of
            RA n => if n = 0 then 1 else (case y of NONE => 2 | SOME m => if m = n then 3 else 4)
          | RB NONE => 5
          | RB (SOME k) => (if k < 3 then 6 else case y of NONE => 7 | SOME _ => 8)
          | RC => 9
End

fun suffix_tac (asl, goal) =
  if OS.FileSys.access ("$marker", []) then
    ALL_TAC (asl, goal)
  else
    let
      val out = TextIO.openOut "$marker"
      val _ = TextIO.closeOut out
    in
      raise Fail "seed suffix failure"
    end;

Theorem many_leaves:
  $(conjuncts)
Proof
  rpt conj_tac >> simp [f_def] >>
  TRY (FIRST [CASE_TAC,IF_CASES_TAC]) >> simp [] >>
  TRY (FIRST [CASE_TAC,IF_CASES_TAC]) >> simp [] >>
  suffix_tac >>
  rpt (FIRST [CASE_TAC,IF_CASES_TAC] >> simp [])
QED
SML

seed_log=$tmpdir/seed.log
if (cd "$project" && "$HOLBUILD_BIN" build ATheory) >"$seed_log" 2>&1; then
  echo "expected seed build to fail" >&2
  exit 1
fi
require_grep "seed suffix failure" "$seed_log"

resume_log=$tmpdir/resume.log
if ! (cd "$project" && "$HOLBUILD_BIN" build ATheory) >"$resume_log" 2>&1; then
  cat "$resume_log" >&2
  echo "failed-prefix resume with large metadata failed" >&2
  exit 1
fi
require_grep "from: failed-prefix checkpoint in many_leaves" "$resume_log"

# holreplay runs from the installed plan to the resumed theorem's call:
# compiling its declaration, which takes milliseconds without the metadata.
build_log=$project/.holbuild/logs/current/failed-prefix-resume-overflow/ATheory/build.log
replay_ms=$(sed -n 's/.* holreplay=\([0-9]*\).*/\1/p' "$build_log" | tail -n 1)
if [[ -z "$replay_ms" ]]; then
  cat "$build_log" >&2
  echo "no holreplay phase in the resumed build's log" >&2
  exit 1
fi
if ((replay_ms > 1000)); then
  echo "compiling the resumed theorem's declaration took ${replay_ms} ms" >&2
  exit 1
fi

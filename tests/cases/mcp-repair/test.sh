#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# holbuild mcp repair: lists gaps and failing steps, searches them with the
# configured background stages, and with --write puts found tactics into the
# script only where a build accepts them.  Needs a HOL toolchain for the pinned
# revision (HOLBUILD_TEST_HOL_REV, and a cache with it under
# HOLBUILD_TEST_GLOBAL_CACHE).

tmpdir=$(make_temp_dir)
cleanup() {
  for pid in $(leftovers); do kill -KILL "$pid" 2>/dev/null || true; done
  rm -rf "$tmpdir"
}
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

leftovers() {
  ps -axo pid=,comm=,args= |
    awk -v s="mcp_worker/bootstrap.sml" \
        'index($0, s) && ($2 == "poly" || $2 == "holbuild") { print $1 }' |
    while IFS= read -r pid; do
      if [ "$(readlink "/proc/$pid/cwd" 2>/dev/null)" = "${1:-$project}" ]; then printf '%s\n' "$pid"; fi
    done
  true
}

project=$tmpdir/project
write_simple_project "$project" mcprepair
script=$project/src/AScript.sml

# Stage 1 is simp[] and stage 2 is fs[]. FS_ONLY's assumption needs fs[] to
# simplify it before it can rewrite the goal, so fs[] closes it at stage 2.
# FAIL_STEP's failing leaf is simp[] at stage 1.
cat >> "$project/holproject.toml" <<'TOML'

[mcp.background]
closers = ["simp[]"]
project_closers = ["fs[]"]
applicable_top = 0
attempt_ms = 2000
gap_ms = 20000
total_ms = 60000
TOML

cat > "$script" <<'SML'
open HolKernel Parse boolLib bossLib;
open arithmeticTheory;
val _ = new_theory "A";

Theorem FS_ONLY:
  !x:num. (~(x = 5) = F) ==> x = 5
Proof
  REPEAT GEN_TAC >> DISCH_TAC >> cheat
QED

Theorem OPEN_GAP:
  !n:num. n = n + 1
Proof
  cheat
QED

Theorem FAIL_STEP:
  T
Proof
  NO_TAC
QED

val _ = export_theory();
SML

sha_before=$(sha256sum "$script" | cut -d' ' -f1)

# --- 1. dry run: two closed lines and one open line, script unchanged
(cd "$project" && "$HOLBUILD_BIN" mcp repair ATheory) \
  > "$tmpdir/dry.out" 2> "$tmpdir/dry.err" || {
  echo "mcp repair dry run failed" >&2
  cat "$tmpdir/dry.err" >&2; cat "$tmpdir/dry.out" >&2; exit 1; }
if ! python3 - "$tmpdir/dry.out" <<'PY'
import re, sys

lines = [line for line in open(sys.argv[1]).read().splitlines() if line.startswith("repair ")]
assert len(lines) == 3, lines
rows = []
for line in lines:
    fields = dict(re.findall(r'([A-Za-z_]+)=([^ ]*)', line))
    assert fields.get("theory") == "A", (line, fields)
    assert fields.get("path"), (line, fields)
    assert fields["status"] in ("closed", "open"), (line, fields)
    assert fields.get("ms", "").isdigit(), (line, fields)
    rows.append((fields["theorem"], fields))

closed = {name: f for name, f in rows if f["status"] == "closed"}
opened = {name: f for name, f in rows if f["status"] == "open"}
assert set(closed) == {"FS_ONLY", "FAIL_STEP"}, rows
assert set(opened) == {"OPEN_GAP"}, rows
assert closed["FS_ONLY"]["tactic"] == "fs[]", closed["FS_ONLY"]
assert closed["FS_ONLY"]["stage"] == "2", closed["FS_ONLY"]
assert closed["FAIL_STEP"]["tactic"] == "simp[]", closed["FAIL_STEP"]
assert closed["FAIL_STEP"]["stage"] == "1", closed["FAIL_STEP"]
assert opened["OPEN_GAP"]["tactic"] == "-", opened["OPEN_GAP"]
assert opened["OPEN_GAP"]["stage"] == "-", opened["OPEN_GAP"]
PY
then
  echo "dry run assertions failed" >&2
  cat "$tmpdir/dry.out" >&2; tail -n 20 "$tmpdir/dry.err" >&2; exit 1
fi
sha_dry=$(sha256sum "$script" | cut -d' ' -f1)
test "$sha_dry" = "$sha_before" || { echo "dry run changed the script" >&2; exit 1; }

# --- 2. --write keeps both found tactics; the open gap remains cheat and the
#     built theory passes
(cd "$project" && "$HOLBUILD_BIN" mcp repair --write ATheory) \
  > "$tmpdir/write.out" 2> "$tmpdir/write.err" || {
  echo "mcp repair --write failed" >&2
  cat "$tmpdir/write.err" >&2; cat "$tmpdir/write.out" >&2; exit 1; }
if [[ "$(tail -n 1 "$tmpdir/write.out")" != "repair written=2 kept=2 reverted=0" ]]; then
  echo "unexpected repair summary: $(tail -n 1 "$tmpdir/write.out")" >&2
  cat "$tmpdir/write.out" >&2; tail -n 20 "$tmpdir/write.err" >&2; exit 1
fi
if ! python3 - "$script" <<'PY'
import sys

text = open(sys.argv[1]).read()
def body(name):
    start = text.index("Theorem " + name + ":")
    end = text.index("Theorem ", start + 1) if "Theorem " in text[start + 1:] else len(text)
    chunk = text[start:end]
    proof = chunk.split("Proof", 1)[1].split("QED", 1)[0]
    return proof.strip()

assert body("FS_ONLY") == "REPEAT GEN_TAC >> DISCH_TAC >> fs[]", body("FS_ONLY")
assert body("FAIL_STEP") == "simp[]", body("FAIL_STEP")
assert body("OPEN_GAP") == "cheat", body("OPEN_GAP")
assert "NO_TAC" not in text, text
PY
then
  echo "written script assertions failed" >&2
  cat -n "$script" >&2; exit 1
fi
(cd "$project" && "$HOLBUILD_BIN" build ATheory) > "$tmpdir/build.log" 2>&1 || {
  echo "build after repair --write failed" >&2
  tail -n 30 "$tmpdir/build.log" >&2; exit 1; }
# The theory still has the open gap as a cheat, and only that theorem.
check_status=0
(cd "$project" && "$HOLBUILD_BIN" check ATheory) > "$tmpdir/check.log" 2>&1 || check_status=$?
if [[ "$check_status" == 0 ]] || ! grep -q '^ATheory.OPEN_GAP: cheat$' "$tmpdir/check.log" ||
   grep -q '^ATheory.FS_ONLY:' "$tmpdir/check.log" || grep -q '^ATheory.FAIL_STEP:' "$tmpdir/check.log"; then
  echo "check after repair --write did not leave only OPEN_GAP cheated" >&2
  cat "$tmpdir/check.log" >&2; exit 1
fi

# --- 3. a replacement found in the worker but invalid in a build is reverted;
#     first show a whole-proof gap write is kept, then inject the bad closer.
badproject=$tmpdir/badproject
write_simple_project "$badproject" mcprepairbad
badscript=$badproject/src/BADScript.sml
cat > "$badscript" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "BAD";

Theorem WHOLE_KEEP:
  T
Proof
  cheat
QED

val _ = export_theory();
SML
sha_bad=$(sha256sum "$badscript" | cut -d' ' -f1)
(cd "$badproject" && "$HOLBUILD_BIN" mcp repair --write --closers 'fs[]' BADTheory) \
  > "$tmpdir/whole.out" 2> "$tmpdir/whole.err" || {
  echo "whole-proof repair --write failed" >&2
  cat "$tmpdir/whole.err" >&2; cat "$tmpdir/whole.out" >&2; exit 1; }
if [[ "$(tail -n 1 "$tmpdir/whole.out")" != "repair written=1 kept=1 reverted=0" ]] ||
   ! grep -q '^  fs\[\]$' "$badscript" || grep -q '^  cheat$' "$badscript"; then
  echo "whole-proof gap was not replaced by its body" >&2
  cat "$tmpdir/whole.out" >&2; cat -n "$badscript" >&2; exit 1
fi
(cd "$badproject" && "$HOLBUILD_BIN" build BADTheory) > "$tmpdir/whole-build.log" 2>&1 || {
  echo "whole-proof repaired theory did not build" >&2
  tail -n 30 "$tmpdir/whole-build.log" >&2; exit 1; }

# restore the cheat body and inject a closer that only compiles in the worker
# (HolbuildWorker is defined by the worker bootstrap, not by a build)
python3 - "$badscript" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read()
text = text.replace("  fs[]\n", "  cheat\n")
open(path, "w").write(text)
PY
test "$(sha256sum "$badscript" | cut -d' ' -f1)" = "$sha_bad" || {
  echo "could not restore the bad project script" >&2; exit 1; }
(cd "$badproject" && "$HOLBUILD_BIN" mcp repair --write \
  --closers '(let val _ = HolbuildWorker.protocol in simp[] end)' BADTheory) \
  > "$tmpdir/bad.out" 2> "$tmpdir/bad.err" || {
  echo "bad-replacement repair --write failed" >&2
  cat "$tmpdir/bad.err" >&2; cat "$tmpdir/bad.out" >&2; exit 1; }
if [[ "$(tail -n 1 "$tmpdir/bad.out")" != "repair written=1 kept=0 reverted=1" ]]; then
  echo "unexpected bad-replacement summary: $(tail -n 1 "$tmpdir/bad.out")" >&2
  cat "$tmpdir/bad.out" >&2; tail -n 20 "$tmpdir/bad.err" >&2; exit 1
fi
test "$(sha256sum "$badscript" | cut -d' ' -f1)" = "$sha_bad" || {
  echo "the rejected replacement was not reverted" >&2; cat -n "$badscript" >&2; exit 1; }

# --- 4. mixed accepted and rejected writes in one run, and a comma inside
#     parentheses in --closers. The first closer closes T only, and fails to
#     compile in a build; fs[] closes the boolean assumption theorem.
mixproject=$tmpdir/mixproject
write_simple_project "$mixproject" mcprepairmix
mixscript=$mixproject/src/MScript.sml
cat > "$mixscript" <<'SML'
open HolKernel Parse boolLib bossLib;
open arithmeticTheory;
val _ = new_theory "M";

Theorem BAD_WRITE:
  T
Proof
  cheat
QED

Theorem GOOD_WRITE:
  !x:num. ~(x = 5) = F ==> x = 5
Proof
  REPEAT GEN_TAC >> DISCH_TAC >> cheat
QED

val _ = export_theory();
SML
(cd "$mixproject" && "$HOLBUILD_BIN" mcp repair --write \
  --closers '(let val _ = (HolbuildWorker.protocol, HolbuildWorker.protocol) in simp[] end),fs[]' MTheory) \
  > "$tmpdir/mix.out" 2> "$tmpdir/mix.err" || {
  echo "mixed repair --write failed" >&2
  cat "$tmpdir/mix.err" >&2; cat "$tmpdir/mix.out" >&2; exit 1; }
if [[ "$(tail -n 1 "$tmpdir/mix.out")" != "repair written=2 kept=1 reverted=1" ]]; then
  echo "unexpected mixed-repair summary: $(tail -n 1 "$tmpdir/mix.out")" >&2
  cat "$tmpdir/mix.out" >&2; tail -n 20 "$tmpdir/mix.err" >&2; exit 1
fi
if ! python3 - "$mixscript" <<'PY'
import sys
text = open(sys.argv[1]).read()
assert "HolbuildWorker.protocol" not in text, text
assert "REPEAT GEN_TAC >> DISCH_TAC >> fs[]" in text, text
def body(name):
    start = text.index("Theorem " + name + ":")
    end = text.index("Theorem ", start + 1) if "Theorem " in text[start + 1:] else len(text)
    return text[start:end].split("Proof", 1)[1].split("QED", 1)[0].strip()
assert body("BAD_WRITE") == "cheat", body("BAD_WRITE")
PY
then
  echo "mixed repair assertions failed" >&2
  cat -n "$mixscript" >&2; exit 1
fi

# --- 5. a pre-existing failing proof in another target: --cheat-failures
#     reports it but the accepted write is still kept.
preproject=$tmpdir/preproject
write_simple_project "$preproject" mcprepairpre
cat > "$preproject/src/GOODScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "GOOD";

Theorem GOOD_GAP:
  T
Proof
  cheat
QED

val _ = export_theory();
SML
cat > "$preproject/src/PREScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "PRE";

Theorem IMPOSSIBLE:
  F
Proof
  FAIL_TAC "boom"
QED

val _ = export_theory();
SML
(cd "$preproject" && "$HOLBUILD_BIN" mcp repair --write --closers 'fs[]' GOODTheory PRETheory) \
  > "$tmpdir/pre.out" 2> "$tmpdir/pre.err" || {
  echo "pre-existing-failure repair --write failed" >&2
  cat "$tmpdir/pre.err" >&2; cat "$tmpdir/pre.out" >&2; exit 1; }
if [[ "$(tail -n 1 "$tmpdir/pre.out")" != "repair written=1 kept=1 reverted=0" ]] ||
   ! grep -q '^  fs\[\]$' "$preproject/src/GOODScript.sml" ||
   ! grep -q '^  FAIL_TAC "boom"$' "$preproject/src/PREScript.sml"; then
  echo "pre-existing-failure repair assertions failed" >&2
  cat "$tmpdir/pre.out" >&2; cat -n "$preproject/src/GOODScript.sml" >&2; exit 1
fi
# Restore GOOD's cheat while keeping the metadata from its accepted fs[] build;
# the next repair writes the same fs[] content again, so the build finds GOOD
# restored or up to date while PRE still fails.
python3 - "$preproject/src/GOODScript.sml" <<'PY'
import sys
path = sys.argv[1]
text = open(path).read().replace("  fs[]\n", "  cheat\n")
open(path, "w").write(text)
PY
(cd "$preproject" && "$HOLBUILD_BIN" mcp repair --write --closers 'fs[]' GOODTheory PRETheory) \
  > "$tmpdir/pre2.out" 2> "$tmpdir/pre2.err" || {
  echo "cached-write repair --write failed" >&2
  cat "$tmpdir/pre2.err" >&2; cat "$tmpdir/pre2.out" >&2; exit 1; }
if [[ "$(tail -n 1 "$tmpdir/pre2.out")" != "repair written=1 kept=1 reverted=0" ]] ||
   ! grep -q '^  fs\[\]$' "$preproject/src/GOODScript.sml"; then
  echo "cached-write repair assertions failed" >&2
  cat "$tmpdir/pre2.out" >&2; cat -n "$preproject/src/GOODScript.sml" >&2; exit 1
fi

for p in "$project" "$badproject" "$mixproject" "$preproject"; do
  if [[ -n "$(leftovers "$p")" ]]; then
    echo "repair left worker processes in $p: $(leftovers "$p")" >&2; exit 1
  fi
done

echo "mcp-repair: ok"

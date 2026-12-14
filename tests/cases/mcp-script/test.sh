#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# Reading a script as text: its declarations with the byte range of each proof
# body, and a replacement that changes nothing else. No HOL process runs.

tmpdir=$(make_temp_dir)
cleanup() { rm -rf "$tmpdir"; }
trap cleanup EXIT
use_case_cache "$tmpdir/cache"

script=$tmpdir/SScript.sml
cat > "$script" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "S";
Theorem FIRST:
  !n. n + 0 = n
Proof
  Induct >> simp[]
QED

Theorem SECOND[local]:
  T /\ T
Proof
  cheat
QED

val _ = export_theory();
SML

outline() { "$HOLBUILD_BIN" mcp outline "$1"; }

# --- the declarations, in order, with the ranges of their proof bodies
outline "$script" > "$tmpdir/outline.txt"
test "$(grep -c '' "$tmpdir/outline.txt")" = "2" || { cat "$tmpdir/outline.txt" >&2; exit 1; }
first=$(sed -n 1p "$tmpdir/outline.txt")
second=$(sed -n 2p "$tmpdir/outline.txt")
test "$(printf '%s' "$first" | cut -f1)" = "Theorem"
test "$(printf '%s' "$first" | cut -f2)" = "FIRST"
test "$(printf '%s' "$first" | cut -f4)" = "!n. n + 0 = n"
test "$(printf '%s' "$second" | cut -f2)" = "SECOND"
# the third field is the body range, marked when the body is a cheat
test "$(printf '%s' "$second" | cut -f3 | awk '{print $2}')" = "cheat"

# The range names exactly the body: cutting it out of the script gives the
# proof text and nothing else.
range=$(printf '%s' "$first" | cut -f3 | awk '{print $1}')
start=${range%%:*}
stop=${range##*:}
body=$(dd if="$script" bs=1 skip="$start" count=$((stop - start)) 2>/dev/null | tr -d '\n\r' | sed 's/^ *//; s/ *$//')
test "$body" = "Induct >> simp[]" || { echo "the range covers '$body'" >&2; exit 1; }

# --- a replacement changes the body and nothing else
printf '  simp[ADD_0]\n' | "$HOLBUILD_BIN" mcp replace "$script" FIRST > "$tmpdir/replaced.sml"
diff <(sed 's/Induct >> simp\[\]/simp[ADD_0]/' "$script") "$tmpdir/replaced.sml" > /dev/null || {
  echo "the replacement changed more than the body" >&2; diff "$script" "$tmpdir/replaced.sml" >&2; exit 1; }
test "$(grep -c 'cheat' "$tmpdir/replaced.sml")" = "1"

# The replaced script still has the same declaration count and statements.
outline "$tmpdir/replaced.sml" > "$tmpdir/outline2.txt"
test "$(cut -f1,2,4 "$tmpdir/outline.txt")" = "$(cut -f1,2,4 "$tmpdir/outline2.txt")"

# --- a body given without a final newline still leaves QED on its own line,
#     so every later declaration is still found
printf '  simp[ADD_0]' | "$HOLBUILD_BIN" mcp replace "$script" FIRST > "$tmpdir/nonl.sml"
grep -q '^QED' "$tmpdir/nonl.sml" && ! grep -q 'ADD_0\]QED' "$tmpdir/nonl.sml" || {
  echo "the body ran into QED" >&2; cat "$tmpdir/nonl.sml" >&2; exit 1; }
outline "$tmpdir/nonl.sml" > "$tmpdir/outline3.txt"
test "$(cut -f1,2,4 "$tmpdir/outline.txt")" = "$(cut -f1,2,4 "$tmpdir/outline3.txt")" || {
  echo "a declaration went missing after a body without newline" >&2; exit 1; }

# --- a declaration the script does not have is an error, not a guess
if "$HOLBUILD_BIN" mcp replace "$script" NOSUCH < /dev/null > "$tmpdir/nosuch.out" 2>&1; then
  echo "replacing a missing declaration was accepted" >&2; exit 1
fi
grep -q 'declares no NOSUCH' "$tmpdir/nosuch.out"

echo "mcp-script: ok"

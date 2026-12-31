#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"
project=$tmpdir/project
write_simple_project "$project" collection
cat >> "$project/holproject.toml" <<'TOML'
tactic_timeout = 60.0
TOML

# One big array makes the allocation area large, and it stays in the area until a
# minor collection.  Each step reports whether anything was collected between the
# previous one and itself.  Poly brings the area down only over a few rounds, and
# may collect fully inside drop_tac, so one round is not enough.
write_script() {
  local i rounds="" round="grow_tac >> collect_tac >> grow_tac >> drop_tac >> idle_tac >> idle_tac >> idle_tac >>"
  for ((i = 0; i < 7; i++)); do rounds+="  $round"$'\n'; done
  cat > "$project/src/AScript.sml" <<SML
open HolKernel Parse boolLib bossLib;
val _ = new_theory "A";

fun area () = #sizeAllocation (PolyML.Statistics.getLocalStats ());
fun collections () = #gcFullGCs (PolyML.Statistics.getLocalStats ());
val mebibyte = 1024 * 1024;
val low_bytes = LargeInt.fromInt (192 * mebibyte);
val last = ref ("start", collections ());
fun step name work g =
  let val (previous, count) = !last
  in
    print (String.concat ["after ", previous, ": ",
                          if collections () > count then "collected" else "not collected", "\n"]);
    work ();
    last := (name, collections ());
    ALL_TAC g
  end;

fun minor_collections () = #gcPartialGCs (PolyML.Statistics.getLocalStats ());
fun drop limit =
  if LargeInt.< (area (), low_bytes) orelse minor_collections () >= limit then ()
  else (ignore (List.tabulate (10000, fn i => [i])); drop limit);
val grow_tac = fn g =>
  step "growing" (fn () => ignore (Word8Array.array (400 * mebibyte, 0w0))) g;
val drop_tac = fn g => step "shrinking" (fn () => drop (minor_collections () + 20)) g;
val idle_tac = fn g => step "idling" (fn () => ()) g;
val collect_tac = fn g => step "its own collection" PolyML.fullGC g;

Theorem first:
  T
Proof
  simp[]
QED

Theorem steps:
  T
Proof
$rounds  idle_tac >> $1
QED

val _ = export_theory();
SML
}

build() {
  local log=$1
  shift
  (cd "$project" && "$HOLBUILD_BIN" build --no-cache "$@" ATheory) > "$log" 2>&1 || { cat "$log" >&2; exit 1; }
}

build_log=$project/.holbuild/logs/current/collection/ATheory/build.log
outputs=$project/.holbuild/obj/src

write_script "simp[]"
build "$tmpdir/unlimited.log" --skip-checkpoints --tactic-timeout 0
require_grep "^after its own collection: not collected$" "$build_log"
require_no_grep "^after \(shrinking\|idling\|its own collection\): collected$" "$build_log"
cp -r "$outputs" "$tmpdir/unlimited"

build "$tmpdir/limited.log" --force
require_grep "^after shrinking: collected$" "$build_log"
require_grep "^after its own collection: not collected$" "$build_log"
require_no_grep "^after \(idling\|its own collection\): collected$" "$build_log"
for output in ATheory.dat ATheory.sig ATheory.sml; do
  cmp "$tmpdir/unlimited/$output" "$outputs/$output"
done

# This run restores the state saved after the first theorem.
write_script "ACCEPT_TAC TRUTH"
build "$tmpdir/restored.log"
require_grep "from: .* checkpoint after first" "$tmpdir/restored.log"
require_grep "^after its own collection: not collected$" "$build_log"
require_no_grep "^after \(shrinking\|idling\|its own collection\): collected$" "$build_log"

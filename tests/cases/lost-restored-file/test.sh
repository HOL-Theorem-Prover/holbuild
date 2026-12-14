#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
HOLDIR=$2
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT

# Which paths in HOL's output exec-action takes for files the hydrate put in
# the action root, as HOL and Poly/ML word them.
cat > "$tmpdir/check.sml" <<'SML'
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";

structure Resident = HolbuildActionResident;
structure Diagnostics = HolbuildBuildExecWorkerDiagnostics;
val root = "/w/action";
val log = valOf (OS.Process.getEnv "HOLBUILD_FAILURE_LOG");
val resident : Resident.t = Resident.empty ();
val _ = Resident.put resident "/w/action/src/fooTheory"
          (Resident.Theory {target = "src/fooTheory", key = "k", source = "s", parents = [], mldeps = [],
                            dat_hash = "d", dat_parents = [], hashes = []});
val _ = Resident.put resident "/w/action/lib/barLib.sml" (Resident.File "h");
fun check (text, expected) =
  if Diagnostics.lost_restored_file resident root text log = expected then ()
  else (TextIO.output (TextIO.stdErr, "wrong answer for: " ^ text ^ "\n");
        OS.Process.exit OS.Process.failure);
val _ = List.app check
  [("Cannot find file /w/action/src/fooTheory.uo", true),
   (* HOL reads a theory's .ui and .uo at their .hol/objs copies. *)
   ("Cannot find file /w/action/src/.hol/objs/fooTheory.ui", true),
   (* An uncaught Fail quotes its message. *)
   ("Exception- Fail \"Cannot find file /w/action/src/fooTheory.uo\" raised", true),
   ("Exception- Fail \"Use: non-existent file /w/action/lib/barLib.sml\" raised", true),
   ("Use: non-existent file /w/action/lib/barLib.sml: gone", true),
   ("Cannot find file /w/action/src/bazTheory.uo", false),
   ("Cannot find file /w/action/src/.hol/objs/bazTheory.uo", false),
   ("Use: non-existent file /w/action/lib/other.sml:", false)];

fun assert message passed = if passed then () else raise Fail message;
fun padding n = CharVector.tabulate (n, fn _ => #"x");
fun write text =
  let val output = TextIO.openOut log
  in TextIO.output (output, text); TextIO.closeOut output end;
val chunk = Diagnostics.failure_log_chunk_size;
val missing = "Cannot find file /w/action/src/fooTheory.uo";
val _ = write (padding (chunk - 10) ^ missing);
val _ = assert "lost file crosses a chunk boundary" (Diagnostics.lost_restored_file resident root "" log);
val _ = write (padding (chunk - size missing) ^ missing ^ "x\n");
val _ = assert "truncated name is not a match" (not (Diagnostics.lost_restored_file resident root "" log));

val no_space = "No space left on device";
val warning = "holbuild: warning: dropping checkpoint ";
val _ = write (warning ^ padding (3 * chunk - size warning - 5) ^ no_space ^ "\n");
val _ = assert "checkpoint warning remains ignored across chunks" (not (Diagnostics.child_reports_no_space log));
val _ = write (warning ^ no_space ^ "\n" ^ padding (chunk - size warning - size no_space - 6) ^ no_space);
val _ = assert "disk failure crosses a chunk boundary" (Diagnostics.child_reports_no_space log);
val _ = OS.Process.exit OS.Process.success;
SML
HOLBUILD_FAILURE_LOG="$tmpdir/build.log" "${HOLBUILD_POLY:-poly}" --script "$tmpdir/check.sml" > "$tmpdir/check.log" 2>&1 || {
  cat "$tmpdir/check.log" >&2
  exit 1
}

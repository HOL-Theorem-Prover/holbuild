#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"

# `holbuild call` runs a solver entry on the state a probe handle names and
# writes each record it emits to a results file, whatever ends the call.

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir"' EXIT
use_case_cache "$tmpdir/cache"
runtime=$SCRIPT_DIR/../../../sml/call_runtime.sml

project=$tmpdir/project
write_simple_project "$project" call

cat > "$project/src/FailScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Fail";

Theorem failing:
  T /\ T
Proof
  conj_tac >> FAIL_TAC "boom"
QED

val _ = export_theory();
SML

cat > "$project/src/HoleScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib;
val _ = new_theory "Hole";

Theorem holey:
  T /\ T
Proof
  conj_tac >- simp[] >- cheat
QED

val _ = export_theory();
SML

build() {
  local log=$1
  shift
  (cd "$project" && "$HOLBUILD_BIN" build --probes-may-follow "$@") >"$log" 2>&1
}

build "$tmpdir/fail.log" FailTheory && { echo "the failing build passed" >&2; exit 1; }
build "$tmpdir/hole.log" HoleTheory

# Compile against the common HOL base, with that heap as a module dependency.
cat > "$tmpdir/compile.sml" <<SML
use "$runtime";
structure CallTest =
struct
fun term_text t = Parse.term_to_string t
fun goal_text {goal = (_, g), focused} = term_text g ^ (if focused then "*" else "")
fun hang () = (OS.Process.sleep (Time.fromMilliseconds 50); hang ())
fun stubborn () = (hang () handle Interrupt => stubborn ())
fun entry ({goals, statement, arguments, emit} : HolbuildCall.input) =
  let
    val about = term_text (#2 statement) ^ " | " ^ String.concatWith "," (map goal_text goals)
    val _ = emit {checked = false, text = about}
  in
    case arguments of
        "once" => ()
      | "two" => emit {checked = true, text = "second"}
      | "hang" => hang ()
      | "stubborn" => stubborn ()
      | "kill" => Posix.Process.kill (Posix.Process.K_PROC (Posix.ProcEnv.getpid ()), Posix.Signal.kill)
      | "exit" => OS.Process.exit OS.Process.success
      | "partial" => emit {checked = true, text = "second"}
      | "limits" => emit {checked = false, text = HolbuildCall.limits () ^ " " ^ Int.toString (HolbuildCall.cores ())}
      | other => raise Fail ("unknown mode " ^ other)
  end
end;
val (base_id, _) = hd (PolyML.SaveState.showHierarchyWithIds ());
PolyML.SaveState.saveDependentModule
  ("$tmpdir/CallTest.pmo", {sigs = [], structs = ["CallTest"], functors = [], onStartup = NONE}, [(base_id, "")]);
SML
(cd "$project" && "$HOLBUILD_BIN" run "$tmpdir/compile.sml") > "$tmpdir/compile.log" 2>&1 || { cat "$tmpdir/compile.log" >&2; exit 1; }
require_file "$tmpdir/CallTest.pmo"

python3 "$SCRIPT_DIR/check_calls.py" "$HOLBUILD_BIN" "$tmpdir"

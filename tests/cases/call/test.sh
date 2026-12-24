#!/usr/bin/env bash
set -euo pipefail

HOLBUILD_BIN=$1
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../../lib.sh
source "$SCRIPT_DIR/../../lib.sh"
export PYTHONPATH="$SCRIPT_DIR/../../lib${PYTHONPATH:+:$PYTHONPATH}"

# `holbuild call` runs a solver entry on the state a probe handle names and
# writes each record it emits to a results file, whatever ends the call.

tmpdir=$(make_temp_dir)
trap 'cleanup_temp_dir "$tmpdir" "$?"' EXIT
use_case_cache "$tmpdir/cache"
runtime=$SCRIPT_DIR/../../../sml/call_runtime.sml

if [[ $(uname -s) == Linux ]]; then
  cc -shared -fPIC -Wall -Wextra -Werror "$SCRIPT_DIR/../../fixtures/call_io_faults.c" \
    -ldl -o "$tmpdir/call-io-faults.so"
fi

project=$tmpdir/project
write_simple_project "$project" call

cat > "$project/src/call.sml" <<'SML'
structure call = struct end;
SML
(cd "$project" && "$HOLBUILD_BIN" call --dry-run && "$HOLBUILD_BIN" call) > "$tmpdir/target.log" 2>&1 ||
  { cat "$tmpdir/target.log" >&2; exit 1; }
require_file "$project/.holbuild/obj/src/call.uo"

cat > "$project/src/ParentScript.sml" <<'SML'
Theory Parent
Ancestors bool

Theorem parent:
  T
Proof
  simp[]
QED
SML

cat > "$project/src/FailScript.sml" <<'SML'
open HolKernel Parse boolLib bossLib ParentTheory;
val _ = new_theory "Fail";
structure Socket = struct end;
structure CallTestMeta = Meta;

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
structure CallTestMeta = Meta;
structure Meta = struct end;

Theorem holey:
  T /\ T
Proof
  conj_tac >- simp[] >- cheat
QED

val _ = export_theory();
SML

if [[ ${HOLBUILD_TEST_REQUIRE_MODULE_HEAPS:-0} == 1 ]]; then
  cat > "$project/src/WarmScript.sml" <<'SML'
open HolKernel ParentTheory;
val _ = new_theory "Warm";
val _ = save_thm ("warmed", parent);
val _ = export_theory ();
SML
  cat > "$tmpdir/load-theory.sml" <<SML
val _ =
  let
    val _ = if List.exists (fn name => name = "expModTheory") (CallTestMeta.loaded ())
            then raise Fail "expModTheory already loaded at the point" else ()
    val {hits, misses, writes} = TheoryModules.statistics ();
    val limit = !CallTestMeta.theoryModuleWriteLimit;
    val _ = CallTestMeta.load "expModTheory";
    val thm = DB.fetch "expMod" "exp_mod_binary_eqn";
    val _ = if Theory.uptodate_thm thm andalso null (Thm.hyp thm) then ()
            else raise Fail "invalid modular exponentiation theorem";
    val after_load = TheoryModules.statistics ();
    val out = TextIO.openOut "$tmpdir/theory-module-result";
    val stats = [#hits after_load - hits, #misses after_load - misses,
                 #writes after_load - writes, limit]
  in
    TextIO.output (out, String.concatWith " " (map Int.toString stats));
    TextIO.closeOut out
  end;
SML
fi

# Compile against the common HOL base, with that heap as a module dependency.
cat > "$tmpdir/compile.sml" <<SML
use "$runtime";
structure CallTest =
struct
fun term_text t = Parse.term_to_string t
fun goal_text {goal = (_, g), focused} = term_text g ^ (if focused then "*" else "")
fun hang () = (OS.Process.sleep (Time.fromMilliseconds 50); hang ())
fun stubborn () = (hang () handle Interrupt => stubborn ())
fun write path text =
  let val out = TextIO.openOut path
  in TextIO.output (out, text); TextIO.closeOut out end
fun wait_for_file path =
  if OS.FileSys.access (path, []) then ()
  else (OS.Process.sleep (Time.fromMilliseconds 10); wait_for_file path)
fun detached_helper () =
  case Posix.Process.fork () of
      NONE =>
        (ignore (Posix.ProcEnv.setsid ());
         write "$tmpdir/helper-ready" "";
         wait_for_file "$tmpdir/helper-release";
         Posix.Process.kill (Posix.Process.K_PROC (Posix.ProcEnv.getpid ()), Posix.Signal.kill))
    | SOME pid =>
        (wait_for_file "$tmpdir/helper-ready";
         write "$tmpdir/helper-pid" (SysWord.toString (Posix.Process.pidToWord pid));
         write "$tmpdir/detached-solver-pid" (SysWord.toString (Posix.Process.pidToWord (Posix.ProcEnv.getpid ())));
         hang ())
fun partial emit =
  let
    val text = CharVector.tabulate (8 * 1024 * 1024, fn _ => #"x")
    val _ = write "$tmpdir/solver-pid" (SysWord.toString (Posix.Process.pidToWord (Posix.ProcEnv.getpid ())))
    val _ = wait_for_file "$tmpdir/send-frame"
    val _ = write "$tmpdir/sending" ""
  in emit {checked = true, text = text} end
fun entry ({goals, statement, arguments, emit} : HolbuildCall.input) =
  if arguments = "first-scan" then
    (QUse.use "$tmpdir/observe-first.sml";
     if QUse.hadError () then raise Fail "could not read saved printer count"
     else emit {checked = true, text = "read saved printer count"})
  else if arguments = "theory-module" then
    let
      val _ = QUse.use "$tmpdir/load-theory.sml"
      val _ = if QUse.hadError () then raise Fail "could not load stock theory" else ()
      val input = TextIO.openIn "$tmpdir/theory-module-result"
      val text = TextIO.inputAll input before TextIO.closeIn input
    in emit {checked = true, text = text} end
  else let
    val about = term_text (#2 statement) ^ " | " ^ String.concatWith "," (map goal_text goals)
    val _ = emit {checked = false, text = about}
  in
    case arguments of
        "once" => ()
      | "two" => emit {checked = true, text = "second"}
      | "hang" => hang ()
      | "flood" => (emit {checked = true, text = CharVector.tabulate (1024 * 1024, fn _ => #"x")}; hang ())
      | "stubborn" => stubborn ()
      | "kill" => Posix.Process.kill (Posix.Process.K_PROC (Posix.ProcEnv.getpid ()), Posix.Signal.kill)
      | "fifo-log" =>
          (OS.FileSys.remove "hol.log"; Posix.FileSys.mkfifo ("hol.log", Posix.FileSys.S.irwxu);
           OS.Process.exit OS.Process.success)
      | "exit" => OS.Process.exit OS.Process.success
      | "partial" => partial emit
      | "detached-helper" => detached_helper ()
      | "write" => write "files/data" "changed"
      | "read" =>
          let
            val path = "files/large"
            val _ = (write path "changed"; raise Fail "a read-only file was written") handle IO.Io _ => ()
            val input = TextIO.openIn path
            val text = TextIO.inputAll input before TextIO.closeIn input
            val inode = Posix.FileSys.ST.ino (Posix.FileSys.stat path)
          in
            emit {checked = true, text =
              text ^ " " ^ LargeInt.toString (SysWord.toLargeInt (Posix.FileSys.inoToWord inode))}
          end
      | "leave" => (OS.FileSys.chDir "/"; raise Fail "solver left")
      | "limits" => emit {checked = false, text = HolbuildCall.limits () ^ " " ^ Int.toString (HolbuildCall.cores ())}
      | "scan" =>
          let
            val {assumed = ["first"], skipped = ["between"]} = valOf (HolbuildCall.scan_provenance ())
            val [{goal, focused = true}, {focused = false, ...}] = goals
            val proof = Thm.CONJ (DB.fetch "Scan" "first") (DB.fetch "Parent" "parent")
            val checked = null (Thm.hyp proof) andalso Term.aconv (Thm.concl proof) (#2 goal)
            val _ = if null (#1 (Tag.dest_tag (Thm.tag proof))) then raise Fail "missing inherited oracle" else ()
          in emit {checked = checked, text = "CONJ first ParentTheory.parent"} end
      | other => raise Fail ("unknown mode " ^ other)
  end
end;
val (base_id, _) = hd (PolyML.SaveState.showHierarchyWithIds ());
PolyML.SaveState.saveDependentModule
  ("$tmpdir/CallTest.pmo", {sigs = [], structs = ["CallTest"], functors = [], onStartup = NONE}, [(base_id, "")]);
fun open_evicted () =
  (Posix.FileSys.unlink (Posix.FileSys.readlink "files/large");
   TextIO.closeIn (TextIO.openIn "files/large"));
PolyML.SaveState.saveDependentModule
  ("$tmpdir/Evict.pmo", {sigs = [], structs = [], functors = [], onStartup = SOME open_evicted}, [(base_id, "")]);
SML
(cd "$project" && "$HOLBUILD_BIN" run "$tmpdir/compile.sml") > "$tmpdir/compile.log" 2>&1 || { cat "$tmpdir/compile.log" >&2; exit 1; }
require_file "$tmpdir/CallTest.pmo"

python3 "$SCRIPT_DIR/check_calls.py" "$HOLBUILD_BIN" "$tmpdir"

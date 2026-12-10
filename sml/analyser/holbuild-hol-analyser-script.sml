fun compile_holdir () =
  case OS.Process.getEnv "HOLBUILD_HOLDIR" of
      SOME h => h
    | NONE =>
      case OS.Process.getEnv "HOLDIR" of
          SOME h => h
        | NONE => raise Fail "set HOLBUILD_HOLDIR or HOLDIR when compiling holbuild-hol-analyser";

fun analyser_src () =
  case OS.Process.getEnv "HOLBUILD_ANALYSER_SRC" of
      SOME h => h
    | NONE => raise Fail "set HOLBUILD_ANALYSER_SRC when compiling holbuild-hol-analyser";

val compile_time_holdir = compile_holdir ();
val source_dir = analyser_src ();
val source_root = OS.Path.dir (OS.Path.dir source_dir);

fun path_join (a, b) = OS.Path.concat(a, b);
fun use_hol rel = use (path_join(compile_time_holdir, rel));
fun use_src rel = use (path_join(source_dir, rel));
fun use_root rel = use (path_join(source_root, rel));

fun load_poly_hol_context () =
  let val origdir = OS.FileSys.getDir ()
  in
    OS.FileSys.chDir (path_join(compile_time_holdir, "tools-poly"));
    use "poly/poly-init2.ML";
    OS.FileSys.chDir origdir
  end;

load_poly_hol_context ();
Meta.quiet_load := true;

fun quiet_holsource_use raw_file =
  let
    val file = holpathdb.subst_pathvars raw_file
    val reader = HOLSource.fileToReader {quietOpen = false, print = fn _ => ()} file
    fun line () = #line (#fileline reader ()) + 1
  in
    while not (#eof reader ()) do
      PolyML.compiler
        (#read reader,
         [PolyML.Compiler.CPFileName file,
          PolyML.Compiler.CPLineNo line,
          PolyML.Compiler.CPOutStream (fn _ => ())])
        ()
  end;

Meta.loadPlan quiet_holsource_use "TacticParse";

use_hol("tools/Holmake/deps/Holdep_tokens.sig");
use_hol("tools/Holmake/deps/Holdep_tokens.sml");
use_hol("tools/Holmake/deps/Holdep.sig");
use_hol("tools/Holmake/deps/Holdep.sml");

use_root "sml/sha256.sml";
use_root "sml/bounded_output.sml";
use_root "sml/spawn.sml";
use_root "sml/temp_path.sml";
use_root "sml/hash.sml";
use_root "sml/proof_ir_types.sml";
use_root "sml/proof_ir.sml";

fun has_module name =
  List.exists (fn loaded => loaded = name) (Meta.loaded ()) orelse
  Option.isSome (Meta.findMod name);

val have_tactic_leaf_source = has_module "TacticLeafSource";
val have_shared_proof_step_plan = has_module "ProofStepPlan";
val _ =
  case (OS.Process.getEnv "HOLBUILD_REQUIRE_TACTIC_LEAF_SOURCE",
        have_tactic_leaf_source) of
      (SOME "1", false) => raise Fail "selected HOL does not provide TacticLeafSource"
    | (SOME "0", true) => raise Fail "selected HOL provides TacticLeafSource"
    | _ => ();
val _ =
  case (OS.Process.getEnv "HOLBUILD_REQUIRE_SHARED_PROOF_STEP_PLAN",
        have_shared_proof_step_plan) of
      (SOME "1", false) => raise Fail "selected HOL does not provide ProofStepPlan"
    | (SOME "0", true) => raise Fail "selected HOL provides ProofStepPlan"
    | _ => ();
val _ =
  if have_shared_proof_step_plan then Meta.loadPlan quiet_holsource_use "ProofStepPlan"
  else ();
val _ =
  if have_tactic_leaf_source then Meta.loadPlan quiet_holsource_use "TacticLeafSource"
  else ();

(* As with the tactic ABI boundary, inspect the installed signature rather
   than ordering revisions or emitting errors from an ill-typed probe.  Strip
   whitespace so harmless signature formatting changes do not affect selection.
   Unexpected API shapes fail explicitly instead of silently using old code. *)
use_src "tactic_parse_capabilities.sml";
fun parser_has_token_spans () =
  let
    val input = TextIO.openIn
      (path_join(compile_time_holdir, "tools/parsing/TacticParse.sig"))
    val text = (TextIO.inputAll input
                handle e => (TextIO.closeIn input; raise e))
    val _ = TextIO.closeIn input
  in
    HolbuildTacticParseCapabilities.has_token_spans text
  end;
val _ =
  if have_shared_proof_step_plan then
    (use_src (if parser_has_token_spans () then
                "tactic_parse_adapter_token_spans.sml"
              else "tactic_parse_adapter_legacy.sml");
     use_src (if have_tactic_leaf_source then "tactic_leaf_program_upstream.sml"
              else "tactic_leaf_program_local.sml");
     use_src "proof_step_plan_adapter_shared.sml")
  else
    use_src "proof_step_plan_adapter_legacy.sml";

use_src "analysis_protocol.sml";
use_src "dependency_extract.sml";
use_src "theory_span_extract.sml";
use_src "proof_ir_extract.sml";
use_src "analyser_main.sml";

fun main () = OS.Process.exit (HolbuildAnalyserMain.main (CommandLine.arguments()))

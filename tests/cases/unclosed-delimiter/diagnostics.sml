use "tests/lib/diagnostic-prerequisites.sml";
use "sml/plan/theory_diagnostics.sml";

structure Diagnostics = HolbuildTheoryDiagnostics;

fun expect needle text =
  if String.isSubstring needle text then ()
  else raise Fail ("expected " ^ needle ^ " in:\n" ^ text);

fun check_unclosed source location opening =
  let
    val error = "HOL source parse error: expected close delimiter\nsource: AScript.sml:" ^ location
  in
    expect ("note: unclosed " ^ opening)
      (Diagnostics.annotate_analyser_parse_error "AScript.sml" source error)
  end;

val () = check_unclosed
  "Theorem broken:\n  T\nProof\n  (ALL_TAC >> Q.SUBGOAL_THEN `(\nval )` ASSUME_TAC\nQED\n"
  "6:1" "'(' opened at AScript.sml:4:3";
val () = List.app (fn entry =>
  check_unclosed ("Theory A[bare\n" ^ entry ^ "\nval next = [1];\n]\n")
    "2:1" "'[' opened at AScript.sml:1:9") ["Ancestors list", "Libs bossLib"];
val () = check_unclosed "Proof\n  (fn _ => ALL_TAC) \"\\^\\\" >> (ALL_TAC\nQED\n"
  "3:1" "'(' opened at AScript.sml:2:30";

val log = valOf (OS.Process.getEnv "HOLBUILD_DIAGNOSTICS_LOG");
val () = HolbuildFileUtil.write_text log
  ("holbuild failed theorem: example\n" ^
   "holbuild goal state at failed fragment: branch close\n" ^
   "holbuild failed fragment span: 0 7\n" ^
   "holbuild plan position: 00 end >- solved\n");

fun branch_note limit source =
  let
    val boundary : HolbuildTheoryCheckpoints.boundary =
      {boundary = size source, in_local = false, kind = "theorem",
       name = "example", prefix_hash = "", proof_attrs = [], safe_name = "example",
       tactic_end = limit, tactic_start = 0, tactic_text = String.substring (source, 0, limit),
       theorem_start = 0, theorem_stop = size source, proof_body = (0, limit), binds_smlname = false}
  in
    case Diagnostics.summarize_failed_fragment_source "AScript.sml" source [boundary] [] log of
        SOME text => text
      | NONE => raise Fail "no branch-close diagnostic"
  end;

fun check_branch tail note =
  let val source = "ALL_TAC " ^ tail
  in expect note (branch_note (size source) source) end;
val branch_end = "note: branch body at 1:1-1:8";
val continuation = "the '>> ...' tactics after it are outside this branch";
val () = List.app (fn tail => check_branch tail branch_end) ["THEN_FOO", ">>~"];
val () = List.app (fn tail => check_branch tail continuation)
  [">>\226\128\152T\226\128\153", ">>\226\128\156T\226\128\157"];
val () = expect branch_end (branch_note 7 "ALL_TAC >> ACCEPT_TAC TRUTH");

fun goal_summary body =
  (HolbuildFileUtil.write_text log
     ("holbuild failed tactic input goal count: 1\n" ^
      "holbuild failed tactic top input goal:\n" ^ body);
   case Diagnostics.summarize_goal_state_with_log_reference true log of
       SOME text => text
     | NONE => raise Fail "no diagnostic for a failed tactic goal");

val large_goal = CharVector.tabulate (70000, fn _ => #"p") ^ "\n";
val () = expect "top goal truncated; showing first " (goal_summary "T");
val () = expect "showing first 4096 bytes; full top goal is in the instrumented log"
  (goal_summary large_goal);

val setenv = Foreign.buildCall3
  (Foreign.getSymbol (Foreign.loadExecutable ()) "setenv",
   (Foreign.cString, Foreign.cString, Foreign.cInt), Foreign.cInt);
val 0 = setenv ("HOLBUILD_GOAL_STATE_LIMIT", "unlimited", 1);
val () =
  if goal_summary (large_goal ^ "holbuild end failed tactic top input goal\ntrailing log text\n") =
     "failed tactic top input goal:\nfailed tactic input goals: 1\n" ^ large_goal
  then () else raise Fail "the complete goal summary must stop at the closing marker";

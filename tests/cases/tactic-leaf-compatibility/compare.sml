val _ =
  if List.exists (fn name => name = "TacticLeafSource") (Meta.loaded ()) orelse
     Option.isSome (Meta.findMod "TacticLeafSource")
  then Meta.load "TacticLeafSource"
  else if OS.Process.getEnv "HOLBUILD_TEST_REQUIRE_TACTIC_LEAF_SOURCE" = SOME "1"
  then raise Fail "cannot compare leaf programs without TacticLeafSource"
  else OS.Process.exit OS.Process.success;
use "sml/proof_ir_types.sml";
use "sml/proof_ir.sml";
use "sml/analyser/tactic_parse_adapter_token_spans.sml";
use "sml/analyser/tactic_leaf_program_local.sml";
use "sml/analyser/proof_step_plan_adapter_shared.sml";
val local_steps = HolbuildAnalyserProofStepPlanAdapter.steps;
use "sml/analyser/tactic_leaf_program_upstream.sml";
use "sml/analyser/proof_step_plan_adapter_shared.sml";
val upstream_steps = HolbuildAnalyserProofStepPlanAdapter.steps;

fun program steps source = HolbuildProofIr.step_program (hd (steps source));
val mapped = "map_every ACCEPT_TAC [TRUTH]";
val suffices = "`T` suffices_by simp[]";
val local_mapped = program local_steps mapped;
val _ =
  if local_mapped = "(ACCEPT_TAC) (TRUTH)" andalso
     program upstream_steps mapped = local_mapped andalso
     program local_steps suffices = "bossLib.qsuff_tac `T`" andalso
     program upstream_steps suffices = "BasicProvers.suffices_byA (`T`, Tactical.ALL_TAC)"
  then ()
  else raise Fail "unexpected tactic leaf programs";

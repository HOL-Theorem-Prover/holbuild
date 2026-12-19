open HolKernel Parse boolLib bossLib;

val _ = new_theory "GoalDifferences";

Datatype:
  branch = First | Second | Third
End

Definition shared_context_def:
  shared_context = T
End

val _ = temp_add_user_printer ("shared_context", ``shared_context``,
  fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => fn _ =>
    smpp.add_string ("shared_context " ^ CharVector.tabulate (6000, fn _ => #"x")));

fun vary_assumptions (goal as (_, conclusion)) =
  if OS.Process.getEnv "GOAL_PRINT_MODE" = SOME "unshared" andalso
     Term.identical (rand conclusion) ``Second`` then
    POP_ASSUM_LIST (K ALL_TAC) goal
  else ALL_TAC goal;

Theorem difference_failure:
  !branch : branch. shared_context ==> local_context branch ==> result branch
Proof
  gen_tac >> disch_tac >> Cases_on `branch` >> disch_tac >>
  vary_assumptions >> FAIL_TAC "three failed goals"
QED

open HolKernel Parse boolLib bossLib;

val _ = new_theory "BoundedGoal";

Definition diagnostic_goal_def:
  diagnostic_goal = T
End

val mode = valOf (OS.Process.getEnv "GOAL_PRINT_MODE");

(* A small shared document with a 1 GiB layout, beyond the test's child heap. *)
fun large_document 0 = PP.add_string (CharVector.tabulate (4096, fn _ => #"x"))
  | large_document n =
      let val half = large_document (n - 1)
      in PP.block PP.CONSISTENT 0 [half, half] end;

val _ = temp_add_user_printer ("diagnostic_goal", ``diagnostic_goal``,
  fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => fn _ =>
    if mode = "slow" then
      (OS.Process.sleep (Time.fromSeconds 60); smpp.add_string "slow goal")
    else smpp.lift large_document 18);

val marked_split = CONJ_TAC THENL [CONV_TAC (REWR_CONV (GSYM diagnostic_goal_def)), ALL_TAC];
val split_tac = if mode = "second" then REVERSE marked_split else marked_split;

Theorem bounded_failure:
  T /\ T
Proof
  split_tac >> FAIL_TAC "bounded goal failure"
QED

val _ = export_theory ();

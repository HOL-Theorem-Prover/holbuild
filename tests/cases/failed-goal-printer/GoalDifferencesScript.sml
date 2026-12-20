open HolKernel Parse boolLib bossLib;

val _ = new_theory "GoalDifferences";

val mode = OS.Process.getEnv "GOAL_PRINT_MODE";
val timeout_cap =
  case mode of
      SOME "timeout" => SOME 1
    | SOME "comparison-timeout" => SOME 2
    | _ => NONE;
val capped = mode = SOME "capped" orelse Option.isSome timeout_cap;
val flags =
  if Option.isSome (#lookupStruct PolyML.globalNameSpace "HOLFlags") then
    "HOLFlags"
  else "Feedback";
val _ = CompilerSpecific.quietbind ("val assumption_limit = " ^ flags ^ ".current_trace;");
val _ =
  if capped then
    CompilerSpecific.quietbind
      ("val _ = " ^ flags ^ ".set_trace \"Goalstack.howmany_printed_assums\" 2;")
  else ();

Datatype:
  branch = First | Second | Third
End

Definition shared_context_def:
  shared_context (payload : bool) = payload
End

val shared_payload =
  boolSyntax.list_mk_conj
    (List.tabulate (192, fn i => mk_var ("shared_variable_" ^ Int.toString i, Type.bool)));

val _ = temp_add_user_printer ("shared_context", ``shared_context (payload : bool)``,
  fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => fn _ =>
    smpp.add_string ("shared_context " ^ CharVector.tabulate (6000, fn _ => #"x")));

val _ =
  if Option.isSome timeout_cap then
    ignore (temp_add_user_printer ("slow_second", ``Second``,
      fn _ => fn _ => fn _ => fn _ => fn _ => fn _ => fn _ =>
        if SOME (assumption_limit "Goalstack.howmany_printed_assums") = timeout_cap then
          (Thread.setAttributes [Thread.InterruptState Thread.InterruptDefer];
           OS.Process.sleep (Time.fromSeconds 8);
           raise term_pp_types.UserPP_Failed)
        else raise term_pp_types.UserPP_Failed))
  else ();

fun vary_assumptions (goal as (_, conclusion)) =
  if mode = SOME "unshared" andalso
     Term.identical (rand conclusion) ``Second`` then
    POP_ASSUM_LIST (K ALL_TAC) goal
  else ALL_TAC goal;

Theorem difference_failure:
  !branch : branch. shared_context ^shared_payload ==> local_context branch ==> result branch
Proof
  gen_tac >> (if capped then ASSUME_TAC TRUTH else ALL_TAC) >>
  disch_tac >> Cases_on `branch` >> disch_tac >>
  vary_assumptions >> FAIL_TAC "three failed goals"
QED

val _ =
  if Option.isSome timeout_cap andalso assumption_limit "Goalstack.howmany_printed_assums" <> 2 then
    raise Fail "assumption display limit was not restored"
  else ();

Theorem after_difference:
  T
Proof
  FAIL_TAC "after timed goal rendering"
QED

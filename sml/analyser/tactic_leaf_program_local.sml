structure HolbuildTacticLeafProgram : sig
  val bind:
    (string -> int * int -> string) ->
    (string -> (int * int) * (int * int) TacticParse.tac_expr -> string) ->
    string -> ProofStepPlan.leaf_kind -> (int * int) TacticParse.tac_expr -> string
end =
struct

fun bind source_text mapped_program =
  let
    open TacticParse

    fun printed source identity tactic =
      case TacticParse.topSpan tactic of
          SOME span => source_text source span
        | NONE =>
            (case TacticParse.printTacAsSML source tactic of
                 SOME text => "(" ^ text ^ ")"
               | NONE => identity)

    fun leaf_program source ProofStepPlan.TacticLeaf tactic =
          (case HolbuildTacticParseAdapter.view tactic of
               HolbuildTacticParseAdapter.ByNode (quotation, Then []) =>
                 "BasicProvers.byA (" ^ source_text source quotation ^
                 ", Tactical.ALL_TAC)"
             | HolbuildTacticParseAdapter.SufficesByNode (quotation, Then []) =>
                 "bossLib.qsuff_tac " ^ source_text source quotation
             | _ => (case tactic of
               MapEvery (function, [argument]) =>
                 mapped_program source (function, argument)
             | Subgoal quotation =>
                 "BasicProvers.subgoal " ^ source_text source quotation
             | Rename patterns =>
                 "Q.RENAME_TAC " ^ source_text source patterns
             | _ => printed source "Tactical.ALL_TAC" tactic))
      | leaf_program source ProofStepPlan.ListTacticLeaf tactic =
          (case tactic of
               LSelectGoal patterns =>
                 "Q.SELECT_GOAL_LT " ^ source_text source patterns
             | LSelectGoals patterns =>
                 "Q.SELECT_GOALS_LT " ^ source_text source patterns
             | _ => printed source "Tactical.ALL_LT" tactic)
  in
    leaf_program
  end

end

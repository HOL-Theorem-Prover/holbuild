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

    fun leaf_program source kind tactic =
      let
        fun upstream () =
          case TacticLeafSource.leafSource source tactic of
              SOME code => TacticLeafSource.sourceText code
            | NONE =>
                case kind of
                    ProofStepPlan.TacticLeaf => "Tactical.ALL_TAC"
                  | ProofStepPlan.ListTacticLeaf => "Tactical.ALL_LT"
        fun binds_tactic_name (Group (_, _, inner)) = binds_tactic_name inner
          | binds_tactic_name (Subgoal _) = true
          | binds_tactic_name (Rename _) = true
          | binds_tactic_name _ = false
      in
        case tactic of
            (* MapEvery does not retain the operator spelling. Reprinting it as
               MAP_EVERY can pick up a different binding from map_every. *)
            MapEvery (function, [argument]) =>
              mapped_program source (function, argument)
          | Group (_, span, inner) =>
              (* Complete calls can name script-local tactics. *)
              if binds_tactic_name inner then source_text source span else upstream ()
          | _ => upstream ()
      end
  in
    leaf_program
  end

end

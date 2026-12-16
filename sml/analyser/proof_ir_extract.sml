structure HolbuildAnalyserProofIrExtract : sig
  exception Error of string

  type theorem_plan =
    {name : string, tactic_start : int, tactic_end : int, steps : HolbuildProofIr.step list}

  val plan_text: {name : string, tactic_start : int, tactic_end : int, tactic_text : string} -> theorem_plan
end =
struct

exception Error of string

type theorem_plan = {name : string, tactic_start : int, tactic_end : int, steps : HolbuildProofIr.step list}

fun plan_text {name, tactic_start, tactic_end, tactic_text} =
  {name = name, tactic_start = tactic_start, tactic_end = tactic_end,
   steps = HolbuildAnalyserProofStepPlanAdapter.steps tactic_text}
  handle e => raise Error ("proof IR extraction failed for " ^ name ^ ": " ^ General.exnMessage e)

end

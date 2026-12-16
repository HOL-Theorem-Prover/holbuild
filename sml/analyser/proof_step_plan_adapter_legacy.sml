structure HolbuildAnalyserProofStepPlanAdapter : sig
  val steps: string -> HolbuildProofIr.step list
end =
struct

val shared = false
val steps = HolbuildProofIrPlanner.steps

end

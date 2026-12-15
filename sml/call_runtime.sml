structure HolbuildCall : sig
  type goal = {goal : Abbrev.goal, focused : bool}
  type result = {checked : bool, text : string}
  type input = {goals : goal list, statement : Abbrev.goal, arguments : string, emit : result -> unit}

  val cores : unit -> int
  val limits : unit -> string
end =
struct

type goal = {goal : Abbrev.goal, focused : bool}
type result = {checked : bool, text : string}
type input = {goals : goal list, statement : Abbrev.goal, arguments : string, emit : result -> unit}

fun cores () = valOf (Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_CALL_CORES"))
fun limits () = Option.getOpt (OS.Process.getEnv "HOLBUILD_CALL_LIMITS", "")

end

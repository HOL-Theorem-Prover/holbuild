structure HolbuildCall : sig
  type goal = {goal : Abbrev.goal, focused : bool}
  type result = {checked : bool, text : string}
  type input = {goals : goal list, statement : Abbrev.goal, arguments : string, emit : result -> unit}
  type scan_provenance = {assumed : string list, skipped : string list}

  val cores : unit -> int
  val limits : unit -> string
  val scan_provenance : unit -> scan_provenance option
end =
struct

type goal = {goal : Abbrev.goal, focused : bool}
type result = {checked : bool, text : string}
type input = {goals : goal list, statement : Abbrev.goal, arguments : string, emit : result -> unit}
type scan_provenance = {assumed : string list, skipped : string list}

fun cores () = valOf (Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_CALL_CORES"))
fun limits () = Option.getOpt (OS.Process.getEnv "HOLBUILD_CALL_LIMITS", "")

fun scan_provenance () =
  case OS.Process.getEnv "HOLBUILD_CALL_PROVENANCE" of
      NONE => NONE
    | SOME "" => NONE
    | SOME path =>
        let
          val input = TextIO.openIn path
          val text = TextIO.inputAll input before TextIO.closeIn input
            handle e => (TextIO.closeIn input; raise e)
          val lines = String.tokens (fn c => c = #"\n") text
          fun names key =
            List.mapPartial (fn line =>
              if String.isPrefix key line then String.fromString (String.extract (line, size key, NONE))
              else NONE) lines
        in SOME {assumed = names "assumed=", skipped = names "skipped="} end

end

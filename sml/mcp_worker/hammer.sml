(* holyHammer stage 4 for the MCP worker.  The HOL side of holyHammer is
   loaded only when the first hammer request runs, and lives in
   hammer_runtime.sml so that it can refer to the structures `load
   "holyHammer"` defines. *)

structure HolbuildMcpHammer =
struct

type result = {tactic_text : string, lemmas : string list}
type request = {dir : string, goal : Tactic.goal, premises : int, timeout_s : int}

val loaded = ref false
val failed = ref false

fun read_text path =
  let
    val input = TextIO.openIn path
    fun loop acc =
      case TextIO.inputLine input of
          NONE => String.concat (rev acc)
        | SOME line => loop (line :: acc)
  in
    (loop [] before TextIO.closeIn input)
    handle e => (TextIO.closeIn input handle _ => (); raise e)
  end

fun ensure_loaded () =
  if !loaded then true
  else if !failed then false
  else
    let
      val sml_dir = case OS.Process.getEnv "HOLMCP_SML_DIR" of
                        SOME p => p
                      | NONE => "sml"
      val runtime = OS.Path.concat (sml_dir, "mcp_worker/hammer_runtime.sml")
      val source =
        (read_text runtime handle _ => "")
    in
      if source = "" then
        (HolbuildWorker.hammer_error := "cannot read " ^ runtime;
         failed := true; false)
      else
        case HolbuildWorker.compile_source source of
            (true, _) => (loaded := true; true)
          | (false, err) =>
              (HolbuildWorker.hammer_error := err; failed := true; false)
    end

fun run (request as {dir, goal, premises, timeout_s} : request) : result option =
  if not (ensure_loaded ()) then NONE
  else
    case !HolbuildWorker.hammer_runtime of
        NONE => NONE
      | SOME runner =>
          (runner request
           handle Interrupt => raise Interrupt
                | e =>
                    let val m = General.exnMessage e
                        val m = if m = "" then General.exnName e else m
                    in HolbuildWorker.hammer_error := m; NONE end)

val _ = HolbuildWorker.hammer_hook := SOME run

end

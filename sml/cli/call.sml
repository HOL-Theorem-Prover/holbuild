structure HolbuildCliCall : sig
  val run : ((unit -> unit) -> HolbuildToolchain.t) -> string list -> unit
end =
struct

exception Error = HolbuildCliOptions.Error

fun output_name path =
  let
    val {dir, file} = OS.Path.splitDirFile path
    val parent = OS.FileSys.fullPath (if dir = "" then "." else dir)
  in OS.Path.concat (parent, file) end
  handle OS.SysErr _ => OS.Path.mkAbsolute {path = path, relativeTo = OS.FileSys.getDir ()}

fun aliases (first, second) =
  output_name first = output_name second orelse
  (OS.FileSys.compare (OS.FileSys.fileId first, OS.FileSys.fileId second) = EQUAL
   handle OS.SysErr _ => false)

fun run toolchain args =
  let
    val (request_path, results_path) =
      case args of
          ["--request", request, "--results", results] => (request, results)
        | _ => raise Error "usage: holbuild call --request FILE --results FILE"
    val destination = HolbuildCommandSummary.destination
    val override = !destination
    val record_path = Option.getOpt (override, results_path ^ ".command.json")
    val _ = destination := NONE
    fun check_destination () =
      if aliases (results_path, record_path)
      then raise Error "the call command record must have a different path from the results"
      else ()
    val _ = check_destination ()
    val request =
      (HolbuildCallRequest.parse (HolbuildFileUtil.read_regular_text request_path)
       handle HolbuildCallRequest.Error msg => raise Error msg)
      handle e => (destination := override; raise e)
    val _ = HolbuildCommandSummary.command_kind := SOME "call"
    fun resolve_toolchain check_running =
      toolchain check_running handle Error msg => raise HolbuildBuildExecBase.Error msg
    fun finish_record () = (check_destination (); destination := SOME record_path)
    val ending =
      (HolbuildCallWorker.run resolve_toolchain request results_path
       handle e => (finish_record (); raise e))
      before finish_record ()
  in
    case ending of
        HolbuildCallWorker.Completed => ()
      | ending => raise Error ("call " ^ HolbuildCallWorker.ending_text ending)
  end

end

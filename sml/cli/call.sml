structure HolbuildCliCall : sig
  val run : ((unit -> unit) -> HolbuildToolchain.t) -> string list -> unit
end =
struct

exception Error = HolbuildCliOptions.Error

fun run toolchain args =
  let
    val (request_path, results_path) =
      case args of
          ["--request", request, "--results", results] => (request, results)
        | _ => raise Error "usage: holbuild call --request FILE --results FILE"
    val request =
      HolbuildCallRequest.parse (HolbuildFileUtil.read_regular_text request_path)
      handle HolbuildCallRequest.Error msg => raise Error msg
    val _ = HolbuildCommandSummary.command_kind := SOME "call"
    val _ =
      if isSome (!HolbuildCommandSummary.destination) then ()
      else HolbuildCommandSummary.destination := SOME (results_path ^ ".command.json")
    fun resolve_toolchain check_running =
      toolchain check_running handle Error msg => raise HolbuildBuildExecBase.Error msg
  in
    case HolbuildCallWorker.run resolve_toolchain request results_path of
        HolbuildCallWorker.Completed => ()
      | ending => raise Error ("call " ^ HolbuildCallWorker.ending_text ending)
  end

end

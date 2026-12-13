structure HolbuildCliCall : sig
  val run : HolbuildToolchain.t -> string list -> unit
end =
struct

exception Error = HolbuildCliOptions.Error

fun run tc args =
  let
    val (request_path, results_path) =
      case args of
          ["--request", request, "--results", results] => (request, results)
        | _ => raise Error "usage: holbuild call --request FILE --results FILE"
    val request =
      HolbuildCallRequest.parse (HolbuildBuildExecBase.read_text request_path)
      handle HolbuildCallRequest.Error msg => raise Error msg
    val _ = HolbuildCommandSummary.command_kind := SOME "call"
    val _ =
      if isSome (!HolbuildCommandSummary.destination) then ()
      else HolbuildCommandSummary.destination := SOME (results_path ^ ".command.json")
  in
    case HolbuildCallWorker.run tc request results_path of
        HolbuildCallWorker.Completed => ()
      | ending => raise Error ("call " ^ HolbuildCallWorker.ending_text ending)
  end

end

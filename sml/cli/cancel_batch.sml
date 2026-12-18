structure HolbuildCliCancelBatch : sig
  exception RequestFailed of string
  val run : string list -> unit
end =
struct

exception RequestFailed of string

fun run args =
  let
    open HolbuildRemoteExec
    val (url, operands) = HolbuildCliOptions.split_value "--remote-exec"
      "--remote-exec requires URL" SOME NONE args
    val batch_id =
      case operands of
          [id] =>
            if size id > 0 andalso CharVector.all (fn c => Char.isAlphaNum c orelse c = #"-" orelse c = #"_") id
            then id else raise HolbuildCliOptions.Error "cancel-batch requires a valid BATCH-ID"
        | _ => raise HolbuildCliOptions.Error "cancel-batch takes one BATCH-ID"
    val base =
      case url of
          SOME value => value
        | NONE => raise RequestFailed "cancel-batch requires --remote-exec URL"
    fun report text = HolbuildStatus.message_stdout ("holbuild: " ^ text ^ "\n")
  in
    case cancel_batch base batch_id of
        BatchCancelled => report ("cancelled remote batch " ^ batch_id)
      | BatchEnded state => report ("remote batch " ^ batch_id ^ " already ended (" ^ state ^ ")")
      | UnknownBatch => report ("unknown remote batch " ^ batch_id)
      | CancelFailed reason => raise RequestFailed reason
  end

end

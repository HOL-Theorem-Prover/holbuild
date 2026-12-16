structure HolbuildCliCall : sig
  val run : ((unit -> unit) -> HolbuildToolchain.t) -> string option -> string list -> unit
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

fun append_timing path entries =
  let
    val flags = Posix.FileSys.O.flags [Posix.FileSys.O.append, Posix.FileSys.O.nonblock]
    fun open_file () =
      Posix.FileSys.createf (path, Posix.FileSys.O_WRONLY, flags, HolbuildFileLock.lock_mode ())
    fun append fd bytes =
      if Word8VectorSlice.isEmpty bytes then ()
      else
        let val written = Posix.IO.writeVec (fd, bytes)
        in if written > 0 then append fd (Word8VectorSlice.subslice (bytes, written, NONE)) else () end
    val bytes = Word8VectorSlice.full (Byte.stringToBytes (String.concat entries))
  in
    ignore (HolbuildFileLock.with_regular_exclusive {path = path, open_file = open_file}
      (fn fd => append fd bytes))
  end
  handle OS.SysErr _ => ()

fun run toolchain override args =
  let
    val (request_path, results_path) =
      case args of
          ["--request", request, "--results", results] => (request, results)
        | _ => raise Error "usage: holbuild call --request FILE --results FILE"
    val destination = HolbuildCommandSummary.destination
    val record_path = Option.getOpt (override, results_path ^ ".command.json")
    fun aliases_call_file path = aliases (request_path, path) orelse aliases (results_path, path)
    fun check_destination () =
      if aliases_call_file record_path
      then raise Error "the call command record must be separate from the request and results"
      else ()
    fun check_timing path =
      if aliases_call_file path orelse aliases (record_path, path)
      then raise Error "the call timing log must be separate from the request, results, and command record"
      else
        (if Posix.FileSys.ST.isReg (Posix.FileSys.stat path) then ()
         else raise Error "the call timing log must be a regular file")
        handle e as OS.SysErr (_, SOME code) => if code = Posix.Error.noent then () else raise e
    fun check_outputs () =
      if aliases (request_path, results_path)
      then raise Error "the call request and results must be separate files"
      else (check_destination (); Option.app check_timing (HolbuildToolchain.timing_log_path ()))
    val _ = check_outputs ()
    val _ = HolbuildCommandSummary.command_kind := SOME "call"
    val request =
      (HolbuildCallRequest.parse (HolbuildFileUtil.read_regular_text request_path)
       handle HolbuildCallRequest.Error msg => raise Error msg)
      handle e => (destination := override; raise e)
    fun resolve_toolchain check_running =
      toolchain check_running handle Error msg => raise HolbuildBuildExecBase.Error msg
    fun finish_record () = (check_destination (); destination := SOME record_path)
    val timing_entries = ref ([] : string list)
    val _ = HolbuildToolchain.set_timing_writer (fn (_, entry) => timing_entries := entry :: !timing_entries)
    fun flush_timing () =
      case rev (!timing_entries) of
          [] => ()
        | entries => Option.app (fn path => append_timing path entries) (HolbuildToolchain.timing_log_path ())
    fun execute () =
      ((HolbuildCallWorker.run resolve_toolchain request {path = results_path, check = check_outputs}
        handle e => (flush_timing (); raise e))
       before flush_timing ())
    val ending =
      (execute ()
       handle HolbuildCallResults.ResultsBusy => raise Error ("call results are already in use: " ^ results_path)
            | e => (finish_record (); raise e))
      before finish_record ()
  in
    case ending of
        HolbuildCallWorker.Completed => ()
      | ending => raise Error ("call " ^ HolbuildCallWorker.ending_text ending)
  end

end

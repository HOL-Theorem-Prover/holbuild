structure HolbuildCliCall : sig
  val selects : string list -> bool
  (* Runs the request in a file, with the results on a descriptor. The runner
     can send the phases itself, before work that the caller needn't wait for. *)
  val run_to_descriptor : ((unit -> unit) -> HolbuildCallRequest.t -> HolbuildCallResults.results -> HolbuildCallWorker.ending) ->
    string option -> string -> int -> HolbuildCallWorker.ending
  val run : bool -> ((unit -> unit) -> HolbuildToolchain.t) -> string option -> string list -> unit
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

fun aliases_any files path = List.exists (fn file => aliases (file, path)) files

fun check_record files path =
  if aliases_any files path
  then raise Error "the call command record must be separate from the call inputs and results"
  else ()

fun check_timing files path =
  if aliases_any files path
  then raise Error "the call timing log must be separate from the call inputs, results, and command record"
  else
    (if Posix.FileSys.ST.isReg (Posix.FileSys.stat path) then ()
     else raise Error "the call timing log must be a regular file")
    handle e as OS.SysErr (_, SOME code) => if code = Posix.Error.noent then () else raise e

fun optional file = Option.getOpt (Option.map (fn path => [path]) file, [])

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

val selects = List.exists (fn arg => arg = "--request" orelse String.isPrefix "--request=" arg)

fun read_request path =
  let val body = HolbuildFileUtil.read_regular_text path
  in (body, HolbuildCallRequest.parse body) end
  handle HolbuildCallRequest.Error msg => raise Error msg

fun require_completed HolbuildCallWorker.Completed = ()
  | require_completed ending = raise Error ("call " ^ HolbuildCallWorker.ending_text ending)

fun run_to_descriptor run_local override request_path fd =
  let
    val _ = if fd < 3 then raise Error "--results-fd must not be a standard stream"
            else HolbuildMachineOutput.output_fd "--results-fd" fd
    val results_fd = Posix.FileSys.wordToFD (SysWord.fromInt fd)
    val _ = Posix.IO.setfd (results_fd, Posix.IO.FD.cloexec)
    val _ = Signal.signal (Posix.Signal.pipe, Signal.SIG_IGN)
    val _ = Option.app (check_record [request_path]) override
    val _ = Option.app (check_timing (request_path :: optional override)) (HolbuildToolchain.timing_log_path ())
    val _ = HolbuildCommandSummary.command_kind := SOME "call"
    val _ = HolbuildCommandSummary.destination := override
    val results = HolbuildCallResults.descriptor results_fd
    val sent = ref false
    fun send_phases () =
      if !sent then ()
      else (sent := true; HolbuildCallResults.write results "phases" (HolbuildCommandSummary.phases ()))
  in run_local send_phases (#2 (read_request request_path)) results before send_phases () end

fun run_to_file run_local override request_path results_path {url, build_record} =
  let
    val destination = HolbuildCommandSummary.destination
    val record_path = Option.getOpt (override, results_path ^ ".command.json")
    val config_path = ref NONE
    fun inputs () = request_path :: optional build_record @ optional (!config_path)
    fun check_destination () = check_record (results_path :: inputs ()) record_path
    fun check_outputs () =
      if aliases_any (inputs ()) results_path
      then raise Error "the call inputs and results must be separate files"
      else
        (check_destination ();
         Option.app (check_timing (record_path :: results_path :: inputs ())) (HolbuildToolchain.timing_log_path ()))
    val _ = check_outputs ()
    val remote = HolbuildRemoteCall.configure (fn path => (config_path := SOME path; check_outputs ()))
      {url = url, build_record = build_record}
    val _ = HolbuildCommandSummary.command_kind := SOME "call"
    val (body, request) =
      read_request request_path handle e => (destination := override; raise e)
    fun finish_record () = (check_destination (); destination := SOME record_path)
    val timing_entries = ref ([] : string list)
    val _ = HolbuildToolchain.set_timing_writer (fn (_, entry) => timing_entries := entry :: !timing_entries)
    fun flush_timing () =
      case rev (!timing_entries) of
          [] => ()
        | entries => Option.app (fn path => append_timing path entries) (HolbuildToolchain.timing_log_path ())
    fun execute () =
      let val output = {path = results_path, check = check_outputs}
      in
        ((case remote of
              NONE => HolbuildCallResults.with_file output (run_local request)
            | SOME remote => HolbuildRemoteCall.run remote body request output)
         handle e => (flush_timing (); raise e))
        before flush_timing ()
      end
    val ending =
      (execute ()
       handle HolbuildCallResults.ResultsBusy => raise Error ("call results are already in use: " ^ results_path)
            | e => (finish_record (); raise e))
      before finish_record ()
  in require_completed ending end

fun run names_toolchain toolchain override args =
  let
    val url = ref NONE
    val build_record = ref NONE
    val request_file = ref NONE
    val results_file = ref NONE
    val results_fd = ref NONE
    val session_checkpoints = ref NONE
    val tracing = ref false
    fun read name target = HolbuildCliOptions.read_operand (name ^ " requires a value")
      (fn text => if isSome (!target) then raise Error ("duplicate " ^ name) else target := SOME text)
    fun option () (name, _, _) =
      case name of
          "--request" => read name request_file
        | "--results" => read name results_file
        | "--results-fd" => read name results_fd
        | "--session-checkpoints" => read name session_checkpoints
        | "--remote-exec" => read name url
        | "--build-record" => read name build_record
        | _ => HolbuildCliOptions.Keep ()
    val (_, rest) =
      HolbuildCliOptions.split_options option () (HolbuildCliOptions.split_switches [("--trknl", tracing)] args)
    val _ =
      if (isSome (!url) orelse isSome (!build_record)) andalso
         (isSome (!results_fd) orelse isSome (!session_checkpoints) orelse names_toolchain orelse !tracing)
      then raise Error "--results-fd, --session-checkpoints, --holdir and --trknl are only for local calls"
      else ()
    fun resolve_toolchain check_running =
      toolchain check_running handle Error msg => raise HolbuildBuildExecBase.Error msg
    fun run_local request results =
      let fun call () = HolbuildCallWorker.run resolve_toolchain request results
      in
        case !session_checkpoints of
            NONE => call ()
          | SOME path =>
              HolbuildBuildExecBase.with_session_checkpoints (HolbuildProject.absolute_from_cwd path) call
      end
  in
    case (!request_file, !results_file, !results_fd, rest) of
        (SOME request, SOME results, NONE, []) =>
          run_to_file run_local override request results {url = !url, build_record = !build_record}
      | (SOME request, NONE, SOME fd, []) =>
          require_completed
            (run_to_descriptor (fn _ => run_local) override request (HolbuildMachineOutput.parse_fd "--results-fd" fd))
      | _ => raise Error "usage: holbuild call --request FILE (--results FILE | --results-fd N) [--session-checkpoints DIR] [--trknl] [--remote-exec URL] [--build-record FILE]"
  end

end

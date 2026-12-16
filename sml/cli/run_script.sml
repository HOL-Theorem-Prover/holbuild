structure HolbuildCliRunScript : sig
  val run : bool ref -> string option -> int option -> int option -> string option -> string list -> unit
end =
struct

structure Base = HolbuildBuildExecBase
structure Client = HolbuildBuildExecRemoteClient
structure Runner = HolbuildBuildExecWorkerRun
structure Inputs = HolbuildBuildExecWorkerInputs
structure Wire = HolbuildMachineOutput
structure Options = HolbuildCliOptions
structure Cache = HolbuildCache
structure Path = OS.Path
structure IOPosix = Posix.IO
exception Error = Options.Error
exception Cancelled

fun required flag value =
  case value of SOME x => x | NONE => raise Error ("run-script requires " ^ flag)

fun timeout text =
  (case Int.fromString text of
       SOME seconds => if seconds > 0 andalso HolbuildVersion.all_digits text then seconds
                       else raise Error "--timeout requires a positive integer"
     | NONE => raise Error "--timeout requires a positive integer")
  handle Overflow => raise Error "--timeout is too large"

fun parse args =
  let
    val context = ref NONE
    val script = ref NONE
    val supports = ref []
    val loads = ref []
    val stages = ref []
    val outputs = ref []
    val streams = ref false
    val timeout_s = ref NONE
    val held = ref NONE
    val fetch_only = ref false
    val probe = ref NONE
    fun argument () (flag, value, raw) =
      let
        fun read f = Options.read_operand (flag ^ " requires a value") f
        fun one r f = read (fn text => if isSome (!r) then raise Error ("duplicate " ^ flag)
                                        else r := SOME (f text))
        fun repeat r = read (fn text => r := text :: !r)
      in
        case (flag, value) of
            ("--context", _) => one context (fn x => x)
          | ("--script", _) => one script (fn x => x)
          | ("--support", _) => repeat supports
          | ("--load", _) => repeat loads
          | ("--stage", _) => repeat stages
          | ("--output", _) => repeat outputs
          | ("--streams", NONE) => Options.set_flag streams
          | ("--timeout", _) => one timeout_s timeout
          | ("--held", _) => one held (fn x => x)
          | ("--fetch-only", NONE) => Options.set_flag fetch_only
          | ("--probe-point", _) => one probe HolbuildCallRequest.probe_point
          | _ => raise Error ("unknown run-script argument: " ^ raw)
      end
    val _ = Options.split_options argument () args
    val _ = if !streams andalso (!fetch_only orelse isSome (!held))
            then raise Error "run-script --streams takes neither --fetch-only nor --held" else ()
    val context = required "--context" (!context)
    val _ = if context = "hol:*" orelse context = "HOL:*"
            then raise Error "run-script requires a single context" else ()
    val context = if String.isPrefix "HOL:" context then "hol" ^ String.extract (context, 3, NONE) else context
    val script = required "--script" (!script)
    val held =
      case !held of
          NONE => []
        | SOME file => String.tokens Char.isSpace (Base.read_text file)
                       handle IO.Io _ => raise Error ("could not read --held " ^ file)
  in
    {request = {targets = [context], script = script, supports = rev (!supports), loads = rev (!loads),
                stages = rev (!stages), outputs = rev (!outputs), timeout = !timeout_s, closure = false,
                streams = !streams}, held = held, fetch_only = !fetch_only, probe = !probe}
  end
  handle HolbuildCallRequest.Error msg => raise Error msg

datatype control = Ready of string * bool | Cancel

(* These control records contain only identifiers and a boolean. *)
fun control_line line =
  let
    fun invalid () = raise Error "expected run_ready or cancel on --control-fd"
    fun skip s = Substring.dropl Char.isSpace s
    fun take c s =
      case Substring.getc (skip s) of SOME (x, tail) => if x = c then tail else invalid ()
                                    | NONE => invalid ()
    fun at c s = not (Substring.isEmpty (skip s)) andalso Substring.sub (skip s, 0) = c
    fun quoted s =
      let val (value, rest) = Substring.splitl (fn c => c <> #"\"") (take #"\"" s)
      in (Substring.string value, take #"\"" rest) end
    fun fields acc s =
      let
        val (name, rest) = quoted s
        val rest = skip (take #":" rest)
        val (value, tail) =
          if at #"\"" rest then let val (text, tail) = quoted rest in ((true, text), tail) end
          else let val (text, tail) = Substring.splitl Char.isAlpha rest
               in ((false, Substring.string text), tail) end
        val _ = if isSome (Binarymap.peek (acc, name)) then invalid () else ()
        val acc = Binarymap.insert (acc, name, value)
      in
        if at #"," tail then fields acc (take #"," tail)
        else if Substring.isEmpty (skip (take #"}" tail)) then Binarymap.listItems acc else invalid ()
      end
  in
    case fields (Binarymap.mkDict String.compare) (take #"{" (Substring.full line)) of
        [("type", (true, "cancel"))] => Cancel
      | [("found", (false, found)), ("key", (true, key)), ("type", (true, "run_ready"))] =>
          if not (HolbuildHash.valid_sha256 key) then invalid ()
          else if found = "true" then Ready (key, true)
          else if found = "false" then Ready (key, false)
          else invalid ()
      | _ => invalid ()
  end

fun open_control event_fd fd =
  let
    val original = Posix.FileSys.wordToFD (SysWord.fromInt fd)
    val _ = if fd = event_fd orelse fd = 1 orelse fd = 2 orelse
               #2 (IOPosix.getfl original) = Posix.FileSys.O_WRONLY
            then raise Error "--control-fd must be readable and distinct from the output descriptors" else ()
    val control =
      if fd <> 0 then original
      else
        let
          val input = IOPosix.dup original
          val empty = Posix.FileSys.openf ("/dev/null", Posix.FileSys.O_RDONLY, Posix.FileSys.O.flags [])
        in
          IOPosix.dup2 {old = empty, new = original};
          IOPosix.close empty;
          input
        end
    val _ = IOPosix.setfd (control, IOPosix.FD.cloexec)
  in
    TextIO.mkInstream (TextIO.StreamIO.mkInstream
      (IOPosix.mkTextReader {fd = control, name = "run control", initBlkMode = true}, ""))
  end
  handle OS.SysErr _ => raise Error "--control-fd is not open"

fun with_control input key run =
  case input of
      NONE => run NONE
    | SOME stream =>
        let
          val found =
            case Option.map control_line (TextIO.inputLine stream) of
                SOME (Ready (reply_key, found)) =>
                  if reply_key = key then found else raise Error "run_ready key does not match run_need"
              | SOME Cancel => raise Cancelled
              | NONE => raise IO.Io {name = "run control", function = "run_ready", cause = Fail "closed before run_ready"}
          fun watch () =
            (case Option.map control_line (TextIO.inputLine stream) of
                NONE => ()
              | SOME _ => HolbuildProcessGroup.cleanup_active_children ())
            handle IO.Io _ => () | Error _ => HolbuildProcessGroup.cleanup_active_children ()
          val _ = Thread.fork (watch, [])
        in
          run (SOME found)
        end

fun run_files check emit token input fetch_only held probe tc project planned request =
  let
    val cache = Cache.cache_root ()
    fun missing plan key nodes =
      case plan of
          NONE => []
        | SOME {options, plan, ...} =>
            List.filter (fn node =>
              not (HolbuildBuildExecLocalBuild.local_entry_satisfies options project plan node (key node))) nodes
    val probe_key = Option.map (fn {family, reference, ...} => family ^ "@" ^ reference) probe
    val {runs, hash_file, ...} = Client.prepare_runs tc project planned missing probe_key request
    val {run, prepare} =
      case runs of [single] => single | _ => raise Error "run-script requires a single context"
    val {name, run_key, ...} = run
    val outputs = #outputs (request : Client.run_request)
    val streams = #streams request
    val dir = Path.concat (Base.project_artifact_root project, ".holbuild/run-output")
    val output_path = Client.run_output_dir dir name
    fun event kind fields = emit (Wire.object (Wire.field "type" (Wire.string kind) :: fields))
    val _ = event "run_need" [Wire.field "key" (Wire.string run_key)]
    fun finish (status, code) =
      (event "run_status" [Wire.field "name" (Wire.string name), Wire.field "run_key" (Wire.string run_key),
                           Wire.field "status" (Wire.string status)];
       code)
    fun publish (spec : Runner.run_spec) files =
      let
        fun output (name, path) =
          let val hash = HolbuildHash.file_sha256 path
          in
            check ();
            case Cache.publish_blob cache {hash = hash, src = path} of
                HolbuildCacheBackend.Conflict msg => raise Inputs.action_failed Inputs.PublishFailure msg
              | _ => (name, hash)
          end
        val text = HolbuildTheoryCacheManifest.run_manifest_text
          {input_key = run_key, parent = Option.map #key (#context_theory spec), outputs = map output files}
      in
        check ();
        case Cache.put_action cache HolbuildCacheBackend.PutIfAbsentOrSame {key = run_key, text = text} of
            HolbuildCacheBackend.Conflict msg => raise Inputs.action_failed Inputs.PublishFailure msg
          | _ => ()
      end
    fun execute output_dir =
      let
        val {text, files} = #spec (prepare ()) ()
        val spec = Runner.parse_run_spec text
        val _ = Runner.verify_run_spec spec
        val sources = List.foldl (fn (src, index) => Binarymap.insert (index, hash_file src, src))
                                 (Binarymap.mkDict String.compare) files
        fun fetch {hash, dst} =
          (check ();
           case Binarymap.peek (sources, hash) of
               NONE => raise Inputs.action_failed (Inputs.InputMissing ["blob " ^ hash]) ("run input changed: " ^ dst)
             | SOME source =>
                 (Base.ensure_parent dst;
                  if HolbuildFileUtil.checked_regular_sha256 check {source = source, copy_to = SOME dst} = hash then ()
                  else raise Inputs.action_failed (Inputs.InputMissing ["blob " ^ hash]) ("run input changed: " ^ source)))
        val root = HolbuildTempPath.temporary "run-script"
        val _ = OS.FileSys.mkDir root
        fun cleanup () = Base.remove_tree root
        val log = Path.concat (root, "run.log")
        val wrote_streams = ref false
        fun on_streams status {stdout, stderr} =
          (Base.copy_binary stdout (Path.concat (output_dir, "STDOUT"));
           Base.copy_binary stderr (Path.concat (output_dir, "STDERR"));
           Base.write_text (Path.concat (output_dir, "STATUS")) (Client.stream_status_text status ^ "\n");
           wrote_streams := true)
        fun on_outputs files =
          (publish spec files;
           List.app (fn (name, path) => Base.link_or_copy_file path (Path.concat (output_dir, name))) files)
        fun launch chain =
          Runner.execute_run (fn f => f ()) check (Inputs.hydrate_local_run fetch) root tc spec log
            {output_dir = Base.in_root root ".holbuild/run-output", chain = chain, token = SOME token,
             record_usage = fn _ => (), on_streams = on_streams, on_outputs = on_outputs}
        fun start () =
          ((case probe of
                NONE => launch []
              | SOME point => (HolbuildSavedPoint.wait check point;
                               HolbuildSavedPoint.with_state check NONE point (fn {chain, ...} => launch chain)));
           SOME ("done", 0))
          handle e as Inputs.ActionFailed (failure, _) =>
            if !wrote_streams then SOME ("failed", Inputs.failure_exit_code failure) else raise e
      in
        (start () before cleanup ()) handle e => (cleanup (); raise e)
      end
    fun run_after found =
      if List.exists (fn key => key = run_key) held then ("held", 0)
      else
        let
          fun use_cache files =
            if fetch_only then List.all (Cache.verify_blob cache o #2) files
            else isSome (Client.with_run_outputs dir run (fn tmp =>
              if List.all (fn (file, hash) => Cache.fetch_blob cache {hash = hash, dst = Path.concat (tmp, file)} =
                                             HolbuildCacheBackend.Hit) files
              then (check (); SOME ()) else NONE))
          fun perform () =
            if streams then (Base.remove_tree output_path; valOf (Client.with_run_outputs dir run execute))
            else
              let val entry = Client.run_entry (Cache.get_action cache) run_key outputs
              in
                if Option.getOpt (Option.map (use_cache o #2) entry, false) then ("cached", 0)
                else if fetch_only then ("missing", 0)
                else if found = SOME true then
                  raise Inputs.action_failed (Inputs.InputMissing ["run " ^ run_key])
                    "run_ready reported a hit without readable cached outputs"
                else valOf (Client.with_run_outputs dir run execute)
              end
        in
          if fetch_only then perform ()
          else HolbuildFileLock.with_exclusive_path_wait_checked check {path = output_path ^ ".lock"}
                 (fn () => (check (); perform ()))
        end
    fun failure (message, code) =
      (HolbuildStatus.message_stderr ("holbuild: " ^ message ^ "\n"); ("failed", code))
    val result =
      with_control input run_key (fn found => (check (); run_after found))
      handle e as Wire.EventOutput _ => raise e
           | Error msg => failure (msg, 4)
           | Cancelled => failure ("run cancelled", 3)
           | Thread.Interrupt => failure ("run cancelled", 3)
           | Inputs.ActionFailed (kind, msg) => failure (msg, Inputs.failure_exit_code kind)
           | HolbuildSavedPoint.Unavailable msg => failure (msg, 3)
           | e => failure (HolbuildBuildExecScheduling.build_error_message e, 3)
  in
    finish result
  end

fun run interrupted holdir maxheap jobs cache_dir args =
  let
    val _ = HolbuildOffline.enable ()
    fun scan flag = Options.split_value flag (flag ^ " requires a descriptor") (SOME o Wire.parse_fd flag) NONE
    val (event_fd, args) = scan "--event-fd" args
    val event_fd = required "--event-fd" event_fd
    val _ = Wire.event_fd event_fd
    val (control_fd, args) = scan "--control-fd" args
    val input = Option.map (open_control event_fd) control_fd
    fun diagnose msg code = (HolbuildStatus.message_stderr ("holbuild: " ^ msg ^ "\n"); code)
    val code =
      (Wire.with_events event_fd (fn emit =>
        HolbuildProcessGroup.with_cancellation_token (fn token =>
          let
            val _ = ignore (required "--cache-dir" cache_dir)
            val {request, held, fetch_only, probe} = parse args
            val tc = HolbuildCliMachinePlan.toolchain NONE holdir maxheap []
            val request = Client.run_request (#holdir tc) request
            val flags = HolbuildCliBuildOptions.split_flags
              ("--skip-proof-steps" :: Client.run_planning_targets (#selection request))
            val result = ref 3
            fun check () =
              if !interrupted then raise Cancelled else HolbuildProcessGroup.require_uncancelled token
            fun execute project planned =
              result := run_files check emit token input fetch_only held probe tc project planned request
          in
            HolbuildCliBuild.run_with_stages (HolbuildCliBuild.UseRunPlan execute) tc jobs request flags;
            !result
          end
          handle e as Wire.EventOutput _ => raise e
               | Error msg => diagnose msg 4
               | Base.Error msg => diagnose msg 4
               | HolbuildBuildPlan.UnknownTarget target =>
                   diagnose (HolbuildBuildPlan.unknown_target_message target) 4
               | e => diagnose (HolbuildBuildExecScheduling.build_error_message e) 3))
       handle Wire.EventOutput e => diagnose ("event stream: " ^ General.exnMessage e) 3)
  in
    HolbuildCommandSummary.exit_code := code;
    OS.Process.exit (RunCall.unsafeCast code)
  end
  handle Error msg => HolbuildCliRunTheory.reject msg

end

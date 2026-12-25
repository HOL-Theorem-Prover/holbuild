structure HolbuildCliRunScript : sig
  val run : bool ref -> string option -> int option -> int option -> string option -> string list -> unit
end =
struct

structure Base = HolbuildBuildExecBase
structure Client = HolbuildBuildExecRemoteClient
structure Inputs = HolbuildBuildExecWorkerInputs
structure Wire = HolbuildMachineOutput
structure Options = HolbuildCliOptions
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
    val inputs = ref []
    val toolchain_exact = ref NONE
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
        fun many r f = read (fn text => r := f text :: !r)
        fun repeat r = many r (fn x => x)
      in
        case (flag, value) of
            ("--context", _) => one context (fn x => x)
          | ("--script", _) => one script (fn x => x)
          | ("--support", _) => repeat supports
          | ("--load", _) => repeat loads
          | ("--stage", _) => repeat stages
          | ("--output", _) => repeat outputs
          | ("--input", _) => many inputs HolbuildRunInputs.parse
          | ("--toolchain-exact", _) => one toolchain_exact (Options.lowercase_sha256 flag)
          | ("--streams", NONE) => Options.set_flag streams
          | ("--timeout", _) => one timeout_s timeout
          | ("--held", _) => one held (fn x => x)
          | ("--fetch-only", NONE) => Options.set_flag fetch_only
          | ("--generated-inputs", NONE) => (HolbuildSourceIndex.take_generated_inputs (); Options.Consume ())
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
                streams = !streams, inputs = rev (!inputs), toolchain_exact = !toolchain_exact},
     held = held, fetch_only = !fetch_only, probe = !probe}
  end
  handle HolbuildCallRequest.Error msg => raise Error msg
       | HolbuildRunInputs.Error msg => raise Error msg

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
    val probe_key = Option.map (fn {family, reference, ...} => family ^ "@" ^ reference) probe
    val {runs, hash_file} = HolbuildLocalRun.prepare tc project planned probe_key request
    val {run, prepare} =
      case runs of [single] => single | _ => raise Error "run-script requires a single context"
    val {name, run_key, ...} = run
    val dir = Path.concat (Base.project_artifact_root project, ".holbuild/run-output")
    fun event kind fields = emit (Wire.object (Wire.field "type" (Wire.string kind) :: fields))
    val _ = event "run_need" [Wire.field "key" (Wire.string run_key), Wire.field "name" (Wire.string name)]
    (* Cancelling kills the child, which reads as an internal failure. *)
    fun known_cause (SOME Inputs.InternalFailure) =
          ((check (); SOME Inputs.InternalFailure) handle Cancelled => NONE | Thread.Interrupt => NONE)
      | known_cause cause = cause
    fun finish (status, cause, code) =
      (event "run_status" ([Wire.field "name" (Wire.string name), Wire.field "run_key" (Wire.string run_key),
                            Wire.field "status" (Wire.string status)] @
                           HolbuildStatus.json_optional_string_field "failure"
                             (Option.map Inputs.failure_name (known_cause cause)));
       code)
    fun run_after found =
      let
        fun with_chain launch =
          case probe of
              NONE => launch []
            | SOME point => (HolbuildSavedPoint.wait check point;
                             HolbuildSavedPoint.with_state check NONE point (fn {chain, ...} => launch chain))
        val (status, failed) = HolbuildLocalRun.run check (SOME token) with_chain tc request
          {dir = dir, held = held, fetch_only = fetch_only, write_fetched = false,
           expect_hit = found = SOME true, report_log = false}
          hash_file run (fn () => #spec (prepare ()) ())
      in
        (status, failed, case failed of NONE => 0 | SOME cause => Inputs.failure_exit_code cause)
      end
    fun failed cause (message, code) =
      (HolbuildStatus.message_stderr ("holbuild: " ^ message ^ "\n"); ("failed", cause, code))
    val failure = failed NONE
    val result =
      with_control input run_key (fn found => (check (); run_after found))
      handle e as Wire.EventOutput _ => raise e
           | Error msg => failure (msg, 4)
           | HolbuildGenerators.Forbidden msg => failure (msg, 4)
           | Cancelled => failure ("run cancelled", 3)
           | Thread.Interrupt => failure ("run cancelled", 3)
           | Inputs.ActionFailed (kind, msg) => failed (SOME kind) (msg, Inputs.failure_exit_code kind)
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
    val _ = Wire.output_fd "--event-fd" event_fd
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
               | HolbuildGenerators.Forbidden msg => diagnose msg 4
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

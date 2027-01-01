structure HolbuildCallWorker : sig
  (* What a staged run without its dependency files lacked. *)
  datatype fallback = Cone | State | Replay
  datatype ending = Completed | Cancelled | Interrupted | Limit | MemoryRefused | Unavailable of string | Failed of string | Stale | Refused of string
                  | Fallback of fallback * string
  exception Ended of ending
  (* How a state saved before a declaration is reported. With [terminal], the status goes first. *)
  type before_bridge = {terminal : (Time.time option -> string -> bool) option, saved : Time.time option -> string -> bool}
  type fleet =
    {remote : HolbuildRemoteCache.t, attempt : string, checkout : string option, lost : unit -> bool,
     admit : {scratch : string, module_stores : string list} -> bool,
     emit : string -> string -> unit, before_bridge : before_bridge option}
  val ending_text : ending -> string
  val run : ((unit -> unit) -> HolbuildToolchain.t) -> HolbuildCallRequest.t -> HolbuildCallResults.results -> ending
  (* What the replaying HOL has at a requested place, before the solver starts. *)
  type arrival = {log : string, parents : (string * string) list}
  (* Replays in a stage that the caller prepares. [refusal] says why a place
     can't be used. With [fallback], that, or HOL failing, ends as Fallback
     before the first requested place, and as Failed after it. [answered] runs
     once the status is out, before a state is saved for later calls. *)
  val run_replay : {fallback : bool, answered : unit -> unit} ->
    ((unit -> unit) -> HolbuildCallRequest.replay ->
     (HolbuildToolchain.t -> (arrival -> (fallback * string) option) -> (string -> (HolbuildCallReplay.launch -> ending) -> ending) -> ending) -> ending) ->
    HolbuildCallRequest.t -> HolbuildCallResults.results -> ending
  val run_fleet : ((unit -> unit) -> HolbuildToolchain.t) -> string -> HolbuildCallRequest.t -> fleet -> ending
end =
struct

structure Inputs = HolbuildBuildExecWorkerInputs
structure Base = HolbuildBuildExecBase
structure Storage = HolbuildBuildExecCheckpointStorage
structure Request = HolbuildCallRequest
structure Replay = HolbuildCallReplay
structure Channel = HolbuildCallChannel
structure Group = HolbuildProcessGroup
structure Diagnostics = HolbuildBuildExecWorkerDiagnostics
structure Path = OS.Path
structure P = Posix.Process
structure FS = Posix.FileSys

datatype fallback = Cone | State | Replay
datatype ending = Completed | Cancelled | Interrupted | Limit | MemoryRefused | Unavailable of string | Failed of string | Stale | Refused of string
                | Fallback of fallback * string
exception Ended of ending

type before_bridge = {terminal : (Time.time option -> string -> bool) option, saved : Time.time option -> string -> bool}
type fleet =
  {remote : HolbuildRemoteCache.t, attempt : string, checkout : string option, lost : unit -> bool,
   admit : {scratch : string, module_stores : string list} -> bool,
   emit : string -> string -> unit, before_bridge : before_bridge option}

type arrival = {log : string, parents : (string * string) list}

fun ending_text Completed = "completed"
  | ending_text Cancelled = "cancelled"
  | ending_text Interrupted = "interrupted"
  | ending_text Limit = "limit"
  | ending_text MemoryRefused = "memory-refused"
  | ending_text (Unavailable why) = "unavailable " ^ why
  | ending_text (Failed why) = "failed " ^ why
  | ending_text Stale = "stale"
  | ending_text (Refused name) = "refused " ^ name
  | ending_text (Fallback (kind, why)) =
      "fallback " ^ (case kind of Cone => "cone " | State => "state " | Replay => "replay ") ^ why

val stop_grace = HolbuildCallResults.stop_grace
val publish_grace = Time.fromSeconds 10
val poll = Time.fromMilliseconds 20
fun earlier (a, b) = if Time.< (a, b) then a else b

fun finally f cleanup =
  (f () handle e => (cleanup (); raise e)) before cleanup ()

fun phase name start finish =
  HolbuildToolchain.append_timing
    (HolbuildToolchain.phase_line {name = name, status = "ok", start = start, finish = finish})

fun require_running stop =
  case stop () of NONE => () | SOME ending => raise Ended ending

fun file_identity stat path =
  let val st = stat path
  in
    if FS.ST.isReg st then
      SOME (SysWord.toString (FS.devToWord (FS.ST.dev st)) ^ ":" ^
            SysWord.toString (FS.inoToWord (FS.ST.ino st)))
    else NONE
  end
  handle OS.SysErr _ => NONE

val read_only_mode = FS.S.flags [FS.S.irusr, FS.S.irgrp, FS.S.iroth]
val write_bits = FS.S.flags [FS.S.iwusr, FS.S.iwgrp, FS.S.iwoth]

fun writable path = FS.S.anySet (write_bits, FS.ST.mode (FS.lstat path))

(* A mode change through a symlink would reach a file outside the cache. *)
fun protect path =
  if writable path andalso FS.ST.isReg (FS.lstat path) then FS.chmod (path, read_only_mode) else ()

fun materialize stop remote dir chain (request : Request.t) =
  let
    val cache = HolbuildCache.cache_root ()
    val files = Path.concat (dir, "files")
    fun destination name = Path.concat (files, name)
    fun fetch path sha =
      let
        val _ = require_running stop
        val source = HolbuildCache.blob_path cache sha
      in
        case remote of
            SOME remote =>
              (Inputs.copy_call_blob remote {hash = sha, dst = path}
               handle Inputs.ActionFailed (Inputs.InternalFailure, msg) =>
                 raise HolbuildRemoteCache.Unavailable msg)
          | NONE =>
              let
                val digest = HolbuildFileUtil.checked_regular_sha256 (fn () => require_running stop)
                  {source = source, copy_to = SOME path}
                  handle e as IO.Io {name, function = "open_regular", cause = OS.SysErr (_, SOME code)} =>
                    if name = source andalso code = Posix.Error.noent then
                      raise Inputs.ActionFailed (Inputs.InputMissing ["blob " ^ sha], "the cache has no blob " ^ sha)
                    else raise e
              in
                if digest = sha then () else raise Ended (Failed ("the cache blob " ^ sha ^ " is corrupt"))
              end
      end
    fun copy name sha =
      let
        val mode = FS.S.flags [FS.S.irusr, FS.S.iwusr]
        val fd = FS.createf (destination name, FS.O_WRONLY, FS.O.excl, mode)
      in
        Posix.IO.close fd;
        fetch (destination name) sha
      end
    fun copy_read_only name sha =
      (copy name sha;
       protect (destination name);
       (* The copy checked the blob, so the next call can link it. *)
       if isSome remote then () else protect (HolbuildCache.blob_path cache sha) handle OS.SysErr _ => ())
    fun link name sha =
      let
        val blob = Path.mkAbsolute
          {path = HolbuildCache.blob_path cache sha, relativeTo = OS.FileSys.getDir ()}
        val path = destination name
        fun stage_link () =
          FS.link {old = blob, new = path}
          handle e as OS.SysErr (_, SOME err) =>
            if err = Posix.Error.xdev then FS.symlink {old = blob, new = path} else raise e
      in
        (* Whoever calls without a remote may have put the blob there. Once checked, it is read-only. *)
        if not (isSome remote) andalso writable blob then NONE
        else
          Option.map (fn id => (protect blob; HolbuildCache.touch blob; stage_link (); id))
            (file_identity FS.lstat blob)
      end
      handle OS.SysErr _ => NONE
    fun shared files = map (fn {input = _, name} => (name, ref NONE)) files
    val modules = shared (#modules request)
    val read_only = shared (#read_only request)
    fun stage {hash, dst} =
      let
        val _ = require_running stop
        val name = Path.file dst
      in
        case List.find (fn (file, _) => file = name) (modules @ read_only) of
            SOME (_, staged) =>
              let val id = link name hash
              in
                if isSome id then () else copy_read_only name hash;
                staged := Option.map (fn id => (hash, id)) id
              end
          | NONE => copy name hash
      end
    fun ready (name, staged) =
      case !staged of
          NONE => name
        | SOME (sha, id) =>
            if file_identity FS.stat (destination name) = SOME id then
              (HolbuildCacheRequestStats.local_hits HolbuildCacheRequestStats.Blob 1;
               name ^ "\t" ^ id)
            else
              (Base.remove_file (destination name);
               (copy_read_only name sha
                handle Inputs.ActionFailed (Inputs.InputMissing _, _) =>
                  raise Ended (Unavailable ("call file left the cache: " ^ name)));
               name)
    fun input_path {input, name} = (input, destination name)
    val _ = OS.FileSys.mkDir files
    val _ = Inputs.stage_run_inputs (fn () => require_running stop) remote stage
      (map input_path (#modules request @ #read_only request @ #data request))
    val _ = fetch (Path.concat (dir, "arguments")) (#arguments request)
    val _ = Base.write_text (Path.concat (dir, "chain")) (String.concatWith "\n" (map String.toString chain))
    fun list name files = Base.write_text (Path.concat (dir, name)) (String.concatWith "\n" (map ready files))
  in
    fn () => (list "modules" modules; list "read-only" read_only)
  end
  handle Inputs.ActionFailed (Inputs.InputMissing _, msg) => raise Ended (Failed msg)

fun signal target sigval =
  Posix.Process.kill (target, sigval)
  handle OS.SysErr (_, SOME error) =>
    if error = Posix.Error.srch then () else raise OS.SysErr (OS.errorMsg error, SOME error)

fun reap_adopted () =
  let
    fun vanished e as_error =
      if e = Posix.Error.noent orelse e = Posix.Error.srch then [] else raise as_error
    fun children task =
      (List.mapPartial (Option.map (P.wordToPid o SysWord.fromInt) o Int.fromString)
         (String.tokens Char.isSpace (Base.read_text (Path.concat (task, "children")))))
      handle IO.Io {cause = e as OS.SysErr (_, SOME error), ...} => vanished error e
           | e as OS.SysErr (_, SOME error) => vanished error e
    fun wait () =
      (case P.waitpid_nh (P.W_ANY_CHILD, []) of
           SOME _ => wait ()
         | NONE =>
             (* Between the scan and the signals, unreaped children still own their PIDs. *)
             (List.app (fn task => List.app (fn child => signal (P.K_PROC child) Posix.Signal.kill)
                                           (children task)) (Storage.children "/proc/self/task");
              OS.Process.sleep (Time.fromMilliseconds 1);
              wait ()))
      handle e as OS.SysErr (_, SOME error) => if error = Posix.Error.child then () else raise e
  in wait () end

fun with_child_tree dir lease launch =
  if List.exists (fn field => field = ("sysname", "Linux")) (Posix.ProcEnv.uname ())
  then
    let
      open Foreign
      val proc = "/proc/self/task/" ^ Group.pid_text (Posix.ProcEnv.getpid ()) ^ "/children"
      val _ = ignore (Base.read_text proc)
      val prctl = getSymbol (loadExecutable ()) "prctl"
      val get_subreaper = buildCall5 (prctl, (cInt, cStar cInt, cUlong, cUlong, cUlong), cInt)
      val set_subreaper = buildCall5 (prctl, (cInt, cUlong, cUlong, cUlong, cUlong), cInt)
      val previous = ref 0
      fun check rc =
        if rc = 0 then () else raise Ended (Failed "could not set up call process reaping")
      val _ = check (get_subreaper (37, previous, 0, 0, 0))
      val _ = check (set_subreaper (36, 1, 0, 0, 0))
    in
      finally (fn () => launch "" (SOME reap_adopted))
        (fn () => finally reap_adopted (fn () => check (set_subreaper (36, !previous, 0, 0, 0))))
    end
  else
    let
      val path = Path.concat (dir, "lifetime")
      val slot = if Option.map Posix.FileSys.fdToWord lease = SOME 0w8 then "7" else "8"
      val _ = Posix.FileSys.mkfifo (path, Posix.FileSys.S.irwxu)
      val reader = Posix.FileSys.openf (path, Posix.FileSys.O_RDONLY, Posix.FileSys.O.nonblock)
      fun wait () =
        (if Word8Vector.length (Posix.IO.readVec (reader, 4096)) = 0 then () else wait ())
        handle e as OS.SysErr (_, SOME error) =>
          if error = Posix.Error.again orelse error = Posix.Error.intr
          then (OS.Process.sleep poll; wait ()) else raise e
      fun run () =
        (Posix.IO.setfd (reader, Posix.IO.FD.cloexec);
         finally (fn () => launch ("exec " ^ slot ^ ">" ^ HolbuildHash.quote path ^ ";\n") NONE) wait)
    in finally run (fn () => Posix.IO.close reader) end

datatype retry = Full of Replay.retry | Restore
datatype attempt = Answer of ending | Retry of retry

fun serve stop dir channel deliver report report_error {fallback, refusal, place}
      (validation : Replay.validation option) {retry_restore, loaded} oom_before admitted reap_writers (process, reap) =
  let
    val output_closed = ref false
    val output_mutex = Mutex.mutex ()
    val output_ended = ConditionVar.conditionVar ()
    val group = ref NONE
    val restored = ref false
    val interruptible = ref false
    val stopping = ref NONE
    val forced = ref false
    val status = ref NONE
    fun launch_output () =
      ((let
          val input = Group.output_of process
          fun parse line =
            Option.map (P.wordToPid o #1) (SysWord.scan StringCvt.DEC Substring.getc (Substring.full line))
        in
          group := Option.mapPartial parse (TextIO.inputLine input);
          ignore (TextIO.inputLine input)
        end handle IO.Io _ => ());
       Mutex.lock output_mutex;
       output_closed := true;
       ConditionVar.signal output_ended;
       Mutex.unlock output_mutex)
    fun signal_writers sigval =
      case !group of
          SOME pid => signal (P.K_GROUP pid) sigval
        | NONE => Group.kill_child sigval process
    fun settle until =
      let
        fun wait () =
          if !output_closed orelse not (ConditionVar.waitUntil (output_ended, output_mutex, until)) then ()
          else wait ()
      in Mutex.lock output_mutex; wait (); Mutex.unlock output_mutex end
    fun reap_launch urgent =
      case !status of
          SOME exit => exit
        | NONE =>
            let
              val _ = if urgent orelse !forced then () else settle (Time.+ (Time.now (), stop_grace))
              val _ = signal_writers Posix.Signal.kill
              val exit = reap ()
              val _ = status := SOME exit
            in exit end
    val terminal = ref NONE
    val terminal_at = ref NONE
    val before_tickets = ref ([] : string list)
    val last_mark = ref admitted
    val replay_us = ref (0 : LargeInt.int)
    val replay_start = ref NONE
    val replayed = ref false
    val first_result = ref NONE
    val last_result = ref NONE
    val retry = ref NONE
    val hol_log = Path.concat (dir, "hol.log")
    val solver_log = Path.concat (dir, "solver.log")
    val missing_dependency = Option.mapPartial #missing_dependency validation
    val logs = if isSome missing_dependency then [hol_log, solver_log] else [hol_log]
    fun missing () =
      case missing_dependency of
          NONE => false
        | SOME wanted => List.exists (Diagnostics.log_names_missing_file wanted) logs
    fun before_result () = not (isSome (!first_result))
    fun mark name =
      let val at = Time.now ()
      in phase name (!last_mark) at; last_mark := at end
    val entered = ref NONE
    fun left_solver () =
      (Option.app (fn at => phase "call-solve" at (Time.now ())) (!entered); entered := NONE)
    fun finished ending =
      (left_solver (); terminal := SOME ending; terminal_at := SOME (Time.now ()))
    fun interrupt () =
      if !interruptible andalso isSome (!group) andalso not (!output_closed) andalso not (isSome (!status))
      then (interruptible := false; signal_writers Posix.Signal.int) else ()
    fun answer_child accepted =
      if isSome (!status) then ()
      else Channel.acknowledge channel (accepted andalso not (isSome (!stopping)))
    fun record tag text =
      let val start = Time.now ()
          val _ = deliver tag text
          val _ = answer_child true
          val at = Time.now ()
      in
        if isSome (!first_result) then () else first_result := SOME (!last_mark, at);
        last_result := SOME at;
        phase "call-deliver-result" start at
      end
    fun parent line =
      case String.tokens Char.isSpace line of
          [name, hash] => (name, hash)
        | _ => raise Fail "invalid parents of a replayed place"
    val rejected_place = ref false
    val reached = ref NONE
    fun retry_with next = (rejected_place := true; retry := SOME next; answer_child false)
    fun parents_changed () =
      if before_result () andalso isSome missing_dependency then retry_with (Full Replay.FromStart)
      else if before_result () andalso retry_restore then retry_with Restore
      else (rejected_place := true; finished (Failed "saved or current HOL parents changed"); answer_child false)
    fun accept_result tag text =
      if isSome (!retry) then answer_child false
      else if before_result () andalso missing () then retry_with (Full Replay.WithKept)
      else record tag text
    fun reject_place () = (rejected_place := true; answer_child false)
    fun ready text =
      let val parents = map parent (String.tokens (fn c => c = #"\n") text)
      in
        if isSome (!retry) then answer_child false
        else if not (Option.getOpt (Option.map (fn policy => #parents_match policy parents) validation, true))
        then parents_changed ()
        else if before_result () andalso missing () then retry_with (Full Replay.WithKept)
        else
          case refusal {log = hol_log, parents = parents} of
              SOME (kind, why) =>
                (finished (if fallback andalso not (!replayed) then Fallback (kind, why) else Failed why);
                 reject_place ())
            | NONE =>
                (reached := place ();
                 Option.app (fn start =>
                   let val now = Time.now ()
                   in phase "call-replay" start now;
                      last_mark := now;
                      replay_us := !replay_us + Time.toMicroseconds (Time.- (now, start));
                      replay_start := NONE; replayed := true
                   end) (!replay_start);
                 if isSome (!stopping) then reject_place () else answer_child true)
      end
    fun frame {tag, text} =
      case tag of
          "booted" => mark "call-start-hol"
        | "hello" => (restored := true; interruptible := true; mark "call-load-state"; loaded ())
        | "replay-start" => (left_solver (); replay_start := SOME (Time.now ()))
        | "replay-ready" => ready text
        | "before-saving" => (before_tickets := text :: !before_tickets; answer_child true)
        | "loaded" => mark "call-load-modules"
        | "entered" => (mark "call-enter"; entered := SOME (!last_mark))
        | "candidate" => accept_result tag text
        | "checked" => accept_result tag text
        | "done" => finished Completed
        | "interrupted" => finished Interrupted
        | "unavailable" => finished (Unavailable text)
        | "error" => finished (Failed text)
        | "refused" => finished (Refused text)
        | _ => raise Fail ("unknown call frame: " ^ tag)
    fun drain eof_by =
      let
        val _ =
          if isSome (!stopping) then interrupt ()
          else if isSome (!status) then ()
          else Option.app (fn ending => stopping := SOME (ending, Time.+ (Time.now (), stop_grace))) (stop ())
        val _ =
          case !stopping of
              SOME (_, at) =>
                if !forced orelse isSome (!status) orelse Time.< (Time.now (), at) then ()
                else (signal_writers Posix.Signal.kill; forced := true)
            | NONE => ()
        val launch_over = !output_closed
        val deadline =
          if isSome eof_by orelse not (!forced orelse launch_over) then eof_by
          else SOME (Time.+ (Time.now (), stop_grace))
      in
        if not (isSome (!status)) andalso
           Option.getOpt (Option.map (fn bound => Time.>= (Time.now (), bound)) deadline, false)
        then
          (ignore (reap_launch true);
           case reap_writers of
               SOME stop_writers => (stop_writers (); drain deadline)
             | NONE => Channel.drain_buffered channel (List.app frame))
        else
          case Channel.receive channel poll of
              Channel.Closed => ()
            | Channel.Frames frames => (List.app frame frames; drain deadline)
            | Channel.AwaitingConnection =>
                if launch_over orelse isSome (!status) then () else drain deadline
            | Channel.Waiting => drain deadline
      end
    fun failure () =
      let val (input, _) = HolbuildFileUtil.open_regular (Path.concat (dir, "hol.log"))
          val text = finally (fn () => TextIO.inputN (input, 4096)) (fn () => TextIO.closeIn input)
      in "HOL exited before the solver finished\n" ^ text end
      handle IO.Io _ => "HOL exited before the solver finished"
    fun result_phases () =
      (left_solver ();
       case (!first_result, !last_result) of
           (SOME (start, first), SOME last) =>
             (phase "call-first-result" start first; phase "call-last-result" first last)
         | _ => ())
    fun light_retry ending =
      let
        val (detail, replay_failed) =
          case ending of Failed why => (why, isSome (!replay_start)) | _ => ("", false)
        val eligible =
          case ending of Completed => true | Failed _ => true | Refused _ => true | Unavailable _ => true | _ => false
      in
        if before_result () andalso isSome missing_dependency andalso
           (isSome (!retry) orelse (eligible andalso (replay_failed orelse missing ()))) andalso
           not (Diagnostics.out_of_store logs detail) andalso
           not (isSome (Diagnostics.oom_killed_since oom_before))
        then SOME (getOpt (!retry, Full Replay.WithKept))
        else NONE
      end
    fun drain_ending () =
      let
        val _ = drain NONE
        val stopped =
          case !stopping of SOME (ending, _) => SOME ending | NONE => stop ()
        fun answer () =
          let val ending = case !terminal of SOME value => value | NONE => Failed (failure ())
          in
            case !retry of
                SOME Restore => Retry Restore
              | _ => (case light_retry ending of SOME next => Retry next | NONE => Answer ending)
          end
      in case stopped of SOME ending => Answer ending | NONE => answer () end
    fun replay_failure (Failed why) =
          if fallback andalso !restored andalso not (!replayed) andalso
             not (Diagnostics.out_of_store logs why)
          then Fallback (Replay, why) else Failed why
      | replay_failure ending = ending
    fun record_replay ending =
      (Option.app (fn start =>
         if ending = Completed then () else
           replay_us := !replay_us + Time.toMicroseconds (Time.- (Time.now (), start))) (!replay_start);
       if !replay_us > 0 then deliver "replay-us" (LargeInt.toString (!replay_us)) else ())
    fun answer () =
      let
        val _ = Thread.fork (launch_output, [])
        fun report_ending value =
          let val ending = replay_failure value
          in
            Option.app (fn at => phase "call-exit" at (Time.now ())) (!terminal_at);
            (case ending of
                 Fallback _ => ()
               | Unavailable _ => record_replay ending
               | _ => (record_replay ending; Option.app (deliver "place") (!reached)));
            (case ending of Refused name => deliver "refused" name | _ => ());
            report ending
              {restored = !restored, keep_before = not (!rejected_place), tickets = rev (!before_tickets),
               cutoff = (case !stopping of SOME (_, until) => Time.- (until, stop_grace)
                          | NONE => getOpt (!terminal_at, Time.now ()))};
            Answer ending
          end
      in
        case finally drain_ending result_phases of
            Answer ending => report_ending ending
          | retry => retry
      end
    fun failed error =
      ((ignore (reap_launch true) handle cleanup => (ignore (report_error error); raise cleanup));
       Answer (report_error error))
    val outcome = answer () handle e => failed e
  in
    {outcome = outcome,
     status = HolbuildToolchain.time_phase "call-reap" (fn () => reap_launch (not (null (!before_tickets))))}
  end

fun environment (request : Request.t) =
  ["HOLBUILD_CALL_ENTRY=" ^ #entry request,
   "HOLBUILD_CALL_CORES=" ^ Int.toString (#cores request),
   "HOLBUILD_CALL_LIMITS=" ^ #limits request]

fun listen_in dir =
  let
    val previous = OS.FileSys.getDir ()
    val _ = OS.FileSys.chDir dir
  in finally (fn () => Channel.listen "ch") (fn () => OS.FileSys.chDir previous) end

fun admit stop launch =
  let
    val started = Time.now ()
    val waiting = ref true
    fun record status finish =
      HolbuildToolchain.append_timing
        (HolbuildToolchain.phase_line {name = "call-admit", status = status, start = started, finish = finish})
    fun admitted lease =
      let val finish = Time.now ()
      in require_running stop; waiting := false; record "ok" finish; launch lease finish end
  in
    HolbuildMachineMemory.reserve_regular (fn () => require_running stop) admitted
    handle e => (if !waiting then record "fail" (Time.now ()) else (); raise e)
  end

val any_arrival = {fallback = false, refusal = fn (_ : arrival) => NONE, place = fn () => NONE}

fun start tc request {stop, deadline, begin_before} remote before_admit deliver report report_error prepare =
  let
    val scratch = HolbuildTempPath.temporary "call"
    val _ = OS.FileSys.mkDir scratch
    fun run () =
      let
        val dir = OS.FileSys.fullPath scratch
        val runtime = HolbuildRuntimePaths.runtime_root ()
        val file = Path.concat (runtime, "sml/call_entry_runtime.sml")
        val launches = ref 0
        fun run_in {directory, env, chain, publish, publish_before, replay, provenance, restore} =
          let
            val call_dir = Path.concat (dir, "launch-" ^ Int.toString (!launches))
            val _ = launches := !launches + 1
            val _ = OS.FileSys.mkDir call_dir
            val arrivals = Option.getOpt (Option.map #arrivals replay, any_arrival)
            val validation = Option.mapPartial #validation replay
            val light = isSome (Option.mapPartial #missing_dependency validation)
            val restore_failed = ref false
            fun run_child () =
              let
                val replay_env = case replay of
                    NONE => []
                  | SOME {script, setup, base, isolate, arrivals = _, validation = _} =>
                      ["HOLBUILD_CALL_DIR=" ^ call_dir, "HOLBUILD_CALL_REPLAY=" ^ script,
                       "HOLBUILD_CALL_SETUP=" ^ setup] @ (if base then ["HOLBUILD_CALL_BASE=1"] else []) @
                      (if isolate then ["HOLBUILD_CALL_ISOLATE=1"] else []) @
                      (if light then ["HOLBUILD_CALL_REPORT_MISSING_LOADS=1"] else [])
                val provenance_path = Path.concat (call_dir, "scan-provenance")
                val _ = Option.app (fn {assumed, skipped} =>
                  Base.write_text provenance_path (HolbuildKVCodec.render
                    (map (fn name => "assumed=" ^ String.toString name) assumed @
                     map (fn name => "skipped=" ^ String.toString name) skipped))) provenance
                val env = ["HOLBUILD_CALL_PROVENANCE=" ^ (if isSome provenance then provenance_path else ""),
                           "HOLBUILD_CALL_SAVE_BEFORE=" ^ (if isSome publish_before then "1" else "0")] @
                          env @ replay_env
                val cwd = if isSome replay then directory else call_dir
                val run_argv = case replay of
                    SOME {base = true, ...} => HolbuildToolchain.theory_run_argv tc
                  | _ => HolbuildToolchain.checkpoint_run_argv tc
                val argv = (if null env then [] else "env" :: env) @
                  run_argv @ ["--noconfig", "--poly", file]
                val ready_inputs = HolbuildToolchain.time_phase "call-inputs"
                  (fn () => materialize stop remote call_dir chain request)
                val channel = listen_in call_dir
                fun read_ticket ticket =
                  let val path = Path.concat (call_dir, "before-" ^ ticket)
                  in
                    case Base.read_probe_sidecar_if_present path Base.proof_log_footer_limit
                           Base.proof_log_footer_overflow of
                        NONE => NONE
                      | SOME text =>
                          (case HolbuildKVCodec.lines text of
                               [when_saved, line] => SOME (Option.map (fn us => (Time.fromMicroseconds us, line))
                                 (LargeInt.fromString when_saved))
                             | _ => SOME NONE)
                  end
                fun retain_before ending cutoff tickets save =
                  let
                    val grace_end = Time.+ (cutoff, stop_grace)
                    fun cap at = case deadline of NONE => at | SOME wall => earlier (at, wall)
                    val until =
                      if ending = Completed then SOME (Option.getOpt (deadline, Time.+ (cutoff, publish_grace)))
                      else SOME (case deadline of NONE => grace_end
                        | SOME wall => earlier (grace_end, Time.+ (wall, stop_grace)))
                    val wait_until = cap (Time.+ (Time.now (), stop_grace))
                    fun check () =
                      if Option.getOpt (Option.map (fn limit => Time.>= (Time.now (), limit)) until, false)
                      then raise Ended Limit
                      else
                        case stop () of
                            NONE => ()
                          | SOME Limit => if ending = Completed then raise Ended Limit else ()
                          | SOME stopped => raise Ended stopped
                    fun gather [] lines = rev lines
                      | gather (ticket :: rest) lines =
                          (check ();
                           case read_ticket ticket of
                               SOME (SOME (saved_at, line)) =>
                                 gather rest (if ending = Completed orelse Time.<= (saved_at, cutoff)
                                              then line :: lines else lines)
                             | NONE =>
                                 if ending = Completed andalso Time.< (Time.now (), wait_until)
                                 then (OS.Process.sleep poll; gather (ticket :: rest) lines)
                                 else gather rest lines
                             | SOME NONE => gather rest lines)
                    fun publish emit =
                      HolbuildToolchain.time_phase "call-publish-before" (fn () =>
                        HolbuildHttp.with_deadline until
                          (fn () => save {check = check, deadline = until} emit (gather tickets [])))
                      handle Thread.Interrupt => raise Thread.Interrupt
                           | Ended Cancelled => ()
                           | Ended Interrupted => ()
                           | Ended Limit => ()
                           | e => Base.warn ("could not keep a before-declaration state: " ^ General.exnMessage e)
                  in
                    case Option.mapPartial (fn begin => begin until ending) begin_before of
                        SOME {emit, answered} => (publish emit; if answered then () else report ending)
                      | NONE => report (if ending = Completed then getOpt (stop (), ending) else ending)
                  end
                fun report_result ending {restored, keep_before, tickets, cutoff} =
                  let
                    fun retain () =
                      case if keep_before andalso not (null tickets) then publish_before else NONE of
                          SOME save => retain_before ending cutoff tickets save
                        | NONE => report ending
                  in
                    case ending of
                        Unavailable _ =>
                          if #retry_restore restore andalso not restored then restore_failed := true else report ending
                      | Completed => (List.app (deliver "saved") (publish ()); retain ())
                      | Failed _ => retain ()
                      | Refused _ => retain ()
                      | Limit => retain ()
                      | _ => report ending
                  end
                fun launch lease admitted =
                  let
                    val _ = ready_inputs ()
                    val _ = require_running stop
                    val _ = HolbuildHolSharedCache.note_hol_start ()
                    fun launch_child run = with_child_tree call_dir lease (fn prefix => fn reap_writers =>
                      let
                        val oom_before = if light then Diagnostics.cgroup_oom_kills () else []
                        val script =
                          "printf '%s\\n' \"$$\";\n" ^ prefix ^
                          HolbuildToolchain.child_script (environment request)
                            (SOME HolbuildBuildExecTheoryCache.theory_child_oom_score)
                            cwd argv run (Path.concat (call_dir, "hol.log")) NONE ^
                          "\nstatus=$?; printf '\\n'; exit \"$status\""
                      in
                        Group.run_shell_process_checked NONE NONE lease script
                          (serve stop call_dir channel deliver report_result report_error arrivals
                            validation restore oom_before admitted reap_writers)
                      end)
                  in HolbuildActionSandbox.launch argv launch_child #status end
                val outcome = finally
                  (fn () =>
                    (HolbuildToolchain.time_phase "call-host-admit" (fn () => before_admit dir);
                     #outcome (admit stop launch)))
                  (fn () => Channel.close channel)
              in
                case outcome of
                    Retry (Full next) => raise Replay.NeedFull next
                  | Retry Restore => raise HolbuildReplay.RestoreFailed
                  | Answer ending => if !restore_failed then raise HolbuildReplay.RestoreFailed else ending
              end
          in
            finally run_child (fn () => HolbuildToolchain.time_phase "call-remove"
              (fn () => HolbuildRemoveTree.remove_untrusted call_dir))
          end
      in prepare dir run_in end
  in finally run (fn () => HolbuildToolchain.time_phase "call-remove"
    (fn () => HolbuildRemoveTree.remove_untrusted scratch)) end

fun run_launch arrivals validation locations run
      ({directory, state, chain, environment, script, setup, publish, publish_before} : HolbuildCallReplay.launch) =
  run {directory = directory, chain = if null chain then [state] else chain, publish = publish, publish_before = publish_before, provenance = NONE,
       restore = {retry_restore = not (null chain), loaded = fn () => ()},
       env = environment, replay = SOME
         {script = script, setup = setup, base = null chain, isolate = length locations > 1, arrivals = arrivals, validation = validation}}

fun execute (request : Request.t) worker_deadline lost connect can_write (bridge : before_bridge option) operate =
  let
    val started = Time.now ()
    val requested = Option.map (fn wall => Time.+ (started, wall)) (#wall request)
    val deadline =
      case (worker_deadline, requested) of
          (SOME worker, SOME local_limit) => SOME (earlier (worker, local_limit))
        | (SOME _, NONE) => worker_deadline
        | (NONE, _) => requested
    val signalled = ref NONE
    val wall_marker = OS.Process.getEnv "HOLBUILD_CALL_WALL_EXPIRED"
    fun signal ending _ =
      (signalled := SOME ending;
       HolbuildRemoteCache.refresh_replicas := false;
       HolbuildRemoteCache.retry_one_node := false)
    val term = Signal.signal (Posix.Signal.term, Signal.SIG_HANDLE (signal Cancelled))
    val int = Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE (signal Interrupted))
    val pipe = Signal.signal (Posix.Signal.pipe, Signal.SIG_IGN)
    fun restore_signals () =
      (ignore (Signal.signal (Posix.Signal.term, term));
       ignore (Signal.signal (Posix.Signal.int, int));
       ignore (Signal.signal (Posix.Signal.pipe, pipe)))
    fun stop () =
      case !signalled of
          SOME Cancelled =>
            if not (lost ()) andalso Option.getOpt (Option.map Storage.file_exists wall_marker, false)
            then SOME Limit else SOME Cancelled
        | SOME ending => SOME ending
        | NONE =>
            if lost () then SOME Cancelled
            else Option.mapPartial (fn t => if Time.>= (Time.now (), t) then SOME Limit else NONE) deadline
    fun check () = require_running stop
    val deliver = connect (isSome o stop)
    val reported = ref false
    fun report ending =
      (reported := true;
       HolbuildToolchain.time_phase "call-report" (fn () => deliver "status" (ending_text ending)))
    val begin_before = Option.map (fn {terminal, saved} => fn until => fn ending =>
      let fun emit line = if saved until line then () else raise Ended Limit
      in
        case terminal of
            NONE => SOME {emit = emit, answered = false}
          | SOME answer =>
              if answer until (ending_text ending)
              then (reported := true; SOME {emit = emit, answered = true})
              else NONE
      end) bridge
    fun classify (Ended ending) = ending
      | classify (IO.Io {cause, ...}) = Failed (General.exnMessage cause)
      | classify (HolbuildSavedPoint.Unavailable msg) = Unavailable msg
      | classify (HolbuildRemoteCache.Unavailable msg) = Unavailable msg
      | classify HolbuildSavedPoint.Stale = Stale
      | classify HolbuildReplay.Stale = Stale
      | classify (OS.SysErr (msg, _)) = Failed msg
      | classify (Base.Error msg) = Failed msg
      | classify (HolbuildToolchain.Error msg) = Failed msg
      | classify (HolbuildRunInputs.Error msg) = Failed msg
      | classify (Inputs.ActionFailed (_, msg)) = Failed msg
      | classify (HolbuildFileLock.Error msg) = Failed msg
      | classify (HolbuildMachineMemory.Error msg) = Failed msg
      | classify e = Failed (General.exnMessage e)
    fun report_error Thread.Interrupt = raise Thread.Interrupt
      | report_error e =
          if !reported orelse not (can_write ()) then raise e
          else
            let val ending = case stop () of SOME ending => ending | NONE => classify e
            in report ending; ending end
    fun run () =
      (deliver "invocation" (#invocation request);
       operate {check = check, stop = stop, deadline = deadline, deliver = deliver, report = report, report_error = report_error,
                begin_before = begin_before})
  in finally (fn () => run () handle e => report_error e) restore_signals end

fun requested toolchain spec (request : Request.t) (fleet : fleet option) {check, stop, deadline, deliver, report, report_error, begin_before} =
  let
    (* The worker stamps the driver's spawn: everything before this is process start, SML load and setup. *)
    val _ = Option.app (fn spawned => phase "call-setup" (Time.fromMicroseconds spawned) (Time.now ()))
      (Option.mapPartial LargeInt.fromString (OS.Process.getEnv "HOLBUILD_CALL_SPAWN_US"))
    fun replay {save_points, before_saves} ({file, deps, locations, placeholders, statement, origin} : Request.replay) =
      let
        fun launch remote attempt checkout before_admit load =
          let
            val tc = toolchain check
            fun prepare dir run =
              let val {spec, parents} = load dir
              in
                HolbuildCallReplay.with_source check remote tc
                  {spec = spec, parents = parents, attempt = attempt, checkout = checkout, file = file, deps = deps,
                   locations = locations, placeholders = placeholders, statement = statement,
                   save_points = save_points, before_saves = before_saves} dir
                  (fn validation => run_launch any_arrival validation locations run)
              end
              handle e as Inputs.ActionFailed (Inputs.InputMissing _, msg) =>
                       if isSome remote then raise e else raise Ended (Unavailable msg)
                   | e as Inputs.ActionFailed (Inputs.SpecRejected, msg) =>
                       if isSome remote then raise e else raise Ended (Unavailable msg)
          in start tc request {stop = stop, deadline = deadline, begin_before = begin_before} remote (before_admit tc) deliver report report_error prepare end
        fun unavailable () = raise Ended (Unavailable "no local source build for the requested action and attempt")
      in
        case (spec, fleet) of
            (SOME text, SOME {remote, attempt, checkout, admit, ...}) =>
              launch (SOME remote) attempt checkout (fn tc => fn scratch =>
                if admit {scratch = scratch, module_stores = [Base.module_store tc]}
                then () else raise Ended MemoryRefused) (fn _ => {spec = text, parents = []})
          | _ =>
              (case origin of
                   NONE => unavailable ()
                 | SOME (identity as {attempt, ...}) =>
                     case HolbuildBuildExecRemoteClient.local_replay_spec identity of
                         NONE => unavailable ()
                       | SOME {spec, parents} =>
                           launch NONE attempt NONE (fn _ => fn _ => ()) (fn dir =>
                             {spec = Inputs.fetch_spec_text_from NONE {hash = spec, dst = Path.concat (dir, "spec")},
                              parents = parents}))
      end
    fun saved (point : Request.point, fallback) =
      let
        val ready = HolbuildToolchain.time_phase "call-find-state" (fn () => HolbuildSavedPoint.ready point)
        val _ = HolbuildToolchain.time_phase "call-wait-save" (fn () =>
          if ready then ()
          else HolbuildSavedPoint.wait check point
            handle e as HolbuildSavedPoint.Unavailable _ => if isSome fleet then () else raise e)
        val pin_start = Time.now ()
        val pin_recorded = ref false
        fun pinned status =
          (pin_recorded := true;
           HolbuildToolchain.append_timing (HolbuildToolchain.phase_line
             {name = "call-pin", status = status, start = pin_start, finish = Time.now ()}))
        fun before_admit module_stores dir =
          case fleet of
              NONE => ()
            | SOME transport =>
                if #admit transport {scratch = dir, module_stores = module_stores}
                then () else raise Ended MemoryRefused
        fun send NONE = deliver
          | send (SOME {assumed, skipped}) =
              let
                fun names key declarations =
                  "\"" ^ key ^ "\":[" ^ String.concatWith ","
                    (map (fn name => "\"" ^ HolbuildStatus.json_escape name ^ "\"") declarations) ^ "]"
                val evidence = HolbuildStatus.json_object_field "provenance"
                  [HolbuildStatus.json_bool_field "scan" true, names "assumed" assumed, names "skipped" skipped]
              in fn tag => fn text =>
                if tag = "checked" orelse tag = "candidate" then
                  deliver tag (HolbuildStatus.json_fields [HolbuildStatus.json_string_field "text" text, evidence])
                else deliver tag text
              end
        (* How reading the state or its modules fails when it is absent, corrupt or unreachable. *)
        fun unreadable (HolbuildSavedPoint.Unavailable _) = true
          | unreadable (HolbuildRemoteCache.Unavailable _) = true
          | unreadable (HolbuildRemoteCache.Error _) = true
          | unreadable (Base.Error _) = true
          | unreadable _ = false
        val from_boundary =
          case (fleet, fallback) of
              (SOME _, SOME boundary) =>
                SOME (fn () => (check (); replay {save_points = false, before_saves = false} boundary))
            | _ => NONE
        fun loaded () = if isSome fleet then deliver "family" (#family point) else ()
        fun run_pinned (state : HolbuildSavedPoint.state, provenance, stores) =
          let
            val _ = pinned "ok"
            val _ = check ()
            val tc = toolchain check
            val _ = List.app HolbuildCache.touch stores
          in
            start tc request {stop = stop, deadline = deadline, begin_before = begin_before} (Option.map #remote fleet) (before_admit stores)
             (send provenance) report report_error (fn dir => fn run =>
               (Option.app (fn _ => HolbuildActionSandbox.enable (dir, dir)) fleet;
                run {directory = dir, env = [], chain = #chain state, replay = NONE, provenance = provenance,
                     publish = fn () => [], publish_before = NONE,
                     restore = {retry_restore = isSome from_boundary, loaded = loaded}}))
          end
      in
        (case fleet of
             NONE => HolbuildSavedPoint.with_call_state check point run_pinned
           | SOME {remote, attempt, ...} =>
               HolbuildSavedPoint.with_fleet_state check remote attempt point run_pinned)
        handle e =>
          let
            (* RestoreFailed: the files were read, but HOL could not load them. *)
            val lost = case e of
                HolbuildReplay.RestoreFailed => true
              | _ => not (!pin_recorded) andalso unreadable e
          in
            if !pin_recorded then () else pinned "fail";
            case (lost, from_boundary) of
                (true, SOME replay_boundary) => replay_boundary ()
              | _ => raise e
          end
      end
  in
    case #target request of
        Request.Saved target => saved target
      | Request.Replay location =>
          replay {save_points = true, before_saves = isSome begin_before} location
  end

fun execute_local request results bridge =
  let fun connect stop = (HolbuildCallResults.stop_when results stop; HolbuildCallResults.write results)
  in execute request NONE (fn () => false) connect (fn () => HolbuildCallResults.can_write results) (SOME bridge) end

fun run toolchain request results =
  let fun saved until line = (HolbuildCallResults.write_until results until "saved" line; true)
  in execute_local request results {terminal = NONE, saved = saved} (requested toolchain NONE request NONE) end

fun run_replay {fallback, answered} with_stage request results =
  let
    fun terminal _ text = (HolbuildCallResults.write results "status" text; answered (); true)
    fun saved until line = (HolbuildCallResults.write_whole results until "saved" (Request.short_handle line); true)
  in
    execute_local request results {terminal = SOME terminal, saved = saved}
      (fn {check, stop, deadline, deliver, report, report_error, begin_before} =>
        case #target request of
            Request.Saved _ => raise Ended (Failed "the request names a saved state, not a place to replay to")
          | Request.Replay (replay as {locations, ...}) =>
              with_stage check replay (fn tc => fn refusal => fn prepare =>
                start tc request {stop = stop, deadline = deadline, begin_before = begin_before} NONE ignore deliver report report_error
                  (fn dir => fn run =>
                    let
                      fun place () =
                        case locations of
                            [visit as Request.Visit _] => SOME (Request.reached_line visit (HolbuildReplay.last_point dir))
                          | _ => NONE
                    in prepare dir (run_launch {fallback = fallback, refusal = refusal, place = place} NONE locations run) end)))
  end

fun run_fleet toolchain spec request (fleet : fleet) =
  execute request
    (Option.map Time.fromMicroseconds
      (Option.mapPartial LargeInt.fromString (OS.Process.getEnv "HOLBUILD_CALL_WALL_DEADLINE_US")))
    (#lost fleet) (fn _ => #emit fleet) (not o #lost fleet) (#before_bridge fleet)
    (requested toolchain (SOME spec) request (SOME fleet))

end

structure HolbuildCallWorker : sig
  datatype ending = Completed | Cancelled | Interrupted | Limit | Unavailable of string | Failed of string
  exception ResultsBusy
  val ending_text : ending -> string
  val with_saved_point : (unit -> ending option) -> HolbuildCallRequest.point ->
    ({chain : string list, parents : (string * string) list, source_name_key : string} -> 'a) -> 'a
  exception Ended of ending
  val run : ((unit -> unit) -> HolbuildToolchain.t) -> HolbuildCallRequest.t ->
    {path : string, check : unit -> unit} -> ending
end =
struct

structure Base = HolbuildBuildExecBase
structure Storage = HolbuildBuildExecCheckpointStorage
structure Actions = HolbuildBuildExecTheoryActions
structure Request = HolbuildCallRequest
structure Channel = HolbuildCallChannel
structure Group = HolbuildProcessGroup
structure Path = OS.Path
structure P = Posix.Process

datatype ending = Completed | Cancelled | Interrupted | Limit | Unavailable of string | Failed of string
exception Ended of ending
exception ResultsBusy

fun ending_text Completed = "completed"
  | ending_text Cancelled = "cancelled"
  | ending_text Interrupted = "interrupted"
  | ending_text Limit = "limit"
  | ending_text (Unavailable why) = "unavailable " ^ why
  | ending_text (Failed why) = "failed " ^ why

val stop_grace = Time.fromSeconds 2
val poll = Time.fromMilliseconds 20

fun finally f cleanup =
  (f () handle e => (cleanup (); raise e)) before cleanup ()

fun phase name start finish =
  HolbuildToolchain.append_timing
    (HolbuildToolchain.phase_line {name = name, status = "ok", start = start, finish = finish})

type result_file = {fd : Posix.IO.file_desc, offset : Position.int option ref}

fun write ({fd, offset} : result_file) tag text =
  let
    val start = valOf (!offset)
    val header = Channel.header tag text
    fun write_slice slice =
      if Word8VectorSlice.length slice = 0 then ()
      else
        let
          val count = Int.min (Word8VectorSlice.length slice, HolbuildBoundedOutput.max_write)
          val written = Posix.IO.writeVec (fd, Word8VectorSlice.subslice (slice, 0, SOME count))
        in
          if written = 0 then raise Fail "could not write call results"
          else write_slice (Word8VectorSlice.subslice (slice, written, NONE))
        end
    fun put bytes = write_slice (Word8VectorSlice.full (Byte.stringToBytes bytes))
  in
    (put header; put text; Posix.IO.fsync fd;
     offset := SOME (Position.+ (start, Position.fromInt (size header + size text))))
    handle e =>
      (offset := NONE;
       Posix.FileSys.ftruncate (fd, start);
       ignore (Posix.IO.lseek (fd, start, Posix.IO.SEEK_SET));
       offset := SOME start;
       raise e)
  end

fun require_running stop =
  case stop () of NONE => () | SOME ending => raise Ended ending

fun with_family stop store family use =
  (require_running stop;
   if Storage.try_lease_store_family store family
   then finally use (fn () => Storage.release_store_family store family)
   else (OS.Process.sleep poll; with_family stop store family use))

fun wait_for_save stop gen =
  if Storage.file_exists gen then ()
  else
    (require_running stop;
     if HolbuildFileLock.probe_locked {path = Actions.probe_pending_path gen}
     then (OS.Process.sleep poll; wait_for_save stop gen)
     else if Storage.file_exists gen then ()
     else raise Ended (Unavailable "the saved generation is absent"))

fun full_path unavailable path =
  OS.FileSys.fullPath path
  handle e as OS.SysErr (_, SOME error) =>
    if error = Posix.Error.noent orelse error = Posix.Error.notdir then unavailable () else raise e

fun state_chain store family reference =
  let
    val {states, modules, parents, source_name_key, ...} =
      Actions.probe_generation store family reference
      handle IO.Io _ => raise Ended (Unavailable "the saved generation is absent")
    val chain = map (Actions.store_path store family) (rev states)
    fun unavailable () = raise Ended (Unavailable "the saved state's hierarchy is incomplete")
    fun regular path = Posix.FileSys.ST.isReg (Posix.FileSys.stat path) handle OS.SysErr _ => false
  in
    if not (null chain) andalso List.all regular chain
    then {chain = map (full_path unavailable) chain, modules = modules, parents = parents, source_name_key = source_name_key}
    else unavailable ()
  end

fun with_saved_modules stop chain modules launch =
  let
    fun check () = require_running stop
    fun unavailable () =
      (check (); raise Ended (Unavailable "the saved state's theory modules are missing or changed"))
    val _ = check ()
    val loaded =
      Actions.chain_module_ids chain
      handle Fail _ => unavailable () | OS.SysErr _ => unavailable ()
    val stores =
      if null loaded then []
      else
        let
          val root = full_path unavailable (Base.module_stores ())
          fun store (_, path) =
            let val dir = Path.dir (full_path unavailable path)
            in if Path.dir dir = root andalso dir <> root then dir else unavailable () end
        in Redblackset.listItems (Redblackset.addList (Redblackset.empty String.compare, map store loaded)) end
    fun module_set references =
      Redblackset.addList (Redblackset.empty String.compare,
        map (fn {id, digest, file} => id ^ " " ^ digest ^ " " ^ file) references)
    val recorded = module_set modules
    fun module_reference (id, path) =
      (let val digest = HolbuildFileUtil.checked_regular_sha256 check {source = path, copy_to = NONE}
       in
         if Actions.module_file_id path = SOME id
         then {id = Actions.module_id_hex id, digest = digest, file = Path.file path}
         else unavailable ()
       end)
      handle IO.Io _ => unavailable () | OS.SysErr _ => unavailable ()
    fun verify () = Redblackset.equal (recorded, module_set (map module_reference loaded))
    fun pin [] =
          let val valid = verify ()
          in check (); if valid then launch () else unavailable () end
      | pin (store :: rest) =
          (check ();
           case HolbuildFileLock.try_acquire_shared_removable {path = HolbuildCache.module_store_lease_path store} of
               SOME lock => finally (fn () => pin rest) (fn () => HolbuildFileLock.release lock)
             | NONE => (OS.Process.sleep poll; pin (store :: rest)))
  in pin stores end

fun with_saved_point stop ({family, reference, saved, ...} : Request.point) use =
  let val store = Storage.share_store (HolbuildCache.cache_root ())
      val gen = Actions.probe_generation_path store family reference
      val _ = if saved then () else raise Ended (Unavailable "the point did not save a state")
      val _ = if Storage.file_exists gen then () else wait_for_save stop gen
  in
    with_family stop store family (fn () =>
      let val {chain, modules, parents, source_name_key} = state_chain store family reference
      in with_saved_modules stop chain modules (fn () =>
        use {chain = chain, parents = parents, source_name_key = source_name_key}) end)
  end

fun materialize stop dir chain (request : Request.t) =
  let
    val cache = HolbuildCache.cache_root ()
    val files = Path.concat (dir, "files")
    fun fetch destination sha =
      let
        val _ = require_running stop
        val source = HolbuildCache.blob_path cache sha
      in
        if not (Storage.file_exists source) then raise Ended (Failed ("the cache has no blob " ^ sha))
        else if HolbuildFileUtil.checked_regular_sha256 (fn () => require_running stop)
          {source = source, copy_to = SOME destination} = sha
        then () else raise Ended (Failed ("the cache blob " ^ sha ^ " is corrupt"))
      end
    fun put {sha, name} =
      let
        val destination = Path.concat (files, name)
        val mode = Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.iwusr]
        val fd = Posix.FileSys.createf (destination, Posix.FileSys.O_WRONLY, Posix.FileSys.O.excl, mode)
      in
        Posix.IO.close fd;
        fetch destination sha
      end
  in
    OS.FileSys.mkDir files;
    List.app put (#modules request @ #data request);
    fetch (Path.concat (dir, "arguments")) (#arguments request);
    Base.write_text (Path.concat (dir, "chain")) (String.concatWith "\n" (map String.toString chain));
    Base.write_text (Path.concat (dir, "modules")) (String.concatWith "\n" (map #name (#modules request)))
  end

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
              OS.Process.sleep poll;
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

fun serve stop dir channel results report report_error admitted reap_writers (process, reap) =
  let
    val output_closed = ref false
    val group = ref NONE
    val interruptible = ref false
    val stopping = ref NONE
    val forced = ref false
    val status = ref NONE
    fun launch_output () =
      ((let
          val input = Unix.textInstreamOf process
          fun parse line =
            Option.map (P.wordToPid o #1) (SysWord.scan StringCvt.DEC Substring.getc (Substring.full line))
        in
          group := Option.mapPartial parse (TextIO.inputLine input);
          ignore (TextIO.inputLine input)
        end handle IO.Io _ => ());
       output_closed := true)
    fun signal_writers sigval =
      case !group of
          SOME pid => signal (P.K_GROUP pid) sigval
        | NONE => Group.kill_child sigval process
    fun settle until =
      if !output_closed orelse Time.>= (Time.now (), until) then ()
      else (OS.Process.sleep poll; settle until)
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
    val last_mark = ref admitted
    val first_result = ref NONE
    val last_result = ref NONE
    fun mark name =
      let val at = Time.now ()
      in phase name (!last_mark) at; last_mark := at end
    fun interrupt () =
      if !interruptible andalso isSome (!group) andalso not (!output_closed) andalso not (isSome (!status))
      then (interruptible := false; signal_writers Posix.Signal.int) else ()
    fun record tag text =
      let val _ = write results tag text
          val at = Time.now ()
      in
        if isSome (!first_result) then () else first_result := SOME at;
        last_result := SOME at;
        if isSome (!status) then () else Channel.acknowledge channel (not (isSome (!stopping)))
      end
    fun frame {tag, text} =
      case tag of
          "hello" =>
            (interruptible := true; mark "call-start-hol")
        | "loaded" => mark "call-load-modules"
        | "entered" => mark "call-enter"
        | "candidate" => record tag text
        | "checked" => record tag text
        | "done" => terminal := SOME Completed
        | "interrupted" => terminal := SOME Interrupted
        | "unavailable" => terminal := SOME (Unavailable text)
        | "error" => terminal := SOME (Failed text)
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
      case (!first_result, !last_result) of
          (SOME first, SOME last) =>
            (phase "call-first-result" (!last_mark) first; phase "call-last-result" first last)
        | _ => ()
    fun drain_ending () =
      let
        val _ = drain NONE
        val stopped =
          case !stopping of SOME (ending, _) => SOME ending | NONE => stop ()
      in
        case (stopped, !terminal) of
            (SOME ending, _) => ending
          | (NONE, SOME ending) => ending
          | _ => Failed (failure ())
      end
    fun answer () =
      let
        val _ = Thread.fork (launch_output, [])
        val ending = finally drain_ending result_phases
      in report ending; ending end
    fun failed error =
      ((ignore (reap_launch true) handle cleanup => (ignore (report_error error); raise cleanup));
       report_error error)
    val ending = answer () handle e => failed e
  in
    {ending = ending, status = reap_launch false}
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
    fun wait () =
      (require_running stop;
       case HolbuildMachineMemory.try_reserve_regular admitted of
           SOME outcome => outcome
         | NONE => (OS.Process.sleep (HolbuildMachineMemory.retry_delay ()); wait ()))
  in
    wait () handle e => (if !waiting then record "fail" (Time.now ()) else (); raise e)
  end

fun start tc request stop results report report_error chain =
  let
    val scratch = HolbuildTempPath.temporary "call"
    val _ = OS.FileSys.mkDir scratch
    fun run () =
      let
        val dir = OS.FileSys.fullPath scratch
        val runtime = HolbuildRuntimePaths.runtime_root ()
        val file = Path.concat (runtime, "sml/call_entry_runtime.sml")
        val argv = HolbuildToolchain.theory_run_argv tc @ ["--noconfig", "--poly", file]
        val quote = HolbuildToolchain.quote
        val _ = materialize stop dir chain request
        val channel = listen_in dir
        fun launch lease admitted =
          let
            val _ = HolbuildHolSharedCache.note_hol_start ()
            fun launch_child run = with_child_tree dir lease (fn prefix => fn reap_writers =>
              let
                val script =
                  "printf '%s\\n' \"$$\";\n" ^ prefix ^
                  HolbuildToolchain.child_script (environment request)
                    (SOME HolbuildBuildExecTheoryCache.theory_child_oom_score)
                    dir argv run (Path.concat (dir, "hol.log")) NONE ^
                  "\nstatus=$?; printf '\\n'; exit \"$status\""
              in
                Group.run_shell_process_checked NONE NONE lease script
                  (serve stop dir channel results report report_error admitted reap_writers)
              end)
          in HolbuildActionSandbox.launch argv launch_child #status end
      in finally (fn () => #ending (admit stop launch)) (fn () => Channel.close channel) end
  in finally run (fn () => HolbuildRemoveTree.remove_untrusted scratch) end

fun run toolchain (request : Request.t) {path, check} =
  let
    val started = Time.now ()
    val deadline = Option.map (fn wall => Time.+ (started, wall)) (#wall request)
    val signalled = ref NONE
    val term = Signal.signal (Posix.Signal.term, Signal.SIG_HANDLE (fn _ => signalled := SOME Cancelled))
    val int = Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE (fn _ => signalled := SOME Interrupted))
    val pipe = Signal.signal (Posix.Signal.pipe, Signal.SIG_IGN)
    fun restore () =
      (ignore (Signal.signal (Posix.Signal.term, term));
       ignore (Signal.signal (Posix.Signal.int, int));
       ignore (Signal.signal (Posix.Signal.pipe, pipe)))
    fun stop () =
      case !signalled of
          SOME ending => SOME ending
        | NONE =>
            Option.mapPartial (fn t => if Time.>= (Time.now (), t) then SOME Limit else NONE) deadline
    fun call (results as {offset, ...} : result_file) =
      let
        val _ = write results "invocation" (#invocation request)
        val reported = ref false
        fun report ending = (reported := true; write results "status" (ending_text ending))
        fun classify (Ended ending) = ending
          | classify (IO.Io {cause, ...}) = Failed (General.exnMessage cause)
          | classify (OS.SysErr (msg, _)) = Failed msg
          | classify (Base.Error msg) = Failed msg
          | classify (HolbuildFileLock.Error msg) = Failed msg
          | classify (HolbuildMachineMemory.Error msg) = Failed msg
          | classify e = Failed (General.exnMessage e)
        fun report_error Thread.Interrupt = raise Thread.Interrupt
          | report_error e =
              if !reported orelse not (isSome (!offset)) then raise e
              else let val ending = classify e in report ending; ending end
        fun execute () =
          let
            val {family, reference, saved, ...} = #point request
            val store = Storage.share_store (HolbuildCache.cache_root ())
            val gen = Actions.probe_generation_path store family reference
            val ready = HolbuildToolchain.time_phase "call-find-state" (fn () =>
              if saved then Storage.file_exists gen
              else raise Ended (Unavailable "the point did not save a state"))
            val _ = HolbuildToolchain.time_phase "call-wait-save" (fn () => if ready then () else wait_for_save stop gen)
            val pin_start = Time.now ()
            val pin_recorded = ref false
            fun pinned status =
              (pin_recorded := true;
               HolbuildToolchain.append_timing (HolbuildToolchain.phase_line
                 {name = "call-pin", status = status, start = pin_start, finish = Time.now ()}))
            fun run_pinned () =
              let val {chain, modules, ...} = state_chain store family reference
              in
                with_saved_modules stop chain modules (fn () =>
                  (pinned "ok";
                   require_running stop;
                   start (toolchain (fn () => require_running stop)) request stop results report report_error chain))
              end
          in
            with_family stop store family run_pinned
            handle e => (if !pin_recorded then () else pinned "fail"; raise e)
          end
      in
        execute () handle e => report_error e
      end
    fun open_results () =
      let
        val permissions = Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.iwusr]
        fun open_file () =
          Posix.FileSys.createf (path, Posix.FileSys.O_WRONLY, Posix.FileSys.O.nonblock, permissions)
        fun write_results fd =
          (check ();
           Posix.FileSys.ftruncate (fd, 0);
           call {fd = fd, offset = ref (SOME 0)})
      in
        case HolbuildFileLock.with_regular_exclusive {path = path, open_file = open_file} write_results of
            SOME ending => ending
          | NONE => raise ResultsBusy
      end
  in finally open_results restore end

end

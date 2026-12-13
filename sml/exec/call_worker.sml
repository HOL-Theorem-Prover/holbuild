structure HolbuildCallWorker : sig
  datatype ending = Completed | Cancelled | Interrupted | Limit | Unavailable of string | Failed of string
  val ending_text : ending -> string
  val run : HolbuildToolchain.t -> HolbuildCallRequest.t -> string -> ending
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

fun write results tag text =
  let
    fun write_slice slice =
      if Word8VectorSlice.length slice = 0 then ()
      else
        let
          val count = Int.min (Word8VectorSlice.length slice, HolbuildBoundedOutput.max_write)
          val written = Posix.IO.writeVec (results, Word8VectorSlice.subslice (slice, 0, SOME count))
        in write_slice (Word8VectorSlice.subslice (slice, written, NONE)) end
    fun put bytes = write_slice (Word8VectorSlice.full (Byte.stringToBytes bytes))
  in
    put (Channel.header tag text);
    put text;
    Posix.IO.fsync results
  end

fun require_running stop =
  case stop () of NONE => () | SOME ending => raise Ended ending

fun wait_for_save stop gen =
  if Storage.file_exists gen then ()
  else
    (require_running stop;
     if HolbuildFileLock.is_locked {path = Actions.probe_pending_path gen}
     then (OS.Process.sleep poll; wait_for_save stop gen)
     else if Storage.file_exists gen then ()
     else raise Ended (Unavailable "the saved generation is absent"))

fun state_chain store family reference =
  let
    val {states, modules, ...} =
      Actions.probe_generation store family reference
      handle IO.Io _ => raise Ended (Unavailable "the saved generation is absent")
    val chain = map (Actions.store_path store family) (rev states)
  in
    if List.all Storage.file_exists chain then (map OS.FileSys.fullPath chain, modules)
    else raise Ended (Unavailable "the saved state's hierarchy is incomplete")
  end

fun with_saved_modules stop chain modules launch =
  let
    fun unavailable () = raise Ended (Unavailable "the saved state's theory modules are missing or changed")
    val loaded =
      Actions.chain_module_ids chain
      handle Fail _ => unavailable () | OS.SysErr _ => unavailable ()
    val root = Base.module_stores ()
    val stores = Redblackset.listItems (Redblackset.addList (Redblackset.empty String.compare,
      List.filter (fn dir => Path.dir dir = root) (map (Path.dir o #2) loaded)))
    val recorded = Redblackset.addList (Redblackset.empty String.compare,
      map (fn {id, digest, file} => id ^ " " ^ digest ^ " " ^ file) modules)
    fun module_row (id, path) =
      if Actions.module_file_id path = SOME id
      then Actions.module_id_hex id ^ " " ^ HolbuildHash.file_sha256 path ^ " " ^ Path.file path
      else unavailable ()
      handle IO.Io _ => unavailable () | OS.SysErr _ => unavailable ()
    fun verify () =
      Redblackset.equal (recorded, Redblackset.addList (Redblackset.empty String.compare, map module_row loaded))
    fun pin [] = if verify () then launch () else unavailable ()
      | pin (store :: rest) =
          (require_running stop;
           case HolbuildFileLock.try_acquire_shared_removable {path = HolbuildCache.module_store_lease_path store} of
               SOME lock => finally (fn () => pin rest) (fn () => HolbuildFileLock.release lock)
             | NONE => (OS.Process.sleep poll; pin (store :: rest)))
  in pin stores end

fun materialize dir chain (request : Request.t) =
  let
    val cache = HolbuildCache.cache_root ()
    val files = Path.concat (dir, "files")
    fun fetch destination sha =
      let val source = HolbuildCache.blob_path cache sha
      in
        if not (Storage.file_exists source) then raise Ended (Failed ("the cache has no blob " ^ sha))
        else
          (Base.copy_binary source destination;
           if HolbuildHash.file_sha256 destination = sha then ()
           else raise Ended (Failed ("the cache blob " ^ sha ^ " is corrupt")))
      end
    fun put {sha, name} = fetch (Path.concat (files, name)) sha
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

fun pid text =
  Option.map P.wordToPid (SysWord.fromString text)

fun read_group dir =
  Option.map P.wordToPid
    (Option.map #1 (SysWord.scan StringCvt.DEC Substring.getc
      (Substring.full (Base.read_text (Path.concat (dir, "group"))))))
  handle IO.Io _ => NONE

fun kill_writers dir process =
  case read_group dir of
      SOME group => signal (P.K_GROUP group) Posix.Signal.kill
    | NONE => Group.kill_child Posix.Signal.kill process

fun group_has_helpers group =
  let
    val {status, output} = HolbuildSpawn.run
      {program = "ps", args = ["-A", "-o", "pid=", "-o", "pgid=", "-o", "stat="], stderr = HolbuildSpawn.Merge}
    val name = Group.pid_text group
    fun live line =
      case String.tokens Char.isSpace line of
          [pid, pgid, state] => pgid = name andalso pid <> name andalso not (String.isPrefix "Z" state)
        | _ => false
  in
    if status = P.W_EXITED then List.exists live (String.tokens (fn c => c = #"\n") output)
    else raise Fail ("could not inspect call's process group: " ^ output)
  end

fun serve stop dir channel results admitted (process, reap) =
  let
    val output_closed = ref false
    val _ = Thread.fork (fn () =>
      ((ignore (TextIO.inputAll (Unix.textInstreamOf process)) handle IO.Io _ => ()); output_closed := true), [])
    fun ended () = !output_closed orelse Storage.file_exists (Path.concat (dir, "ended"))
    val child = ref NONE
    val stopping = ref NONE
    val forced = ref false
    val terminal = ref NONE
    val last_mark = ref admitted
    val first_result = ref NONE
    val last_result = ref NONE
    fun mark name =
      let val at = Time.now ()
      in phase name (!last_mark) at; last_mark := at end
    fun interrupt child = signal (P.K_PROC child) Posix.Signal.int
    fun request_stop ending =
      (stopping := SOME (ending, Time.+ (Time.now (), stop_grace));
       Option.app interrupt (!child))
    fun record tag text =
      let val _ = write results tag text
          val at = Time.now ()
      in
        if isSome (!first_result) then () else first_result := SOME at;
        last_result := SOME at;
        Channel.acknowledge channel (not (isSome (!stopping)))
      end
    fun frame {tag, text} =
      case tag of
          "hello" =>
            (child := pid text; mark "call-start-hol";
             if isSome (!stopping) then Option.app interrupt (!child) else ())
        | "loaded" => mark "call-load-modules"
        | "entered" => mark "call-enter"
        | "candidate" => record tag text
        | "checked" => record tag text
        | "done" => terminal := SOME Completed
        | "interrupted" => terminal := SOME Interrupted
        | "error" => terminal := SOME (Failed text)
        | _ => raise Fail ("unknown call frame: " ^ tag)
    fun drain () =
      let
        val _ =
          case (!stopping, !terminal) of
              (NONE, NONE) => Option.app request_stop (stop ())
            | _ => ()
        val _ =
          case !stopping of
              SOME (_, at) =>
                if !forced orelse Time.< (Time.now (), at) then ()
                else (kill_writers dir process; forced := true)
            | NONE => ()
        val ready = !forced orelse ended ()
      in
        case Channel.receive channel (if ready then Time.zeroTime else poll) of
            Channel.Closed => ()
          | Channel.Frames frames => (List.app frame frames; drain ())
          | Channel.Waiting => if ready then () else drain ()
      end
    fun settle until =
      if !forced orelse ended () then ()
      else if Time.>= (Time.now (), until) then kill_writers dir process
      else (OS.Process.sleep poll; settle until)
    fun finish urgent =
      let
        val _ = if urgent then kill_writers dir process else settle (Time.+ (Time.now (), stop_grace))
        (* Keep the leader unreaped so its process group cannot be reused. *)
        fun clean group =
          if group_has_helpers group then
            (signal (P.K_GROUP group) Posix.Signal.kill; OS.Process.sleep poll; clean group)
          else ()
        val _ = Option.app clean (read_group dir)
      in reap () end
    fun failure () =
      let
        val input = BinIO.openIn (Path.concat (dir, "hol.log"))
        val bytes = finally (fn () => BinIO.inputN (input, 4096)) (fn () => BinIO.closeIn input)
      in "HOL exited before the solver finished\n" ^ Byte.bytesToString bytes end
      handle IO.Io _ => "HOL exited before the solver finished"
    fun answer () =
      let
        val _ = drain ()
        val ending =
          case (!stopping, !terminal) of
              (SOME (ending, _), _) => ending
            | (NONE, SOME ending) => ending
            | _ => Failed (failure ())
        val _ = Option.app (phase "call-first-result" (!last_mark)) (!first_result)
        val _ =
          case (!first_result, !last_result) of
              (SOME first, SOME last) => phase "call-last-result" first last
            | _ => ()
      in write results "status" (ending_text ending); ending end
    val ending = answer () handle e => (ignore (finish true); raise e)
  in
    {ending = ending, status = finish false}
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
  (require_running stop;
   case HolbuildMachineMemory.reserve false (fn _ => ()) launch of
       SOME outcome => outcome
     | NONE => (OS.Process.sleep (HolbuildMachineMemory.retry_delay ()); admit stop launch))

fun start tc request stop results chain =
  let
    val dir = HolbuildTempPath.temporary "call"
    val _ = OS.FileSys.mkDir dir
    val runtime = HolbuildRuntimePaths.runtime_root ()
    val file = Path.concat (runtime, "sml/call_entry_runtime.sml")
    val api = Path.concat (runtime, "sml/call_runtime.sml")
    val argv = HolbuildToolchain.theory_run_argv tc @ ["--noconfig", "--poly", file]
    val quote = HolbuildToolchain.quote
    fun run () =
      let
        val _ = materialize dir chain request
        val channel = listen_in dir
        val admit_start = Time.now ()
        fun launch lease =
          let
            val admitted = Time.now ()
            val _ = phase "call-admit" admit_start admitted
            val _ = HolbuildHolSharedCache.note_hol_start ()
            fun launch_child run =
              let
                val script =
                  "printf '%s\\n' \"$$\" > " ^ quote (Path.concat (dir, "group")) ^ ";\n" ^
                  HolbuildToolchain.child_script (("HOLBUILD_CALL_API=" ^ api) :: environment request)
                    (SOME HolbuildBuildExecTheoryCache.theory_child_oom_score)
                    dir argv run (Path.concat (dir, "hol.log")) NONE ^
                  "\nstatus=$?; : > ended; exit \"$status\""
              in
                Group.run_shell_process_checked NONE NONE lease script (serve stop dir channel results admitted)
              end
          in HolbuildActionSandbox.launch argv launch_child #status end
      in finally (fn () => #ending (admit stop launch)) (fn () => Channel.close channel) end
  in finally run (fn () => HolbuildRemoveTree.remove_untrusted dir) end

fun run tc (request : Request.t) results_path =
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
    val {family, reference, saved} = #point request
    val store = Storage.share_store (HolbuildCache.cache_root ())
    val gen = Actions.probe_generation_path store family reference
    fun call results =
      let
        val _ = write results "invocation" (#invocation request)
        fun execute () =
          let
            val ready = HolbuildToolchain.time_phase "call-find-state" (fn () =>
              if saved then Storage.file_exists gen
              else raise Ended (Unavailable "the point did not save a state"))
            val _ = HolbuildToolchain.time_phase "call-wait-save" (fn () => if ready then () else wait_for_save stop gen)
          in
            Storage.with_store_family_lease store family (fn () =>
              let val pin_start = Time.now ()
                  val (chain, modules) = state_chain store family reference
              in
                with_saved_modules stop chain modules (fn () =>
                  (phase "call-pin" pin_start (Time.now ()); start tc request stop results chain))
              end)
          end
        fun early ending = (write results "status" (ending_text ending); ending)
      in
        execute ()
        handle Ended ending => early ending
             | HolbuildMachineMemory.Error msg => early (Failed msg)
             | IO.Io {cause, ...} => early (Failed (General.exnMessage cause))
             | OS.SysErr (msg, _) => early (Failed msg)
      end
    fun open_results () =
      let
        val open_mode = Posix.FileSys.O.trunc
        val permissions = Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.iwusr]
        val fd = Posix.FileSys.createf (results_path, Posix.FileSys.O_WRONLY, open_mode, permissions)
        val _ = Posix.IO.setfd (fd, Posix.IO.FD.cloexec)
      in finally (fn () => call fd) (fn () => Posix.IO.close fd) end
  in finally open_results restore end

end

structure HolbuildCallEntry : sig
  val set_entry :
    ({goals : {goal : 'goal, focused : bool} list, statement : 'goal,
      arguments : string, emit : {checked : bool, text : string} -> unit} -> unit) ->
    ('saved -> {statement : 'goal, goals : 'goal list, focus : int}) -> 'saved option -> unit
  val run : unit -> unit
  val set_read_only_modules : (unit -> unit) -> unit
  val replay_ready : string list -> unit
  val solve : (unit -> unit) -> (string -> unit) option -> unit
  val finish_replay : unit -> unit
  val unavailable_replay : unit -> unit
  val refuse_replay : string -> unit
end =
struct

structure Mutex = Thread.Mutex
structure Thread = Thread.Thread
structure FS = Posix.FileSys

fun send sock text =
  let
    fun write slice =
      if Word8VectorSlice.length slice = 0 then ()
      else write (Word8VectorSlice.subslice (slice, Socket.sendVec (sock, slice), NONE))
  in write (Word8VectorSlice.full (Byte.stringToBytes text)) end

fun read_file path =
  let val input = BinIO.openIn path
  in Byte.bytesToString (BinIO.inputAll input) before BinIO.closeIn input end

fun finally f cleanup = (f () handle e => (cleanup (); raise e)) before cleanup ()

fun copy_file source destination =
  let val input = BinIO.openIn source
  in
    finally (fn () =>
      let
        val output = BinIO.openOut destination
        fun copy () =
          let val bytes = BinIO.inputN (input, 65536)
          in if Word8Vector.length bytes = 0 then () else (BinIO.output (output, bytes); copy ()) end
      in finally copy (fn () => BinIO.closeOut output) end)
      (fn () => BinIO.closeIn input)
  end

fun private_inputs linked source destination =
  let
    fun copy name =
      let
        val src = OS.Path.concat (source, name)
        val dst = OS.Path.concat (destination, name)
      in copy_file src dst; FS.chmod (dst, FS.ST.mode (FS.stat src)) end
    fun stage name =
      let
        val path = OS.Path.concat ("files", name)
        val src = OS.Path.concat (source, path)
        val dst = OS.Path.concat (destination, path)
      in
        if not (List.exists (fn file => file = name) linked) then copy path
        else if FS.ST.isLink (FS.lstat src) then FS.symlink {old = FS.readlink src, new = dst}
        else FS.link {old = src, new = dst}
      end
    val _ = OS.FileSys.mkDir destination
    val _ = List.app copy ["arguments", "modules"]
    val _ = OS.FileSys.mkDir (OS.Path.concat (destination, "files"))
    val files = OS.FileSys.openDir (OS.Path.concat (source, "files"))
    fun loop () =
      case OS.FileSys.readDir files of
          NONE => ()
        | SOME name => (stage name; loop ())
  in finally loop (fn () => OS.FileSys.closeDir files) end

fun on_darwin () =
  List.exists (fn field => field = ("sysname", "Darwin")) (Posix.ProcEnv.uname ())

fun prevent_socket_inheritance fd =
  (Posix.IO.setfd (fd, Posix.IO.FD.cloexec);
   if on_darwin () then
     let
       open Foreign
       val symbol = getSymbol (loadExecutable ()) "change_fdguard_np"
       val guard = buildCall6 (symbol, (cInt, cPointer, cUint, cStar cUint64, cUint, cPointer), cInt)
       (* GUARD_CLOSE | GUARD_DUP | GUARD_SOCKET_IPC | GUARD_FILEPORT *)
       val rc = guard (SysWord.toInt (Posix.FileSys.fdToWord fd), Memory.null, 0, ref 1, 15, Memory.null)
     in if rc = 0 then () else raise Fail "could not guard the call socket" end
   else ())

fun close_writer_socket sock fd =
  if on_darwin () then
    let
      open Foreign
      val symbol = getSymbol (loadExecutable ()) "close_guarded_np"
      val close = buildCall2 (symbol, (cInt, cStar cUint64), cInt)
    in
      if close (SysWord.toInt (FS.fdToWord fd), ref 1) = 0 then ()
      else raise Fail "could not close the writer's call socket"
    end
  else Socket.close sock

type invocation = {arguments : string, emit : {checked : bool, text : string} -> unit}
val entry : (invocation -> unit) option ref = ref NONE

fun set_entry solver project saved =
  let
    val {statement, goals, focus} =
      project (case saved of SOME point => point | NONE => raise Fail "the saved state has no call point")
    fun mark _ [] = []
      | mark n (goal :: rest) = {goal = goal, focused = n > 0} :: mark (n - 1) rest
    val goals = mark focus goals
  in
    entry := SOME (fn {arguments, emit} =>
      solver {goals = goals, statement = statement, arguments = arguments, emit = emit})
  end

fun evaluate source =
  let
    val chars = ref (explode source)
    fun reader () = case !chars of [] => NONE | c :: rest => (chars := rest; SOME c)
    val messages = ref ""
    fun message {message, ...} = PolyML.prettyPrint (fn text => messages := !messages ^ text, 70) message
  in
    (PolyML.compiler (reader, [PolyML.Compiler.CPErrorMessageProc message])
     handle Fail _ => raise Fail ("could not bind call entry:\n" ^ !messages)) ()
  end

fun bind name =
  evaluate ("val _ = HolbuildCallEntry.set_entry " ^ name ^
    " (fn p => {statement = #statement p, goals = #goals p, focus = #focus p})" ^
    " (HolbuildProbePoints.saved_point ());")

val replay_ready_ref = ref (fn (_ : string list) => raise Fail "no replay")
val solve_ref = ref (fn (_ : unit -> unit) => fn (_ : (string -> unit) option) => raise Fail "no replay")
val finish_ref = ref (fn () => raise Fail "no replay")
val unavailable_ref = ref (fn () => raise Fail "no replay")
val refuse_ref = ref (fn (_ : string) => raise Fail "no replay")
fun replay_ready parents = !replay_ready_ref parents
fun solve prepare save = !solve_ref prepare save
fun finish_replay () = !finish_ref ()
fun unavailable_replay () = !unavailable_ref ()
fun refuse_replay name = !refuse_ref name

exception StateUnavailable of string
exception FileUnavailable of string

fun file_identity path =
  let val st = FS.stat path
  in
    if FS.ST.isReg st then
      SOME (SysWord.toString (FS.devToWord (FS.ST.dev st)) ^ ":" ^
            SysWord.toString (FS.inoToWord (FS.ST.ino st)))
    else NONE
  end
  handle OS.SysErr _ => NONE

val read_only_modules = ref (fn () => ())
fun set_read_only_modules setter = read_only_modules := setter

fun load_state base =
  let
    (* Keep the compiled transport across the namespace restore. The
       solver and point are bound together against the restored HOL types. *)
    val ns = PolyML.globalNameSpace
    val bridge = valOf (#lookupStruct ns "HolbuildCallEntry")
    (* The restored script may shadow Meta. Keep the original HOL binding. *)
    val _ = case #lookupStruct ns "Meta" of
        SOME meta =>
          if isSome (#lookupVal (PolyML.NameSpace.Structures.contents meta) "theoryModuleWriteLimit")
          then evaluate "val _ = HolbuildCallEntry.set_read_only_modules (fn () => Meta.theoryModuleWriteLimit := 0);"
          else ()
      | NONE => ()
    val paths = map (valOf o String.fromString) (String.tokens (fn c => c = #"\n") (read_file "chain"))
  in
    ((if base then PolyML.SaveState.loadState (hd paths) else PolyML.SaveState.loadHierarchy paths)
     handle Fail msg => raise StateUnavailable msg
          | e as OS.SysErr _ => raise StateUnavailable (General.exnMessage e));
    #enterStruct ns ("HolbuildCallEntry", bridge);
    (!read_only_modules) ()
  end

fun cloexec_pipe () =
  let val pipe as {infd, outfd} = Posix.IO.pipe ()
  in
    List.app (fn fd => Posix.IO.setfd (fd, Posix.IO.FD.cloexec)) [infd, outfd];
    pipe
  end

fun run () =
  let
    val dir = Option.getOpt (OS.Process.getEnv "HOLBUILD_CALL_DIR", ".")
    val replay = OS.Process.getEnv "HOLBUILD_CALL_REPLAY"
    val sock = UnixSock.Strm.socket ()
    val fd = valOf (Posix.FileSys.iodToFD (Socket.ioDesc sock))
    val _ = prevent_socket_inheritance fd
    val previous = OS.FileSys.getDir ()
    fun in_dir path f =
      (OS.FileSys.chDir path; finally f (fn () => OS.FileSys.chDir previous))
    val _ = in_dir dir (fn () => Socket.connect (sock, UnixSock.toAddr "ch"))
    val lock = Mutex.mutex ()
    fun send_frame tag text = (send sock (tag ^ " " ^ Int.toString (size text) ^ "\n"); send sock text)
    val _ = send_frame "booted" ""
    fun serial f =
      let
        val attributes = Thread.getAttributes ()
        val _ = Thread.setAttributes [Thread.InterruptState Thread.InterruptDefer]
        val _ = Mutex.lock lock
        fun release () = (Mutex.unlock lock; Thread.setAttributes attributes)
      in (f () handle e => (release (); raise e)) before release () end
    fun accepted tag text =
      serial (fn () => (send_frame tag text; Byte.bytesToString (Socket.recvVec (sock, 1)))) = "A"
    fun emit {checked, text} =
      if accepted (if checked then "checked" else "candidate") text then () else raise Thread.Interrupt
    fun finish tag text = serial (fn () => send_frame tag text)
    val report_missing = OS.Process.getEnv "HOLBUILD_CALL_REPORT_MISSING_LOADS" = SOME "1"
    fun failure e =
      let
        val () =
          case e of
              Fail msg =>
                if report_missing andalso
                   List.exists (fn prefix => String.isPrefix prefix msg) ["Cannot find file ", "Use: non-existent file "]
                then (TextIO.output (TextIO.stdErr, "\n" ^ msg ^ "\n"); TextIO.flushOut TextIO.stdErr)
                else ()
            | _ => ()
      in finish "error" (General.exnMessage e) end
    val owner = Thread.self ()
    val _ = Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE (fn _ => Thread.interrupt owner))
    val lifetime =
      if OS.Process.getEnv "HOLBUILD_CALL_SAVE_BEFORE" = SOME "1" then
        SOME (cloexec_pipe ())
      else NONE
    fun exit_replay status =
      let
        fun wait {infd, outfd} =
          (Posix.IO.close outfd; ignore (Posix.IO.readVec (infd, 1)); Posix.IO.close infd)
        val _ = Thread.setAttributes [Thread.InterruptState Thread.InterruptDefer]
        val _ = Socket.shutdown (sock, Socket.NO_SENDS)
        (* The watcher must see a live replay leader until the writers leave. *)
        val _ = Option.app wait lifetime
      in OS.Process.exit status end
    fun end_process tag text = (finish tag text; exit_replay OS.Process.success)
    fun staged_file line =
      case String.fields (fn c => c = #"\t") line of
          [name] => (name, NONE)
        | [name, id] => (name, SOME id)
        | _ => raise Fail "invalid call file entry"
    fun staged_files list = map staged_file
      (String.tokens (fn c => c = #"\n") (read_file (OS.Path.concat (dir, list))))
    val modules = staged_files "modules"
    val read_only = staged_files "read-only"
    fun invoke loaded cwd =
      let
        fun input name = OS.Path.concat (cwd, name)
        fun staged name = input (OS.Path.concat ("files", name))
        fun check (name, id) =
          if not (isSome id) orelse file_identity (staged name) = id then ()
          else raise FileUnavailable ("call file left the cache: " ^ name)
        fun reading files f =
          (List.app check files;
           f () handle Thread.Interrupt => raise Thread.Interrupt | e => (List.app check files; raise e))
        fun load_module (file as (name, _)) =
          (reading [file] (fn () => ignore (PolyML.SaveState.loadModule (staged name))); check file)
        fun solve () =
          (List.app load_module modules;
           loaded ();
           List.app check read_only;
           send_frame "loaded" "";
           bind (valOf (OS.Process.getEnv "HOLBUILD_CALL_ENTRY"));
           let val arguments = read_file (input "arguments")
           in
             send_frame "entered" "";
             valOf (!entry) {arguments = arguments, emit = emit}
           end)
      in reading read_only solve end
    fun run_replay script =
      let
        val _ = in_dir dir (fn () => load_state (isSome (OS.Process.getEnv "HOLBUILD_CALL_BASE")))
        val _ = send_frame "hello" ""
        val _ = send_frame "replay-start" ""
        val isolate = isSome (OS.Process.getEnv "HOLBUILD_CALL_ISOLATE")
        val linked = List.mapPartial (fn (name, id) => Option.map (fn _ => name) id) (modules @ read_only)
        val solvers = ref 0
        fun working_dir index =
          if isolate then
            let val path = OS.Path.concat (dir, "solver-" ^ Int.toString index)
            in private_inputs linked dir path; path end
          else dir
        fun abandon () = exit_replay OS.Process.failure
        fun redirect old new = if old = new then () else Posix.IO.dup2 {old = old, new = new}
        fun quiet_output () =
          let
            val null = FS.openf ("/dev/null", FS.O_WRONLY, FS.O.flags [])
            val err =
              if report_missing then
                FS.createf (OS.Path.concat (dir, "solver.log"), FS.O_WRONLY,
                  FS.O.flags [FS.O.append], FS.S.flags [FS.S.irusr, FS.S.iwusr])
              else null
            val () = redirect null FS.stdout
            val () = redirect err FS.stderr
            fun close fd = if fd = FS.stdout orelse fd = FS.stderr then () else Posix.IO.close fd
          in close null; if err = null then () else close err end
        (* Saving beside the module loads would delay the solver, so the writer
           waits until the returned function is called or the solver exits. *)
        fun start_writer index save =
          let
            val ticket = Int.toString index
            val forked = SOME (cloexec_pipe (), Posix.Process.fork ()) handle OS.SysErr _ => NONE
          in
            case forked of
                SOME ({infd, outfd}, NONE) =>
                  ((ignore (Signal.signal (Posix.Signal.int, Signal.SIG_IGN));
                    close_writer_socket sock fd;
                    Posix.IO.close outfd;
                    ignore (Posix.IO.readVec (infd, 1));
                    save (OS.Path.concat (dir, "before-" ^ ticket));
                    Posix.Process.exit 0w0)
                   handle _ => Posix.Process.exit 0w1)
              | SOME ({infd, outfd}, SOME _) =>
                  (Posix.IO.close infd;
                   ignore (accepted "before-saving" ticket);
                   fn () => Posix.IO.close outfd)
              | NONE => ignore
          end
        fun fork_solver prepare save =
          let
            val index = !solvers
            val _ = solvers := index + 1
            val cwd = working_dir index
            val () = if report_missing then (TextIO.flushOut TextIO.stdOut; TextIO.flushOut TextIO.stdErr) else ()
          in case Posix.Process.fork () of
              NONE =>
                ((Option.app (Posix.IO.close o #infd) lifetime;
                  quiet_output ();
                  prepare ();
                  let val loaded = getOpt (Option.map (start_writer index) save, ignore)
                  in in_dir cwd (fn () => invoke loaded cwd) end;
                  Posix.Process.exit 0w0)
                 handle Thread.Interrupt => Posix.Process.exit 0w2
                      | FileUnavailable msg => (finish "unavailable" msg; Posix.Process.exit 0w1)
                      | e => (failure e; Posix.Process.exit 0w1))
            | SOME pid =>
                (case Posix.Process.waitpid (Posix.Process.W_CHILD pid, []) of
                     (_, Posix.Process.W_EXITED) => send_frame "replay-start" ""
                   | (_, Posix.Process.W_EXITSTATUS 0w2) => raise Thread.Interrupt
                   | (_, Posix.Process.W_EXITSTATUS 0w1) => abandon ()
                   | _ => end_process "error" "the replay solver failed")
          end
        val _ = replay_ready_ref := (fn parents =>
          if accepted "replay-ready" (String.concatWith "\n" parents) then () else abandon ())
        val _ = solve_ref := fork_solver
        val _ = finish_ref := (fn () => end_process "done" "")
        fun unavailable () = end_process "unavailable" "the replay ended without reaching its location"
        val _ = unavailable_ref := unavailable
        val _ = refuse_ref := (fn name => end_process "refused" name)
      in
        use script;
        unavailable ()
      end
    fun run_entry () =
      case replay of
          SOME script => run_replay script
        | NONE => (load_state false; send_frame "hello" ""; invoke ignore (OS.FileSys.getDir ()); finish "done" "")

  in
    (run_entry ()
     handle Thread.Interrupt => finish "interrupted" ""
          | FileUnavailable msg => finish "unavailable" msg
          | StateUnavailable msg =>
              send_frame "unavailable" ("could not restore saved call state: " ^ msg)
          | e => failure e);
    exit_replay OS.Process.success
  end

end

val _ = HolbuildCallEntry.run ()

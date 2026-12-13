(* Load the stored hierarchy by name. Its original parent paths can have been
   reused by a later check. This phrase runs before compiling against HOL. *)
val _ =
  let
    val chain = TextIO.openIn "chain"
    val paths = TextIO.inputAll chain before TextIO.closeIn chain
  in
    PolyML.SaveState.loadHierarchy
      (map (valOf o String.fromString) (String.tokens (fn c => c = #"\n") paths))
  end;

val _ = use (valOf (OS.Process.getEnv "HOLBUILD_CALL_API"));

structure HolbuildCallEntry : sig
  val entry : (HolbuildCall.input -> unit) option ref
  val run : unit -> unit
end =
struct

fun send sock text =
  let
    fun write slice =
      if Word8VectorSlice.length slice = 0 then ()
      else write (Word8VectorSlice.subslice (slice, Socket.sendVec (sock, slice), NONE))
  in write (Word8VectorSlice.full (Byte.stringToBytes text)) end

fun frame_header tag text = tag ^ " " ^ Int.toString (size text) ^ "\n"

fun read_file path =
  let val input = BinIO.openIn path
  in Byte.bytesToString (BinIO.inputAll input) before BinIO.closeIn input end

fun prevent_socket_inheritance fd =
  (Posix.IO.setfd (fd, Posix.IO.FD.cloexec);
   if List.exists (fn field => field = ("sysname", "Darwin")) (Posix.ProcEnv.uname ()) then
     let
       open Foreign
       val symbol = getSymbol (loadExecutable ()) "change_fdguard_np"
       val guard = buildCall6 (symbol, (cInt, cPointer, cUint, cStar cUint64, cUint, cPointer), cInt)
       (* GUARD_CLOSE | GUARD_DUP | GUARD_SOCKET_IPC | GUARD_FILEPORT *)
       val rc = guard (SysWord.toInt (Posix.FileSys.fdToWord fd), Memory.null, 0, ref 1, 15, Memory.null)
     in if rc = 0 then () else raise Fail "could not guard the call socket" end
   else ())

val entry : (HolbuildCall.input -> unit) option ref = ref NONE

fun resolve name =
  let
    val chars = ref (explode ("val _ = HolbuildCallEntry.entry := SOME " ^ name ^ ";"))
    fun reader () = case !chars of [] => NONE | c :: rest => (chars := rest; SOME c)
    val messages = ref ""
    fun message {message, ...} = PolyML.prettyPrint (fn text => messages := !messages ^ text, 70) message
  in
    (PolyML.compiler (reader, [PolyML.Compiler.CPErrorMessageProc message]) ()
     handle Fail _ => raise Fail ("could not bind call entry " ^ name ^ ":\n" ^ !messages));
    valOf (!entry)
  end

fun run () =
  let
    val owner = Thread.self ()
    val _ = Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE (fn _ => Thread.interrupt owner))
    val sock = UnixSock.Strm.socket ()
    val fd = valOf (Posix.FileSys.iodToFD (Socket.ioDesc sock))
    val _ = prevent_socket_inheritance fd
    val _ = Socket.connect (sock, UnixSock.toAddr "ch")
    val lock = Mutex.mutex ()
    fun send_frame tag text = (send sock (frame_header tag text); send sock text)
    fun serial f =
      let
        val attributes = Thread.getAttributes ()
        val _ = Thread.setAttributes [Thread.InterruptState Thread.InterruptDefer]
        val _ = Mutex.lock lock
        fun release () = (Mutex.unlock lock; Thread.setAttributes attributes)
      in (f () handle e => (release (); raise e)) before release () end
    fun emit {checked, text} =
      if serial (fn () =>
        (send_frame (if checked then "checked" else "candidate") text;
         Byte.bytesToString (Socket.recvVec (sock, 1)))) = "A" then ()
      else raise Thread.Interrupt
    fun run_entry () =
      let
        val names = String.tokens (fn c => c = #"\n") (read_file "modules")
        val _ = List.app (fn name => ignore (PolyML.SaveState.loadModule (OS.Path.concat ("files", name)))) names
        val _ = send_frame "loaded" ""
        val solver = resolve (valOf (OS.Process.getEnv "HOLBUILD_CALL_ENTRY"))
        val {statement, goals, focus, ...} = valOf (HolbuildProbePoints.saved_point ())

        fun mark _ [] = []
          | mark n (goal :: rest) = {goal = goal, focused = n > 0} :: mark (n - 1) rest
        val goals = mark focus goals
        val input = {goals = goals, statement = statement, arguments = read_file "arguments", emit = emit}
      in
        send_frame "entered" "";
        solver input;
        serial (fn () => send_frame "done" "")
      end
  in
    send_frame "hello" (SysWord.toString (Posix.Process.pidToWord (Posix.ProcEnv.getpid ())));
    (run_entry ()
     handle Thread.Interrupt => serial (fn () => send_frame "interrupted" "")
          | e => serial (fn () => send_frame "error" (General.exnMessage e)));
    Socket.shutdown (sock, Socket.NO_SENDS);
    OS.Process.exit OS.Process.success
  end

end

val _ = HolbuildCallEntry.run ()

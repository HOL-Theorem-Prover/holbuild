structure HolbuildCallEntry : sig
  val set_entry :
    ({goals : {goal : 'goal, focused : bool} list, statement : 'goal,
      arguments : string, emit : {checked : bool, text : string} -> unit} -> unit) ->
    ('saved -> {statement : 'goal, goals : 'goal list, focus : int}) -> 'saved option -> unit
  val run : unit -> unit
end =
struct

structure Thread = Thread.Thread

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

fun bind name =
  let
    val chars = ref (explode ("val _ = HolbuildCallEntry.set_entry " ^ name ^
      " (fn p => {statement = #statement p, goals = #goals p, focus = #focus p})" ^
      " (HolbuildProbePoints.saved_point ());"))
    fun reader () = case !chars of [] => NONE | c :: rest => (chars := rest; SOME c)
    val messages = ref ""
    fun message {message, ...} = PolyML.prettyPrint (fn text => messages := !messages ^ text, 70) message
  in
    (PolyML.compiler (reader, [PolyML.Compiler.CPErrorMessageProc message])
     handle Fail _ => raise Fail ("could not bind call entry " ^ name ^ ":\n" ^ !messages)) ()
  end

exception StateUnavailable of string

fun load_state () =
  let
    (* Keep the compiled transport across the namespace restore. The
       solver and point are bound together against the restored HOL types. *)
    val ns = PolyML.globalNameSpace
    val bridge = valOf (#lookupStruct ns "HolbuildCallEntry")
    val paths = map (valOf o String.fromString) (String.tokens (fn c => c = #"\n") (read_file "chain"))
  in
    (PolyML.SaveState.loadHierarchy paths handle Fail msg => raise StateUnavailable msg);
    #enterStruct ns ("HolbuildCallEntry", bridge)
  end

fun run () =
  let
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
        val _ = load_state ()
        val owner = Thread.self ()
        val _ = Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE (fn _ => Thread.interrupt owner))
        val _ = send_frame "hello" (SysWord.toString (Posix.Process.pidToWord (Posix.ProcEnv.getpid ())))
        val names = String.tokens (fn c => c = #"\n") (read_file "modules")
        val _ = List.app (fn name => ignore (PolyML.SaveState.loadModule (OS.Path.concat ("files", name)))) names
        val _ = send_frame "loaded" ""
        val _ = bind (valOf (OS.Process.getEnv "HOLBUILD_CALL_ENTRY"))
        val arguments = read_file "arguments"
      in
        send_frame "entered" "";
        valOf (!entry) {arguments = arguments, emit = emit};
        serial (fn () => send_frame "done" "")
      end
  in
    (run_entry ()
     handle Thread.Interrupt => serial (fn () => send_frame "interrupted" "")
          | StateUnavailable msg =>
              send_frame "unavailable" ("could not restore saved call state: " ^ msg)
          | e => serial (fn () => send_frame "error" (General.exnMessage e)));
    Socket.shutdown (sock, Socket.NO_SENDS);
    OS.Process.exit OS.Process.success
  end

end

val _ = HolbuildCallEntry.run ()

structure HolbuildTheoryControl : sig
  datatype message =
      ParentOutline of {input_key : string, outline_key : string}
    | ParentFinal of string
    | ModuleReady of {key : string, found : bool}
    | ToolCacheReady of {key : string, found : bool}
    | AdmitRun of string
  exception Rejected of string
  exception Cancelled
  exception Closed
  type t
  val start : int option -> t
  val present : t -> bool
  val check : t -> unit
  val take : t -> (message -> 'a option) -> 'a option
  val await : t -> (message -> 'a option) -> 'a
end =
struct

datatype message =
    ParentOutline of {input_key : string, outline_key : string}
  | ParentFinal of string
  | ModuleReady of {key : string, found : bool}
  | ToolCacheReady of {key : string, found : bool}
  | AdmitRun of string

exception Rejected of string
exception Cancelled
exception Closed

datatype state = Open | Ended | Cancel | Invalid of string

type t = {state : state ref, pending : message list ref, mutex : Mutex.mutex,
          wake : ConditionVar.conditionVar, present : bool}

fun decode line =
  let
    val input = JSONParser.openString line
    fun complete () =
      let
        val value = JSONParser.parse input
        val (tail, _) = valOf (!input)
        val _ = if CharVector.all Char.isSpace (#1 (TextIO.StreamIO.inputAll tail)) then ()
                else raise Fail "unexpected text after control object"
      in value end
    val value =
      (complete () before JSONParser.close input)
      handle Fail msg => (JSONParser.close input; raise Rejected ("invalid control JSON: " ^ msg))
    val fields =
      case value of JSON.OBJECT fields => fields | _ => raise Rejected "expected a control object"
    fun read name =
      case List.filter (fn (key, _) => key = name) fields of
          [(_, value)] => value
        | _ => raise Rejected ("control message needs one " ^ name)
    fun key name =
      case read name of
          JSON.STRING sha => if HolbuildHash.valid_sha256 sha then sha
                             else raise Rejected ("invalid control key " ^ name)
        | _ => raise Rejected ("control key " ^ name ^ " must be a string")
    fun answer () =
      {key = key "key", found = case read "found" of JSON.BOOL b => b
                               | _ => raise Rejected "control found must be a boolean"}
  in
    case read "type" of
        JSON.STRING "parent_outline" => SOME (ParentOutline {input_key = key "input_key", outline_key = key "outline_key"})
      | JSON.STRING "parent_final" => SOME (ParentFinal (key "input_key"))
      | JSON.STRING "module_ready" => SOME (ModuleReady (answer ()))
      | JSON.STRING "tool_cache_ready" => SOME (ToolCacheReady (answer ()))
      | JSON.STRING "admit_run" => SOME (AdmitRun (key "input_key"))
      | JSON.STRING "cancel" => NONE
      | _ => raise Rejected "unknown control message type"
  end

fun locked mutex f =
  (Mutex.lock mutex; (f () before Mutex.unlock mutex) handle e => (Mutex.unlock mutex; raise e))

fun start control_fd =
  let
    val state = ref (if isSome control_fd then Open else Ended)
    val pending = ref []
    val mutex = Mutex.mutex ()
    val wake = ConditionVar.conditionVar ()
    fun update f = locked mutex (fn () => (f (); ConditionVar.broadcast wake))
    fun stop reason = (update (fn () => state := reason); HolbuildToolchain.cleanup_active_children ())
    fun start_reader fd =
      let
        val original = Posix.FileSys.wordToFD (SysWord.fromInt fd)
        val _ =
          if #2 (Posix.IO.getfl original) = Posix.FileSys.O_WRONLY
          then raise Rejected "control fd is not readable" else ()
        val copy = Posix.IO.dup original
        val _ = Posix.IO.setfd (copy, Posix.IO.FD.cloexec)
        val _ =
          if fd <> 0 then Posix.IO.setfd (original, Posix.IO.FD.cloexec)
          else
            let
              val null = Posix.FileSys.openf ("/dev/null", Posix.FileSys.O_RDONLY, Posix.FileSys.O.flags [])
            in
              Posix.IO.dup2 {old = null, new = original} before Posix.IO.close null
              handle e => (Posix.IO.close null; raise e)
            end
        val input = TextIO.mkInstream
          (TextIO.StreamIO.mkInstream
            (Posix.IO.mkTextReader {fd = copy, name = "control stream", initBlkMode = true}, ""))
        fun loop () =
          case TextIO.inputLine input of
              NONE => update (fn () => state := Ended)
            | SOME line =>
                case decode line of
                    NONE => stop Cancel
                  | SOME message => (update (fn () => pending := !pending @ [message]); loop ())
        fun read () =
          (loop () handle Rejected msg => stop (Invalid msg) | IO.Io _ => stop (Invalid "could not read control stream"))
          before TextIO.closeIn input
      in
        ignore (Thread.fork (read, []))
      end
    val _ = Option.app start_reader control_fd
  in {state = state, pending = pending, mutex = mutex, wake = wake, present = isSome control_fd} end

fun present ({present, ...} : t) = present

fun check_state state =
  case !state of Cancel => raise Cancelled | Invalid msg => raise Rejected msg | _ => ()

fun check ({state, mutex, ...} : t) = locked mutex (fn () => check_state state)

fun find pending select =
  let
    fun scan _ [] = NONE
      | scan earlier (message :: rest) =
          case select message of
              SOME result => (pending := List.revAppend (earlier, rest); SOME result)
            | NONE => scan (message :: earlier) rest
  in scan [] (!pending) end

fun take ({state, pending, mutex, ...} : t) select =
  locked mutex (fn () =>
    (check_state state;
     case find pending select of
         NONE => if !state = Ended then raise Closed else NONE
       | result => result))

fun await ({state, pending, mutex, wake, ...} : t) select =
  let
    fun wait () =
      (check_state state;
       case find pending select of
           SOME result => result
         | NONE => if !state = Ended then raise Closed
                   else (ConditionVar.wait (wake, mutex); wait ()))
  in locked mutex wait end

end

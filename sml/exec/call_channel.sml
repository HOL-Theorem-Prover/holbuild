structure HolbuildCallChannel : sig
  type t
  type frame = {tag : string, text : string}
  datatype read = AwaitingConnection | Waiting | Frames of frame list | Closed

  val header : string -> string -> string
  val listen : string -> t
  val receive : t -> Time.time -> read
  val drain_buffered : t -> (frame list -> unit) -> unit
  val acknowledge : t -> bool -> unit
  val close : t -> unit

  type sender
  val with_sender : string -> (sender -> 'a) -> 'a
  val send_frame : sender -> string -> string -> bool
  val send_final_frame : sender -> Time.time option -> string -> string -> bool
  val disconnected : sender -> bool
end =
struct

type frame = {tag : string, text : string}
datatype read = AwaitingConnection | Waiting | Frames of frame list | Closed
datatype pending = Header of string | Body of {tag : string, left : int, chunks : string list}

type t = {listener : (UnixSock.unix, Socket.passive Socket.stream) Socket.sock,
          connection : (UnixSock.unix, Socket.active Socket.stream) Socket.sock option ref,
          pending : pending ref}

fun header tag text = tag ^ " " ^ Int.toString (size text) ^ "\n"

fun frames input pending =
  let
    fun read (Header prefix) rest acc =
          (case CharVector.findi (fn (_, c) => c = #"\n") rest of
               NONE => (rev acc, Header (prefix ^ rest))
             | SOME (newline, _) =>
                 (case String.tokens (fn c => c = #" ") (prefix ^ String.substring (rest, 0, newline)) of
                      [tag, n] =>
                        read (Body {tag = tag, left = valOf (Int.fromString n), chunks = []})
                             (String.extract (rest, newline + 1, NONE)) acc
                    | _ => raise Fail "invalid call frame header"))
      | read (Body {tag, left, chunks}) rest acc =
          if size rest < left then (rev acc, Body {tag = tag, left = left - size rest, chunks = rest :: chunks})
          else
            let val text = String.concat (rev (String.substring (rest, 0, left) :: chunks))
            in read (Header "") (String.extract (rest, left, NONE)) ({tag = tag, text = text} :: acc) end
  in read pending input [] end

fun listen path : t =
  let
    val listener = UnixSock.Strm.socket ()
    val fd = valOf (Posix.FileSys.iodToFD (Socket.ioDesc listener))
    val _ = (Posix.IO.setfd (fd, Posix.IO.FD.cloexec);
             Socket.bind (listener, UnixSock.toAddr path);
             Socket.listen (listener, 1))
            handle e => (Socket.close listener; raise e)
  in {listener = listener, connection = ref NONE, pending = ref (Header "")} end

fun ready socket timeout =
  not (null (#rds (Socket.select {rds = [Socket.sockDesc socket], wrs = [], exs = [], timeout = SOME timeout})))

fun connect ({listener, connection, ...} : t) timeout =
  case !connection of
      NONE =>
        if ready listener timeout
        then (connection := Option.map #1 (Socket.acceptNB listener); !connection)
        else NONE
    | current => current

fun parse pending bytes =
  let val (complete, rest) = frames (Byte.bytesToString bytes) (!pending)
  in pending := rest; complete end

fun on_reset fallback f =
  f () handle e as OS.SysErr (_, SOME error) =>
    if OS.errorName error = "ECONNRESET" then fallback else raise e

fun receive (channel as {pending, ...} : t) timeout =
  let
    val connected = isSome (!(#connection channel))
  in
    case connect channel timeout of
        NONE => AwaitingConnection
      | SOME sock =>
          if not (ready sock (if connected then timeout else Time.zeroTime)) then Waiting
          else
            on_reset Closed (fn () =>
              let val bytes = Socket.recvVec (sock, 65536)
              in if Word8Vector.length bytes = 0 then Closed else Frames (parse pending bytes) end)
  end

fun drain_buffered (channel as {pending, ...} : t) consume =
  case connect channel Time.zeroTime of
      NONE => ()
    | SOME sock =>
        let
          fun drain 0 = ()
            | drain left =
                case on_reset NONE (fn () => Socket.recvVecNB (sock, Int.min (left, 65536))) of
                    NONE => ()
                  | SOME bytes =>
                      let val count = Word8Vector.length bytes
                      in if count = 0 then () else (consume (parse pending bytes); drain (left - count)) end
        in drain (on_reset 0 (fn () => Socket.Ctl.getNREAD sock)) end

fun acknowledge ({connection, ...} : t) keep_going =
  let
    val sock = valOf (!connection)
    val byte = Byte.stringToBytes (if keep_going then "A" else "S")
  in
    ignore (Socket.sendVec (sock, Word8VectorSlice.full byte))
    handle e as OS.SysErr (_, SOME error) =>
      if error = Posix.Error.pipe orelse OS.errorName error = "ECONNRESET" then () else raise e
  end

fun close ({listener, connection, ...} : t) =
  (Option.app Socket.close (!connection); Socket.close listener)

type sender = (UnixSock.unix, Socket.active Socket.stream) Socket.sock

fun with_sender path use =
  let
    val sock = UnixSock.Strm.socket ()
    fun connect () =
      let val fd = valOf (Posix.FileSys.iodToFD (Socket.ioDesc sock))
      in
        Posix.IO.setfd (fd, Posix.IO.FD.cloexec);
        Socket.connect (sock, UnixSock.toAddr path);
        use sock
      end
  in (connect () handle e => (Socket.close sock; raise e)) before Socket.close sock end

fun send_frame sock tag text =
  let
    fun send slice =
      if Word8VectorSlice.isEmpty slice then ()
      else
        let val n = Socket.sendVec (sock, slice)
        in if n > 0 then send (Word8VectorSlice.subslice (slice, n, NONE))
           else raise Fail "the call worker connection closed" end
    fun write value = send (Word8VectorSlice.full (Byte.stringToBytes value))
  in
    write (header tag text);
    write text;
    Byte.bytesToString (Socket.recvVec (sock, 1)) = "A"
  end

(* Optional frames are the last exchange on the bridge. A partial send
   can close the stream because the worker already has the terminal status. *)
fun send_final_frame sock NONE tag text = send_frame sock tag text
  | send_final_frame sock (SOME until) tag text =
      let
        exception Elapsed
        val desc = Socket.sockDesc sock
        fun remaining () =
          let val now = Time.now ()
          in if Time.< (now, until) then Time.- (until, now) else raise Elapsed end
        fun wait_for writing =
          (ignore (Socket.select {rds = if writing then [] else [desc], wrs = if writing then [desc] else [],
                                  exs = [], timeout = SOME (remaining ())});
           ignore (remaining ()))
        fun send slice =
          if Word8VectorSlice.isEmpty slice then ()
          else
            (ignore (remaining ());
             case Socket.sendVecNB (sock, slice) of
                 NONE => (wait_for true; send slice)
               | SOME 0 => raise Elapsed
               | SOME n => send (Word8VectorSlice.subslice (slice, n, NONE)))
        fun receive () =
          (ignore (remaining ());
           case Socket.recvVecNB (sock, 1) of
               NONE => (wait_for false; receive ())
             | SOME data => Byte.bytesToString data = "A")
        fun close_output () = (Socket.shutdown (sock, Socket.NO_SENDS) handle OS.SysErr _ => ())
        fun write value = send (Word8VectorSlice.full (Byte.stringToBytes value))
      in
        (write (header tag text); write text; receive ())
        handle Elapsed => (close_output (); false)
             | OS.SysErr _ => (close_output (); false)
      end

fun disconnected sock =
  on_reset true (fn () =>
    case Socket.recvVecNB (sock, 1) of
        NONE => false
      | SOME data => Word8Vector.length data = 0)

end

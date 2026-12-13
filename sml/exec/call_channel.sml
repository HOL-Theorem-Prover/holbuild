structure HolbuildCallChannel : sig
  type t
  type frame = {tag : string, text : string}
  datatype read = AwaitingConnection | Waiting | Frames of frame list | Closed

  val header : string -> string -> string
  val listen : string -> t
  val receive : t -> Time.time -> read
  val acknowledge : t -> bool -> unit
  val close : t -> unit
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

fun receive (channel as {listener, connection, pending} : t) timeout =
  case !connection of
      NONE =>
        if ready listener timeout
        then (connection := SOME (#1 (Socket.accept listener)); receive channel Time.zeroTime)
        else AwaitingConnection
    | SOME sock =>
        if not (ready sock timeout) then Waiting
        else
          let
            val bytes = Byte.bytesToString (Socket.recvVec (sock, 65536))
              handle e as OS.SysErr (_, SOME error) =>
                if OS.errorName error = "ECONNRESET" then "" else raise e
          in
            if bytes = "" then Closed
            else
              let val (complete, rest) = frames bytes (!pending)
              in pending := rest; Frames complete end
          end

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

end

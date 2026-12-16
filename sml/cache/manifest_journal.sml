structure HolbuildManifestJournal :
sig
  val append : string -> {current : string option, next : string option,
                          cause : HolbuildCacheBackend.manifest_bump,
                          entry : HolbuildCacheBackend.manifest_entry} -> unit
end =
struct

structure Backend = HolbuildCacheBackend
structure FS = Posix.FileSys
structure Fd = Posix.IO

val tail_bytes = 2048
val journal_limit = 4 * 1024 * 1024

fun field text =
  size text > 0 andalso text <> "-" andalso
  not (CharVector.exists (fn c => c = #"\t" orelse c = #"\n" orelse c = #"\r") text)

fun token (SOME text) = if field text andalso size text <= 64 then text else "-"
  | token NONE = "-"

fun read_tail fd end_pos =
  let
    val count = Position.toInt (Position.min (end_pos, Position.fromInt tail_bytes))
    val start = end_pos - Position.fromInt count
    val _ = Fd.lseek (fd, start, Fd.SEEK_SET)
    val text = Byte.bytesToString (Fd.readVec (fd, count))
  in
    if count = 0 orelse size text <> count orelse not (String.isSuffix "\n" text) then NONE
    else
      let
        val row = Substring.taker (fn c => c <> #"\n") (Substring.substring (text, 0, count - 1))
      in
        if start > 0 andalso Substring.size row = count - 1 then NONE
        else
          case Substring.fields (fn c => c = #"\t") row of
              [epoch, ordinal, _, generation, _, _] =>
                (case IntInf.fromString (Substring.string ordinal) of
                     SOME seq =>
                       if seq > 0 andalso IntInf.toString seq = Substring.string ordinal
                       then SOME (Substring.string epoch, seq, Substring.string generation)
                       else NONE
                   | NONE => NONE)
            | _ => NONE
      end
  end

fun append path {current, next, cause, entry} =
  let
    val key =
      case entry of
          Backend.Reset => "-"
        | Backend.Key key =>
            if field key andalso size key <= 255 then key
            else raise IO.Io {name = path, function = "append", cause = Fail "invalid manifest journal key"}
    val current = token current
    val next = token next
    val fd = FS.createf (path, FS.O_RDWR, FS.O.append, HolbuildFileLock.lock_mode ())
    fun write () =
      let
        val end_pos = Fd.lseek (fd, 0, Fd.SEEK_END)
        val tail =
          if end_pos > Position.fromInt (journal_limit - tail_bytes) then NONE
          else read_tail fd end_pos
        val (epoch, seq, tail_token) =
          case tail of
              SOME tail => tail
            | NONE =>
                (if end_pos = 0 then () else FS.ftruncate (fd, 0);
                 (HolbuildTempPath.suffix (), 0, "-"))
        val time = IntInf.toString (Time.toNanoseconds (Time.now ()))
        fun row n generation cause key =
          String.concatWith "\t" [epoch, IntInf.toString n, time, generation, cause, key] ^ "\n"
        val (prefix, seq) =
          if current <> "-" andalso tail_token = current then ("", seq)
          else (row (seq + 1) current "gap" "-", seq + 1)
        val text = prefix ^ row (seq + 1) next (Backend.manifest_bump_name cause) key
        val written = Fd.writeVec (fd, Word8VectorSlice.full (Byte.stringToBytes text))
      in
        if written = size text then ()
        else raise IO.Io {name = path, function = "append", cause = Fail "short manifest journal write"}
      end
  in
    (write () handle e => ((Fd.close fd handle OS.SysErr _ => ()); raise e)) before Fd.close fd
  end

end

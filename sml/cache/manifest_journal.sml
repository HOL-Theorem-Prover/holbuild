structure HolbuildManifestJournal :
sig
  val head : string -> HolbuildCacheBackend.manifest_fence option
  val can_append : string -> bool
  val check : string -> {generation : string, anchor : HolbuildCacheBackend.manifest_fence option,
                         intersects : string Binaryset.set -> bool, settled : unit -> bool} ->
              HolbuildCacheBackend.manifest_check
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
type row = {fence : Backend.manifest_fence, entry : Backend.manifest_entry}

fun field text =
  size text > 0 andalso text <> "-" andalso
  not (CharVector.exists (fn c => c = #"\t" orelse c = #"\n" orelse c = #"\r") text)

fun valid_token text = field text andalso size text <= 64
fun valid_key text = field text andalso size text <= 255
fun token (SOME text) = if valid_token text then text else "-"
  | token NONE = "-"

val reset_causes = "gap" :: map Backend.manifest_bump_name [Backend.Settle, Backend.Forget]
val key_causes = map Backend.manifest_bump_name
  [Backend.Evict, Backend.Replace, Backend.Stale, Backend.Outline, Backend.OutlinePublish,
   Backend.Rerun, Backend.Mismatch, Backend.BlobMissing, Backend.BadParent, Backend.Retired,
   Backend.Transient, Backend.Rejected, Backend.Drop]

fun decimal s =
  Substring.size s > 0 andalso Substring.foldl (fn (c, ok) => ok andalso Char.isDigit c) true s andalso
  (Substring.size s = 1 orelse Substring.sub (s, 0) <> #"0")

fun parse_row line : row option =
  case Substring.fields (fn c => c = #"\t") line of
      [epoch, ordinal, time, generation, cause, key] =>
        let
          val epoch = Substring.string epoch
          val generation = Substring.string generation
          val cause = Substring.string cause
          val key = Substring.string key
          val entry =
            if key = "-" andalso List.exists (fn s => s = cause) reset_causes then SOME Backend.Reset
            else if valid_key key andalso List.exists (fn s => s = cause) key_causes then SOME (Backend.Key key)
            else NONE
        in
          if not (field epoch andalso decimal ordinal andalso decimal time andalso
                  (generation = "-" orelse valid_token generation)) then NONE
          else
            case (IntInf.fromString (Substring.string ordinal), entry) of
                (SOME n, SOME entry) =>
                  if n > 0 then SOME {fence = {epoch = epoch, ordinal = n, generation = generation}, entry = entry}
                  else NONE
              | _ => NONE
        end
    | _ => NONE

fun with_fd fd f =
  (f fd handle e => ((Fd.close fd handle OS.SysErr _ => ()); raise e)) before Fd.close fd

fun read_file path f = with_fd (FS.openf (path, FS.O_RDONLY, FS.O.nonblock)) f
fun open_append path = FS.createf (path, FS.O_RDWR, FS.O.append, HolbuildFileLock.lock_mode ())
fun can_append path = with_fd (open_append path) (fn _ => true) handle OS.SysErr _ => false

fun read_window fd end_pos bytes =
  let
    val count = Position.toInt (Position.min (end_pos, Position.fromInt bytes))
    val start = end_pos - Position.fromInt count
    val _ = Fd.lseek (fd, start, Fd.SEEK_SET)
    fun read n parts =
      let val part = Byte.bytesToString (Fd.readVec (fd, n))
      in
        if size part = n then
          SOME (Substring.full (if null parts then part else String.concat (rev (part :: parts))), start = 0)
        else if size part = 0 then NONE
        else read (n - size part) (part :: parts)
      end
  in read count [] end

fun last_row (text, whole) =
  if Substring.isEmpty text orelse Substring.sub (text, Substring.size text - 1) <> #"\n" then NONE
  else
    let
      val body = Substring.trimr 1 text
      val line = Substring.taker (fn c => c <> #"\n") body
      val before_line = Substring.trimr (Substring.size line) body
    in
      if not whole andalso Substring.isEmpty before_line then NONE
      else SOME (line, (before_line, whole))
    end

fun tail_row window = Option.mapPartial (parse_row o #1) (last_row window)
fun read_tail fd end_pos = Option.mapPartial tail_row (read_window fd end_pos tail_bytes)
fun end_of fd = Fd.lseek (fd, 0, Fd.SEEK_END)

fun head path =
  read_file path (fn fd =>
    let val ending = end_of fd
    in
      if ending > Position.fromInt journal_limit then NONE
      else
        case read_tail fd ending of
            SOME {fence, ...} => if #generation fence = "-" then NONE else SOME fence
          | NONE => NONE
    end) handle OS.SysErr _ => NONE

datatype suffix = More | Checked of string option

fun check_suffix (anchor : Backend.manifest_fence) (fence : Backend.manifest_fence) intersects window =
  let
    fun walk n keys (window as (_, whole)) =
      case last_row window of
          NONE => if whole then Checked (SOME "missing-anchor") else More
        | SOME (line, rest) =>
            (case parse_row line of
                 NONE => Checked (SOME "invalid-journal")
               | SOME {fence = current, entry} =>
                   if #epoch current <> #epoch fence orelse #ordinal current <> n then
                     Checked (SOME "sequence-gap")
                   else if n = #ordinal anchor then
                     if current <> anchor then Checked (SOME "anchor-token")
                     else Checked (if intersects keys then SOME "bundle-key" else NONE)
                   else if #generation current = "-" then Checked (SOME "missing-token")
                   else
                     case entry of
                         Backend.Reset => Checked (SOME "reset")
                       | Backend.Key key => walk (n - 1) (Binaryset.add (keys, key)) rest)
  in walk (#ordinal fence) (Binaryset.empty String.compare) window end

fun check path {generation, anchor, intersects, settled} =
  let
    fun read fd =
      let
        val ending = end_of fd
        fun validate fence window =
          let
            fun scan at bytes window =
              case check_suffix at fence intersects window of
                  Checked reason => reason
                | More =>
                    let val next = Int.min (journal_limit, 4 * bytes)
                    in
                      if next = bytes then SOME "missing-anchor"
                      else case read_window fd ending next of
                               SOME window => scan at next window
                             | NONE => SOME "invalid-journal"
                    end
          in
            case anchor of
                NONE => (false, NONE)
              | SOME at =>
                  if #epoch at <> #epoch fence orelse #ordinal at > #ordinal fence then (false, SOME "missing-anchor")
                  else if #ordinal at = #ordinal fence then (false, if at = fence then NONE else SOME "anchor-token")
                  else (true, scan at tail_bytes window)
          end
      in
        if ending > Position.fromInt journal_limit then Backend.ManifestUnfenced "oversized-journal"
        else
          case read_window fd ending tail_bytes of
              NONE => Backend.ManifestUnfenced "invalid-journal"
            | SOME window =>
                (case tail_row window of
                     NONE => Backend.ManifestUnfenced "invalid-journal"
                   | SOME {fence, ...} =>
                       if #generation fence <> generation orelse not (valid_token generation) then
                         Backend.ManifestUnfenced "journal-token"
                       else
                         let val (scanned, refusal) = validate fence window
                         in
                           if settled () andalso (not scanned orelse head path = SOME fence) then
                             Backend.ManifestFenced {fence = fence, refusal = refusal}
                           else Backend.ManifestsBusy
                         end)
      end
  in
    read_file path read
    handle OS.SysErr (_, SOME e) =>
      Backend.ManifestUnfenced (if e = Posix.Error.noent then "missing-journal" else "journal-io")
         | OS.SysErr _ => Backend.ManifestUnfenced "journal-io"
  end

fun append path {current, next, cause, entry} =
  let
    val key =
      case entry of
          Backend.Reset => "-"
        | Backend.Key key =>
            if valid_key key then key
            else raise IO.Io {name = path, function = "append", cause = Fail "invalid manifest journal key"}
    val current = token current
    val next = token next
    fun write fd =
      let
        val end_pos = end_of fd
        val tail =
          if end_pos > Position.fromInt (journal_limit - tail_bytes) then NONE
          else read_tail fd end_pos
        val (epoch, seq, tail_token) =
          case tail of
              SOME {fence = {epoch, ordinal, generation}, ...} => (epoch, ordinal, generation)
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
    with_fd (open_append path) write
  end

end

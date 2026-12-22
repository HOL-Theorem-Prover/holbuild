(* File-system helpers shared by the client's modules.  Runtime sources keep
   their own copies: they are part of the runtime identity. *)
structure HolbuildFileUtil =
struct

structure Path = OS.Path
structure FS = OS.FileSys

fun path_exists path = FS.access(path, []) handle OS.SysErr _ => false

fun readable path = FS.access(path, [FS.A_READ]) handle OS.SysErr _ => false

fun is_dir path = FS.isDir path handle OS.SysErr _ => false

(* FS.fullPath, resolving each directory once.  Only a path known to be no
   link takes the shortcut. *)
fun full_paths () =
  let
    val dirs = ref (Binarymap.mkDict String.compare)
    fun directory dir =
      case Binarymap.peek (!dirs, dir) of
          SOME real => real
        | NONE => let val real = FS.fullPath dir in dirs := Binarymap.insert (!dirs, dir, real); real end
    fun shortcut path =
      let val {dir, file} = Path.splitDirFile path
      in
        if dir = "" orelse file = "" orelse file = Path.currentArc orelse file = Path.parentArc then NONE
        else
          let val real = Path.concat (directory dir, file)
          in if FS.isLink real then NONE else SOME real end
      end
      handle OS.SysErr _ => NONE
  in
    fn path => case shortcut path of SOME real => real | NONE => FS.fullPath path
  end

fun missing_entry (OS.SysErr (_, SOME err)) = err = Posix.Error.noent
  | missing_entry _ = false

(* As path_exists, but under STRICT only a missing entry reads as absent: any
   other failure to inspect PATH raises. *)
fun entry_exists strict path =
  if not strict then path_exists path
  else (ignore (Posix.FileSys.stat path); true)
       handle e as OS.SysErr (msg, err) =>
         if missing_entry e orelse err = SOME Posix.Error.notdir then false
         else raise OS.SysErr ("could not inspect " ^ path ^ ": " ^ msg, err)

fun directory_names dir =
  let
    val stream = FS.openDir dir
    fun loop acc =
      case FS.readDir stream of
          NONE => rev acc
        | SOME name => loop (if name = "." orelse name = ".." then acc else name :: acc)
    val names = loop [] handle e => (FS.closeDir stream; raise e)
  in
    FS.closeDir stream;
    names
  end

val has_prefix = String.isPrefix
val has_suffix = String.isSuffix

fun with_input_stream input f =
  (f input before TextIO.closeIn input)
  handle e => ((TextIO.closeIn input handle _ => ()); raise e)

fun with_input path f = with_input_stream (TextIO.openIn path) f

(* inputAll can abort on multi-MB files in a fresh Poly/ML 5.9.2 process. *)
fun read_text_and_close input =
  with_input_stream input (fn input =>
    let
      fun loop pieces =
        case TextIO.inputN (input, 65536) of
            "" => String.concat (rev pieces)
          | piece => loop (piece :: pieces)
    in loop [] end)

fun read_text path = read_text_and_close (TextIO.openIn path)

fun sml_stream_sha256 produce =
  let
    open HolbuildSha256
    val hash = Array.fromList initial
    val words = Array.array (64, 0w0 : W.word)
    val rest = ref ""
    val bytes = ref (0w0 : LargeWord.word)
    fun feed chunk =
      let
        val text = !rest ^ chunk
        val stop = size text - size text mod 64
        fun byte i = W.fromInt (Char.ord (String.sub (text, i)))
        fun word i = W.orb (W.orb (W.<< (byte i, 0w24), W.<< (byte (i + 1), 0w16)),
                            W.orb (W.<< (byte (i + 2), 0w8), byte (i + 3)))
        fun load base j =
          if j < 16 then (Array.update (words, j, word (base + 4 * j)); load base (j + 1)) else ()
        fun block i =
          if i < stop then
            (load i 0; compress (hash, words); block (i + 64))
          else ()
      in
        block 0;
        rest := String.extract (text, stop, NONE);
        bytes := !bytes + LargeWord.fromInt (size chunk)
      end
    val _ = produce feed
    val bit_length = LargeWord.<< (!bytes, 0w3)
    val padding = String.implode (List.tabulate ((119 - size (!rest)) mod 64, fn _ => #"\000"))
    val trailer = CharVector.tabulate (8, fn i =>
      Char.chr (LargeWord.toInt (LargeWord.andb (LargeWord.>> (bit_length, Word.fromInt (56 - 8 * i)), 0wxff))))
  in
    feed (String.str (Char.chr 128) ^ padding ^ trailer);
    hex_digest hash
  end

local
fun external_sha256_fd fd =
  let
    val input = " < /dev/fd/" ^ SysWord.fmt StringCvt.DEC (Posix.FileSys.fdToWord fd)
    fun attempt command =
      let
        val _ = Posix.IO.lseek (fd, 0, Posix.IO.SEEK_SET)
        val {status, output} = HolbuildProcessGroup.run_shell_process NONE (SOME fd)
          ("exec " ^ command ^ input ^ " 2>/dev/null") HolbuildProcessGroup.reap_with_output
      in
        if OS.Process.isSuccess status then
          Option.mapPartial (fn hash => if HolbuildHash.valid_sha256 hash then SOME (String.map Char.toLower hash) else NONE)
            (HolbuildHash.first_token output)
        else NONE
      end
  in
    case attempt "sha256sum" of SOME digest => SOME digest | NONE => attempt "shasum -a 256"
  end

in
fun open_regular_fd path =
  let val fd = Posix.FileSys.openf (path, Posix.FileSys.O_RDONLY, Posix.FileSys.O.nonblock)
  in
    (let val st = Posix.FileSys.fstat fd
     in
       if Posix.FileSys.ST.isReg st then
         (Posix.IO.setfd (fd, Posix.IO.FD.cloexec); (fd, st))
       else raise OS.SysErr ("not a regular file: " ^ path, NONE)
     end)
    handle e => ((Posix.IO.close fd handle OS.SysErr _ => ()); raise e)
  end
  handle e as OS.SysErr _ => raise IO.Io {name = path, function = "open_regular", cause = e}

fun open_regular path =
  let val (fd, st) = open_regular_fd path
  in
    (TextIO.mkInstream (TextIO.StreamIO.mkInstream
      (Posix.IO.mkTextReader {fd = fd, name = path, initBlkMode = true}, "")), st)
    handle e => ((Posix.IO.close fd handle OS.SysErr _ => ()); raise e)
  end

fun read_regular_text path = read_text_and_close (#1 (open_regular path))

fun checked_regular_sha256 check {source, copy_to} =
  let
    fun produce feed =
      let
        val _ = check ()
        val (input, _) = open_regular_fd source
        fun loop put =
          let
            val _ = check ()
            val bytes = Posix.IO.readVec (input, 65536)
            val _ = check ()
          in
            if Word8Vector.length bytes = 0 then ()
            else (put bytes; feed (Byte.bytesToString bytes); loop put)
          end
        fun copy destination =
          let
            val output = BinIO.openOut destination
          in
            (loop (fn bytes => BinIO.output (output, bytes))
             handle e => ((BinIO.closeOut output handle _ => ()); raise e))
            before BinIO.closeOut output
          end
        fun digest () =
          case copy_to of SOME destination => copy destination | NONE => loop (fn _ => ())
      in
        (digest () handle e => (Posix.IO.close input; raise e)) before Posix.IO.close input
      end
  in
    case HolbuildHash.native_stream_sha256 produce of
        SOME hash => hash
      | NONE => sml_stream_sha256 produce
  end

fun hash_regular_checked path check =
  let
    val (fd, st) = open_regular_fd path
    fun produce feed =
      let
        val _ = Posix.IO.lseek (fd, 0, Posix.IO.SEEK_SET)
        fun read () = case Byte.bytesToString (Posix.IO.readVec (fd, 65536)) of
            "" => ()
          | chunk => (feed chunk; read ())
      in read () end
    fun digest () =
      case HolbuildHash.native_stream_sha256 produce of
          SOME hash => hash
        | NONE =>
            case if Posix.FileSys.ST.size st >= Position.fromInt HolbuildHash.external_hash_limit
                 then external_sha256_fd fd else NONE of
                SOME hash => hash
              | NONE => sml_stream_sha256 produce
  in
    ((check st, digest ()) before Posix.IO.close fd)
    handle e => ((Posix.IO.close fd handle OS.SysErr _ => ()); raise e)
  end
  handle e as OS.SysErr _ => raise IO.Io {name = path, function = "hash_regular", cause = e}
end

fun hash_regular_with_stat path = hash_regular_checked path (fn st => st)

fun hash_regular path = #2 (hash_regular_with_stat path)

(* Read linewise and keep close failures from masking read failures. *)
fun read_text_by_line path =
  let
    val input = TextIO.openIn path
    fun close () = TextIO.closeIn input handle _ => ()
    fun loop acc =
      case TextIO.inputLine input of
          NONE => String.concat (rev acc)
        | SOME line => loop (line :: acc)
  in
    (loop [] before close ()) handle e => (close (); raise e)
  end

fun write_text_and_close (out, text) =
  (HolbuildBoundedOutput.text (out, text); TextIO.closeOut out)
  handle e => ((TextIO.closeOut out handle _ => ()); raise e)

fun write_text path text = write_text_and_close (TextIO.openOut path, text)

fun ensure_dir path =
  if path = "" orelse path = "." orelse is_dir path then ()
  else (ensure_dir (Path.dir path); FS.mkDir path handle OS.SysErr _ => ())

fun ensure_parent path = ensure_dir (Path.dir path)

fun remove_file path = FS.remove path handle OS.SysErr _ => ()

(* Rename over an existing NEW, removing it first where rename refuses to. *)
fun rename_replace {old, new} =
  FS.rename {old = old, new = new}
  handle e as OS.SysErr _ =>
    (remove_file new;
     FS.rename {old = old, new = new} handle _ => raise e)

fun write_text_atomic_using publish path text =
  let val tmp = HolbuildTempPath.near path ".tmp"
  in
    (write_text tmp text; publish {old = tmp, new = path})
    handle e => (remove_file tmp; raise e)
  end
val write_text_atomic = write_text_atomic_using rename_replace

(* The largest file a fleet message carries inline. *)
val inline_max_bytes = 65536

fun bytes_to_hex bytes =
  let
    fun digit n = String.sub ("0123456789abcdef", n)
  in
    CharVector.tabulate (2 * size bytes, fn i =>
      let val byte = Char.ord (String.sub (bytes, i div 2))
      in digit (if i mod 2 = 0 then byte div 16 else byte mod 16) end)
  end

(* NONE unless HEX is lowercase hex of even length. *)
fun hex_to_bytes hex =
  let
    fun nibble c =
      if Char.isDigit c then Char.ord c - Char.ord #"0"
      else if #"a" <= c andalso c <= #"f" then Char.ord c - Char.ord #"a" + 10
      else raise Domain
    fun byte i = Char.chr (16 * nibble (String.sub (hex, 2 * i)) + nibble (String.sub (hex, 2 * i + 1)))
  in
    if size hex mod 2 <> 0 then NONE
    else SOME (CharVector.tabulate (size hex div 2, byte)) handle Domain => NONE
  end

end

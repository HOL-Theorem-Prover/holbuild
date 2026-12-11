(* File-system helpers shared by the client's modules.  Runtime sources keep
   their own copies: they are part of the runtime identity. *)
structure HolbuildFileUtil =
struct

structure Path = OS.Path
structure FS = OS.FileSys

fun path_exists path = FS.access(path, []) handle OS.SysErr _ => false

fun readable path = FS.access(path, [FS.A_READ]) handle OS.SysErr _ => false

fun is_dir path = FS.isDir path handle OS.SysErr _ => false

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

fun open_regular path =
  let val fd = Posix.FileSys.openf (path, Posix.FileSys.O_RDONLY, Posix.FileSys.O.nonblock)
  in
    (let val st = Posix.FileSys.fstat fd
     in
       if Posix.FileSys.ST.isReg st then
         (TextIO.mkInstream (TextIO.StreamIO.mkInstream
           (Posix.IO.mkTextReader {fd = fd, name = path, initBlkMode = true}, "")), st)
       else raise OS.SysErr ("not a regular file: " ^ path, NONE)
     end)
    handle e => ((Posix.IO.close fd handle OS.SysErr _ => ()); raise e)
  end
  handle e as OS.SysErr _ => raise IO.Io {name = path, function = "open_regular", cause = e}

fun read_regular_text path = read_text_and_close (#1 (open_regular path))

fun hash_regular path =
  let
    fun produce feed =
      with_input_stream (#1 (open_regular path)) (fn input =>
        let
          fun read () =
            case TextIO.inputN (input, 65536) of
                "" => ()
              | chunk => (feed chunk; read ())
        in read () end)
  in
    case HolbuildHash.native_stream_sha256 produce of
        SOME hash => hash
      | NONE => HolbuildHash.string_sha256_large (read_regular_text path)
  end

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

fun write_text_atomic path text =
  let val tmp = HolbuildTempPath.near path ".tmp"
  in
    (write_text tmp text; rename_replace {old = tmp, new = path})
    handle e => (remove_file tmp; raise e)
  end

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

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

fun with_input path f =
  let val input = TextIO.openIn path
  in (f input before TextIO.closeIn input)
     handle e => ((TextIO.closeIn input handle _ => ()); raise e)
  end

(* inputAll can abort on multi-MB files in a fresh Poly/ML 5.9.2 process. *)
fun read_text path =
  with_input path (fn input =>
    let
      fun loop pieces =
        case TextIO.inputN (input, 65536) of
            "" => String.concat (rev pieces)
          | piece => loop (piece :: pieces)
    in loop [] end)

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

end

(* File-system helpers shared by the client's modules.  Runtime sources keep
   their own copies: they are part of the runtime identity. *)
structure HolbuildFileUtil =
struct

structure Path = OS.Path
structure FS = OS.FileSys

fun path_exists path = FS.access(path, []) handle OS.SysErr _ => false

fun readable path = FS.access(path, [FS.A_READ]) handle OS.SysErr _ => false

fun is_dir path = FS.isDir path handle OS.SysErr _ => false

val has_suffix = String.isSuffix

fun with_input path f =
  let val input = TextIO.openIn path
  in (f input before TextIO.closeIn input)
     handle e => (TextIO.closeIn input; raise e)
  end

fun read_text path =
  let val input = TextIO.openIn path
  in TextIO.inputAll input before TextIO.closeIn input end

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

fun write_text path text =
  let val out = TextIO.openOut path
  in HolbuildBoundedOutput.text (out, text); TextIO.closeOut out end

fun ensure_dir path =
  if path = "" orelse path = "." then ()
  else if path_exists path then ()
  else (ensure_dir (Path.dir path); FS.mkDir path handle OS.SysErr _ => ())

fun ensure_parent path = ensure_dir (Path.dir path)

fun remove_file path = FS.remove path handle OS.SysErr _ => ()

(* Rename over an existing NEW, removing it first where rename refuses to. *)
fun rename_replace {old, new} =
  FS.rename {old = old, new = new}
  handle OS.SysErr _ =>
    (FS.remove new handle OS.SysErr _ => ();
     FS.rename {old = old, new = new})

end

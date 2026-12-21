structure HolbuildRemoveTree : sig
  exception Error of string
  val lstat: string -> Posix.FileSys.ST.stat option
  val remove: string -> unit
  val remove_strict: string -> unit
  val remove_untrusted: string -> unit
  val remove_untrusted_strict: string -> unit
  val remove_with: {restore_access : bool, unlink : string -> unit} -> string -> unit
  val strict: (string -> unit) -> string -> unit
end =
struct

structure Path = OS.Path
structure FS = OS.FileSys

exception Error of string

fun lstat path = SOME (Posix.FileSys.lstat path) handle OS.SysErr _ => NONE

(* rm -rf: symlinks are removed, never followed; errors are ignored.  With
   restore, a directory without owner access gets it back first. *)
fun remove_entry (options as {restore_access, unlink}) path =
  (case lstat path of
       NONE => ()
     | SOME st =>
         if Posix.FileSys.ST.isDir st then
           let
             val owner = Posix.FileSys.S.irwxu
             val _ = if not restore_access orelse Posix.FileSys.S.allSet (owner, Posix.FileSys.ST.mode st) then ()
                     else Posix.FileSys.chmod (path, owner)
             val dir = FS.openDir path
             fun names acc = case FS.readDir dir of NONE => acc | SOME name => names (name :: acc)
             val entries = (names [] handle e => (FS.closeDir dir; raise e)) before FS.closeDir dir
           in
             List.app (fn name => remove_entry options (Path.concat (path, name))) entries;
             FS.rmDir path
           end
         else unlink path)
  handle OS.SysErr _ => ()

fun unsafe path = path = "" orelse path = "." orelse path = "/"

fun remove_with options path =
  if unsafe path then
    raise Error ("refusing to remove unsafe path: " ^ path)
  else remove_entry options path

val remove = remove_with {restore_access = false, unlink = FS.remove}

(* Only a missing path counts as removed; one that cannot be inspected is an error. *)
fun strict remove path =
  (remove path;
   ignore (Posix.FileSys.lstat path);
   raise Error ("failed to remove path: " ^ path))
  handle OS.SysErr (msg, err) =>
    if err = SOME Posix.Error.noent orelse err = SOME Posix.Error.notdir then ()
    else raise Error ("could not inspect removed path: " ^ path ^ ": " ^ msg)

(* Like remove, but raises if anything is left at path. *)
val remove_strict = strict remove

(* For trees submitted code wrote: it can create a directory without owner
   access, which would otherwise survive removal. *)
val remove_untrusted = remove_with {restore_access = true, unlink = FS.remove}
val remove_untrusted_strict = strict remove_untrusted

end

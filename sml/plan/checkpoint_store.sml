structure HolbuildCheckpointStore =
struct

structure FS = OS.FileSys

fun ok_path path = path ^ ".ok"

val remove_file = HolbuildFileUtil.remove_file

val file_exists = HolbuildFileUtil.readable

fun rename_file old new = FS.rename {old = old, new = new}

val read_text = HolbuildFileUtil.read_text_by_line

fun current_metadata path = SOME (read_text path) handle IO.Io _ => NONE

(* A failed-prefix replacement may leave any of these after interruption. *)
val replacement_suffixes =
  List.concat (map (fn suffix => [".new" ^ suffix, ".new" ^ suffix ^ ".tmp"]) ["", ".ok", ".meta", ".prefix"])

val spine_suffix = ".spine.save"

fun checkpoint_file_paths path =
  map (fn suffix => path ^ suffix)
      ([".ok.tmp", ".tmp", ".ok.bak", ".bak", ".ok", ".meta", ".prefix", ".steps"] @ replacement_suffixes @ ["", spine_suffix])

fun leaf_paths path = [path ^ ".new", path]

fun remove_checkpoint_with remove_file path =
  let
    fun absent file =
      (ignore (Posix.FileSys.lstat file); false) handle e as OS.SysErr _ => HolbuildFileUtil.missing_entry e
    fun remove file =
      if file <> path ^ spine_suffix orelse List.all absent (leaf_paths path) then remove_file file else ()
  in List.app remove (checkpoint_file_paths path) end

val remove_checkpoint = remove_checkpoint_with remove_file

fun remove_tree {restore_access, strict} path =
  let
    fun unlink_if_present file =
      FS.remove file handle e as OS.SysErr _ => if HolbuildFileUtil.missing_entry e then () else raise e
    fun unlink file =
      (if String.isSuffix ("_failed_prefix.save" ^ spine_suffix) file then
         List.app unlink_if_present (leaf_paths (String.substring (file, 0, size file - size spine_suffix)))
       else ();
       FS.remove file)
    val remove = HolbuildRemoveTree.remove_with {restore_access = restore_access, unlink = unlink}
  in (if strict then HolbuildRemoveTree.strict remove else remove) path end

val ok_header = "holbuild-checkpoint-ok-v2"

fun ok_text kind fields =
  HolbuildKVCodec.render (ok_header :: map HolbuildKVCodec.field (("kind", kind) :: fields))

fun remove_incomplete_residue warn path =
  if file_exists (ok_path path) andalso not (file_exists path) then
    (warn ("checkpoint metadata exists without checkpoint file; discarding metadata: " ^ path);
     remove_file (ok_path path);
     remove_file (path ^ ".meta");
     remove_file (path ^ ".prefix"))
  else ()

fun metadata_matches_fields fields text =
  let val lines = HolbuildKVCodec.lines text
  in
    List.exists (fn line => line = ok_header) lines andalso
    List.all (fn (key, value) => HolbuildKVCodec.find key lines = SOME value) fields
  end

fun current_matches path metadata_matches =
  file_exists path andalso
  (case current_metadata (ok_path path) of
       SOME text => metadata_matches text
     | NONE => false)

fun checkpoint_matches warn path metadata_matches =
  (remove_incomplete_residue warn path;
   current_matches path metadata_matches)

fun ok_matches warn path fields =
  checkpoint_matches warn path (metadata_matches_fields fields)

(* Without the project lock, residue may belong to a running build. *)
fun ok_current path fields =
  current_matches path (metadata_matches_fields fields)

end

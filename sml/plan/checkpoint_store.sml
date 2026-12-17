structure HolbuildCheckpointStore : sig
  val checkpoint_file_paths : string -> string list
  val ok_current : string -> (string * string) list -> bool
  val ok_matches : (string -> 'a) -> string -> (string * string) list -> bool
  val ok_path : string -> string
  val ok_text : string -> (string * string) list -> string
  val remove_checkpoint : string -> unit
  val remove_checkpoint_with : (string -> unit) -> string -> unit
end =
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

fun checkpoint_file_paths path =
  map (fn suffix => path ^ suffix)
      ([".ok.tmp", ".tmp", ".ok.bak", ".bak", ".ok", ".meta", ".prefix", ".steps"] @ replacement_suffixes @ [""])

fun remove_checkpoint_with remove_file path = List.app remove_file (checkpoint_file_paths path)

val remove_checkpoint = remove_checkpoint_with remove_file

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

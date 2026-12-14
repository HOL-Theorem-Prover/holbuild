structure HolbuildCheckpointStore : sig
  val ok_current: string -> (string * string) list -> bool
  val ok_matches: (string -> 'a) -> string -> (string * string) list -> bool
  val ok_path: string -> string
  val ok_text: string -> (string * string) list -> string
  val remove_checkpoint: string -> unit
end =
struct

structure FS = OS.FileSys

fun ok_path path = path ^ ".ok"

val remove_file = HolbuildFileUtil.remove_file

val file_exists = HolbuildFileUtil.readable

val read_text = HolbuildFileUtil.read_text_by_line

fun current_metadata path = SOME (read_text path) handle IO.Io _ => NONE

fun remove_checkpoint path =
  (remove_file (ok_path path ^ ".tmp");
   remove_file (path ^ ".tmp");
   remove_file (ok_path path ^ ".bak");
   remove_file (path ^ ".bak");
   remove_file (ok_path path);
   remove_file (path ^ ".meta");
   remove_file (path ^ ".prefix");
   remove_file (path ^ ".steps");
   (* A failed-prefix checkpoint's replacement, left by a process killed
      while writing it. *)
   app (fn suffix => (remove_file (path ^ ".new" ^ suffix);
                      remove_file (path ^ ".new" ^ suffix ^ ".tmp")))
       ["", ".ok", ".meta", ".prefix"];
   remove_file path)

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

(* Source paths captured in reusable call states. The cache lease keeps the
   source in place while a replay or solver can still read it. *)
structure HolbuildCallSource : sig
  type t
  type script = {digest : string, directory : string, name : string}
  exception Unavailable
  exception StageUnavailable of string
  val stage_io : (unit -> 'a) -> 'a
  val family : t -> string
  val digest : t -> string
  val matches_identity : script -> t -> bool
  val matches_script : script -> t -> bool
  val encode : t -> string
  val decode : string -> t
  val create : string -> string -> string -> string -> t
  val stage_root : string -> t -> string
  val directory : string -> t -> string
  val path : string -> t -> string
  val verify : (unit -> unit) -> string -> t -> unit
  val discard : string -> t -> unit
  val finish_stage : string -> t list -> t -> unit
  val unfinished : string -> bool
  val reclaim_abandoned : string -> unit
  val add : t -> t list -> t list
  val with_stage : string -> string -> t -> (unit -> 'a) -> 'a
  val with_files : (unit -> unit) -> string -> (string -> string -> unit) -> t list -> (unit -> 'a) -> 'a
  val with_edited_files : (unit -> unit) -> string -> {digest : string, text : string} ->
    t list -> (t list -> 'a) -> 'a
end =
struct

structure Base = HolbuildBuildExecBase
structure Storage = HolbuildBuildExecCheckpointStorage
structure Path = OS.Path
structure FS = Posix.FileSys
structure File = HolbuildFileUtil
structure Protocol = HolbuildAnalysisProtocol

type t = {digest : string, id : string, script_dir : string, name : string, location : string}
type script = {digest : string, directory : string, name : string}
exception Unavailable
exception StageUnavailable of string

fun stage_io f =
  f () handle e as IO.Io _ => raise StageUnavailable (General.exnMessage e)
            | e as OS.SysErr _ => raise StageUnavailable (General.exnMessage e)
            | Base.Error msg => raise StageUnavailable msg
            | HolbuildFileLock.Error msg => raise StageUnavailable msg
            | Unavailable => raise StageUnavailable "the source stage is unavailable"

val family_prefix = Storage.probe_family_prefix ^ "source-"
fun family ({id, ...} : t) = family_prefix ^ id
fun finished dir = Path.concat (dir, "source-ready")

fun digest (source : t) = #digest source

fun matches_identity ({directory, name, ...} : script) (source : t) =
  #script_dir source = directory andalso #name source = name

fun matches_script (script : script) source =
  digest source = #digest script andalso matches_identity script source

fun at_digest digest ({id, script_dir, name, location, ...} : t) =
  {digest = digest, id = id, script_dir = script_dir, name = name, location = location}

fun encode ({digest, id, script_dir, name, location} : t) =
  Protocol.join [digest, id, script_dir, name, location]

fun component name =
  name <> "" andalso name <> "." andalso name <> ".." andalso Path.file name = name andalso
  not (CharVector.exists (fn c => c = #"\000") name)

fun arcs "" = []
  | arcs directory =
      let val {isAbs, vol, arcs} = Path.fromString directory
      in if not isAbs andalso vol = "" andalso List.all component arcs then arcs else raise Unavailable end

fun decode text =
  case Protocol.split text of
      [digest, id, script_dir, name, location] =>
        if List.all HolbuildHash.valid_sha256 [digest, id, location] andalso component name then
          (ignore (arcs script_dir);
           {digest = digest, id = id, script_dir = script_dir, name = name, location = location})
        else raise Unavailable
    | _ => raise Unavailable

fun folders id = [family_prefix ^ id, ".holbuild", "stage", "action"]
fun script_folders (source : t) = folders (#id source) @ arcs (#script_dir source)
fun inside store dirs = foldl (fn (dir, parent) => Path.concat (parent, dir)) store dirs

fun stage_root store (source : t) = inside (OS.FileSys.fullPath store) (folders (#id source))

fun directory store (source : t) =
  let val path = inside (OS.FileSys.fullPath store) (script_folders source)
  in if HolbuildHash.string_sha256 path = #location source then path else raise Unavailable end

fun path store (source : t) = Path.concat (directory store source, #name source)

fun checked_directory create path =
  let
    fun check () = if FS.ST.isDir (FS.lstat path) then () else raise Unavailable
  in
    check () handle e as OS.SysErr _ =>
      if create andalso File.missing_entry e then
        ((FS.mkdir (path, FS.S.irwxu) handle e as OS.SysErr (_, SOME code) =>
           if code = Posix.Error.exist then () else raise e); check ())
      else raise e
  end

fun create store digest script_dir name =
  let
    val _ = Base.ensure_dir store
    val id = HolbuildHash.string_sha256 (HolbuildTempPath.suffix ())
    val stage = inside (OS.FileSys.fullPath store) (folders id @ arcs script_dir)
  in
    if component name then
      {digest = digest, id = id, script_dir = script_dir, name = name,
       location = HolbuildHash.string_sha256 stage}
    else raise Unavailable
  end

fun add (source : t) sources =
  if List.exists (fn other : t => #location source = #location other andalso #name source = #name other) sources
  then sources else source :: sources

fun retain store (source : t) =
  let
    fun keep dir next nested =
      if Storage.path_exists dir then
        (checked_directory false dir;
         List.app (fn name => if name = next then () else
           HolbuildRemoveTree.remove_untrusted (Path.concat (dir, name))) (File.directory_names dir);
         nested (Path.concat (dir, next)))
      else ()
    fun trim_to_source dir [] = keep dir (#name source) (fn _ => ())
      | trim_to_source dir (next :: rest) = keep dir next (fn sub => trim_to_source sub rest)
  in
    ignore (directory store source);
    trim_to_source (Path.dir (Path.dir (stage_root store source)))
      ("stage" :: "action" :: arcs (#script_dir source));
    File.write_text_atomic (finished (Path.concat (store, family source))) ""
  end

fun discard store source =
  HolbuildRemoveTree.remove_untrusted (Path.concat (store, family source))

fun finish_stage store references source =
  if List.exists (fn reference => family reference = family source) references
  then retain store source
  else discard store source

fun unfinished dir =
  let
    val name = Path.file dir
  in
    String.isPrefix family_prefix name andalso
    HolbuildHash.valid_sha256 (String.extract (name, size family_prefix, NONE)) andalso
    not (Storage.file_exists (finished dir))
  end

fun reclaim_abandoned store =
  let
    fun reclaim dir =
      if unfinished dir then
        ignore (Storage.try_evict_store_family_if (fn () => unfinished dir) dir)
      else ()
  in List.app reclaim (Storage.children store) end

fun check_folders create store source =
  let
    fun step (name, parent) =
      let val dir = Path.concat (parent, name)
      in checked_directory create dir; dir end
  in ignore (foldl step (OS.FileSys.fullPath store) (script_folders source)) end

fun matches check source file =
  File.checked_regular_sha256 check {source = file, copy_to = NONE} = digest source

fun verify check store source =
  let
    val file = path store source
    val _ = check_folders false store source
  in if matches check source file then () else raise Unavailable end

fun materialize check store fetch source =
  let
    val dst = path store source
    val _ = check_folders true store source
    val tmp = HolbuildTempPath.near dst ".source"
    fun copy () =
      (fetch (digest source) tmp;
       if matches check source tmp then
         (File.rename_replace {old = tmp, new = dst};
          File.write_text_atomic (finished (Path.concat (store, family source))) "")
       else raise Unavailable)
  in
    (copy () before Base.remove_file tmp) handle e => (Base.remove_file tmp; raise e)
  end

fun available run =
  run () handle IO.Io _ => raise Unavailable | OS.SysErr _ => raise Unavailable
              | HolbuildFileLock.Error _ => raise Unavailable

fun with_view store source acquire run =
  let
    val dir = Path.concat (store, family source)
    val _ = available (fn () => checked_directory true dir)
    val running = ref false
    fun hold (SOME (path, fd)) =
          (acquire path fd; running := true; HolbuildProcessGroup.with_child_leases [fd] run)
      | hold NONE = raise Unavailable
    fun use () = Storage.with_source_view_descriptor true dir hold
  in
    use () handle e => if !running then raise e else available (fn () => raise e)
  end

(* A fresh stage has a unique path. Pin it without excluding readers of the
   captured view while the child and its process-group watcher exit. *)
fun with_stage store root source run =
  let
    fun acquire path fd =
      stage_io (fn () => if HolbuildFileLock.try_flock_shared path fd then () else raise Unavailable)
    fun objects () =
      let val holbuild = Path.dir (Path.dir (stage_root store source))
      in
        checked_directory true holbuild;
        FS.symlink {old = Path.concat (OS.FileSys.fullPath root, ".holbuild/obj"),
                    new = Path.concat (holbuild, "obj")}
      end
    val running = ref false
  in
    with_view store source acquire (fn () => (stage_io objects; running := true; run ()))
    handle Unavailable => if !running then raise Unavailable else
      raise StageUnavailable "the source stage is unavailable"
  end

fun with_files check store fetch sources run =
  let
    fun add_view source views =
      let val key = family source
      in
        case Binarymap.peek (views, key) of
            NONE => Binarymap.insert (views, key, source)
          | SOME other => if encode source = encode other then views else raise Unavailable
      end
    val views = Binarymap.listItems (foldl (fn (source, views) => add_view source views)
      (Binarymap.mkDict String.compare) sources)
    fun acquire source lock fd =
      let
        fun current () = (verify check store source; true)
          handle Unavailable => false | IO.Io _ => false | OS.SysErr _ => false
      in
        if not (HolbuildFileLock.try_flock_shared lock fd) then raise Unavailable
        else if current () then ()
        else if HolbuildFileLock.try_flock_exclusive lock fd then
          (if current () then () else materialize check store fetch source;
           (* flock may release the write lock before granting the read lock. *)
           if HolbuildFileLock.try_flock_shared lock fd andalso current () then () else raise Unavailable)
        else raise Unavailable
      end
    fun pin [] =
          run ()
      | pin ((family, source) :: rest) =
          (check ();
           if available (fn () => Storage.try_lease_store_family store family) then
             let fun release () = Storage.release_store_family store family
                 fun locked () = with_view store source (acquire source) (fn () => pin rest)
             in (locked () before release ()) handle e => (release (); raise e) end
           else raise Unavailable)
  in pin views end

fun with_edited_files check store {digest, text} sources run =
  let val edited = map (at_digest digest) sources
  in with_files check store (fn _ => fn dst => File.write_text_atomic dst text) edited (fn () => run edited) end

end

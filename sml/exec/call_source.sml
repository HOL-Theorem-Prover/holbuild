(* Source paths captured in reusable call states. The cache lease keeps the
   source in place while a replay or solver can still read it. *)
structure HolbuildCallSource : sig
  type t
  exception Unavailable
  val family_for : string -> string -> string -> string
  val family : t -> string
  val digest : t -> string
  val encode : t -> string
  val decode : string -> t
  val create : string -> string -> string -> string -> string -> string -> t
  val stage_root : string -> t -> string
  val directory : string -> t -> string
  val path : string -> t -> string
  val verify : (unit -> unit) -> string -> t -> unit
  val trim : string -> t -> unit
  val discard : string -> t -> unit
  val add : t -> t list -> t list
  val with_files : (unit -> unit) -> string -> (string -> string -> unit) -> t list -> (unit -> 'a) -> 'a
end =
struct

structure Base = HolbuildBuildExecBase
structure Storage = HolbuildBuildExecCheckpointStorage
structure Path = OS.Path
structure FS = Posix.FileSys
structure File = HolbuildFileUtil
structure Protocol = HolbuildAnalysisProtocol

type t = {runtime : string, deps : string, digest : string, id : string,
          script_dir : string, name : string, location : string}
exception Unavailable

fun family_for runtime deps digest =
  Storage.probe_family_prefix ^
  HolbuildHash.string_sha256
    (HolbuildKVCodec.render ["holbuild-probe-points-v1", "deps=" ^ deps, "file=" ^ digest,
                             "runtime=" ^ runtime])

fun family ({runtime, deps, digest, ...} : t) = family_for runtime deps digest
fun digest (source : t) = #digest source

fun encode ({runtime, deps, digest, id, script_dir, name, location} : t) =
  Protocol.join [runtime, deps, digest, id, script_dir, name, location]

fun component name =
  name <> "" andalso name <> "." andalso name <> ".." andalso Path.file name = name andalso
  not (CharVector.exists (fn c => c = #"\000") name)

fun arcs "" = []
  | arcs directory =
      let val {isAbs, vol, arcs} = Path.fromString directory
      in if not isAbs andalso vol = "" andalso List.all component arcs then arcs else raise Unavailable end

fun decode text =
  case Protocol.split text of
      [runtime, deps, digest, id, script_dir, name, location] =>
        if List.all HolbuildHash.valid_sha256 [deps, digest, id, location] andalso component name then
          (ignore (arcs script_dir);
           {runtime = runtime, deps = deps, digest = digest, id = id, script_dir = script_dir, name = name,
            location = location})
        else raise Unavailable
    | _ => raise Unavailable

fun folders (source : t) = [family source, "sources", #id source]
fun script_folders (source : t) = folders source @ arcs (#script_dir source)
fun inside store dirs = foldl (fn (dir, parent) => Path.concat (parent, dir)) store dirs

fun stage_root store source = inside (OS.FileSys.fullPath store) (folders source)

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

fun create store runtime deps digest script_dir name =
  let
    val dir = OS.FileSys.fullPath store
    val id = HolbuildHash.string_sha256 (HolbuildTempPath.suffix ())
    val stage = inside dir ([family_for runtime deps digest, "sources", id] @ arcs script_dir)
    val family = Path.concat (dir, family_for runtime deps digest)
    val stages = Path.concat (family, "sources")
    val _ = checked_directory true family
    val _ = checked_directory true stages
    val _ = FS.mkdir (Path.concat (stages, id), FS.S.irwxu)
    val source = {runtime = runtime, deps = deps, digest = digest, id = id, script_dir = script_dir, name = name,
                  location = HolbuildHash.string_sha256 stage}
  in if component name then source else raise Unavailable end

fun add (source : t) sources =
  if List.exists (fn other : t => #location source = #location other andalso #name source = #name other) sources
  then sources else source :: sources

fun trim store (source : t) =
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
    trim_to_source (stage_root store source) (arcs (#script_dir source))
  end

fun discard store source =
  let
    val stage = stage_root store source
    val _ = HolbuildRemoveTree.remove_untrusted stage
  in OS.FileSys.rmDir (Path.dir stage) handle OS.SysErr _ => () end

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

fun materialize check store fetch (source : t) =
  let
    val dst = path store source
    val _ = check_folders true store source
    fun install () =
      let
        val tmp = HolbuildTempPath.near dst ".source"
        fun copy () =
          (fetch (digest source) tmp;
           if matches check source tmp then File.rename_replace {old = tmp, new = dst} else raise Unavailable)
      in (copy () before Base.remove_file tmp) handle e => (Base.remove_file tmp; raise e) end
  in
    if (matches check source dst handle IO.Io {cause, ...} =>
          if File.missing_entry cause then false else raise Unavailable)
    then () else install ()
  end

fun with_files check store fetch sources run =
  let
    val families = Redblackset.listItems
      (Redblackset.addList (Redblackset.empty String.compare, map family sources))
    fun pin [] =
          ((List.app (materialize check store fetch) sources
            handle IO.Io _ => raise Unavailable | OS.SysErr _ => raise Unavailable);
           run ())
      | pin (family :: rest) =
          (check ();
           if Storage.try_lease_store_family store family then
             let fun release () = Storage.release_store_family store family
             in (pin rest before release ()) handle e => (release (); raise e) end
           else (OS.Process.sleep (Time.fromMilliseconds 20); pin (family :: rest)))
  in pin families end

end

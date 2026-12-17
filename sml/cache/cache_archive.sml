structure HolbuildCacheArchive : sig
  type export_entry =
     {key: string, logical: string, package: string, root: bool, source_path: string}
  type metadata =
     {created_at: string option,
       hol_repo: string option,
       hol_rev: string option, source_repo: string option, source_rev: string option}
  exception Error of string
  val create_export :
     {archive_path: string,
       entries: export_entry list,
       metadata: metadata, source: HolbuildCacheTransfer.source, targets: string list} -> unit
  val format : string
  val fs_destination : HolbuildFSCacheBackend.t -> HolbuildCacheTransfer.destination
  val fs_source : HolbuildFSCacheBackend.t -> HolbuildCacheTransfer.source
  val with_entries :
     {archive_path: string,
       f: {keys: string list, source: HolbuildCacheTransfer.source} -> 'a, stage_parent: string}
       -> 'a
end =
struct

structure Path = OS.Path
structure FS = OS.FileSys

exception Error of string

val format = "holbuild-hbx-v2"
val payload_dir = "holbuild-cache"

type metadata =
  {created_at : string option,
   source_repo : string option,
   source_rev : string option,
   hol_repo : string option,
   hol_rev : string option}

val path_exists = HolbuildFileUtil.path_exists
val ensure_dir = HolbuildFileUtil.ensure_dir
val remove_file = HolbuildFileUtil.remove_file

(* Archives can hold a directory without owner access, so staging trees are
   removed as untrusted ones. *)
fun remove_tree path =
  HolbuildRemoveTree.remove_untrusted path handle HolbuildRemoveTree.Error msg => raise Error msg

val read_text = HolbuildFileUtil.read_text

fun write_text path text =
  let
    val _ = HolbuildFileUtil.ensure_parent path
    val output = TextIO.openOut path
      handle e => raise Error ("could not write " ^ path ^ ": " ^ General.exnMessage e)
    fun close () = TextIO.closeOut output handle _ => ()
  in
    (HolbuildBoundedOutput.text (output, text); TextIO.closeOut output)
    handle e => (close (); raise e)
  end

fun temp_dir_near path =
  HolbuildTempPath.near path ".d"

fun temp_file_near path =
  HolbuildTempPath.near path ".tmp"

fun tar_operation operation =
  operation () handle HolbuildTar.Error msg => raise Error msg

fun tar_create {stage_dir, archive_tmp} =
  tar_operation
    (fn () => HolbuildTar.create
      {archive_path = archive_tmp,
       sources = [(stage_dir, [payload_dir])],
       excludes = [],
       hard_dereference = false})

fun rename_new {old, new} =
  FS.rename {old = old, new = new}
  handle OS.SysErr (msg, _) => raise Error ("could not install archive " ^ new ^ ": " ^ msg)

fun fs_source cache : HolbuildCacheTransfer.source =
  {get_action = HolbuildFSCacheBackend.get_action cache,
   fetch_blob = HolbuildFSCacheBackend.fetch_blob cache}

fun fs_destination cache : HolbuildCacheTransfer.destination =
  {has_blob = HolbuildFSCacheBackend.verify_blob cache,
   put_action = HolbuildFSCacheBackend.put_action cache,
   publish_blob = HolbuildFSCacheBackend.consume_verified_blob cache}

fun manifest_value text =
  String.translate (fn #"\n" => " " | #"\r" => " " | c => str c) text

fun optional_manifest_line name value =
  case value of
      SOME text => [HolbuildKVCodec.field (name, manifest_value text)]
    | NONE => []

fun metadata_manifest_lines ({created_at, source_repo, source_rev, hol_repo, hol_rev} : metadata) =
  ["holbuild_version=" ^ HolbuildVersion.version] @
  optional_manifest_line "created_at" created_at @
  optional_manifest_line "source_repo" source_repo @
  optional_manifest_line "source_rev" source_rev @
  optional_manifest_line "hol_repo" hol_repo @
  optional_manifest_line "hol_rev" hol_rev

fun manifest_text {keys, targets, metadata} =
  HolbuildKVCodec.render
    ([format,
      "created_by=holbuild " ^ HolbuildVersion.version] @
     metadata_manifest_lines metadata @
     ["target_count=" ^ Int.toString (length targets),
      "action_count=" ^ Int.toString (length keys)] @
     map (fn target => "target " ^ target) targets @
     map (fn key => "action " ^ key) keys)

fun action_key_line line =
  case String.tokens Char.isSpace line of
      ["action", key] => SOME key
    | _ => NONE

fun action_keys_from_manifest text =
  List.mapPartial action_key_line (HolbuildKVCodec.lines text)

type export_entry =
  {key : string,
   package : string,
   logical : string,
   source_path : string,
   root : bool}

fun safe_package_dir package =
  let
    fun safe_char c = if Char.isAlphaNum c orelse c = #"_" orelse c = #"-" then str c else "_"
    val readable = String.translate safe_char package
    val base = if readable = "" then "package" else readable
    val hash = HolbuildHash.string_sha256 package
  in
    base ^ "-" ^ String.substring(hash, 0, 12)
  end

fun package_view_dir payload {root, package} =
  if root then Path.concat(payload, "project")
  else Path.concat(Path.concat(payload, "deps"), safe_package_dir package)

fun unique_strings values =
  let
    fun member value = List.exists (fn existing => existing = value)
    fun add (value, kept) = if member value kept then kept else value :: kept
  in
    rev (List.foldl add [] values)
  end

fun entry_key ({key, ...} : export_entry) = key
fun entry_package ({package, ...} : export_entry) = package
fun entry_root ({root, ...} : export_entry) = root

fun same_package left right =
  entry_package left = entry_package right andalso entry_root left = entry_root right

fun group_entries entries =
  let
    fun add (entry, groups) =
      let
        fun loop acc rest =
          case rest of
              [] => rev ((entry, [entry]) :: acc)
            | (representative, members) :: more =>
                if same_package representative entry then
                  rev acc @ ((representative, entry :: members) :: more)
                else loop ((representative, members) :: acc) more
      in
        loop [] groups
      end
  in
    map (fn (representative, members) => (representative, rev members))
        (List.foldl add [] entries)
  end

fun package_manifest_text representative entries =
  HolbuildKVCodec.render
    (["holbuild-hbx-package-v1",
      "role=" ^ (if entry_root representative then "project" else "dependency"),
      "package=" ^ entry_package representative,
      "action_count=" ^ Int.toString (length entries)] @
     List.concat
       (map (fn {key, logical, source_path, ...} =>
               ["action " ^ key,
                "logical " ^ key ^ " " ^ logical,
                "source " ^ key ^ " " ^ source_path])
            entries))

fun write_package_action_ref payload package_path key =
  let
    val source_manifest = Path.concat(Path.concat(Path.concat(payload, "actions"), key), "manifest")
    val destination_manifest = Path.concat(Path.concat(Path.concat(package_path, "actions"), key), "manifest")
  in
    write_text destination_manifest (read_text source_manifest)
  end

fun write_package_group payload (representative, entries) =
  let
    val dir = package_view_dir payload {root = entry_root representative, package = entry_package representative}
    val _ = write_text (Path.concat(dir, "manifest")) (package_manifest_text representative entries)
  in
    List.app (write_package_action_ref payload dir o entry_key) entries
  end

fun write_package_index payload entries =
  List.app (write_package_group payload) (group_entries entries)

fun manifest_path payload = Path.concat(payload, "manifest")

fun require_manifest payload =
  let
    val path = manifest_path payload
    val text = read_text path
      handle e => raise Error ("could not read cache archive manifest: " ^ General.exnMessage e)
  in
    if String.isPrefix (format ^ "\n") text then text
    else raise Error ("unsupported cache archive format in " ^ path)
  end

fun stage_cache stage_dir {source, entries, targets, metadata} =
  let
    val keys = unique_strings (map entry_key entries)
    val payload = Path.concat(stage_dir, payload_dir)
    val cache = payload
  in
    ensure_dir payload;
    HolbuildFSCacheBackend.ensure_layout cache;
    (* The stage is removed whether or not the copy finishes; a growth
       journal appended at exit would recreate it. *)
    (ignore (HolbuildCacheTransfer.copy_entries
               {source = source,
                destination = fs_destination cache,
                stage_dir = HolbuildFSCacheBackend.blobs_dir cache}
               keys)
     handle e => (HolbuildFSCacheBackend.discard_growth cache; raise e));
    HolbuildFSCacheBackend.discard_growth cache;
    write_package_index payload entries;
    write_text (manifest_path payload) (manifest_text {keys = keys, targets = targets, metadata = metadata})
  end

fun create_export {archive_path, source, entries, targets, metadata} =
  if path_exists archive_path then
    raise Error ("cache archive already exists: " ^ archive_path)
  else
    let
      val stage_dir = temp_dir_near archive_path
      val archive_tmp = temp_file_near archive_path
      fun cleanup () = (remove_file archive_tmp; remove_tree stage_dir handle _ => ())
    in
      (ensure_dir stage_dir;
       stage_cache stage_dir {source = source, entries = entries, targets = targets, metadata = metadata};
       tar_create {stage_dir = stage_dir, archive_tmp = archive_tmp};
       rename_new {old = archive_tmp, new = archive_path};
       remove_tree stage_dir)
      handle e => (cleanup (); raise e)
    end

fun payload_members archive_path =
  let
    val names = tar_operation (fn () => HolbuildTar.checked_names archive_path)
    fun has_member spelling =
      List.exists (fn name => name = spelling orelse String.isPrefix (spelling ^ "/") name) names
  in
    List.filter has_member [payload_dir, "./" ^ payload_dir]
  end

(* A fresh staging directory under `parent`; unlike ensure_dir, a failure to
   make it is reported, since it is not the archive's fault. *)
fun make_stage_dir parent =
  let val dir = HolbuildTempPath.near (Path.concat(parent, "import")) ".d"
  in
    (ensure_dir parent; FS.mkDir dir; dir)
    handle OS.SysErr (msg, _) =>
      raise Error ("could not create staging directory " ^ dir ^ ": " ^ msg)
  end

(* Stage under the cache so the archive can live in a read-only directory. *)
fun with_entries {archive_path, stage_parent, f} =
  let
    val members = payload_members archive_path
    val _ = if null members then raise Error ("archive has no cache payload: " ^ archive_path) else ()
    val stage_dir = make_stage_dir stage_parent
    val payload = Path.concat(stage_dir, payload_dir)
    val cache = payload
    fun cleanup () = remove_tree stage_dir handle _ => ()
  in
    (tar_operation (fn () => HolbuildTar.extract_members
            {archive_path = archive_path, destination = stage_dir, members = members});
     f {source = fs_source cache, keys = action_keys_from_manifest (require_manifest payload)}
     before cleanup ())
    handle e => (cleanup (); raise e)
  end

end

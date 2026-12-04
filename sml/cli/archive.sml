structure HolbuildCliArchive : sig
  val export : string list -> HolbuildToolchain.t -> int option -> string list -> unit
  val import : string list -> unit
end =
struct

structure Options = HolbuildCliOptions
structure BuildOptions = HolbuildCliBuildOptions
structure Build = HolbuildCliBuild
structure Project = HolbuildCliProjectContext
exception Error = Options.Error

fun chomp text =
  let
    fun loop n =
      if n > 0 andalso
         (String.sub(text, n - 1) = #"\n" orelse String.sub(text, n - 1) = #"\r") then
        loop (n - 1)
      else String.substring(text, 0, n)
  in
    loop (size text)
  end

fun command_output command =
  let
    val output = HolbuildTempPath.temporary "command-output"
    val status = OS.Process.system (command ^ " > " ^ HolbuildHash.quote output ^ " 2>/dev/null")
    val text = if OS.Process.isSuccess status then chomp (HolbuildFileUtil.read_text output) else ""
    val _ = OS.FileSys.remove output handle OS.SysErr _ => ()
  in
    if text = "" then NONE else SOME text
  end
  handle _ => NONE

fun git_output root args =
  command_output (HolbuildOffline.git_command () ^ " -C " ^ HolbuildHash.quote root ^ " " ^ args)

fun current_utc_timestamp () =
  Date.fmt "%Y-%m-%dT%H:%M:%SZ" (Date.fromTimeUniv (Time.now ()))

fun hol_dependency_metadata project =
  case HolbuildProject.resolved_hol_dependency project of
      SOME (HolbuildProject.Dependency {source = HolbuildProject.GitSource {git, rev}, ...}) =>
        {hol_repo = SOME (HolbuildRemoteCacheConfig.node_identity git), hol_rev = SOME rev}
    | _ => {hol_repo = NONE, hol_rev = NONE}

fun hbx_export_metadata project =
  let
    val {hol_repo, hol_rev} = hol_dependency_metadata project
  in
    {created_at = SOME (current_utc_timestamp ()),
     source_repo = Option.map HolbuildRemoteCacheConfig.node_identity
                     (git_output (#root project) "config --get remote.origin.url"),
     source_rev = git_output (#root project) "rev-parse HEAD",
     hol_repo = hol_repo,
     hol_rev = hol_rev} : HolbuildCacheArchive.metadata
  end

datatype export_mode = PackageCut | Closure | SourcesOnly

fun parse_export_args args =
  let
    val usage = "usage: holbuild export [--build] [--closure | --sources-only] -o FILE [--metadata-out FILE] [TARGET ...]"
    fun parse (state as (build_first, closure, sources_only, output, metadata_out)) (name, value, arg) =
      case (name, value) of
          ("--build", NONE) => Options.Consume (true, closure, sources_only, output, metadata_out)
        | ("--closure", NONE) => Options.Consume (build_first, true, sources_only, output, metadata_out)
        | ("--sources-only", NONE) => Options.Consume (build_first, closure, true, output, metadata_out)
        | ("-o", NONE) =>
            Options.ReadValue ("export -o requires FILE", fn path => (build_first, closure, sources_only, SOME path, metadata_out))
        | ("--output", _) =>
            Options.ReadValue ("export --output requires FILE", fn path => (build_first, closure, sources_only, SOME path, metadata_out))
        | ("--metadata-out", _) =>
            Options.ReadValue ("export --metadata-out requires FILE", fn path => (build_first, closure, sources_only, output, SOME path))
        | _ =>
            if String.isPrefix "--" arg then raise Error ("unknown export option: " ^ arg)
            else Options.Keep state
    val ((build_first, closure, sources_only, output, metadata_out), targets) =
      Options.split_options parse (false, false, false, NONE, NONE) args
    val mode =
      if closure andalso sources_only then raise Error "export --closure and --sources-only are exclusive"
      else if closure then Closure
      else if sources_only then SourcesOnly
      else PackageCut
    val _ =
      if sources_only andalso build_first then raise Error "export --sources-only does not build; drop --build"
      else if sources_only andalso not (null targets) then raise Error "export --sources-only takes no targets"
      else ()
  in
    case output of
        SOME path => {build_first = build_first, mode = mode, output = path,
                      metadata_out = metadata_out, targets = targets}
      | NONE => raise Error usage
  end

fun cache_key_usable root key =
  case HolbuildCache.get_action root key of
      SOME text => HolbuildBuildExecTheoryCache.cache_entry_usable root key text
    | NONE => false

fun portable_cache_key_for_node root keys node =
  let
    val logical = HolbuildBuildPlan.logical_name node
    val cache_key = HolbuildBuildPlan.input_key_for keys node
  in
    if cache_key_usable root cache_key then cache_key
    else
      raise Error ("target " ^ logical ^
                   " is not built in the cache; run `holbuild build " ^
                   logical ^ "` first, or use `holbuild export --build`")
  end

fun export_entry_for_node project root keys node =
  let
    val cache_key = portable_cache_key_for_node root keys node
    val source = HolbuildBuildPlan.source_of node
    val package = HolbuildBuildPlan.package node
  in
    {key = cache_key,
     package = package,
     logical = HolbuildBuildPlan.logical_name node,
     source_path = #relative_path source,
     root = package = HolbuildProject.root_package_name project}
  end

(* The theory outputs an export of the selected targets carries.  A capsule
   keeps the root package's own theories; the others are dropped before their
   keys are asked for, so an unbuilt dependency does not fail it. *)
fun export_entries project mode plan keys =
  let
    val root = HolbuildCache.cache_root ()
    val theory_nodes = List.filter (HolbuildNames.is_theory_source o HolbuildBuildPlan.source_of)
                                  (HolbuildBuildPlan.selected_nodes plan)
    val _ = if null theory_nodes then raise Error "export found no theory build outputs in the selected targets" else ()
    val kept =
      case mode of
          Closure => theory_nodes
        | _ => List.filter (fn node => HolbuildBuildPlan.package node = HolbuildProject.root_package_name project) theory_nodes
  in
    map (export_entry_for_node project root keys) kept
  end
  handle HolbuildBuildExecBase.Error msg => raise Error msg

(* The requested targets a capsule keeps: those naming a root-package node. *)
fun root_package_targets project plan targets =
  List.filter
    (fn target =>
        List.exists (fn node => HolbuildBuildPlan.package node = HolbuildProject.root_package_name project)
                    (HolbuildBuildPlan.lookup plan target))
    targets

fun file_size_string path = Position.toString (OS.FileSys.fileSize path)

fun json_escape text =
  let
    fun escape_char c =
      case c of
          #"\\" => "\\\\"
        | #"\"" => "\\\""
        | #"\n" => "\\n"
        | #"\r" => "\\r"
        | #"\t" => "\\t"
        | _ => if Char.ord c < 32 then "" else str c
  in
    "\"" ^ String.translate escape_char text ^ "\""
  end

fun json_raw_field name value = json_escape name ^ ": " ^ value
fun json_string_field name value = json_raw_field name (json_escape value)

fun optional_json_string_field name value =
  case value of
      SOME text => [json_string_field name text]
    | NONE => []

(* What a sidecar says about the root package, whichever parts the archive has. *)
type package_info =
  {name : string,
   version : string option,
   toolchain_key : string,
   dependencies : HolbuildPackageDefinition.dependency list}

fun json_object fields = "{" ^ String.concatWith ", " fields ^ "}"

(* A dependency as its manifest declares it; a git URL loses any userinfo,
   as the repository URLs of the cache manifest do. *)
fun dependency_json (HolbuildPackageDefinition.Dependency {name, source, ...}) =
  json_object
    (json_string_field "name" name ::
     (case source of
          HolbuildPackageDefinition.GitSource {git, rev} =>
            [json_string_field "git" (HolbuildRemoteCacheConfig.node_identity git),
             json_string_field "rev" rev]
        | HolbuildPackageDefinition.FromSource {from, path, manifest} =>
            [json_string_field "from" from,
             json_string_field "path" path,
             json_string_field "manifest" manifest]))

fun export_metadata_json {archive_path, targets, action_count, metadata, package, has_cache, has_package} =
  let
    val sha256 = HolbuildHash.file_sha256 archive_path
    val {created_at, source_repo, source_rev, hol_repo, hol_rev} : HolbuildCacheArchive.metadata = metadata
    val {name, version, toolchain_key, dependencies} : package_info = package
    val fields =
      [json_string_field "format" "holbuild-hbx-metadata-v1"] @
      (if has_cache then [json_string_field "archive_format" HolbuildCacheArchive.format] else []) @
      (if has_package then [json_string_field "capsule_format" HolbuildCacheArchive.capsule_format] else []) @
      [json_string_field "archive" (OS.Path.file archive_path),
       json_string_field "sha256" sha256,
       json_raw_field "size" (file_size_string archive_path),
       json_string_field "name" name] @
      optional_json_string_field "version" version @
      [json_string_field "toolchain_key" toolchain_key,
       json_raw_field "dependencies" ("[" ^ String.concatWith ", " (map dependency_json dependencies) ^ "]"),
       json_raw_field "targets" ("[" ^ String.concatWith ", " (map json_escape targets) ^ "]"),
       json_raw_field "action_count" (Int.toString action_count),
       json_string_field "holbuild_version" HolbuildVersion.version] @
      optional_json_string_field "created_at" created_at @
      optional_json_string_field "source_repo" source_repo @
      optional_json_string_field "source_rev" source_rev @
      optional_json_string_field "hol_repo" hol_repo @
      optional_json_string_field "hol_rev" hol_rev
  in
    "{\n  " ^ String.concatWith ",\n  " fields ^ "\n}\n"
  end

fun export identity_prefix tc jobs args =
  let
    val ({url, remote_only}, args) = BuildOptions.split_remote_prebuild_flags "export" args
    val {build_first, mode, output, metadata_out, targets = requested_targets} = parse_export_args args
    val _ =
      if Option.isSome url andalso not build_first then
        raise Error "export --remote-exec requires --build"
      else ()
    val remote_args =
      case url of
          NONE => []
        | SOME u => "--remote-exec" :: u :: (if remote_only then ["--remote-only"] else [])
    val _ = if build_first then Build.run identity_prefix tc jobs (remote_args @ requested_targets) else ()
    val project = HolbuildToolchain.time_phase "project.discover" Project.load
    val package_info =
      {name = HolbuildProject.root_package_name project,
       version = #version project,
       toolchain_key = HolbuildToolchain.action_toolchain_key tc HolbuildToolchain.toolchain_key,
       dependencies = HolbuildPackageDefinition.dependencies (HolbuildProject.package_definition project)} : package_info
    val metadata = hbx_export_metadata project
    (* The cache part: the entries of the selected targets, none for --sources-only. *)
    val cache_part =
      case mode of
          SourcesOnly => NONE
        | _ =>
            let
              val resolution = Project.resolution_for_toolchain tc
              val {index, components} = Project.prepare_source_index "export" resolution project
              val {targets, plan} = Project.prepare_targets resolution components (#holdir tc) project index requested_targets
              val keys = Build.default_build_input_keys tc project index components plan
              val entries = export_entries project mode plan keys
              val cache = HolbuildFSCacheBackend.default () handle HolbuildFSCacheBackend.Error msg => raise Error msg
              val kept_targets = if mode = Closure then targets else root_package_targets project plan targets
            in
              SOME {source = HolbuildCacheArchive.fs_source cache, entries = entries, targets = kept_targets, metadata = metadata}
            end
    (* The package part: the root package's source snapshot, none for --closure. *)
    val package_part =
      case mode of
          Closure => NONE
        | _ =>
            SOME {name = #name package_info,
                  version = #version package_info,
                  toolchain_key = #toolchain_key package_info,
                  root = #root project,
                  directories = HolbuildPackageSnapshot.directories (HolbuildProject.project_package project)
                                handle HolbuildPackageSnapshot.Error msg => raise Error msg,
                  files = HolbuildPackageSnapshot.files (HolbuildProject.project_package project)
                          handle HolbuildPackageSnapshot.Error msg => raise Error msg}
    val entries = case cache_part of SOME {entries, ...} => entries | NONE => []
    val targets = case cache_part of SOME {targets, ...} => targets | NONE => []
  in
    HolbuildCacheArchive.create_capsule {archive_path = output, cache = cache_part, package = package_part};
    Option.app (fn path =>
      HolbuildFileUtil.write_text path
        (export_metadata_json {archive_path = output, targets = targets, action_count = length entries,
                               metadata = metadata, package = package_info,
                               has_cache = Option.isSome cache_part,
                               has_package = Option.isSome package_part})) metadata_out;
    print ("exported " ^
           String.concatWith " and "
             ((if Option.isSome cache_part then [Int.toString (length entries) ^ " cache action(s)"] else []) @
              (if Option.isSome package_part then ["the source snapshot of " ^ #name package_info] else [])) ^
           " to " ^ output ^ "\n")
  end

fun import args =
  case args of
      [archive_path] =>
        let
          val destination = HolbuildFSCacheBackend.default () handle HolbuildFSCacheBackend.Error msg => raise Error msg
          val _ = HolbuildFSCacheBackend.ensure_layout destination
          val result_count = ref 0
          fun validate_action source key =
            case #get_action source key of
                SOME text =>
                  ignore (HolbuildBuildExecTheoryCache.cache_manifest_blobs_from_lines key
                            (HolbuildBuildExecTheoryCache.cache_manifest_lines text))
              | NONE => raise Error ("archive action missing: " ^ key)
          fun copy {source, keys} =
            let
              val _ = List.app (validate_action source) keys
              val results = HolbuildCacheTransfer.copy_entries
                              {source = source,
                               destination = HolbuildCacheArchive.fs_destination destination,
                               stage_dir = HolbuildFSCacheBackend.blobs_dir destination}
                              keys
            in
              result_count := length results
            end
        in
          HolbuildCacheArchive.with_entries
            {archive_path = archive_path,
             stage_parent = HolbuildFSCacheBackend.tmp_dir destination,
             f = copy};
          print ("imported " ^ Int.toString (!result_count) ^ " cache action(s) from " ^ archive_path ^ "\n");
          (* Run inside a project, its [gc] settings apply; one that does not
             load skips automatic GC rather than falling back to the defaults. *)
          HolbuildCliGc.automatic (fn () =>
                     case HolbuildProject.find_manifest_from (HolbuildProject.source_dir ()) of
                         NONE => NONE
                       | SOME _ => SOME (Project.load ()))
        end
    | _ => raise Error "usage: holbuild import FILE"

end

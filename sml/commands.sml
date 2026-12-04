structure HolbuildCommands =
struct

structure Options = HolbuildCliOptions
structure BuildOptions = HolbuildCliBuildOptions
structure Build = HolbuildCliBuild
structure Project = HolbuildCliProjectContext
exception Error = Options.Error

(* EX_TEMPFAIL, the exit status of a --remote-only build that stopped where
   a local build would go on (HolbuildHolSharedCache.local_build_needed).
   Poly/ML's OS.Process.status is the exit code, but opaque. *)
val local_build_needed_status : OS.Process.status = RunCall.unsafeCast (75 : int)

(* An interrupted build exits with status 1, whatever else stopped it, so
   that nobody builds locally what its user stopped.  Set before anything
   else the interrupt does, since build threads may still fail after it. *)
val interrupted = ref false

fun err_with_debug_artifacts msg artifacts =
  (HolbuildCommandSummary.exit_code :=
     (if !HolbuildHolSharedCache.local_build_needed andalso not (!interrupted) then 75 else 1);
   if HolbuildStatus.json_mode () then HolbuildStatus.error_with_debug_artifacts msg artifacts
   else HolbuildStatus.message_stderr ("holbuild: " ^ msg ^ "\n");
   OS.Process.exit (if !HolbuildHolSharedCache.local_build_needed andalso not (!interrupted)
                    then local_build_needed_status
                    else OS.Process.failure))

fun err msg = err_with_debug_artifacts msg HolbuildStatus.no_debug_artifacts

val command_names = HolbuildNames.command_names

fun known_command command =
  List.exists (fn name => name = command) command_names orelse command = "goalfrag-plan"

fun configure_cooperation dir budget_mb charge_mb maxheap =
  let
    val dir =
      case dir of
          SOME _ => dir
        | NONE =>
            (case OS.Process.getEnv "HOLBUILD_COOPERATE_DIR" of
                 SOME "" => NONE
               | env => env)
  in
    case (dir, budget_mb, charge_mb) of
        (SOME dir, _, _) =>
          let
            val default = HolbuildMachineMemory.default_charge_mb
            (* The flat default leans on the MemAvailable check; without it a
               child is charged all it may reach, as before that check. *)
            fun default_charge () =
              if HolbuildMachineMemory.has_mem_available () then
                Int.min (Option.getOpt (maxheap, default), default)
              else
                case maxheap of
                    SOME mb => mb + 1024
                  | NONE => raise Error ("--cooperate-dir requires --max-heap MB or --child-charge MB " ^
                                         "where MemAvailable cannot be read")
          in
            HolbuildMachineMemory.configure
              {dir = dir, budget_mb = budget_mb,
               charge_mb = case charge_mb of SOME mb => mb | NONE => default_charge ()}
          end
      | (NONE, SOME _, _) => raise Error "--machine-max-mem requires --cooperate-dir DIR"
      | (NONE, NONE, SOME _) => raise Error "--child-charge requires --cooperate-dir DIR"
      | (NONE, NONE, NONE) => ()
  end

fun context (tc : HolbuildToolchain.t) =
  let
    val project = Project.load ()
    val resolution = Project.resolution_for_toolchain tc
    val _ = HolbuildProjectGraph.resolve
              {project = project, resolution = resolution}
  in
    HolbuildProject.describe_with resolution project
  end

fun timed_phase name f = HolbuildToolchain.time_phase name f

fun configure_analyser_for_toolchain ({holdir, ...} : HolbuildToolchain.t) =
  HolbuildDependencies.configure_analyser_for_holdir holdir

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

datatype export_args = ExportArgs of {build_first : bool, mode : export_mode, output : string, metadata_out : string option, targets : string list}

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
        SOME path => ExportArgs {build_first = build_first, mode = mode, output = path, metadata_out = metadata_out, targets = targets}
      | NONE => raise Error usage
  end

fun root_package_name project =
  HolbuildProject.package_name (HolbuildProject.project_package project)

fun theory_node node =
  #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript

fun cache_key_usable root key =
  case HolbuildCache.get_action root key of
      SOME text => HolbuildBuildExec.cache_entry_usable root key text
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
     root = package = root_package_name project}
  end

(* The theory outputs an export of the selected targets carries.  A capsule
   keeps the root package's own theories; the others are dropped before their
   keys are asked for, so an unbuilt dependency does not fail it. *)
fun export_entries project mode plan keys =
  let
    val root = HolbuildCache.cache_root ()
    val theory_nodes = List.filter theory_node (HolbuildBuildPlan.selected_nodes plan)
    val _ = if null theory_nodes then raise Error "export found no theory build outputs in the selected targets" else ()
    val kept =
      case mode of
          Closure => theory_nodes
        | _ => List.filter (fn node => HolbuildBuildPlan.package node = root_package_name project) theory_nodes
  in
    map (export_entry_for_node project root keys) kept
  end
  handle HolbuildBuildExec.Error msg => raise Error msg

(* The requested targets a capsule keeps: those naming a root-package node. *)
fun root_package_targets project plan targets =
  List.filter
    (fn target =>
        List.exists (fn node => HolbuildBuildPlan.package node = root_package_name project)
                    (HolbuildBuildPlan.lookup plan target))
    targets

fun fs_cache_source cache : HolbuildCacheTransfer.source =
  {get_action = HolbuildFSCacheBackend.get_action cache,
   fetch_blob = HolbuildFSCacheBackend.fetch_blob cache}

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

fun json_string_field name value = json_escape name ^ ": " ^ json_escape value
fun json_int_field name value = json_escape name ^ ": " ^ Int.toString value
fun json_raw_field name value = json_escape name ^ ": " ^ value
fun json_array_field name values =
  json_escape name ^ ": [" ^ String.concatWith ", " (map json_escape values) ^ "]"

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
       json_array_field "targets" targets,
       json_int_field "action_count" action_count,
       json_string_field "holbuild_version" HolbuildVersion.version] @
      optional_json_string_field "created_at" created_at @
      optional_json_string_field "source_repo" source_repo @
      optional_json_string_field "source_rev" source_rev @
      optional_json_string_field "hol_repo" hol_repo @
      optional_json_string_field "hol_rev" hol_rev
  in
    "{\n  " ^ String.concatWith ",\n  " fields ^ "\n}\n"
  end

fun write_export_metadata {path, archive_path, targets, action_count, metadata, package, has_cache, has_package} =
  HolbuildFileUtil.write_text path (export_metadata_json {archive_path = archive_path,
                                              targets = targets,
                                              action_count = action_count,
                                              metadata = metadata,
                                              package = package,
                                              has_cache = has_cache,
                                              has_package = has_package})

fun export_archive tc jobs args =
  let
    val ({url, remote_only}, args) = BuildOptions.split_remote_prebuild_flags "export" args
    val ExportArgs {build_first, mode, output, metadata_out, targets = requested_targets} = parse_export_args args
    val _ =
      if Option.isSome url andalso not build_first then
        raise Error "export --remote-exec requires --build"
      else ()
    val remote_args =
      case url of
          NONE => []
        | SOME u => "--remote-exec" :: u :: (if remote_only then ["--remote-only"] else [])
    val _ = if build_first then Build.run tc jobs (remote_args @ requested_targets) else ()
    val project = timed_phase "project.discover" Project.load
    val package_info =
      {name = root_package_name project,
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
              SOME {source = fs_cache_source cache, entries = entries, targets = kept_targets, metadata = metadata}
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
    Option.app (fn path => write_export_metadata {path = path,
                                                  archive_path = output,
                                                  targets = targets,
                                                  action_count = length entries,
                                                  metadata = metadata,
                                                  package = package_info,
                                                  has_cache = Option.isSome cache_part,
                                                  has_package = Option.isSome package_part}) metadata_out;
    print ("exported " ^
           String.concatWith " and "
             ((if Option.isSome cache_part then [Int.toString (length entries) ^ " cache action(s)"] else []) @
              (if Option.isSome package_part then ["the source snapshot of " ^ #name package_info] else [])) ^
           " to " ^ output ^ "\n")
  end

fun fs_cache_destination cache : HolbuildCacheTransfer.destination =
  {has_blob = HolbuildFSCacheBackend.verify_blob cache,
   put_action = HolbuildFSCacheBackend.put_action cache,
   publish_blob = HolbuildFSCacheBackend.consume_verified_blob cache}

fun import_archive args =
  case args of
      [archive_path] =>
        let
          val destination = HolbuildFSCacheBackend.default () handle HolbuildFSCacheBackend.Error msg => raise Error msg
          val _ = HolbuildFSCacheBackend.ensure_layout destination
          val result_count = ref 0
          fun validate_action source key =
            case #get_action source key of
                SOME text =>
                  ignore (HolbuildBuildExec.cache_manifest_blobs_from_lines key
                            (HolbuildBuildExec.cache_manifest_lines text))
              | NONE => raise Error ("archive action missing: " ^ key)
          fun copy {source, keys} =
            let
              val _ = List.app (validate_action source) keys
              val results = HolbuildCacheTransfer.copy_entries
                              {source = source,
                               destination = fs_cache_destination destination,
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


fun clean_targets args =
  let
    val project = timed_phase "project.discover" Project.load
    val _ = if null args then raise Error "usage: holbuild clean THEORY..." else ()
    val _ = Project.reject_object_targets args
    fun execute_clean () =
      let
        val _ = Project.reset_extra_output_roots HolbuildProject.standard_resolution project
        val {index, components} = Project.prepare_source_index "clean"
                                  HolbuildProject.standard_resolution project
        val args = HolbuildSourceIndex.resolve_path_targets index args
        val plan = timed_phase "build.plan"
                     (fn () => HolbuildBuildPlan.plan_targets components "" index args)
        fun target_nodes target =
          case HolbuildBuildPlan.lookup plan target of
              [] => raise Error ("unknown clean target: " ^ target)
            | matches => matches
        fun require_theory node =
          case #kind (HolbuildBuildPlan.source_of node) of
              HolbuildSourceIndex.TheoryScript => node
            | _ => raise Error ("clean only supports theory targets: " ^ HolbuildBuildPlan.logical_name node)
        val nodes = List.concat (map target_nodes args)
        val theory_nodes = map require_theory nodes
        val _ = List.app (HolbuildBuildExec.clean_theory_node project plan) theory_nodes
        val _ = List.app (fn node => print ("cleaned " ^ HolbuildBuildPlan.logical_name node ^ "\n")) theory_nodes
        val _ = print "note: subsequent builds may restore cleaned targets from the global cache; use `holbuild build --no-cache TARGET...` to force a local rebuild\n"
      in
        ()
      end
  in
    HolbuildBuildExec.with_project_lock project "clean" execute_clean
  end

fun heap_kind_name HolbuildProject.HeapImage = "heap"
  | heap_kind_name (HolbuildProject.ExecutableImage _) = "executable"

val heap_kind_matches = HolbuildNames.heap_kind_matches

fun heap_named project command target =
  let
    fun matches (HolbuildProject.Heap {name, ...}) = name = target
  in
    case List.find matches (#heaps project) of
        SOME (heap as HolbuildProject.Heap {kind, ...}) =>
        if heap_kind_matches command kind then heap
        else raise Error (target ^ " is a " ^ heap_kind_name kind ^ " target, not a " ^ command ^ " target")
      | NONE =>
          raise Error ("unknown " ^ command ^ " target: " ^ target ^
                       HolbuildSuggest.did_you_mean target
                         (HolbuildNames.heap_names command (#heaps project)))
  end

fun build_heap_kind tc cli_jobs command args =
  let
    val ({url, remote_only}, args) = BuildOptions.split_remote_prebuild_flags command args
    val target =
      case args of
          [target] => target
        | _ => raise Error ("usage: holbuild " ^ command ^ " NAME")
    val project = timed_phase "project.discover" Project.load
    val jobs = Project.effective_jobs project cli_jobs
    val _ = HolbuildDependencies.set_analyser_jobs jobs
    val _ =
      case url of
          NONE => ()
        | SOME u =>
            let
              val HolbuildProject.Heap {objects, ...} = heap_named project command target
              val {index, ...} = Project.prepare_source_index "heap" (Project.resolution_for_toolchain tc) project
              val expanded = HolbuildSourceIndex.expand_group_tokens index (HolbuildProject.project_package project) objects
              val _ = if null expanded then raise Error (command ^ " target has no objects: " ^ target) else ()
            in
              Build.prebuild
                (Build.RemoteExec {url = u, remote_only = remote_only, detach = false, attach = NONE, priority = 0,
                          speculative_loading = NONE})
                tc cli_jobs (BuildOptions.prebuild_request {for_check = false} objects)
            end
    fun execute_heap () =
      let
        val HolbuildProject.Heap {output, objects, kind, ...} = heap_named project command target
        fun plan_heap () =
          let
            val {index, components} = Project.prepare_source_index "heap"
                                      (Project.resolution_for_toolchain tc) project
            val objects = HolbuildSourceIndex.expand_group_tokens index (HolbuildProject.project_package project) objects
            val _ = if null objects then raise Error (command ^ " target has no objects: " ^ target) else ()
            val plan = timed_phase "build.plan" (fn () => HolbuildBuildPlan.plan_targets components (#holdir tc) index objects)
            (* Unused without proof steps, but resolved so invalid configuration is
               reported here as it is by build. *)
            val _ = HolbuildTacticTimeoutPolicy.theory_timeouts project index plan
          in
            {index = index, components = components, plan = plan}
          end
        val _ = Project.reset_extra_output_roots (Project.resolution_for_toolchain tc) project
        val toolchain_key = timed_phase "toolchain.key" (fn () => HolbuildToolchain.toolchain_key tc)
        val output_path = HolbuildProject.abs_under (#root project) output
        fun build_plan plan =
          HolbuildBuildExecScheduling.build
            (BuildOptions.execution_defaults
               {proof_steps = false, node_tactic_timeouts = HolbuildTacticTimeoutPolicy.no_timeouts,
                trknl = HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc)})
            tc project plan toolchain_key jobs
        val {index, components, plan} = plan_heap ()
        fun observe plan = if Option.isSome url then () else HolbuildCommandSummary.observe_plan project plan
        val plan =
          (if Project.build_generated_source_owners build_plan components (#holdir tc) index plan then #plan (plan_heap ())
           else plan) handle e => (observe plan; raise e)
        val _ = observe plan
      in
        build_plan plan;
        HolbuildBuildExec.export_heap tc project plan output_path kind
      end
  in
    HolbuildBuildExec.with_project_lock project (command ^ " " ^ target) execute_heap;
    HolbuildCliGc.automatic (fn () => SOME project)
  end

fun build_heap tc cli_jobs args = build_heap_kind tc cli_jobs "heap" args
fun build_executable tc cli_jobs args = build_heap_kind tc cli_jobs "executable" args

(* `--from THEORY` leads the HOL arguments; `--remote-exec URL` and
   `--remote-only` may appear before or after the HOL arguments, and everything
   else after `--from` is passed to HOL unchanged. *)
fun split_run_options args =
  let
    fun select NONE theory =
          if theory = "" then raise Error "--from requires THEORY" else SOME theory
      | select (SOME _) _ = raise Error "--from given more than once"
    (* Remote options can follow operands. After the first operand all
       spellings of the context selector pass through to HOL. *)
    fun parse (leading, from, url, remote_only) (name, value, _) =
      case (name, value, leading) of
          ("--from", NONE, true) =>
            Options.read_operand "--from requires THEORY" (fn theory => (true, select from theory, url, remote_only))
        | ("--from", SOME theory, true) => Options.Consume (true, select from theory, url, remote_only)
        | ("--remote-exec", NONE, _) =>
            Options.read_operand "--remote-exec requires URL" (fn text => (leading, from, SOME text, remote_only))
        | ("--remote-only", NONE, _) => Options.Consume (leading, from, url, true)
        | _ => Options.Keep (false, from, url, remote_only)
    val ((_, from, url, remote_only), rest) = Options.split_options parse (true, NONE, NONE, false) args
  in
    ({from = from, url = url, remote_only = remote_only}, rest)
  end

(* A .sig/.sml pair shares a logical name; a theory's name is unique. *)
fun from_theory_node plan theory =
  let
    val nodes = HolbuildBuildPlan.lookup plan theory
  in
    case (List.filter theory_node nodes, nodes) of
        (node :: _, _) => node
      | ([], node :: _) =>
          raise Error ("--from requires a theory target, not " ^ HolbuildBuildPlan.logical_name node)
      | ([], []) => raise Error ("--from " ^ theory ^ ": unknown build target: " ^ theory)
  end

fun resolve_from_theory tc project theory =
  let
    val {index, components} = Project.prepare_source_index "run.from" (Project.resolution_for_toolchain tc) project
    val target = hd (HolbuildSourceIndex.resolve_path_targets index [theory])
                 handle HolbuildSourceIndex.Error msg => raise Error ("--from " ^ theory ^ ": " ^ msg)
    val plan = timed_phase "run.from.plan"
                 (fn () => HolbuildBuildPlan.plan_targets components (#holdir tc) index [target])
                 handle HolbuildBuildPlan.Error msg => raise Error ("--from " ^ theory ^ ": " ^ msg)
                      | HolbuildBuildPlan.UnknownTarget unknown =>
                          raise Error ("--from " ^ theory ^ ": " ^ HolbuildBuildPlan.unknown_target_message unknown)
    val node = from_theory_node plan target
  in
    {index = index, components = components, plan = plan, node = node}
  end

fun from_theory_state tc project theory =
  let
    val {index, components, plan, node} = resolve_from_theory tc project theory
    val keys = Build.default_build_input_keys tc project index components plan
  in
    HolbuildBuildExec.run_from_state tc project plan keys node
  end

(* The state HOL starts from, the lines the run context runs first, and the
   modules it loads before [run].loads. *)
type run_start = {holstate : string, context_lines : string list, loads : string list}

fun checkpoint_start path loads =
  {holstate = path, context_lines = HolbuildBuildExec.child_policy_reset_lines, loads = loads}

(* Where run and repl start: an explicit --from theory, the theory inferred
   from the script files HOL is given, or the fallback state (check). *)
datatype run_from = FromTheory of string | FromScripts of string list | NoFrom

(* The arguments HOL loads as scripts. *)
fun script_args args =
  List.filter
    (fn arg => String.isSuffix ".sml" arg andalso
               (OS.FileSys.access (arg, [OS.FileSys.A_READ]) handle OS.SysErr _ => false))
    args

(* Of the root-package targets and their ancestors, pick the theory with
   the most ancestors. *)
fun infer_from_targets tc project {index, components} targets =
  let
    val root = root_package_name project
    fun root_source name =
      List.exists (fn (source : HolbuildSourceIndex.source) =>
                     #logical_name source = name andalso #package source = root)
                  index
    val targets =
      List.foldr (fn (name, kept) => if List.exists (fn k => k = name) kept then kept else name :: kept)
        [] (List.filter root_source targets)
  in
    if null targets then NONE
    else
      let
        val plan = timed_phase "run.infer.plan"
                     (fn () => HolbuildBuildPlan.plan_targets components (#holdir tc) index targets)
        val theories =
          List.filter (fn node => theory_node node andalso HolbuildBuildPlan.package node = root)
            (HolbuildBuildPlan.selected_nodes plan)
        fun ancestors node =
          length (List.filter theory_node (HolbuildBuildPlan.transitive_project_deps plan node))
        fun deeper (node, NONE) = SOME node
          | deeper (node, SOME best) = SOME (if ancestors node > ancestors best then node else best)
      in
        Option.map HolbuildBuildPlan.logical_name (List.foldl deeper NONE theories)
      end
  end

(* Infer targets from scripts using the same dependency analysis as builds. *)
fun infer_from_theory tc project scripts =
  let
    val _ = configure_analyser_for_toolchain tc
    val prepared = Project.prepare_source_index "run.infer" (Project.resolution_for_toolchain tc) project
    fun referenced script =
      let val {loads, holdep_mentions, ...} = HolbuildDependencies.extract script
      in loads @ holdep_mentions end
  in
    infer_from_targets tc project prepared (List.concat (map referenced scripts))
  end

(* A usable --from checkpoint takes precedence over [run].heap; without one,
   run starts from [run].heap when RUN_HEAP and it is configured, and from the
   base state otherwise. *)
fun run_start tc project run_heap from : run_start =
  let
    val (fallback, fallback_name) =
      case (run_heap, HolbuildProject.abs_run_heap project) of
          (true, SOME heap) => (heap, "[run].heap " ^ heap)
        | _ => (HolbuildToolchain.base_state tc, "the HOL base state")
    val fallback_start = {holstate = fallback, context_lines = [], loads = []}
    fun start label theory =
      let
        fun note text =
          if run_heap then HolbuildStatus.message_stderr ("holbuild: " ^ label ^ ": " ^ text ^ "\n")
          else ()
      in
        case from_theory_state tc project theory of
            HolbuildBuildExec.DepsLoadedState {path, load = SOME stem} =>
              (note ("starting from its deps_loaded checkpoint and loading " ^ OS.Path.file stem);
               checkpoint_start path [stem])
          | HolbuildBuildExec.DepsLoadedState {path, load = NONE} =>
              (note ("it is not built for its current source; starting from its deps_loaded " ^
                     "checkpoint, which has only its ancestors loaded");
               checkpoint_start path [])
          | HolbuildBuildExec.NoRunFromState reason =>
              (note (reason ^ "; starting from " ^ fallback_name); fallback_start)
      end
  in
    case from of
        NoFrom => fallback_start
      | FromTheory theory => start ("--from " ^ theory) theory
      | FromScripts scripts =>
          (* Nobody asked for a theory, so a script or project the analysis or
             checkpoint lookup cannot handle starts HOL as it would without
             inference. *)
          (case infer_from_theory tc project scripts of
               NONE => fallback_start
             | SOME theory => start ("--from " ^ theory ^ " (inferred from the scripts' dependencies)") theory)
          handle exn =>
            case Build.build_iteration_error_message exn of
                SOME msg =>
                  (HolbuildStatus.message_stderr
                     ("holbuild: could not infer --from from the scripts' dependencies: " ^ msg ^
                      "; starting from " ^ fallback_name ^ "\n");
                   fallback_start)
              | NONE => raise exn
  end

fun hol_run_argv tc holstate subcommand context user_args =
  HolbuildToolchain.hol_subcommand_argv tc subcommand @ ["--holstate", holstate, context] @ user_args

fun remote_from_targets tc project from =
  case from of
      NoFrom => []
    | FromTheory theory => [HolbuildBuildPlan.logical_name (#node (resolve_from_theory tc project theory))]
    | FromScripts scripts =>
        ((case infer_from_theory tc project scripts of
              NONE => []
            | SOME theory => [theory])
         handle exn =>
           case Build.build_iteration_error_message exn of
               SOME _ => []
             | NONE => raise exn)

(* With run_heap false, HOL starts from a valid deps_loaded checkpoint or the
   toolchain's base state even when [run].heap is configured. build_request
   builds the [run].loads targets (and on RemoteExec with run_heap true, any
   --from or inferred theory) in build_mode. *)
fun run_hol_status runner tc cli_jobs build_mode build_request run_heap from subcommand user_args =
  let
    val configured_project = timed_phase "project.discover" Project.load
    val run_loads = #run_loads configured_project
    val extra_targets =
      case (run_heap, build_mode) of
          (true, Build.RemoteExec _) =>
            List.filter (fn t => not (List.exists (fn l => l = t) run_loads))
              (remote_from_targets tc configured_project from)
        | _ => []
    val prebuild_targets = run_loads @ extra_targets
    val _ =
      if null prebuild_targets then ()
      else Build.prebuild build_mode tc cli_jobs (build_request prebuild_targets)
    val project =
      if null prebuild_targets then configured_project
      else timed_phase "run.project.rediscover" Project.load
    val {holstate, context_lines, loads} = run_start tc project run_heap from
    val packages = Project.resolved_packages (Project.resolution_for_toolchain tc) project
    fun invoke context =
      runner (hol_run_argv tc holstate subcommand context user_args)
  in
    HolbuildToolchain.with_run_context project packages context_lines loads invoke
  end

fun run_hol_with runner tc cli_jobs subcommand args =
  let
    val ({from, url, remote_only}, user_args) = split_run_options args
    val build_mode =
      case url of
          SOME url => Build.RemoteExec {url = url, remote_only = remote_only, detach = false, attach = NONE, priority = 0,
                          speculative_loading = NONE}
        | NONE =>
            if remote_only then raise Error "--remote-only needs --remote-exec URL"
            else Build.BuildTargets
    val run_from =
      case from of
          SOME theory => FromTheory theory
        | NONE =>
            (case script_args user_args of
                 [] => NoFrom
               | scripts => FromScripts scripts)
  in
    if HolbuildToolchain.success (run_hol_status runner tc cli_jobs build_mode (BuildOptions.prebuild_request {for_check = false}) true run_from subcommand user_args) then ()
    else raise Error ("hol " ^ subcommand ^ " failed")
  end

fun run_hol tc cli_jobs subcommand user_args =
  run_hol_with HolbuildToolchain.run_reserved tc cli_jobs subcommand user_args

fun repl_hol tc cli_jobs user_args =
  run_hol_with HolbuildToolchain.run_interactive tc cli_jobs "repl" user_args

fun parse_check_selector selector =
  case String.fields (fn c => c = #":") selector of
      [theory] =>
        if theory = "" then raise Error "check requires THEORY or THEORY:THEOREM"
        else {theory = theory, theorem = NONE}
    | [theory, theorem] =>
        if theory = "" orelse theorem = "" then
          raise Error "check requires THEORY or THEORY:THEOREM"
        else {theory = theory, theorem = SOME theorem}
    | _ => raise Error "check requires THEORY or THEORY:THEOREM"

(* The implicit HOL package's id as source-index nodes carry it, so that
   HOL's own sources can be told apart from the project's. *)
fun hol_package_id tc project =
  let
    val graph = HolbuildProjectGraph.resolve {project = project, resolution = Project.resolution_for_toolchain tc}
    val hol = HolbuildProjectGraph.hol graph
  in
    case List.find (fn package => HolbuildProjectGraph.package_id package = hol)
                   (HolbuildProjectGraph.packages graph) of
        SOME package => HolbuildSourceIndex.source_graph_package_id package
      | NONE => raise Error "dependency graph has no hol package"
  end

(* The theory names HOL itself does not declare: those of the root package
   and its dependency packages.  Axioms in these theories are findings. *)

fun project_theory_names hol index =
  let
    fun project_theory source =
      HolbuildNames.is_theory_source source andalso #package_id (#node source) <> hol
  in
    map (HolbuildBuildExec.theory_name_from_logical o #logical_name)
        (List.filter project_theory index)
  end

(* Calls that can forge a theorem or change the logical context while leaving
   no oracle tag or axiom in the exported theory: HOL kernel and theory-loading
   internals, and Poly/ML escapes that defeat type abstraction or run code a
   source scan can't see.  Calls that leave a tag (mk_thm, mk_oracle_thm) or an
   axiom (new_axiom) are reported from the loaded theory instead. *)
val kernel_bypass_names =
  ["disk_thm", "Tag.read_disk_tag", "mk_axiom_thm", "register_replayed_axiom",
   "upd_binding", "incorporate_types", "incorporate_consts", "link_parents",
   "TheoryReader", "RunCall", "unsafeCast", "PolyML.compiler", "PolyML.Compiler",
   "PolyML.use", "OS.Process.system", "Unix.execute"]

(* The kernel-bypass names a source text uses, as (line, name), in order. *)
fun kernel_bypass_uses text =
  let
    val code = HolbuildDependencies.blank_comments_and_strings text
    val n = size code
    fun boundary i = i < 0 orelse i >= n orelse not (HolbuildDependencies.is_word_char (String.sub (code, i)))
    fun name_at i name =
      i + size name <= n andalso String.sub (code, i) = String.sub (name, 0) andalso
      boundary (i - 1) andalso boundary (i + size name) andalso
      String.substring (code, i, size name) = name
    fun scan i line acc =
      if i >= n then rev acc
      else
        let
          val acc = List.foldl (fn (name, acc) => if name_at i name then (line, name) :: acc else acc)
                               acc kernel_bypass_names
          val line = if String.sub (code, i) = #"\n" then line + 1 else line
        in scan (i + 1) line acc end
  in
    scan 0 1 []
  end

(* For each of LOGICAL_NAMES, the kernel-bypass findings in the sources the
   theory is built from, outside HOL.  One plan covers them all; a theory's
   sources are its closure in that plan, in the order its own plan would give,
   and each source is read and scanned once. *)
fun kernel_bypass_findings tc hol components index logical_names =
  let
    val plan = HolbuildBuildPlan.plan_targets components (#holdir tc) index
                 (HolbuildBuildPlan.unique_strings logical_names)
    val scanned : (string, string list) Redblackmap.dict ref = ref (Redblackmap.mkDict String.compare)
    fun findings source =
      case Redblackmap.peek (!scanned, #source_path source) of
          SOME found => found
        | NONE =>
            let
              val found =
                map (fn (line, name) =>
                        #package source ^ ":" ^ #relative_path source ^ ":" ^ Int.toString line ^
                        ": kernel bypass: " ^ name)
                    (kernel_bypass_uses (HolbuildFileUtil.read_text (#source_path source)))
            in scanned := Redblackmap.insert (!scanned, #source_path source, found); found end
  in
    fn logical_name =>
      List.concat (map findings
        (List.filter (fn source => #package_id (#node source) <> hol)
           (map HolbuildBuildPlan.source_of
              (HolbuildBuildPlan.selected_closure plan (HolbuildBuildPlan.lookup plan logical_name)))))
  end

(* An SML script for `hol run` that loads the theory and prints the
   findings.  Theorems loaded from disk keep their oracles but not the axioms
   they depend on, so axioms are found by scanning the ancestry instead. *)
fun check_script {logical_name, theorem, project_theories, source_findings} =
  let
    val sml_string = HolbuildToolchain.sml_string
    val theory = HolbuildBuildExec.theory_name_from_logical logical_name
    val selected =
      case theorem of
          NONE => "NONE"
        | SOME name => "SOME " ^ sml_string name
  in
    String.concatWith "\n"
      [HolbuildToolchain.run_load_line logical_name,
       "local",
       "  val theory = " ^ sml_string theory,
       "  val selected : string option = " ^ selected,
       "  val project_theories = " ^ HolbuildToolchain.sml_list project_theories,
       "  val source_findings = " ^ HolbuildToolchain.sml_list source_findings,
       "  fun out s = (TextIO.output(TextIO.stdOut, s ^ \"\\n\"); TextIO.flushOut TextIO.stdOut)",
       "  fun fail s = (TextIO.output(TextIO.stdErr, \"holbuild: \" ^ s ^ \"\\n\");",
       "                TextIO.flushOut TextIO.stdErr; OS.Process.exit OS.Process.failure)",
       "  fun qualified thy name = thy ^ \"Theory.\" ^ name",
       "  fun by_name ((a, _), (b, _)) = String.compare(a, b)",
       "  val stored = Listsort.sort by_name (DB.thms theory)",
       "  val checked =",
       "    case selected of",
       "        NONE => stored",
       "      | SOME name =>",
       "          (case List.filter (fn (n, _) => n = name) stored of",
       "               [] => fail (\"theorem not found: \" ^ qualified theory name)",
       "             | found => found)",
       "  fun theorem_oracles (name, th) =",
       "    case List.filter (fn s => s <> \"DISK_THM\") (#1 (Tag.dest_tag (Thm.tag th))) of",
       "        [] => []",
       "      | oracles => [qualified theory name ^ \": \" ^ String.concatWith \", \" oracles]",
       "  fun theorem_hypotheses (name, th) =",
       "    if null (Thm.hyp th) then []",
       "    else [qualified theory name ^ \": undischarged hypotheses\"]",
       "  fun project_theory thy = List.exists (fn t => t = thy) project_theories",
       "  fun theory_axioms thy =",
       "    map (fn (name, _) => qualified thy name ^ \": axiom\")",
       "        (Listsort.sort by_name (DB.axioms thy))",
       "  val findings =",
       "    source_findings @",
       "    List.concat (map theorem_oracles checked) @",
       "    List.concat (map theorem_hypotheses checked) @",
       "    List.concat (map theory_axioms",
       "                   (List.filter project_theory (theory :: Theory.ancestry theory)))",
       "  fun count n noun = Int.toString n ^ \" \" ^ noun ^ (if n = 1 then \"\" else \"s\")",
       "  val subject =",
       "    case selected of NONE => theory ^ \"Theory\" | SOME name => qualified theory name",
       "in",
       "  val _ = List.app out findings",
       "  val _ =",
       "    if null findings then",
       "      out (subject ^ \": clean (\" ^ count (length checked) \"theorem\" ^ \")\")",
       "    else",
       "      (out (subject ^ \": \" ^ count (length findings) \"finding\");",
       "       HolbuildCheckFailed := true)",
       "end;",
       ""]
  end

(* An SML script for `hol run` that loads the theory and prints one line per
   axiom, definition and theorem stored in it and its ancestors.  The lines
   start with "fingerprint" to tell them from build and HOL messages, which
   share stdout. *)
fun fingerprint_script logical_names =
  let
    val logical_names = HolbuildBuildPlan.unique_strings logical_names
    val theories = map HolbuildBuildExec.theory_name_from_logical logical_names
  in
    String.concatWith "\n"
      (["local"] @ map HolbuildToolchain.run_load_line logical_names @
      ["  val theories = " ^ HolbuildToolchain.sml_list theories,
       "  fun oracles th =",
       "    case Listsort.sort String.compare",
       "           (List.filter (fn s => s <> \"DISK_THM\") (#1 (Tag.dest_tag (Thm.tag th)))) of",
       "        [] => \"-\"",
       "      | names => String.concatWith \",\" names",
       "  fun items thy (kind, stored) =",
       "    map (fn (name, th) =>",
       "            String.concatWith \"\\t\"",
       "              [\"fingerprint\", thy ^ \"Theory\", kind, name, HolbuildFingerprint.thm th,",
       "               oracles th] ^ \"\\n\")",
       "        (stored thy)",
       "  fun theory_items thy =",
       "    List.concat (map (items thy)",
       "      [(\"axiom\", DB.axioms), (\"definition\", DB.definitions), (\"theorem\", DB.theorems)])",
       "  val ancestry = Redblackset.listItems (Redblackset.addList",
       "    (Redblackset.empty String.compare,",
       "     List.concat (map (fn thy => thy :: Theory.ancestry thy) theories)))",
       "  val lines = List.concat (map theory_items ancestry)",
       "in",
       "  val _ = List.app (fn line => TextIO.output (TextIO.stdOut, line))",
       "                   (Listsort.sort String.compare lines)",
       "  val _ = TextIO.flushOut TextIO.stdOut",
       "end;",
       ""])
  end

(* Build once for all selectors, then inspect the restored artifacts. *)
fun with_check_targets tc cli_jobs build_mode theories inspect =
  let
    val project = timed_phase "project.discover" Project.load
    val {index, ...} = Project.prepare_source_index "check" (Project.resolution_for_toolchain tc) project
    val logical_names = map (#logical_name o HolbuildCliExecutionPlan.find_theory_source "check" index) theories
    val targets = HolbuildBuildPlan.unique_strings logical_names
    val _ = Build.prebuild build_mode tc cli_jobs (BuildOptions.prebuild_request {for_check = true} targets)
    val project = timed_phase "check.project.rediscover" Project.load
    val {index, components} = Project.prepare_source_index "check" (Project.resolution_for_toolchain tc) project
  in
    inspect {project = project, index = index, components = components,
             logical_names = logical_names}
  end

(* Fingerprinting needs HOL terms; ordinary checks only need stored metadata. *)
fun run_check_script tc cli_jobs build_mode theories make_script =
  with_check_targets tc cli_jobs build_mode theories
  (fn context as {project, index, components, logical_names} =>
  let
    val targets = HolbuildBuildPlan.unique_strings logical_names
    val from =
      case targets of
          [target] => FromTheory target
        | _ =>
            (* These targets were just built, so their plan needs no script-analysis fallback. *)
            (case infer_from_targets tc project {index = index, components = components} targets of
                 SOME target => FromTheory target
               | NONE => NoFrom)
    val script_path = HolbuildToolchain.invocation_sml_file project "holbuild-check"
    val _ = HolbuildFileUtil.write_text script_path
              (make_script context)
    fun cleanup () = OS.FileSys.remove script_path handle OS.SysErr _ => ()
    val status =
      (* A run heap may hold an older copy of the theory, which load would keep. *)
      run_hol_status HolbuildToolchain.run_reserved tc cli_jobs build_mode (BuildOptions.prebuild_request {for_check = true}) false from "run" [script_path]
      handle e => (cleanup (); raise e)
  in
    cleanup ();
    if HolbuildToolchain.success status then () else OS.Process.exit OS.Process.failure
  end)

type check_theorem = {oracles : string list, hypotheses : bool, axiom : bool}
type check_data = {parents : string list, stored : (string * check_theorem) list}

(* Read no terms: tags and the presence of hypotheses are in the export metadata. *)
fun read_check_data path theory : check_data =
  let
    open HolbuildBuildExec
    fun items sexp =
      let fun loop (SSymbol "nil") acc = rev acc
            | loop (SCons (a, b)) acc = loop b (a :: acc)
            | loop _ _ = raise BadTheoryData
      in loop sexp [] end
    fun tagged tag (SCons (SSymbol name, rest)) =
          if name = tag then rest else raise BadTheoryData
      | tagged _ _ = raise BadTheoryData
    fun string (SString s) =
          (case String.scan Substring.getc (Substring.full s) of
               SOME (value, rest) => if Substring.isEmpty rest then value else raise BadTheoryData
             | NONE => raise BadTheoryData)
      | string _ = raise BadTheoryData
    val (header, core) =
      case items (parse_sexp (HolbuildFileUtil.read_text path)) of
          [SSymbol "theory", header, core, _, _] => (header, core)
        | _ => raise BadTheoryData
    val parents =
      case header of
          SCons (name, parents) =>
            if string name <> theory then raise BadTheoryData
            else map (fn SCons (name, _) => string name | _ => raise BadTheoryData) (items parents)
        | _ => raise BadTheoryData
    val (tables, exports) =
      case tagged "core-data" core of
          SCons pair => pair
        | _ => raise BadTheoryData
    val strings =
      case items (tagged "tables" tables) of
          table :: _ => Vector.fromList (map string (items (tagged "string-table" table)))
        | _ => raise BadTheoryData
    val theorems =
      case items (tagged "exports" exports) of
          [_, _, theorems] => items theorems
        | _ => raise BadTheoryData
    fun theorem entry =
      case items entry of
          [SInteger name, SCons (_, tags), info, terms] =>
            let
              val name =
                case strict_nonnegative_int name of
                    SOME i => Vector.sub (strings, i)
                  | NONE => raise BadTheoryData
              val axiom =
                case items info of
                    SInteger class :: SInteger _ :: _ =>
                      if List.exists (fn c => c = class) ["0", "1", "2"] then class = "0"
                      else raise BadTheoryData
                  | _ => raise BadTheoryData
              val hypotheses =
                case items terms of [] => raise BadTheoryData | _ :: hyps => not (null hyps)
              val oracles = Redblackset.listItems (Redblackset.addList
                (Redblackset.empty String.compare, List.filter (fn s => s <> "DISK_THM") (map string (items tags))))
            in (name, {oracles = oracles, hypotheses = hypotheses, axiom = axiom}) end
        | _ => raise BadTheoryData
    (* DB.bindl replaces an earlier binding with the same exact name. *)
    val stored = List.foldl (fn (entry, acc) => Redblackmap.insert (acc, #1 entry, #2 entry))
                  (Redblackmap.mkDict String.compare) (map theorem theorems)
  in
    {parents = parents, stored = Redblackmap.listItems stored}
  end
  handle HolbuildBuildExec.BadTheoryData => raise Error ("malformed theory data: " ^ path)
       | Subscript => raise Error ("invalid string index in theory data: " ^ path)

fun check_stored_data tc cli_jobs build_mode selections {project, index, components, logical_names} =
  let
    val run_loads = #run_loads project
    val _ = if null run_loads then () else
      Build.prebuild build_mode tc cli_jobs (BuildOptions.prebuild_request {for_check = true} run_loads)
    val hol = hol_package_id tc project
    val bypass_findings = kernel_bypass_findings tc hol components index logical_names
    val sources = List.filter HolbuildNames.is_theory_source index
    val project_theories = Redblackset.addList
      (Redblackset.empty String.compare, project_theory_names hol index)
    val paths = List.foldl (fn (source, acc) =>
      Redblackmap.insert (acc, HolbuildBuildExec.theory_name_from_logical (#logical_name source),
        HolbuildBuildExec.one_with_suffix ".dat" (#theory_data (#artifacts source))))
      (Redblackmap.mkDict String.compare) sources
    val summaries : (string, check_data) Redblackmap.dict ref = ref (Redblackmap.mkDict String.compare)
    fun data thy =
      case Redblackmap.peek (!summaries, thy) of
          SOME summary => summary
        | NONE =>
            let
              val path = case Redblackmap.peek (paths, thy) of
                  SOME path => path | NONE => raise Error ("theory data not found: " ^ thy ^ "Theory")
              val summary = read_check_data path thy
            in summaries := Redblackmap.insert (!summaries, thy, summary); summary end
    fun qualified thy name = thy ^ "Theory." ^ name
    fun count n noun = Int.toString n ^ " " ^ noun ^ (if n = 1 then "" else "s")
    fun out s = (HolbuildBoundedOutput.text (TextIO.stdOut, s ^ "\n"); TextIO.flushOut TextIO.stdOut)
    fun check (logical_name, {theory = _, theorem}) =
      let
        val thy = HolbuildBuildExec.theory_name_from_logical logical_name
        val summary = data thy
        val checked = case theorem of
            NONE => #stored summary
          | SOME name =>
              (case List.filter (fn (n, _) => n = name) (#stored summary) of
                   [] => raise Error ("theorem not found: " ^ qualified thy name)
                 | found => found)
        (* Theory.Graph.ancestryl folds left, prepending before visiting parents. *)
        fun ancestors parents state = List.foldl (fn (parent, (seen, acc)) =>
          if not (Redblackset.member (project_theories, parent)) orelse
             Redblackset.member (seen, parent) then (seen, acc)
          else ancestors (#parents (data parent)) (Redblackset.add (seen, parent), parent :: acc)) state parents
        val (_, ancestry) = ancestors (#parents summary) (Redblackset.empty String.compare, [])
        val ancestry = if Redblackset.member (project_theories, thy) then thy :: ancestry else ancestry
        fun axioms ancestor = map (fn (name, _) => qualified ancestor name ^ ": axiom")
          (List.filter (fn (_, info) => #axiom info) (#stored (data ancestor)))
        val findings = bypass_findings logical_name @
          List.mapPartial (fn (name, info) => if null (#oracles info) then NONE
            else SOME (qualified thy name ^ ": " ^ String.concatWith ", " (#oracles info))) checked @
          List.mapPartial (fn (name, info) => if #hypotheses info
            then SOME (qualified thy name ^ ": undischarged hypotheses") else NONE) checked @
          List.concat (map axioms ancestry)
        val subject = case theorem of NONE => thy ^ "Theory" | SOME name => qualified thy name
      in
        List.app out findings;
        out (subject ^ ": " ^ (if null findings then "clean (" ^ count (length checked) "theorem" ^ ")"
                                else count (length findings) "finding"));
        not (null findings)
      end
    val failed = ListPair.mapEq check (logical_names, selections)
  in
    if List.exists (fn failure => failure) failed then OS.Process.exit OS.Process.failure else ()
  end

(* with_fingerprints also prints the fingerprint listing of the selected
   theories, in the same HOL session, before the exit status is decided. *)
fun check_selectors tc cli_jobs build_mode {with_fingerprints} selectors =
  let
    val selections = map parse_check_selector selectors
    fun make_script {project, index, components, logical_names} =
      let
        val hol = hol_package_id tc project
        val project_theories = project_theory_names hol index
        val bypass_findings = kernel_bypass_findings tc hol components index logical_names
        fun block (logical_name, {theory, theorem}) =
          check_script {logical_name = logical_name, theorem = theorem,
                        project_theories = project_theories,
                        source_findings = bypass_findings logical_name}
      in
        "local val HolbuildCheckFailed = ref false in\n" ^
        String.concat (ListPair.mapEq block (logical_names, selections)) ^
        (if with_fingerprints then fingerprint_script logical_names else "") ^
        "val _ = if !HolbuildCheckFailed then OS.Process.exit OS.Process.failure else ();\nend;\n"
      end
  in
    if with_fingerprints then
      run_check_script tc cli_jobs build_mode (map #theory selections) make_script
    else
      with_check_targets tc cli_jobs build_mode (map #theory selections)
        (check_stored_data tc cli_jobs build_mode selections)
  end

fun check_fingerprint tc cli_jobs build_mode selectors =
  let
    fun theory selector =
      case parse_check_selector selector of
          {theory, theorem = NONE} => theory
        | _ => raise Error "check --fingerprint takes a theory, not THEORY:THEOREM"
  in
    run_check_script tc cli_jobs build_mode (map theory selectors) (fingerprint_script o #logical_names)
  end

fun check_command tc cli_jobs args =
  let
    val ({url, remote_only}, args) = BuildOptions.split_remote_prebuild_flags "check" args
    val selectors =
      case args of
          "--fingerprint" :: rest => rest
        | "--with-fingerprints" :: rest => rest
        | _ => args
    val _ =
      case List.find (String.isPrefix "-") selectors of
          SOME flag => raise Error ("unknown check option: " ^ flag)
        | NONE => ()
    val build_mode =
      case url of
          SOME u => Build.RemoteExec {url = u, remote_only = remote_only, detach = false, attach = NONE, priority = 0,
                          speculative_loading = NONE}
        | NONE => Build.BuildTargets
  in
    case args of
        "--fingerprint" :: (theories as _ :: _) => check_fingerprint tc cli_jobs build_mode theories
      | [] => raise Error "usage: holbuild check THEORY[:THEOREM] [THEORY[:THEOREM] ...] | check --fingerprint THEORY [THEORY ...]"
      | ["--fingerprint"] => raise Error "check --fingerprint requires at least one theory"
      | "--with-fingerprints" :: (selectors as _ :: _) =>
          check_selectors tc cli_jobs build_mode {with_fingerprints = true} selectors
      | ["--with-fingerprints"] => raise Error "check --with-fingerprints requires at least one selector"
      | selectors => check_selectors tc cli_jobs build_mode {with_fingerprints = false} selectors
  end

fun reject_json command =
  if HolbuildStatus.json_mode () then
    raise Error ("--json does not support " ^ command ^ " yet")
  else ()

fun dispatch tc jobs args =
  case args of
      [] => Build.run tc jobs []
    | "execution-plan" :: rest => (reject_json "execution-plan"; HolbuildCliExecutionPlan.run Project.load tc rest)
    | "check" :: rest => (reject_json "check"; check_command tc jobs rest)
    | "build" :: rest => Build.run tc jobs rest
    | "clean" :: rest => (reject_json "clean"; clean_targets rest)
    | "heap" :: rest => (reject_json "heap"; build_heap tc jobs rest)
    | "executable" :: rest => (reject_json "executable"; build_executable tc jobs rest)
    | "run" :: rest => (reject_json "run"; run_hol tc jobs "run" rest)
    | "repl" :: rest => (reject_json "repl"; repl_hol tc jobs rest)
    | "export" :: rest => (reject_json "export"; export_archive tc jobs rest)
    | "action-spec" :: rest => (reject_json "action-spec"; Build.action_spec_command tc jobs rest)
    | "run-action" :: rest => (reject_json "run-action"; Build.run_action_command tc jobs rest)
    | cmd :: _ =>
        if known_command cmd then raise Error ("unknown command: " ^ cmd)
        else
          (* A first word that is no target may be a mistyped command. *)
          Build.run tc jobs args
          handle HolbuildBuildPlan.UnknownTarget (target, candidates) =>
            raise HolbuildBuildPlan.UnknownTarget
                    (target, if target = cmd then command_names @ candidates else candidates)

fun reject_holdir holdir =
  case holdir of
      SOME _ => raise Error "--holdir is no longer supported; declare dependencies.hol"
    | NONE => ()

fun project_hol_holdir kernel_variant jobs project =
  let val resolution = {kernel_variant = kernel_variant}
  in
    (ignore (HolbuildProjectGraph.resolve {project = project, resolution = resolution});
     case HolbuildProject.resolved_hol_dependency_with resolution project of
         SOME (HolbuildProject.Dependency {source = HolbuildProject.GitSource {git, rev}, ...}) =>
           HolbuildHolSharedCache.ensure_built_with_kernel jobs
             {git = git, rev = rev, kernel_variant = kernel_variant}
       | _ => raise Error "schema 2 project has no dependencies.hol")
  end

fun effective_toolchain_for kernel_variant holdir maxheap jobs =
  let
    val project = Project.load ()
    val _ = reject_holdir holdir
  in
    {holdir = project_hol_holdir kernel_variant jobs project, maxheap = maxheap,
     kernel_variant = kernel_variant}
  end

fun effective_toolchain holdir maxheap jobs =
  effective_toolchain_for HolbuildHolToolchainConfig.StandardKernel holdir maxheap jobs

fun tracing_toolchain holdir maxheap jobs =
  effective_toolchain_for HolbuildHolToolchainConfig.TracingKernel holdir maxheap jobs

fun context_toolchain_for kernel_variant holdir maxheap =
  let
    val _ = Project.load ()
    val _ = reject_holdir holdir
  in
    {holdir = "", maxheap = maxheap, kernel_variant = kernel_variant}
  end

fun parse_kernel_variant command args =
  case args of
      [] => HolbuildHolToolchainConfig.StandardKernel
    | ["--trknl"] => HolbuildHolToolchainConfig.TracingKernel
    | _ => raise Error ("usage: holbuild " ^ command ^ " [--trknl]")

fun buildhol holdir maxheap jobs args =
  let
    val kernel_variant = parse_kernel_variant "buildhol" args
    val project = Project.load ()
    val _ = reject_holdir holdir
    val holdir = project_hol_holdir kernel_variant jobs project
  in
    print (holdir ^ "\n")
  end

fun removed_legacy_proof_step_build_arg arg =
  arg = "--goalfrag" orelse arg = "--goalfrag-plan" orelse String.isPrefix "--goalfrag-plan=" arg

fun trace_steps_build_arg arg = arg = "--trace-steps" orelse arg = "--goalfrag-trace"

fun dispatch_with_options {holdir, source_dir, cache_dir, remote_cache, jobs, maxheap, prefetch_concurrency, json, verbosity} args =
  (HolbuildStatus.set_json_mode json;
   HolbuildStatus.set_verbosity verbosity;
   HolbuildStatus.set_retain_debug_artifacts false;
   Option.app HolbuildProject.set_source_dir source_dir;
   Option.app HolbuildCacheConfig.set_cache_root cache_dir;
   Option.app HolbuildRemoteCacheConfig.set_url remote_cache;
   Option.app HolbuildRemoteCacheConfig.set_prefetch_concurrency prefetch_concurrency;
   if args = ["--version"] then print ("holbuild " ^ HolbuildVersion.version ^ "\n")
   else if HolbuildHelp.is_global args then HolbuildHelp.show_global ()
   else if HolbuildHelp.handle_command args then () else
   (HolbuildHolSharedCache.restore_only := List.exists (fn arg => arg = "--remote-only") args;
   case args of
       (* Workers use this to check trust before a release's first action. *)
       ["sandbox-check"] => ignore (HolbuildActionSandbox.trusted_repositories ())
     | "gc" :: rest => (reject_json "gc"; HolbuildCliGc.run Project.load rest)
     | "cache" :: rest => (reject_json "cache"; HolbuildCliGc.cache rest)
     | "import" :: rest => (reject_json "import"; import_archive rest)
     | "buildhol" :: rest => buildhol holdir maxheap jobs rest
     | "exec-action" :: rest =>
         (reject_json "exec-action"; reject_holdir holdir;
          HolbuildCliExecAction.run Build.build_iteration_error_message maxheap jobs rest)
     | "goalfrag-plan" :: _ => raise Error "goalfrag-plan has been removed; use execution-plan THEORY:THEOREM"
     | "context" :: rest =>
         let val tc = context_toolchain_for (parse_kernel_variant "context" rest) holdir maxheap
         in reject_json "context"; context tc end
     | _ =>
         let
           val _ =
             case args of
                 "build" :: rest =>
                   (case List.find removed_legacy_proof_step_build_arg rest of
                        SOME "--goalfrag" => raise Error "--goalfrag has been removed; proof steps are enabled by default"
                      | SOME _ => raise Error "--goalfrag-plan has been removed; use execution-plan THEORY:THEOREM"
                      | NONE =>
                          if json andalso List.exists trace_steps_build_arg rest then
                            raise Error "--json does not support --trace-steps until structured proof-step trace events exist"
                          else ())
               | _ => ()
           val toolchain = if List.exists (fn arg => arg = "--trknl") args then tracing_toolchain
                           else effective_toolchain
         in dispatch (toolchain holdir maxheap jobs) jobs args end))

fun is_broken_pipe (IO.Io {cause = OS.SysErr (msg, _), ...}) = msg = "Broken pipe"
  | is_broken_pipe _ = false

fun install_signal_handlers () =
  let
    fun handler _ =
      (interrupted := true;
       HolbuildToolchain.cleanup_active_children ();
       HolbuildRemoteExec.cancel_followed ();
       err "interrupted")
    val _ = Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE handler)
    val _ = Signal.signal (Posix.Signal.term, Signal.SIG_HANDLE handler)
  in
    ()
  end

(* The process's own command line, without argv[0], or [] where /proc is
   unavailable. Each argument ends in a NUL, so the last field is empty. *)
fun process_arguments () =
  (case String.fields (fn c => c = #"\000")
          (HolbuildFileUtil.with_input "/proc/self/cmdline" TextIO.inputAll) of
       [] => []
     | _ :: args => (case rev args of "" :: rest => rev rest | _ => args))
  handle IO.Io _ => []

(* The Poly/ML runtime removes its own options (--maxheap, --gcthreads, -H,
   ...) and their values from the command line before CommandLine.arguments,
   so they set holbuild's own runtime and never reach HOL. The process's own
   arguments, readable where /proc exists, still hold them: those that
   CommandLine.arguments lacks and that start with "-", as every runtime
   option does, are such options. Others (an option's value; the program
   path, when a dynamic loader started holbuild) are skipped. *)
fun runtime_options args =
  let
    fun consumed [] _ = []
      | consumed (x :: xs) (y :: ys) = if x = y then consumed xs ys else missing x xs (y :: ys)
      | consumed (x :: xs) [] = missing x xs []
    and missing x xs ys = if String.isPrefix "-" x then x :: consumed xs ys else consumed xs ys
  in
    consumed (process_arguments ()) args
  end

(* --maxheap would cap holbuild's own heap, never HOL's, so it is always an
   error. Other runtime options may tune holbuild's own runtime on purpose,
   except with run and repl, whose extra arguments are meant for HOL. *)
fun reject_runtime_options options args =
  let
    val consumed = " is consumed by holbuild's Poly/ML runtime and does not reach child HOL processes"
  in
    case (List.find (String.isPrefix "--maxheap") options, options, args) of
        (SOME arg, _, _) => raise Error (arg ^ consumed ^ "; use --max-heap MB")
      | (NONE, arg :: _, command :: _) =>
          if command = "run" orelse command = "repl" then raise Error (arg ^ consumed) else ()
      | _ => ()
  end

fun main raw_args =
  (let
     val _ = HolbuildCommandSummary.initialize ()
     val _ = HolbuildOffline.initialize ()
     val _ = install_signal_handlers ()
     (* exec-action leaves through Posix.Process.exit, which skips this, so
        fleet workers, whose cache their cap sweep bounds, keep no journal. *)
     val _ = OS.Process.atExit HolbuildFSCacheBackend.flush_growth
     val _ = HolbuildStatus.set_json_mode (List.exists (fn s => s = "--json") raw_args)
     val runtime_options = runtime_options raw_args
     val _ =
       if raw_args = ["--version"] then
         (print ("holbuild " ^ HolbuildVersion.version ^ "\n"); HolbuildCommandSummary.exit_code := 0; OS.Process.exit OS.Process.success)
       else if HolbuildHelp.is_global raw_args
       then (HolbuildHelp.show_global (); HolbuildCommandSummary.exit_code := 0; OS.Process.exit OS.Process.success)
       else ()
     val ((cooperate_dir, machine_max_mem, child_charge), raw_args) = Options.parse_cooperation_options raw_args
     val (options, args) = Options.parse_global_options raw_args
     val _ =
       if HolbuildOffline.enabled () then
         (if Option.isSome (#remote_cache options) then
            raise Error "--offline conflicts with explicit --remote-cache" else ();
          if List.exists (fn arg => arg = "--remote-exec") args then
            raise Error "--offline conflicts with explicit --remote-exec" else ();
          if HolbuildHelp.has_flag args then () else case args of
              "exec-action" :: _ => HolbuildOffline.require_online "execute a remote action"
            | "action-spec" :: rest =>
                if List.exists (fn arg => arg = "--upload") rest then
                  HolbuildOffline.require_online "upload action specs" else ()
            | _ => ())
       else ()
     val _ = reject_runtime_options runtime_options args
   in
     configure_cooperation cooperate_dir machine_max_mem child_charge (#maxheap options);
     dispatch_with_options options args;
     HolbuildCommandSummary.exit_code := 0
   end)
  handle Thread.Interrupt => (interrupted := true; HolbuildToolchain.cleanup_active_children (); err "interrupted")
       | HolbuildOffline.Error msg => err msg
       | Error msg => err msg
       | HolbuildRemoteBuild.Error msg => err msg
       | HolbuildHelp.Error msg => err msg
       | HolbuildToolchain.Error msg => err msg
       | HolbuildProject.Error msg => err msg
       | HolbuildProjectGraph.Error msg => err msg
       | HolbuildGenerators.Error msg => err msg
       | HolbuildGenerators.ErrorWithDebugArtifacts (msg, artifacts) => err_with_debug_artifacts msg artifacts
       | HolbuildPackagePrepare.Error msg => err msg
       | HolbuildPackagePrepare.ErrorWithDebugArtifacts (msg, artifacts) => err_with_debug_artifacts msg artifacts
       | HolbuildPackageComponent.Error msg => err msg
       | HolbuildComponentProvider.Error msg => err msg
       | HolbuildSourceIndex.Error msg => err msg
       | HolbuildSourceIndex.ErrorWithDebugArtifacts (msg, artifacts) => err_with_debug_artifacts msg artifacts
       | HolbuildDependencies.Error msg => err msg
       | HolbuildBuildPlan.Error msg => err msg
       | HolbuildPlanRecord.Error msg => err msg
       | HolbuildBuildPlan.UnknownTarget unknown => err (HolbuildBuildPlan.unknown_target_message unknown)
       | HolbuildBuildExec.Error msg => err msg
       | HolbuildBuildExec.ErrorWithDebugArtifacts (msg, artifacts) => err_with_debug_artifacts msg artifacts
       | HolbuildHolSharedCache.Error msg => err msg
       | HolbuildProcessGroup.Error msg => err msg
       | HolbuildCache.Error msg => err msg
       | HolbuildCacheArchive.Error msg => err msg
       | HolbuildCacheTransfer.Error msg => err msg
       | HolbuildCacheConfig.Error msg => err msg
       | HolbuildRemoteCacheConfig.Error msg => err msg
       | HolbuildWatch.Error msg => err msg
       | e => if is_broken_pipe e then
                (HolbuildCommandSummary.exit_code := (if HolbuildStatus.json_mode () then 1 else 0);
                 OS.Process.exit (if HolbuildStatus.json_mode () then OS.Process.failure else OS.Process.success))
              else err (General.exnMessage e)

end

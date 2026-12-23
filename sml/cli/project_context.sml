structure HolbuildCliProjectContext =
struct

exception Error = HolbuildCliOptions.Error

val time = HolbuildToolchain.time_phase

fun detected_processors () =
  let
    fun count ins n =
      case TextIO.inputLine ins of
          NONE => n
        | SOME line =>
            if String.isPrefix "processor" line then count ins (n + 1)
            else count ins n
    val n = HolbuildFileUtil.with_input "/proc/cpuinfo" (fn ins => count ins 0)
  in
    if n > 0 then n else 2
  end
  handle _ => 2

fun default_jobs () = Int.max (1, detected_processors () div 2)

fun effective_jobs (project : HolbuildProject.t) cli_jobs =
  case cli_jobs of
      SOME jobs => jobs
    | NONE => Option.getOpt (#local_build_jobs project, default_jobs ())

fun load () =
  let
    val project = HolbuildProject.discover ()
    val _ = HolbuildRemoteCacheConfig.set_local_url (HolbuildProject.remote_cache_url project)
    val _ = HolbuildRemoteCacheConfig.set_local_curl_config (HolbuildProject.remote_cache_curl_config project)
    val _ = HolbuildRemoteCacheConfig.setup_client ()
  in
    project
  end
  handle HolbuildProject.Error msg => raise Error msg

fun reject_holdir holdir =
  case holdir of
      SOME _ => raise Error "--holdir is no longer supported; declare dependencies.hol"
    | NONE => ()

fun load_without_holdir holdir =
  let val project = load ()
  in reject_holdir holdir; project end

fun acquire_project_hol acquire kernel_variant dependency =
  case dependency of
      SOME (HolbuildProject.Dependency {source = HolbuildProject.GitSource {git, rev}, ...}) =>
        acquire {git = git, rev = rev, kernel_variant = kernel_variant}
    | _ => raise Error "schema 2 project has no dependencies.hol"

fun project_hol_holdir acquire kernel_variant project =
  let val resolution = {kernel_variant = kernel_variant}
  in
    ignore (HolbuildProjectGraph.resolve {project = project, resolution = resolution});
    acquire_project_hol acquire kernel_variant
      (HolbuildProject.resolved_hol_dependency_with resolution project)
  end

fun acquire_toolchain remote_only jobs =
  if remote_only then HolbuildHolSharedCache.require_ready_with_kernel
  else HolbuildHolSharedCache.ensure_built_with_kernel jobs

fun toolchain_using acquire kernel_variant maxheap : HolbuildToolchain.t =
  let
    val root = project_hol_holdir acquire kernel_variant (load ())
    val _ = HolbuildManifestUtil.forget_checkout_absence (HolbuildHolSharedCache.hol_source_manifest_for_holdir root)
  in
    {holdir = root, maxheap = maxheap, kernel_variant = kernel_variant}
  end

fun effective_toolchain acquire kernel_variant holdir maxheap =
  (reject_holdir holdir;
   toolchain_using acquire kernel_variant maxheap)

fun command_kernel args =
  if List.exists (fn arg => arg = "--trknl") args then HolbuildHolToolchainConfig.TracingKernel
  else HolbuildHolToolchainConfig.StandardKernel

fun toolchain_for_command holdir maxheap jobs args =
  let
    val remote_only = List.exists (fn arg => arg = "--remote-only") args
  in
    effective_toolchain (acquire_toolchain remote_only jobs) (command_kernel args) holdir maxheap
  end

fun call_toolchain kernel_variant holdir maxheap check_running : HolbuildToolchain.t =
  let
    fun project_root () =
      let
        val _ = HolbuildManifestUtil.track_checkout_reads ()
        val dependency = HolbuildProject.local_hol_dependency check_running
                           {kernel_variant = kernel_variant} (HolbuildProject.discover ())
      in
        acquire_project_hol (HolbuildHolSharedCache.require_call_runtime check_running)
          kernel_variant dependency
      end
    val root =
      case holdir of
          SOME path => #physical (HolbuildHolSharedCache.require_ready_holdir check_running path)
        | NONE => project_root ()
  in
    {holdir = root, maxheap = maxheap, kernel_variant = kernel_variant}
  end
  handle HolbuildProject.Error msg => raise Error msg
       | HolbuildHolSharedCache.Error msg => raise Error msg

fun parse_kernel_variant command args =
  case args of
      [] => HolbuildHolToolchainConfig.StandardKernel
    | ["--trknl"] => HolbuildHolToolchainConfig.TracingKernel
    | _ => raise Error ("usage: holbuild " ^ command ^ " [--trknl]")

fun context_kernel holdir args =
  let val kernel = parse_kernel_variant "context" args
  in ignore (load_without_holdir holdir); kernel end

fun context kernel_variant =
  let
    val _ = if HolbuildOffline.enabled ()
            then HolbuildToolchainProbeCache.disable_poly_version_writes () else ()
    val project = load ()
    val resolution = {kernel_variant = kernel_variant}
    val _ = HolbuildProjectGraph.resolve
              {project = project, resolution = resolution}
  in
    HolbuildProject.describe_with resolution project
  end

fun buildhol holdir jobs args =
  let
    val remote_only = ref false
    val restore_only = ref false
    val archive_id = ref false
    val archive = ref NONE
    val archive_out = ref NONE
    fun read_file name target =
      HolbuildCliOptions.read_operand (name ^ " requires FILE") (fn path => target := SOME path)
    fun parse () (name, value, _) =
      case (name, value) of
          ("--remote-only", NONE) => HolbuildCliOptions.set_flag remote_only
        | ("--restore-only", NONE) => HolbuildCliOptions.set_flag restore_only
        | ("--archive-id", NONE) => HolbuildCliOptions.set_flag archive_id
        | ("--archive", _) => read_file name archive
        | ("--archive-out", _) => read_file name archive_out
        | _ => HolbuildCliOptions.Keep ()
    val ((), flags) = HolbuildCliOptions.split_options parse () args
    val kernel = parse_kernel_variant "buildhol" flags
    val acquire =
      case (!archive_id, !restore_only, !remote_only, !archive, !archive_out) of
          (true, false, false, NONE, NONE) => HolbuildHolSharedCache.archive_id
        | (false, true, false, archive, NONE) => HolbuildHolSharedCache.restore_only_with_kernel archive
        | (false, false, remote_only, NONE, NONE) => acquire_toolchain remote_only jobs
        | (false, false, remote_only, NONE, SOME path) =>
            HolbuildHolSharedCache.write_archive path (acquire_toolchain remote_only jobs)
        | _ => raise Error ("use buildhol with [--remote-only] [--archive-out FILE], " ^
                            "--restore-only [--archive FILE] or --archive-id")
  in
    print (project_hol_holdir acquire kernel (load_without_holdir holdir) ^ "\n")
  end

fun reject_object_target target =
  if List.exists (fn suffix => String.isSuffix suffix target) [".uo", ".ui", ".dat", ".art"] then
    raise Error ("build targets are logical names, not object files: " ^ target)
  else ()

fun reject_object_targets targets = List.app reject_object_target targets

fun resolved_packages resolution project =
  HolbuildProjectGraph.packages
    (HolbuildProjectGraph.resolve {project = project, resolution = resolution})

fun project_has_default_targets resolution project =
  List.exists HolbuildSourceIndex.package_has_default_targets
    (resolved_packages resolution project)

fun default_build_targets resolution project index targets =
  if null targets then HolbuildSourceIndex.default_targets_with resolution index project
  else
    (reject_object_targets targets;
     HolbuildSourceIndex.expand_group_tokens index (HolbuildProject.project_package project)
       (HolbuildSourceIndex.resolve_path_targets index targets))

fun discovered resolution project index target =
  List.all (fn name => List.exists (fn source => #logical_name source = name) index)
    (default_build_targets resolution project index [target])
  handle Error _ => false | HolbuildSourceIndex.Error _ => false

fun build_target_plan resolution components holdir project index requested_targets targets =
  if null requested_targets andalso null targets andalso not (project_has_default_targets resolution project) then
    HolbuildBuildPlan.plan_targets components holdir index (HolbuildSourceIndex.root_package_targets index project)
  else
    HolbuildBuildPlan.plan_targets components holdir index targets

fun prepare_targets resolution components holdir project index requested =
  let
    val targets = time "targets.default" (fn () => default_build_targets resolution project index requested)
    val _ = reject_object_targets targets
    val plan = time "build.plan" (fn () => build_target_plan resolution components holdir project index requested targets)
  in
    {targets = targets, plan = plan}
  end

fun resolution_for_toolchain (tc : HolbuildToolchain.t) =
  {kernel_variant = #kernel_variant tc}

(* Source-index IDs distinguish the implicit HOL package from project dependencies. *)
fun hol_package_id tc project =
  let
    val graph = HolbuildProjectGraph.resolve {project = project, resolution = resolution_for_toolchain tc}
    val hol = HolbuildProjectGraph.hol graph
  in
    case List.find (fn package => HolbuildProjectGraph.package_id package = hol)
                   (HolbuildProjectGraph.packages graph) of
        SOME package => HolbuildSourceIndex.source_graph_package_id package
      | NONE => raise Error "dependency graph has no hol package"
  end

fun load_stems (index : HolbuildSourceIndex.t) name =
  let
    val sources = List.filter (fn source => #logical_name source = name) index
    val (signatures, implementations) =
      List.partition (fn source => #kind source = HolbuildSourceIndex.Sig) sources
    val implementation =
      case implementations of
          source :: _ => HolbuildBuildExecBase.source_load_stem source
        | [] => raise Error ("run load has no theory or structure: " ^ name)
    val interface =
      case signatures of
          companion :: _ => HolbuildBuildExecBase.source_load_stem companion
        | [] => implementation
  in
    {interface = interface, implementation = implementation}
  end

fun with_load_stems index names body =
  let
    val stems = map (load_stems index) names
    fun split {interface, implementation} = interface <> implementation
  in
    if List.exists split stems then
      let
        val dir = HolbuildTempPath.temporary "check-loads"
        fun place from to =
          (HolbuildBuildExecBase.link_or_copy_file from to; HolbuildBuildExecBase.place_root_object to)
        (* Meta.load opens both manifests at one stem. *)
        fun load_stem (pair as {interface, implementation}) =
          if split pair then
            let val stem = OS.Path.concat (dir, OS.Path.file implementation)
            in
              place (interface ^ ".ui") (stem ^ ".ui");
              place (implementation ^ ".uo") (stem ^ ".uo");
              stem
            end
          else implementation
        fun cleanup () = HolbuildBuildExecBase.remove_tree dir
      in
        (body (map load_stem stems) before cleanup ())
        handle e => (cleanup (); raise e)
      end
    else body (map #implementation stems)
  end

fun prepare_source_inventory {observe_dirs, record_generator_runs} phase_prefix resolution project =
  let
    val graph = time (phase_prefix ^ ".graph.resolve")
                  (fn () => HolbuildProjectGraph.resolve
                    {project = project, resolution = resolution})
    val {scans, dirs = prevalidated_dirs} = time (phase_prefix ^ ".policies.prevalidate")
                  (fn () => HolbuildSourceIndex.prevalidate_graph {observe_dirs = observe_dirs} graph)
    val preparation = time (phase_prefix ^ ".generators.prepare")
                        (fn () => HolbuildPackagePrepare.prepare record_generator_runs graph)
    val {discovery, dirs} = time (phase_prefix ^ ".inventory.construct")
                      (fn () => HolbuildSourceIndex.discover_prepared_with_inventories
                        {observe_dirs = observe_dirs} scans preparation)
  in
    {preparation = preparation, discovery = discovery, dirs = prevalidated_dirs @ dirs}
  end

fun prepare_source_index_with observations phase_prefix resolution project =
  let
    val {preparation, discovery, dirs} = prepare_source_inventory observations phase_prefix resolution project
    val components = time (phase_prefix ^ ".components.load")
                       (fn () => HolbuildComponentProvider.load
                         HolbuildComponentProvider.LiveProvider
                         {preparation = preparation, discovery = discovery})
  in
    {sources = {index = HolbuildComponentProvider.sources components, components = components},
     dirs = dirs}
  end

fun prepare_source_index phase_prefix resolution project =
  #sources (prepare_source_index_with
    {observe_dirs = false, record_generator_runs = ignore} phase_prefix resolution project)

(* A reset invalidates any source index prepared before taking the lock. *)
fun reset_extra_output_roots resolution project =
  time "extra_outputs.reset"
    (fn () => not (null (HolbuildBuildExecBase.reset_extra_output_roots project
                           (HolbuildProjectGraph.resolve {project = project, resolution = resolution}))))

(* Builds the theories writing files that planning reads, planning again after
   each round so dependencies and keys use the generated files, which other
   generators may read.  LAST has the input key each theory last ran under in
   this command, which is what its files were written from.  A generator is
   settled while that is its current key, and no theory reads a file of one
   that isn't.  VIEW has no components for a plan that already has the files.
   PLAN_KEYS gives the plan's input keys and KEYS_OF those of a part of it.
   BUILD and the caller get the nodes that ran last under their current keys:
   running one again could rewrite a file its readers are keyed on. *)
fun build_generated_input_owners project holdir {view, plan_keys, keys_of, build, replan} initial =
  let
    fun is_current last keys node =
      Binarymap.peek (last, HolbuildBuildPlan.key node) = SOME (HolbuildBuildPlan.input_key_for keys node)
    fun already_ran last plan keys =
      Binaryset.addList (Binaryset.empty String.compare,
        if Binarymap.numItems last = 0 then []
        else map HolbuildBuildPlan.key (List.filter (is_current last keys) (HolbuildBuildPlan.selected_nodes plan)))
    fun settle {last, rounds, replanned} planned =
      let val {components, index, plan} = view planned
      in
        if time "extra_outputs.undeclared"
             (fn () => HolbuildBuildExecBase.drop_undeclared_extra_outputs project plan) then
          settle {last = last, rounds = rounds, replanned = true} (replan ())
        else case components of
            NONE => (planned, already_ran last, replanned)
          | SOME components =>
              let
                val {generators, ...} = HolbuildBuildPlan.generators plan
                fun part nodes =
                  HolbuildBuildPlan.plan_targets components holdir index
                    (HolbuildBuildPlan.unique_strings (map HolbuildBuildPlan.logical_name nodes))
                (* The key of a blocked one can't be computed. *)
                val ran = map #node (List.filter (fn {node, blocked, ...} =>
                  not blocked andalso isSome (Binarymap.peek (last, HolbuildBuildPlan.key node))) generators)
                val is_settled =
                  if null ran then fn _ => false
                  else if length ran = length generators then is_current last (plan_keys planned)
                  else
                    let val keys = keys_of planned (part ran)
                    in fn node => List.exists (fn other => HolbuildBuildPlan.key other = HolbuildBuildPlan.key node) ran
                                  andalso is_current last keys node end
                val unsettled = List.filter (not o is_settled) (map #node generators)
              in
                if null unsettled then (planned, already_ran last, replanned)
                else if rounds >= 3 * length generators then
                  raise Error ("theories keep changing the files they read from each other: " ^
                               String.concatWith ", " (map HolbuildBuildPlan.logical_name unsettled))
                else
                  let
                    val round = part (HolbuildBuildPlan.next_generators plan generators unsettled)
                    val keys = keys_of planned round
                    val _ = build planned round keys (already_ran last round keys)
                    val last = List.foldl (fn (node, last) =>
                        Binarymap.insert (last, HolbuildBuildPlan.key node, HolbuildBuildPlan.input_key_for keys node))
                      last (HolbuildBuildPlan.selected_nodes round)
                  in settle {last = last, rounds = rounds + 1, replanned = true} (replan ()) end
              end
      end
  in settle {last = Binarymap.mkDict String.compare, rounds = 0, replanned = false} initial end

end

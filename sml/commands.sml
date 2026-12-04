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

fun reject_json command =
  if HolbuildStatus.json_mode () then
    raise Error ("--json does not support " ^ command ^ " yet")
  else ()

fun dispatch tc jobs args =
  case args of
      [] => Build.run tc jobs []
    | "execution-plan" :: rest => (reject_json "execution-plan"; HolbuildCliExecutionPlan.run Project.load tc rest)
    | "check" :: rest => (reject_json "check"; HolbuildCliCheck.run tc jobs rest)
    | "build" :: rest => Build.run tc jobs rest
    | "clean" :: rest => (reject_json "clean"; clean_targets rest)
    | "heap" :: rest => (reject_json "heap"; build_heap tc jobs rest)
    | "executable" :: rest => (reject_json "executable"; build_executable tc jobs rest)
    | "run" :: rest => (reject_json "run"; HolbuildCliSession.run tc jobs rest)
    | "repl" :: rest => (reject_json "repl"; HolbuildCliSession.repl tc jobs rest)
    | "export" :: rest => (reject_json "export"; HolbuildCliArchive.export tc jobs rest)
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
     | "import" :: rest => (reject_json "import"; HolbuildCliArchive.import rest)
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

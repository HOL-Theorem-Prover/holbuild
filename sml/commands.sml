structure HolbuildCommands =
struct

structure Options = HolbuildCliOptions
structure Build = HolbuildCliBuild
structure BuildOptions = HolbuildCliBuildOptions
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

fun reject_json command =
  if HolbuildStatus.json_mode () then
    raise Error ("--json does not support " ^ command ^ " yet")
  else ()

fun dispatch identity_context tc jobs args =
  case args of
      [] => Build.run ("build" :: identity_context) tc jobs []
    | "execution-plan" :: rest => (reject_json "execution-plan"; HolbuildCliExecutionPlan.run Project.load tc rest)
    | "check" :: rest => (reject_json "check"; HolbuildCliCheck.run tc jobs rest)
    | "build" :: rest => Build.run ("build" :: identity_context) tc jobs rest
    | "clean" :: rest => (reject_json "clean"; HolbuildCliArtifact.clean rest)
    | "heap" :: rest => (reject_json "heap"; HolbuildCliArtifact.build_image tc jobs "heap" rest)
    | "executable" :: rest => (reject_json "executable"; HolbuildCliArtifact.build_image tc jobs "executable" rest)
    | "run" :: rest => (reject_json "run"; HolbuildCliSession.run tc jobs rest)
    | "repl" :: rest => (reject_json "repl"; HolbuildCliSession.repl tc jobs rest)
    | "export" :: rest =>
        (reject_json "export"; HolbuildCliArchive.export ("export" :: identity_context) tc jobs rest)
    | "action-spec" :: rest => (reject_json "action-spec"; Build.action_spec_command tc jobs rest)
    | "run-action" :: rest => (reject_json "run-action"; Build.run_action_command tc jobs rest)
    | cmd :: _ =>
        if List.exists (fn name => name = cmd) command_names then raise Error ("unknown command: " ^ cmd)
        else
          (* A first word that is no target may be a mistyped command. *)
          Build.run ("build" :: identity_context) tc jobs args
          handle HolbuildBuildPlan.UnknownTarget (target, candidates) =>
            raise HolbuildBuildPlan.UnknownTarget
                    (target, if target = cmd then command_names @ candidates else candidates)

fun dispatch_with_options identity_context
    {holdir, source_dir, cache_dir, remote_cache, jobs, maxheap, prefetch_concurrency, json, verbosity} args =
  (HolbuildStatus.set_json_mode json;
   HolbuildStatus.set_verbosity verbosity;
   HolbuildStatus.set_retain_debug_artifacts false;
   Option.app HolbuildProject.set_source_dir source_dir;
   Option.app HolbuildCacheConfig.set_cache_root cache_dir;
   Option.app HolbuildRemoteCacheConfig.set_url remote_cache;
   Option.app HolbuildRemoteCacheConfig.set_prefetch_concurrency prefetch_concurrency;
   if HolbuildHelp.handle_global args orelse HolbuildHelp.handle_command args then () else
   (HolbuildHolSharedCache.restore_only := List.exists (fn arg => arg = "--remote-only") args;
   case args of
       (* Workers use this to check trust before a release's first action. *)
       ["sandbox-check"] => ignore (HolbuildActionSandbox.trusted_repositories ())
     | "gc" :: rest => (reject_json "gc"; HolbuildCliGc.run Project.load rest)
     | "cache" :: rest => (reject_json "cache"; HolbuildCliGc.cache rest)
     | "import" :: rest => (reject_json "import"; HolbuildCliArchive.import rest)
     | "buildhol" :: rest => Project.buildhol holdir jobs rest
     | "exec-action" :: rest =>
         (reject_json "exec-action"; Project.reject_holdir holdir;
          HolbuildCliExecAction.run Build.build_iteration_error_message maxheap jobs rest)
     | "goalfrag-plan" :: _ => raise Error "goalfrag-plan has been removed; use execution-plan THEORY:THEOREM"
     | "context" :: rest =>
         let val kernel = Project.context_kernel holdir rest
         in reject_json "context"; Project.context kernel end
     | "mcp" :: rest =>
         (reject_json "mcp";
          let
            (* A file in a git worktree outside the server's cwd belongs to
               that worktree's project, not the directory mcp serve started in. *)
            fun project_for_file file =
              case HolbuildProject.find_manifest_from (OS.Path.dir file) of
                  SOME manifest => HolbuildProject.parse manifest
                | NONE => Project.load ()
          in
          HolbuildMcpSupervisor.plan_hook :=
            (fn {file, theorem} =>
              SOME (HolbuildCliExecutionPlan.plan_for_file
                      (project_for_file file)
                      (Project.toolchain_for_command holdir maxheap jobs [])
                      {file = file, theorem = theorem})
              handle _ => NONE);
          HolbuildMcpSessionStart.theory_built_hook :=
            (fn (theory, file) =>
              let
                val target = if String.isSuffix "Theory" theory then theory else theory ^ "Theory"
                val project = project_for_file file
                val tc = Project.toolchain_for_command holdir maxheap jobs []
                val _ = HolbuildDependencies.configure_analyser_for_holdir (#holdir tc)
                val {index, components} =
                  Project.prepare_source_index "mcp.session_start"
                    (Project.resolution_for_toolchain tc) project
                val target_path = hd (HolbuildSourceIndex.resolve_path_targets index [target])
                val plan = HolbuildBuildPlan.plan_targets components (#holdir tc) index [target_path]
                fun target_node [] = raise Fail ("unknown theory target " ^ target)
                  | target_node nodes =
                      case List.find (HolbuildNames.is_theory_source o HolbuildBuildPlan.source_of) nodes of
                          SOME node => node
                        | NONE => (case nodes of node :: _ => node | [] => raise Fail ("unknown theory target " ^ target))
                val node = target_node (HolbuildBuildPlan.lookup plan target)
                val keys = Build.default_build_input_keys tc project index components plan
              in
                case HolbuildBuildExecLocalBuild.run_from_state tc project plan keys node of
                    HolbuildBuildExecLocalBuild.DepsLoadedState {load = SOME _, ...} => true
                  | _ =>
                      (* A bare or --skip-checkpoints build keeps no local
                         checkpoint, but its installed output still counts
                         only when it matches this source's build input key. *)
                      HolbuildBuildExecLocalBuild.built_for_current_source project plan keys node
              end
              handle _ => false)
          end;
          HolbuildCliMcp.run rest)
     | _ =>
         let
           val _ =
             case args of
                 "build" :: rest => BuildOptions.check_before_toolchain rest
               | _ => ()
         in
           dispatch identity_context (Project.toolchain_for_command holdir maxheap jobs args) jobs args
         end))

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

fun main raw_args =
  (let
     val _ = HolbuildCommandSummary.initialize ()
     val _ = HolbuildOffline.initialize ()
     val _ = install_signal_handlers ()
     (* exec-action leaves through Posix.Process.exit, which skips this, so
        fleet workers, whose cache their cap sweep bounds, keep no journal. *)
     val _ = OS.Process.atExit HolbuildFSCacheBackend.flush_growth
     val _ = HolbuildStatus.set_json_mode (List.exists (fn s => s = "--json") raw_args)
     val runtime_options = Options.runtime_options raw_args
     val _ =
       if HolbuildHelp.handle_global raw_args then
         (HolbuildCommandSummary.exit_code := 0; OS.Process.exit OS.Process.success)
       else ()
     val ((cooperate_dir, machine_max_mem, child_charge), raw_args, cooperation_args) =
       Options.parse_cooperation_options raw_args
     val (options, args, global_args) = Options.parse_global_options raw_args
     val identity_context =
       [Int.toString (length cooperation_args), Int.toString (length global_args)] @
       cooperation_args @ global_args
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
     val _ = Options.reject_runtime_options runtime_options args
   in
     Options.configure_cooperation cooperate_dir machine_max_mem child_charge (#maxheap options);
     dispatch_with_options identity_context options args;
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
       | HolbuildBuildExecBase.Error msg => err msg
       | HolbuildBuildExecBase.ErrorWithDebugArtifacts (msg, artifacts) => err_with_debug_artifacts msg artifacts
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

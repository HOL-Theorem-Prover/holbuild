structure HolbuildCommands =
struct

structure Options = HolbuildCliOptions
structure Build = HolbuildCliBuild
structure BuildOptions = HolbuildCliBuildOptions
structure Project = HolbuildCliProjectContext
exception Error = Options.Error

(* An interrupted build exits with status 1, whatever else stopped it, so
   that nobody builds locally what its user stopped; an interrupted
   run-theory exits with 3, retryable.  Set before anything else the
   interrupt does, since build threads may still fail after it. *)
val interrupted = ref false
val interrupted_status = ref 1

(* 75 is EX_TEMPFAIL, the exit status of a --remote-only build that stopped
   where a local build would go on (HolbuildHolSharedCache.local_build_needed);
   plan --json, which never builds its toolchain, exits with 3, retryable.
   Poly/ML's OS.Process.status is the exit code, but opaque. *)
val local_build_needed_status = ref 75

val machine_run = ref false
val planning = ref false

fun exit_error code (failure as {message, ...} : HolbuildStatus.failure) =
  (HolbuildCommandSummary.exit_code := code;
   if HolbuildStatus.json_mode () then HolbuildStatus.error failure
   else HolbuildStatus.message_stderr ("holbuild: " ^ message ^ "\n");
   OS.Process.exit (RunCall.unsafeCast code))

fun report_error failure =
  let val code = if !interrupted then !interrupted_status
                 else if !HolbuildHolSharedCache.local_build_needed then !local_build_needed_status else 1
  in exit_error code failure end

fun err_with_debug_artifacts msg artifacts = report_error (HolbuildStatus.inferred_failure msg artifacts)

fun err msg = err_with_debug_artifacts msg HolbuildStatus.no_debug_artifacts

fun plan_error msg =
  if !planning then HolbuildCliRunTheory.reject msg else err msg

val command_names = HolbuildNames.command_names

fun reject_json command =
  if HolbuildStatus.json_mode () then
    raise Error ("--json does not support " ^ command ^ " yet")
  else ()

fun dispatch identity_context toolchain jobs args =
  case args of
      [] => Build.run ("build" :: identity_context) toolchain jobs []
    | "execution-plan" :: rest => (reject_json "execution-plan"; HolbuildCliExecutionPlan.run Project.load (toolchain ()) rest)
    | "check" :: rest => HolbuildCliCheck.run (toolchain ()) jobs rest
    | "build" :: rest => Build.run ("build" :: identity_context) toolchain jobs rest
    | "clean" :: rest => (ignore (toolchain ()); reject_json "clean"; HolbuildCliArtifact.clean rest)
    | "heap" :: rest => (reject_json "heap"; HolbuildCliArtifact.build_image (toolchain ()) jobs "heap" rest)
    | "executable" :: rest => (reject_json "executable"; HolbuildCliArtifact.build_image (toolchain ()) jobs "executable" rest)
    | "run" :: rest => (reject_json "run"; HolbuildCliSession.run (toolchain ()) jobs rest)
    | "repl" :: rest => (reject_json "repl"; HolbuildCliSession.repl (toolchain ()) jobs rest)
    | "export" :: rest =>
        (reject_json "export"; HolbuildCliArchive.export ("export" :: identity_context) (toolchain ()) jobs rest)
    | "action-spec" :: rest => (reject_json "action-spec"; Build.action_spec_command (toolchain ()) jobs rest)
    | "run-action" :: rest => (reject_json "run-action"; Build.run_action_command (toolchain ()) jobs rest)
    | cmd :: _ =>
        if cmd <> "call" andalso List.exists (fn name => name = cmd) command_names then
          raise Error ("unknown command: " ^ cmd)
        else
          (* A first word that is no target may be a mistyped command. *)
          Build.run ("build" :: identity_context) toolchain jobs args
          handle HolbuildBuildPlan.UnknownTarget (target, candidates) =>
            raise HolbuildBuildPlan.UnknownTarget
                    (target, if target = cmd then command_names @ candidates else candidates)

fun machine_command ("plan" :: _) = true
  | machine_command ("run-theory" :: _) = true
  | machine_command ("run-script" :: _) = true
  | machine_command ("write-modules" :: _) = true
  | machine_command _ = false

fun dispatch_with_options identity_context call_record
    {holdir, source_dir, cache_dir, remote_cache, jobs, maxheap, prefetch_concurrency, json, verbosity} args =
  (HolbuildStatus.set_json_mode (json andalso not (machine_command args));
   HolbuildStatus.set_verbosity verbosity;
   HolbuildStatus.set_retain_debug_artifacts false;
   Option.app HolbuildProject.set_source_dir source_dir;
   Option.app HolbuildCacheConfig.set_cache_root cache_dir;
   Option.app (fn url => HolbuildRemoteCacheConfig.set_url url
                         handle HolbuildRemoteCacheConfig.Error msg => plan_error msg) remote_cache;
   Option.app HolbuildRemoteCacheConfig.set_prefetch_concurrency prefetch_concurrency;
   if HolbuildHelp.handle_global args orelse HolbuildHelp.handle_command args then () else
   (if (case args of "call" :: rest => HolbuildCliCall.selects rest | _ => false) then
      (reject_json "call"; HolbuildCliCall.run (isSome holdir) (Project.call_toolchain (Project.command_kernel args) holdir maxheap) call_record (tl args))
    else case args of
       (* Workers use this to check trust before a release's first action. *)
       ["sandbox-check"] => ignore (HolbuildActionSandbox.trusted_repositories ())
     | "plan" :: rest => Build.machine_plan_command json holdir maxheap jobs rest
     | "run-theory" :: rest => HolbuildCliRunTheory.run interrupted holdir maxheap jobs rest
     | "run-script" :: rest => HolbuildCliRunScript.run interrupted holdir maxheap jobs cache_dir rest
     | "write-modules" :: rest => HolbuildCliWriteModules.run interrupted holdir maxheap rest
     | "gc" :: rest => (reject_json "gc"; HolbuildCliGc.run Project.load rest)
     | "cache" :: rest => (reject_json "cache"; HolbuildCliGc.cache rest)
     | "import" :: rest => (reject_json "import"; HolbuildCliArchive.import rest)
     | "buildhol" :: rest => Project.buildhol holdir jobs rest
     | "exec-call" :: rest =>
         (reject_json "exec-call"; Project.reject_holdir holdir; HolbuildCliExecCall.run maxheap rest)
     | "exec-action" :: rest =>
         (reject_json "exec-action"; Project.reject_holdir holdir;
          HolbuildCliExecAction.run Build.build_iteration_error_message maxheap jobs rest)
     | "goalfrag-plan" :: _ => raise Error "goalfrag-plan has been removed; use execution-plan THEORY:THEOREM"
     | "context" :: rest =>
         let val kernel = Project.context_kernel holdir rest
         in reject_json "context"; Project.context kernel end
     | _ =>
         let
           val _ =
             case args of
                 "build" :: rest => BuildOptions.check_before_toolchain rest
               | _ => ()
         in
           dispatch identity_context (fn () => Project.toolchain_for_command holdir maxheap jobs args) jobs args
         end))

fun is_broken_pipe (IO.Io {cause = OS.SysErr (msg, _), ...}) = msg = "Broken pipe"
  | is_broken_pipe _ = false

fun exit_interrupted cancel =
  (interrupted := true;
   HolbuildToolchain.cleanup_active_children ();
   ((cancel () handle OS.SysErr (reason, _) => HolbuildBuildExecBase.warn ("could not cancel the remote batch: " ^ reason))
    handle IO.Io _ => ());
   (HolbuildBuildExecScheduling.warn_interrupted_remote_logs () handle IO.Io _ => ());
   (err "interrupted" handle IO.Io _ => OS.Process.exit (RunCall.unsafeCast (!interrupted_status))))

fun install_signal_handlers () =
  let
    fun handler _ = exit_interrupted HolbuildRemoteExec.cancel_followed
    val _ = Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE handler)
    val _ = Signal.signal (Posix.Signal.term, Signal.SIG_HANDLE handler)
  in
    ()
  end

fun may_select_call [] = false
  | may_select_call ("call" :: rest) = HolbuildCliCall.selects rest
  | may_select_call (_ :: rest) = may_select_call rest

fun main raw_args =
  (let
     val _ = HolbuildCommandSummary.initialize ()
     val destination = HolbuildCommandSummary.destination
     val override = !destination
     val defer_record = Option.isSome override andalso may_select_call raw_args
     val _ = if defer_record then destination := NONE else ()
     val _ = HolbuildOffline.initialize ()
     val _ = HolbuildGenerators.initialize ()
     val _ = OS.Process.atExit HolbuildBuildExecRemoteClient.discard_staged_run_outputs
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
     (* Select the command before reporting an invalid global option. *)
     val option_error = ref NONE
     fun report msg = if isSome (!option_error) then () else option_error := SOME msg
     val ((cooperate_dir, machine_max_mem, child_charge), raw_args, cooperation_args) =
       Options.parse_cooperation_options_report report raw_args
     val (options, args, global_args) = Options.parse_global_options_report report raw_args
     val _ = case args of "plan" :: _ => planning := true | _ => ()
     val _ = Option.app (fn msg => raise Error msg) (!option_error)
     val _ =
       case args of
           "cancel-batch" :: rest =>
             (Options.reject_runtime_options runtime_options args;
              if HolbuildHelp.handle_command args then ()
              else (reject_json "cancel-batch"; HolbuildCliCancelBatch.run rest);
              HolbuildCommandSummary.exit_code := 0;
              OS.Process.exit OS.Process.success)
         | _ => ()
     val _ =
       case args of
           "run-theory" :: _ => (interrupted_status := 3; machine_run := true)
         | "run-script" :: _ => (interrupted_status := 3; machine_run := true)
         | "write-modules" :: _ => (interrupted_status := 3; machine_run := true)
         | "plan" :: _ => local_build_needed_status := 3
         | _ => ()
     val call_record =
       case args of
           "call" :: rest => if HolbuildCliCall.selects rest then override else NONE
         | _ => (if defer_record then destination := override else (); NONE)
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
     dispatch_with_options identity_context call_record options args;
     HolbuildCommandSummary.exit_code := 0
   end)
  handle Thread.Interrupt => exit_interrupted (fn () => ())
       | HolbuildOffline.Error msg => err msg
       | HolbuildCliCancelBatch.RequestFailed msg =>
           exit_error 75 (HolbuildStatus.inferred_failure msg HolbuildStatus.no_debug_artifacts)
       | Error msg => if !machine_run then HolbuildCliRunTheory.reject msg else plan_error msg
       | HolbuildRemoteBuild.Error msg => err msg
       | HolbuildHelp.Error msg => err msg
       | HolbuildToolchain.Error msg => err msg
       | HolbuildProject.Error msg => plan_error msg
       | e as TOMLerror.ParseError problem =>
           if !planning then plan_error ("invalid TOML: " ^ TOMLerror.toString problem)
           else err (General.exnMessage e)
       | HolbuildProjectGraph.Error msg => plan_error msg
       | HolbuildGenerators.Error msg => err msg
       | HolbuildGenerators.Forbidden msg =>
           if !planning then HolbuildCliRunTheory.reject msg
           else exit_error 4 (HolbuildStatus.inferred_failure msg HolbuildStatus.no_debug_artifacts)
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
       | HolbuildBuildPlan.UnknownTarget unknown => plan_error (HolbuildBuildPlan.unknown_target_message unknown)
       | HolbuildBuildExecBase.Error msg => err msg
       | HolbuildBuildExecBase.BuildFailure failure => report_error failure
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

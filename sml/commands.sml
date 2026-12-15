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

fun err_with_debug_artifacts msg artifacts =
  let
    val code = if !interrupted then !interrupted_status
               else if !HolbuildHolSharedCache.local_build_needed then !local_build_needed_status else 1
  in
    HolbuildCommandSummary.exit_code := code;
    if HolbuildStatus.json_mode () then HolbuildStatus.error_with_debug_artifacts msg artifacts
    else HolbuildStatus.message_stderr ("holbuild: " ^ msg ^ "\n");
    OS.Process.exit (RunCall.unsafeCast code)
  end

fun err msg = err_with_debug_artifacts msg HolbuildStatus.no_debug_artifacts

val command_names = HolbuildNames.command_names

fun reject_json command =
  if HolbuildStatus.json_mode () then
    raise Error ("--json does not support " ^ command ^ " yet")
  else ()

fun dispatch identity_context toolchain jobs args =
  case args of
      [] => Build.run ("build" :: identity_context) toolchain jobs []
    | "execution-plan" :: rest => (reject_json "execution-plan"; HolbuildCliExecutionPlan.run Project.load (toolchain ()) rest)
    | "check" :: rest => (reject_json "check"; HolbuildCliCheck.run (toolchain ()) jobs rest)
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

fun dispatch_with_options reject identity_context call_record
    {holdir, source_dir, cache_dir, remote_cache, jobs, maxheap, prefetch_concurrency, json, verbosity} args =
  (HolbuildStatus.set_verbosity verbosity;
   HolbuildStatus.set_retain_debug_artifacts false;
   Option.app HolbuildProject.set_source_dir source_dir;
   Option.app HolbuildCacheConfig.set_cache_root cache_dir;
   (Option.app HolbuildRemoteCacheConfig.set_url remote_cache
    handle HolbuildRemoteCacheConfig.Error msg => reject msg);
   Option.app HolbuildRemoteCacheConfig.set_prefetch_concurrency prefetch_concurrency;
   if HolbuildHelp.handle_global args orelse HolbuildHelp.handle_command args then () else
   (HolbuildHolSharedCache.restore_only := List.exists (fn arg => arg = "--remote-only") args;
   case args of
       (* Workers use this to check trust before a release's first action. *)
       ["sandbox-check"] => ignore (HolbuildActionSandbox.trusted_repositories ())
     | "plan" :: rest => Build.machine_plan_command json holdir maxheap jobs rest
     | "run-theory" :: rest => HolbuildCliRunTheory.run interrupted holdir maxheap jobs rest
     | "gc" :: rest => (reject_json "gc"; HolbuildCliGc.run Project.load rest)
     | "cache" :: rest => (reject_json "cache"; HolbuildCliGc.cache rest)
     | "import" :: rest => (reject_json "import"; HolbuildCliArchive.import rest)
     | "buildhol" :: rest => Project.buildhol holdir jobs rest
     | "call" :: (rest as "--request" :: _) =>
         (reject_json "call"; HolbuildCliCall.run (Project.call_toolchain holdir maxheap) call_record rest)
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

fun may_select_call [] = false
  | may_select_call ("call" :: rest) = List.exists (fn arg => arg = "--request") rest
  | may_select_call (_ :: rest) = may_select_call rest

fun main raw_args =
  (let
     val _ = HolbuildCommandSummary.initialize ()
     val destination = HolbuildCommandSummary.destination
     val override = !destination
     val defer_record = Option.isSome override andalso may_select_call raw_args
     val _ = if defer_record then destination := NONE else ()
     val _ = HolbuildOffline.initialize ()
     val _ = install_signal_handlers ()
     (* exec-action leaves through Posix.Process.exit, which skips this, so
        fleet workers, whose cache their cap sweep bounds, keep no journal. *)
     val _ = OS.Process.atExit HolbuildFSCacheBackend.flush_growth
     val runtime_options = Options.runtime_options raw_args
     val _ =
       if HolbuildHelp.handle_global raw_args then
         (HolbuildCommandSummary.exit_code := 0; OS.Process.exit OS.Process.success)
       else ()
     val invalid = ref NONE
     fun remember_error msg = if isSome (!invalid) then () else invalid := SOME msg
     val ((cooperate_dir, machine_max_mem, child_charge), remaining, cooperation_groups) =
       Options.parse_cooperation_options remember_error raw_args
     val (options, args, global_groups) = Options.parse_global_options remember_error remaining
     val groups = cooperation_groups @ global_groups
     val missing = Options.missing_machine_operand groups args [raw_args, remaining]
     val command = case missing of SOME (_, command) => command
                                 | NONE => (case args of command :: _ => command | [] => "build")
     (* A flag-shaped path that consumed the next flag leaves that flag's operand
        first: a machine command after it still decides how the request fails. *)
     val command =
       if List.exists (fn name => name = command) HolbuildNames.command_names then command
       else
         case List.find Options.machine_command args of
             SOME machine => ((Options.check_machine_path_operands groups; command) handle Options.Error _ => machine)
           | NONE => command
     val _ = HolbuildStatus.set_json_mode
       (#json options andalso not (Options.machine_command command))
     val reject = if command = "run-theory" then HolbuildCliRunTheory.reject else err
     val _ = if command = "run-theory" then interrupted_status := 3 else ()
     val _ = if command = "plan" then local_build_needed_status := 3 else ()
     val _ = Option.app (fn (flag, name) => reject (flag ^ " requires a value before " ^ name)) missing
     val call_record =
       case args of
           "call" :: "--request" :: _ => override
         | _ => (if defer_record then destination := override else (); NONE)
     val _ = Option.app reject (!invalid)
     val _ =
       if Options.machine_command command then
         (Options.check_machine_path_operands groups
          handle Error msg => reject msg)
       else ()
     val cooperation_args = List.concat cooperation_groups
     val global_args = List.concat (List.filter (fn group => group <> ["--json"]) global_groups)
     val identity_context =
       [Int.toString (length cooperation_args), Int.toString (length global_args)] @
       cooperation_args @ global_args
     val _ =
       if HolbuildOffline.enabled () then
         (if Option.isSome (#remote_cache options) then
            reject "--offline conflicts with explicit --remote-cache" else ();
          if List.exists (fn arg => arg = "--remote-exec") args then
            reject "--offline conflicts with explicit --remote-exec" else ();
          if HolbuildHelp.has_flag args then () else case args of
              "exec-action" :: _ => HolbuildOffline.require_online "execute a remote action"
            | "action-spec" :: rest =>
                if List.exists (fn arg => arg = "--upload") rest then
                  HolbuildOffline.require_online "upload action specs" else ()
            | _ => ())
       else ()
     val _ =
       (Options.reject_runtime_options runtime_options args;
        Options.configure_cooperation cooperate_dir machine_max_mem child_charge (#maxheap options))
       handle Error msg => reject msg
   in
     dispatch_with_options reject identity_context call_record options args;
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

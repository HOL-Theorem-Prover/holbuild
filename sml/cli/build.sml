structure HolbuildCliBuild =
struct

structure Options = HolbuildCliOptions
structure BuildOptions = HolbuildCliBuildOptions
structure Project = HolbuildCliProjectContext
structure BP = HolbuildBuildPlan
structure GeneratedInputs = HolbuildGeneratedInputs
structure RunClient = HolbuildBuildExecRemoteClient
structure Handoff = HolbuildTheoryHandoff
structure Planner = HolbuildCliBuildPlanner
exception Error = Options.Error

val time = HolbuildToolchain.time_phase

(* What a planned build does: build its targets, or export their uncached
   theories for remote execution. *)
datatype theory_plan_transfer =
    PlanHere
  | WritePlan of string
  | ReadPlan of {path : string, target : string}

type machine_plan_mode =
  {transfer : theory_plan_transfer,
                checkpoint_targets : string list -> string list,
                check_only_targets : string list -> string list,
                run_targets : {staged : (HolbuildSourceIndex.t -> string list) option,
                               empty : HolbuildProject.t -> string -> unit} option,
                run : HolbuildProject.t -> HolbuildBuildExecProofSetup.build_options -> BP.t -> string ->
                      (string, string) Binarymap.dict ->
                      {entry_plan : BP.t option, generated : HolbuildCliMachinePlan.generated option} -> unit}

datatype build_mode =
    BuildTargets
  | ExportActionSpecs of {upload : bool}
  | RunAction of HolbuildCliRunAction.mode
  | UseRunPlan of (HolbuildProject.t ->
       {options : HolbuildBuildExecProofSetup.build_options, plan : BP.t, toolchain_key : string} option -> unit)
  | UsePlan of machine_plan_mode
  | RemoteExec of HolbuildRemoteBuild.request

fun remote_prebuild_mode url remote_only priority =
  RemoteExec {url = url, remote_only = remote_only, detach = false, attach = NONE, priority = priority,
              batch_deadline = BuildOptions.default_batch_deadline (),
              speculative_loading = NONE, probe = NONE, resubmit_args = "prebuild" :: CommandLine.arguments (),
              wait_for_heaps = false}


type execution =
  {tc : HolbuildToolchain.t, project : HolbuildProject.t, resolution : HolbuildProject.resolution,
   jobs : int, targets : string list, flags : BuildOptions.flags, prepared_or_watch : bool,
   effective : BuildOptions.plan_options, planner : Planner.t}

fun with_build_lock ({project, planner, ...} : execution) label f =
  HolbuildBuildExecCheckpointStorage.with_project_lock project label
    (fn () => (Planner.reset_outputs planner; f ()))

fun after_success ({tc, project, flags = {library_warnings, ...}, ...} : execution) plan =
  if library_warnings then HolbuildCliLibraryWarnings.run tc project plan else ()

fun describe_dry_run ({planner, tc, project, ...} : execution) () =
  let
    val result as {planned = {plan, toolchain_key, ...}, options, ...} =
      Planner.plan planner {defer_write = false}
    val _ = Planner.deny_unreachable planner result
  in
    time "dry_run.describe"
      (fn () => BP.describe (HolbuildBuildExecTheoryActions.build_config_lines_for_node options project)
                  (HolbuildRemoteBuild.action_toolchain_key tc toolchain_key) plan)
  end

fun execute_local ({tc, project, jobs, ...} : execution) options plan toolchain_key keys =
  let
    val prepare = RunClient.prepare_local_replay HolbuildCommandSummary.observe_local_action
      options tc project plan keys toolchain_key
  in
    time "build.execute" (fn () =>
      HolbuildBuildExecScheduling.build_checked NONE [] options tc project plan keys toolchain_key jobs prepare)
  end

fun execute (execution as {tc, project, ...} : execution) options plan toolchain_key =
  execute_local execution options plan toolchain_key
    (HolbuildRemoteBuild.build_input_keys tc project options plan toolchain_key)

fun execute_build (execution as {tc, project, targets, flags = {probes_may_follow, ...}, ...} : execution)
                  plan after_owners before_execute () =
  let
    val initial as {planned = {plan = original, ...}, ...} : Planner.result = plan false
    val ({planned = {plan = actual, toolchain_key, ...}, options, keys, record, checkout, ...} : Planner.result, _) =
      after_owners false (fn (options, plan, key) => execute execution options plan key) initial
      handle e => (HolbuildCommandSummary.observe_plan project original; raise e)
    val _ = HolbuildCommandSummary.observe_plan project actual
    val keys = keys ()
    val _ = before_execute (options, actual, keys)
    fun run () = execute_local execution options actual toolchain_key keys
  in
    (if not probes_may_follow then run ()
     else
       let val write =
         HolbuildResubmit.prepare_checkout project tc (CommandLine.arguments ()) targets record checkout
           options actual keys toolchain_key
       in HolbuildResubmit.on_local_failure actual write run; write () end);
    after_success execution actual
  end

fun local_build (execution as {planner, ...} : execution) () =
  let
    fun after_owners defer_write build_owners initial =
      let val (result, rebuilt) = Planner.after_owners planner {defer_write = defer_write} build_owners initial
      in Planner.deny_unreachable planner result; (result, rebuilt) end
  in
    execute_build execution (fn defer_write => Planner.plan planner {defer_write = defer_write})
      after_owners ignore ()
  end

fun export_action_specs ({tc, project, jobs, targets, planner, ...} : execution) upload () =
  let val {planned = {plan, toolchain_key, ...}, options, keys, ...} = Planner.plan planner {defer_write = false}
  in
    time "action_spec.export"
      (fn () => HolbuildBoundedOutput.print (#batch (RunClient.export_action_specs options tc project plan (keys ()) toolchain_key jobs
                         {upload = upload, keep_specs = true, local_resumable = false, forced = [], skip = [], defer = false,
                          publish = [], ledger = false, named_targets = not (null targets), submit = []})))
  end

fun planned_runs ({targets, planner, ...} : execution) () =
  if null targets then NONE
  else
    let val {planned = {plan, toolchain_key, ...}, options, ...} = Planner.plan planner {defer_write = false}
    in SOME {options = options, plan = plan, toolchain_key = toolchain_key} end

fun run_action (execution as {tc, project, jobs, ...} : execution) mode =
  case mode of
      HolbuildCliRunAction.Export request =>
        with_build_lock execution "run-action" (HolbuildCliRunAction.export tc project jobs (planned_runs execution) request)
    | HolbuildCliRunAction.Remote request =>
        if HolbuildCliRunAction.uses_coordinator_or_remote_cache request then
          HolbuildCliRunAction.remote tc project jobs (planned_runs execution) (with_build_lock execution "run-action") request
        else HolbuildCliRunAction.run_local tc project (planned_runs execution) (with_build_lock execution "run-action") request

fun read_handoff ({project, tc, resolution, planner, ...} : execution) handoff_options {path, target} =
  let
    val {preparation, discovery, ...} = Project.prepare_source_inventory
      {observe_dirs = false, record_generator_runs = ignore} "theory_handoff" resolution project
    val index = HolbuildSourceIndex.sources_of discovery
    val toolchain_key = time "toolchain.key" (fn () => HolbuildToolchain.toolchain_key tc)
    val (plan, timeouts) = time "theory_handoff.read" (fn () => Handoff.read path
      {project = project, preparation = preparation, index = index, holdir = #holdir tc,
       toolchain_key = toolchain_key, options = handoff_options, target = target})
    val _ = HolbuildDependencies.configure_analyser_for_holdir (#holdir tc)
  in
    Planner.adopt planner
      {index = index, targets = [target], entry_plan = NONE, plan = plan,
       toolchain_key = toolchain_key, components = NONE} timeouts
  end

fun finish_machine_plan ({project, planner, ...} : execution) finish_with
                        (result as {planned = {plan, ...}, ...} : Planner.result) =
  if not (HolbuildSourceIndex.takes_generated_inputs ()) then
    finish_with NONE (fn plan => GeneratedInputs.refuse_read {root = #root project, plan = plan}) result
  else
    let
      val found as {generators, ready, lacking} = GeneratedInputs.find plan
      fun finish_generated complete generators =
        finish_with (SOME {complete = complete, generators = generators})
          (fn part => GeneratedInputs.check {root = #root project, whole = plan, plan = part} found)
      val names = map BP.logical_name
    in
      (* Without generators, computing the keys reports the missing file. *)
      if null lacking orelse null generators then finish_generated true generators result
      else if null ready then
        raise Error ("extra inputs are missing, and no theory that writes files can run without them: " ^
                     String.concatWith ", " (names lacking))
      else finish_generated false ready
             (Planner.plan_targets planner (names (map #node ready)) (Planner.sources planner))
    end

fun machine_plan (execution as {tc, project, resolution, targets, planner,
                  effective = {proof_steps, ...}, flags = {proof_scope, tactic_timeout, tactic_timeout_set, ...}, ...} : execution)
                 ({transfer, run_targets, run, ...} : machine_plan_mode) =
  let
    val handoff_options =
      {proof_steps = proof_steps, proof_scope = proof_scope,
       tactic_timeout = if tactic_timeout_set then SOME tactic_timeout else NONE}
    fun write_handoff toolchain_key planned =
      case transfer of
          WritePlan path =>
            time "theory_handoff.write" (fn () =>
              Handoff.write path
                {project = project,
                 graph = HolbuildProjectGraph.resolve {project = project, resolution = resolution},
                 toolchain_key = toolchain_key, options = handoff_options, planned = planned})
        | _ => ()
    fun finish_with generated check ({planned = {index, plan, entry_plan, toolchain_key, ...},
                                      options, keys, ...} : Planner.result) =
      let
        val keys = keys ()
        val _ = check plan
        val _ = BP.remember_base_loaded plan (HolbuildBuildExecWorkerRun.known_base_loaded_modules tc)
        val _ = write_handoff toolchain_key
          (SOME {index = index, plan = plan, entry_plan = entry_plan, timeouts = #node_tactic_timeouts options})
      in fn () => run project options plan toolchain_key keys {entry_plan = entry_plan, generated = generated} end
    val finish = finish_machine_plan execution finish_with
    fun empty_plan empty =
      let
        val toolchain_key = time "toolchain.key" (fn () => HolbuildToolchain.toolchain_key tc)
        val _ = write_handoff toolchain_key NONE
      in fn () => empty project toolchain_key end
    fun plan_targets () =
      (Planner.reset_outputs planner;
       case transfer of
           ReadPlan request =>
             (finish_with NONE ignore (read_handoff execution handoff_options request)
              handle HolbuildSourceIndex.Error msg => raise Error msg
                   | HolbuildProject.Error msg => raise Error msg
                   | BP.Error msg => raise Error msg)
         | _ => finish (Planner.plan planner {defer_write = false}))
    fun prepare () =
      case run_targets of
          NONE => plan_targets ()
        | SOME {staged = NONE, empty} =>
            if null targets then empty_plan empty else plan_targets ()
        | SOME {staged = SOME select, empty} =>
            let
              val _ = Planner.reset_outputs planner
              val sources = Planner.sources planner
              val selected = BP.unique_strings (targets @ select (#index sources))
            in
              if null selected then empty_plan empty
              else finish (Planner.plan_targets planner selected sources)
            end
  in
    HolbuildProjectLock.with_machine_plan project prepare (fn complete => complete ())
    handle Handoff.Error msg => raise Error msg
  end

fun remote_build (execution as {tc, project, resolution, jobs, targets, prepared_or_watch, planner,
                  flags = {fail_fast, check_only, ...}, effective = {skip_checkpoints, ...}, ...} : execution) remote =
  let
    val pending_plan_write = ref (fn () => ())
    val last_plan_record = ref (NONE : HolbuildPlanRecord.t option)
    val last_checkout = ref (NONE : HolbuildResubmit.snapshot option)
    val plan_dropped = ref false
    val planning_ahead = ref false
    fun write_pending_plan () =
      let val write = !pending_plan_write
      in pending_plan_write := (fn () => ()); if !plan_dropped then () else write () end
    fun defer_write requested =
      {defer_write = requested andalso (HolbuildPlanRecord.mode () <> HolbuildPlanRecord.Check orelse !planning_ahead)}
    fun remember (result as {record, checkout, write_later, ...} : Planner.result) =
      (last_plan_record := record;
       last_checkout := checkout;
       Option.app (fn write => pending_plan_write := write) write_later;
       result)
    fun plan requested = remember (Planner.plan planner (defer_write requested))
    fun after_owners requested build_owners initial =
      let
        val (result, rebuilt) = Planner.after_owners planner (defer_write requested) build_owners initial
        val result = if rebuilt then remember result else result
      in
        (* A denied build still writes the newly planned record during remote cleanup. *)
        Planner.deny_unreachable planner result;
        (result, rebuilt)
      end
    fun remote_plan ({planned, options, keys, ...} : Planner.result) = (planned, options, keys)
    fun after_remote_owners requested build_owners (planned, options, keys) =
      let
        val (result, rebuilt) = after_owners requested build_owners
          {planned = planned, options = options, keys = keys, record = !last_plan_record,
           checkout = !last_checkout, write_later = NONE}
      in
        (remote_plan result, rebuilt)
      end
    fun build_theory_locally options toolchain_key logical =
      let val (options, plan) = Planner.plan_theory planner options logical
      in execute execution options plan toolchain_key end
  in
    HolbuildRemoteBuild.after_remote_build write_pending_plan (fn () =>
      HolbuildRemoteBuild.build
        {tc = tc, project = project, resolution = resolution, jobs = jobs, targets = targets,
         fail_fast = fail_fast, check_only = check_only, skip_checkpoints = skip_checkpoints,
         prepared_or_watch = prepared_or_watch,
         planning_ahead = planning_ahead, plan_dropped = plan_dropped, pending_plan_write = pending_plan_write,
         last_plan_record = last_plan_record, last_checkout = last_checkout,
         plan_build_with = remote_plan o plan, plan_after_source_owners = after_remote_owners,
         build_theory_locally = build_theory_locally, write_pending_plan = write_pending_plan,
         execute_build = execute_build execution plan after_owners, after_success = after_success execution} remote)
  end

fun run_once mode tc cli_jobs (prepared : Planner.prepared option)
    (flags as {dry_run, watch, repl_on_failure, retain_debug_artifacts, probes_may_follow, library_warnings, ...}, targets) =
  let
    val project =
      case prepared of
          SOME {project, ...} => project
        | NONE => time "project.discover" Project.load
    val resolution = Project.resolution_for_toolchain tc
    val trknl = HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc)
    val effective = BuildOptions.plan_options
      {trknl = trknl, restore_only = (case mode of RemoteExec {remote_only, ...} => remote_only | _ => false)} flags
    val _ = HolbuildStatus.set_retain_debug_artifacts retain_debug_artifacts
    val _ = HolbuildBuildExecBase.show_probe_handles := probes_may_follow
    val jobs = if repl_on_failure then 1 else Project.effective_jobs project cli_jobs
    val _ = HolbuildDependencies.set_analyser_jobs jobs
    val purpose =
      case mode of
          UsePlan {checkpoint_targets, check_only_targets, ...} =>
            Planner.MachinePlan {checkpoint_targets = checkpoint_targets, check_only_targets = check_only_targets}
        | _ => Planner.Build
    val planner = Planner.create {project = project, resolution = resolution, tc = tc, flags = flags,
                                  targets = targets, prepared = prepared, purpose = purpose, effective = effective}
    val execution = {tc = tc, project = project, resolution = resolution, jobs = jobs, targets = targets,
                     flags = flags, prepared_or_watch = Option.isSome prepared orelse watch,
                     effective = effective, planner = planner}
  in
    case mode of
        UsePlan request => machine_plan execution request
      | ExportActionSpecs {upload} => with_build_lock execution "action-spec" (export_action_specs execution upload)
      | UseRunPlan run => HolbuildProjectLock.with_machine_plan project (planned_runs execution) (run project)
      | RunAction mode => run_action execution mode
      | BuildTargets =>
          with_build_lock execution (if dry_run then "dry-run" else "build")
            (if dry_run then describe_dry_run execution else local_build execution)
      | RemoteExec remote =>
          (if library_warnings then HolbuildToolchain.require_startable tc else ();
           with_build_lock execution "build" (fn () => remote_build execution remote))
  end

fun validate kernel_variant flags =
  BuildOptions.validate
    {json = HolbuildStatus.json_mode (), trknl = HolbuildToolchain.kernel_variant_tracing kernel_variant,
     tool_cache = isSome (!HolbuildBuildExecBase.tool_cache_dir)} flags

fun run_validated mode (tc : HolbuildToolchain.t) cli_jobs prepared (parsed as (flags, _)) =
  (validate (#kernel_variant tc) flags; run_once mode tc cli_jobs prepared parsed)

fun prebuild mode tc cli_jobs parsed = run_validated mode tc cli_jobs NONE parsed

fun with_theory_plan transfer run {checkpoint_target, check_only} tc jobs parsed =
  run_validated (UsePlan {transfer = transfer, run = fn project => fn options => fn plan => fn key => fn keys => fn _ =>
                       run project options plan key keys, run_targets = NONE,
                     checkpoint_targets = fn targets => if checkpoint_target then targets else [],
                     check_only_targets = fn targets => if check_only then targets else []})
    tc jobs NONE parsed

(* The options of a full plan whose targets are the sources named ROOT_NAMES. *)
fun edit_options (flags as {proof_scope, tactic_timeout, tactic_timeout_set, check_only, ...}) (tc : HolbuildToolchain.t)
                 project plan root_names =
  let
    val {proof_steps, options, ...} = BuildOptions.plan_options
      {trknl = HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc), restore_only = false} flags
    val timeout = if tactic_timeout_set then tactic_timeout else Planner.default_tactic_timeout project
  in
    options
      {force_targets = root_names, checkpoint_targets = root_names,
       check_only_targets = if check_only then root_names else [],
       node_tactic_timeouts = if proof_steps then HolbuildTacticTimeoutPolicy.plan_timeouts proof_scope project plan timeout
                              else HolbuildTacticTimeoutPolicy.no_timeouts}
  end

fun machine_plan_command json holdir maxheap jobs args =
  let
    val _ = if json then () else raise Error "plan requires --json"
    val _ = if isSome maxheap then raise Error "plan does not accept --max-heap" else ()
    val (plan_out, args) = Options.split_value "--plan-out" "--plan-out requires FILE" SOME NONE args
    val (base_slice, args) = Options.split_value "--base-slice" "--base-slice requires FILE" SOME NONE args
    fun file flag = Options.split_value flag (flag ^ " requires FILE") SOME NONE
    val (load_index, args) = file "--load-index-out" args
    val (plan_deps, args) = file "--plan-deps-out" args
    val (base_delta, args) = file "--base-plan-deps-delta" args
    val (delta_out, args) = file "--plan-deps-delta-out" args
    val (base_load_index, args) = file "--base-load-index" args
    val (base_plan_deps, args) = file "--base-plan-deps" args
    val tables =
      case (base_load_index, base_plan_deps, delta_out) of
          (NONE, NONE, _) => NONE
        | (SOME load_index, SOME plan_deps, SOME _) =>
            SOME {load_index = load_index, plan_deps = plan_deps, delta = base_delta}
        | _ => raise Error "--base-load-index and --base-plan-deps go together, with --plan-deps-delta-out"
    val _ =
      case base_slice of
          SOME _ =>
            if isSome load_index orelse isSome plan_deps then
              raise Error "use --load-index-out and --plan-deps-out with a full plan"
            else if isSome base_delta andalso not (isSome delta_out) then
              raise Error "--base-plan-deps-delta requires --plan-deps-delta-out"
            else ()
        | NONE => if isSome base_delta orelse isSome delta_out orelse isSome tables then
                    raise Error "plan dependency deltas require --base-slice"
                  else ()
    val request = args
    val generated_inputs = ref false
    val args = Options.split_switches [("--generated-inputs", generated_inputs)] args
    val _ = if !generated_inputs then HolbuildSourceIndex.take_generated_inputs () else ()
    fun parse (contexts, loads, stages) (flag, _, _) =
      let fun read f = Options.read_operand (flag ^ " requires a value") f
      in
        case flag of
            "--context" => read (fn value => (value :: contexts, loads, stages))
          | "--load" => read (fn value => (contexts, value :: loads, stages))
          | "--stage" => read (fn value => (contexts, loads, value :: stages))
          | _ => Options.Keep (contexts, loads, stages)
      end
    val ((contexts, loads, stages), args) = Options.split_options parse ([], [], []) args
    val (flags, targets) = HolbuildCliMachinePlan.build_flags args
    val _ = List.app (fn target => if String.isPrefix "-" target then
               raise Error ("unknown plan option: " ^ target) else ()) targets
    val run_mode = not (null contexts andalso null loads andalso null stages)
    val _ = if run_mode andalso not (null targets) then
              raise Error "plan cannot combine positional targets with --context, --load or --stage"
            else ()
    val _ = if isSome base_slice andalso isSome plan_out then
              raise Error "plan cannot combine --base-slice with --plan-out"
            else ()
    (* The base tables don't tell which theories a run selects. *)
    val tables = if run_mode then NONE else tables
    val transfer = case plan_out of NONE => PlanHere | SOME path => WritePlan path
    val (options, _) = BuildOptions.split_flags flags
  in
    HolbuildMachineOutput.with_events 1 (fn emit =>
      case base_slice of
          SOME slice => emit (HolbuildCliMachinePlan.incremental
            {holdir = holdir, flags = flags, request = request, jobs = jobs, slice = slice, tables = tables,
             delta = Option.map (fn output => {base = base_delta, output = output}) delta_out,
             explicit_targets = not (null targets), options = edit_options options})
        | NONE =>
      let
        val tc = HolbuildCliMachinePlan.toolchain NONE holdir NONE flags
        val theories = RunClient.toolchain_theories (#holdir tc)
        fun write project key planned =
          emit (HolbuildCliMachinePlan.render jobs {load_index = load_index, plan_deps = plan_deps} request tc theories project key planned)
        fun empty project key = write project key NONE
        val selection =
          if run_mode then
            SOME (RunClient.run_selection "plan" (#holdir tc) (fn () => theories)
                    {contexts = rev contexts, loads = rev loads, stages = rev stages}
                  handle HolbuildBuildExecBase.Error msg => raise Error msg)
          else NONE
        val run_targets =
          Option.map (fn selected => {staged = RunClient.run_stage_targets selected, empty = empty}) selection
        fun validate_library_targets plan =
          let val is_theory = HolbuildNames.is_theory_source o BP.source_of
          in
            case if run_mode orelse null targets then []
                 else List.filter (not o is_theory) (BP.root_nodes plan) of
                [] => ()
              | libraries =>
                  let
                    val theories = List.filter is_theory (BP.selected_nodes plan)
                    val loaded = Binaryset.addList (Binaryset.empty String.compare,
                                   map BP.key (BP.selected_closure plan theories))
                    val unsupported = List.filter (fn node => not (Binaryset.member (loaded, BP.key node)))
                                        libraries
                  in
                    if null unsupported then ()
                    else raise Error ("plan only schedules theories. No planned theory loads: " ^
                                      String.concatWith ", " (map BP.logical_name unsupported))
                  end
          end
        val targets = case selection of SOME selected => RunClient.run_planning_targets selected | NONE => targets
        fun run project options plan key keys {entry_plan, generated} =
          (if getOpt (Option.map #complete generated, true) then
             (validate_library_targets plan;
              Option.app (RunClient.validate_run_selection plan) selection
              handle HolbuildBuildExecBase.Error msg => raise Error msg)
           else ();
           write project key
             (SOME {options = options, plan = plan, keys = keys, entry_plan = entry_plan, generated = generated}))
      in
        prebuild (UsePlan {transfer = transfer, checkpoint_targets = fn targets => targets,
                           check_only_targets = fn targets => targets, run_targets = run_targets, run = run})
          tc jobs (options, targets)
      end)
  end

fun action_spec_command tc cli_jobs args =
  let
    val upload = ref false
    val args = Options.split_switches [("--upload", upload), ("--remote-only", ref false)] args
    val parsed as ({dry_run, watch, repl_on_failure, ...}, _) =
      BuildOptions.split_flags (BuildOptions.split_action_operands args)
    val _ =
      if dry_run orelse watch orelse repl_on_failure then
        raise Error "action-spec does not run builds: remove --dry-run, --watch and --repl-on-failure"
      else ()
  in
    prebuild (ExportActionSpecs {upload = !upload}) tc cli_jobs parsed
  end

fun run_with_stages mode tc cli_jobs (request : RunClient.run_request) (flags, targets) =
  case RunClient.run_stage_targets (#selection request) of
      NONE => prebuild mode tc cli_jobs (flags, targets)
    | SOME select =>
        let
          val project = Project.load ()
          val {index, components} = Project.prepare_source_index "run-action" (Project.resolution_for_toolchain tc) project
          val targets = BP.unique_strings (targets @ select index)
        in
          run_validated mode tc cli_jobs (SOME {project = project, index = index, components = components}) (flags, targets)
        end

fun run_action_command tc cli_jobs args =
  let
    val (mode, parsed) = HolbuildCliRunAction.parse tc args
    val request =
      case mode of HolbuildCliRunAction.Export request => request
                 | HolbuildCliRunAction.Remote {request, ...} => request
  in
    run_with_stages (RunAction mode) tc cli_jobs request parsed
  end

fun build_iteration_error_message exn =
  case exn of
      Error msg => SOME msg
    | HolbuildRemoteBuild.Error msg => SOME msg
    | HolbuildProcessGroup.Error msg => SOME msg
    | HolbuildToolchain.Error msg => SOME msg
    | HolbuildProject.Error msg => SOME msg
    | HolbuildGenerators.Error msg => SOME msg
    | HolbuildGenerators.ErrorWithDebugArtifacts (msg, _) => SOME msg
    | HolbuildPackagePrepare.Error msg => SOME msg
    | HolbuildPackagePrepare.ErrorWithDebugArtifacts (msg, _) => SOME msg
    | HolbuildPackageComponent.Error msg => SOME msg
    | HolbuildComponentProvider.Error msg => SOME msg
    | HolbuildSourceIndex.Error msg => SOME msg
    | HolbuildSourceIndex.ErrorWithDebugArtifacts (msg, _) => SOME msg
    | HolbuildDependencies.Error msg => SOME msg
    | HolbuildBuildPlan.Error msg => SOME msg
    | HolbuildBuildPlan.UnknownTarget unknown => SOME (HolbuildBuildPlan.unknown_target_message unknown)
    | HolbuildBuildExecBase.Error msg => SOME msg
    | HolbuildBuildExecBase.BuildFailure {message, ...} => SOME message
    | HolbuildHolSharedCache.Error msg => SOME msg
    | HolbuildCache.Error msg => SOME msg
    | HolbuildCacheConfig.Error msg => SOME msg
    | HolbuildWatch.Error msg => SOME msg
    | _ => NONE

fun current_watch_state resolution previous_paths =
  let
    val project = time "watch.project.discover" Project.load
    val {index, components} = Project.prepare_source_index "watch" resolution project
    val watch_set = HolbuildWatch.watch_paths_with resolution project index
  in
    {prepared = SOME {project = project, index = index, components = components},
     watch_set = watch_set}
  end
  handle exn =>
    case (build_iteration_error_message exn, previous_paths) of
        (SOME msg, SOME watch_set) =>
          (HolbuildBuildExecBase.warn ("could not recompute watch set: " ^ msg);
           {prepared = NONE, watch_set = watch_set})
      | (SOME msg, NONE) => raise Error ("could not compute watch set: " ^ msg)
      | (NONE, _) => raise exn

fun build_watch tc cli_jobs (parsed as ({probes_may_follow, ...}, _)) =
  let
    val resolution = Project.resolution_for_toolchain tc
    (* Each build checks a check-only theory afresh. *)
    fun attempt prepared =
      (HolbuildBuildExecTheoryCache.forget_checked_verdicts ();
       if probes_may_follow then
         (HolbuildManifestUtil.track_checkout_reads ();
          run_once BuildTargets
            (Project.effective_toolchain (HolbuildHolSharedCache.ensure_built_with_kernel cli_jobs)
               (#kernel_variant tc) NONE (#maxheap tc))
            cli_jobs NONE parsed; ())
       else (run_once BuildTargets tc cli_jobs prepared parsed; ()))
      handle exn =>
        case build_iteration_error_message exn of
            SOME msg => HolbuildBuildExecBase.warn ("build failed: " ^ msg)
          | NONE => raise exn
    fun loop previous_paths =
      let
        val {prepared, watch_set = previous} = current_watch_state resolution previous_paths
        val before_build = HolbuildWatch.snapshot previous
        val _ = attempt prepared
        (* Recompute the watch set after the build so inputs created during the
           build are watched immediately, not only after the next change. *)
        val {prepared = _, watch_set} = current_watch_state resolution (SOME previous)
        val _ =
          if HolbuildWatch.snapshot watch_set <> before_build then
            HolbuildBuildExecBase.warn "project inputs changed during the build; rebuilding"
          else
            (HolbuildBuildExecBase.warn ("watching " ^ Int.toString (length (#paths watch_set)) ^
                   " project path(s); waiting for changes");
             HolbuildWatch.wait_for_change watch_set)
      in
        loop (SOME watch_set)
      end
  in
    loop NONE
  end

fun run identity_prefix toolchain cli_jobs args =
  let
    val _ = HolbuildDiagnosticLimits.validate ()
    val kernel_variant = Project.command_kernel args
    val (batch_priority, args) = BuildOptions.split_build_priority args
    val priority = Option.getOpt (batch_priority, 0)
    val (batch_deadline, args) = BuildOptions.split_batch_deadline args
    val (speculative_loading, args) = BuildOptions.split_speculative_loading args
    val (probe, args) = BuildOptions.split_probe args
    val resubmit_args = identity_prefix @ args
    val args = BuildOptions.split_action_operands args
    val ({url, remote_only, detach, attach}, args) = BuildOptions.split_remote_exec_flags args
    val wait_for_heaps = ref false
    val args = Options.split_switches [("--wait-for-heaps", wait_for_heaps)] args
    val parsed as (flags as {dry_run, watch, repl_on_failure, trace_steps, check_only, no_checkpoint_saves,
                             probes_may_follow, library_warnings, ...}, _) =
      BuildOptions.split_build_flags args
    val _ =
      if library_warnings andalso (dry_run orelse watch orelse detach orelse Option.isSome attach orelse check_only)
      then raise Error "--library-warnings requires a completed build; remove --dry-run, --watch, --detach, --attach or --check-only"
      else ()
    val _ = if probes_may_follow then
              (HolbuildResubmit.track_executable (); HolbuildHolSharedCache.track_poly_selection ();
               HolbuildManifestUtil.track_checkout_reads ()) else ()
    (* Automatic GC evicts and reindexes checkpoints, which a build under
       --no-checkpoint-saves leaves as they were. *)
    val gc_after = not dry_run andalso not no_checkpoint_saves
    val _ =
      if watch andalso HolbuildStatus.json_mode () then
        raise Error "--json does not support build --watch yet"
      else if watch andalso dry_run then
        raise Error "--watch does not support --dry-run"
      else if watch andalso repl_on_failure then
        raise Error "--watch does not support --repl-on-failure"
      else if Option.isSome batch_priority andalso not (Option.isSome url) then
        raise Error "--priority needs --remote-exec URL"
      else if Option.isSome batch_deadline andalso not (Option.isSome url) then
        raise Error "--batch-deadline needs --remote-exec URL"
      else if detach andalso Option.isSome batch_deadline then
        raise Error "--batch-deadline cannot be used with --detach"
      else if Option.isSome speculative_loading andalso not (Option.isSome url) then
        raise Error "--speculative-loading needs --remote-exec URL"
      else if dry_run andalso (detach orelse Option.isSome attach orelse !wait_for_heaps) then
        raise Error "--dry-run submits no batch: remove --detach, --attach or --wait-for-heaps"
      else if not (Option.isSome url) andalso not dry_run andalso
              (remote_only orelse detach orelse Option.isSome attach) then
        raise Error "--remote-only, --detach and --attach need --remote-exec URL"
      else if Option.isSome url andalso (watch orelse repl_on_failure) then
        raise Error "--remote-exec does not support --watch or --repl-on-failure"
      (* A check-only pass is recorded from the batch's report alone, which
         only a batch this build submits and follows is known to match. *)
      else if check_only andalso (detach orelse Option.isSome attach) then
        raise Error "--check-only takes its verdicts from the batch it submits: remove --detach or --attach"
      (* Whether a batch was submitted marked is known to the build that
         submitted it, not to one that attaches. *)
      else if probes_may_follow andalso Option.isSome attach then
        raise Error "--probes-may-follow marks the batch it submits: remove --attach"
      (* A detached build reports no log, so no handle. *)
      else if probes_may_follow andalso detach then
        raise Error "--probes-may-follow prints the handles from the batch it follows: remove --detach"
      else if detach andalso Option.isSome attach then
        raise Error "--detach and --attach exclude each other"
      else if !wait_for_heaps andalso not remote_only then
        raise Error "--wait-for-heaps needs --remote-only"
      (* An attached batch didn't submit the cached targets that report their heap key. *)
      else if !wait_for_heaps andalso (detach orelse Option.isSome attach) then
        raise Error "--wait-for-heaps confirms the heaps of the batch it submits: remove --detach or --attach"
      else ()
    val _ = validate kernel_variant flags
    val _ = if watch then HolbuildWatch.ensure_inotifywait () else ()
    val mode =
      case if dry_run then NONE else url of
          NONE => BuildTargets
        | SOME url =>
            let
              val deadline =
                case (detach, batch_deadline) of
                    (true, _) => NONE
                  | (false, SOME seconds) => SOME seconds
                  | (false, NONE) => BuildOptions.default_batch_deadline ()
              (* The project can name the remote cache. *)
              val _ = Project.load ()
              val _ = HolbuildRemoteBuild.require_remote_cache ()
            in
              RemoteExec {url = url, remote_only = remote_only, detach = detach, attach = attach,
                          priority = priority, batch_deadline = deadline, speculative_loading = speculative_loading,
                          probe = probe, resubmit_args = resubmit_args, wait_for_heaps = !wait_for_heaps}
            end
    val tc = toolchain ()
  in
    if watch then build_watch tc cli_jobs parsed
    else
      ((run_once mode tc cli_jobs NONE parsed;
        HolbuildBuildExecScheduling.print_probe_logs ())
       handle Thread.Interrupt => raise Thread.Interrupt
            | e => ((HolbuildBuildExecScheduling.print_probe_logs () handle Thread.Interrupt => raise Thread.Interrupt | _ => ());
                    raise e);
       if gc_after andalso not detach then HolbuildCliGc.automatic (SOME o Project.load) else ())
  end

(* Input keys a plain `holbuild build` uses for PLAN's nodes; they name the
   cache entries and checkpoints that build leaves behind. *)
fun default_build_input_keys tc project index components plan =
  let
    val entry_plan = Planner.explicit_entry_plan project index (Planner.plan_entries tc components index)
    val action_toolchain_key = HolbuildToolchain.action_toolchain_key tc HolbuildToolchain.toolchain_key
    val trknl = HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc)
    val node_tactic_timeouts =
      HolbuildTacticTimeoutPolicy.replace_timeouts
        (Planner.default_node_timeouts HolbuildTacticTimeoutPolicy.ProofRoot project index entry_plan plan)
        (HolbuildTacticTimeoutPolicy.theory_timeouts project index plan)
    val options = BuildOptions.execution_defaults
      {proof_steps = true, node_tactic_timeouts = node_tactic_timeouts, trknl = trknl}
  in
    HolbuildBuildPlan.input_keys (HolbuildBuildExecTheoryActions.build_config_lines_for_node options project)
      action_toolchain_key plan
  end

end

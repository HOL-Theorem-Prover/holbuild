structure HolbuildCliBuild =
struct

structure Options = HolbuildCliOptions
structure BuildOptions = HolbuildCliBuildOptions
structure Project = HolbuildCliProjectContext
structure BP = HolbuildBuildPlan
structure RunClient = HolbuildBuildExecRemoteClient
structure Handoff = HolbuildTheoryHandoff
exception Error = Options.Error

val time = HolbuildToolchain.time_phase

fun unreachable_scripts rooted_packages index plan =
  let
    val built_keys = Redblackset.addList (Redblackset.empty String.compare,
      map (BP.source_key o BP.source_of) (BP.selected_nodes plan))
    fun is_unreachable (source : HolbuildSourceIndex.source) =
      #kind source = HolbuildSourceIndex.TheoryScript andalso
      List.exists (fn package => package = #package source) rooted_packages andalso
      not (Redblackset.member (built_keys, BP.source_key source))
  in
    List.filter is_unreachable index
  end

fun report_unreachable deny (unreachable : HolbuildSourceIndex.source list) =
  if null unreachable then ()
  else
    let
      fun describe source = #package source ^ ":" ^ #relative_path source ^ " (" ^ #logical_name source ^ ")"
      val limit = 20
      val count = length unreachable
      val shown = if deny then unreachable else List.take (unreachable, Int.min (limit, count))
      val warn = HolbuildBuildExecBase.warn
    in
      warn (Int.toString count ^ " discoverable theory script(s) are not reachable from build.roots");
      List.app (fn source => warn ("  unreachable: " ^ describe source)) shown;
      if deny then raise Error "--deny-unreachable: build has unreachable theory scripts"
      else if count > limit then warn ("  ... " ^ Int.toString (count - limit) ^ " more")
      else ()
    end

(* What a planned build does: build its targets, or export their uncached
   theories for remote execution. *)
datatype theory_plan_transfer =
    PlanHere
  | WritePlan of string
  | ReadPlan of {path : string, target : string}

datatype build_mode =
    BuildTargets
  | ExportActionSpecs of {upload : bool}
  | RunAction of HolbuildCliRunAction.mode
  | UseRunPlan of (HolbuildProject.t ->
       {options : HolbuildBuildExecProofSetup.build_options, plan : BP.t, toolchain_key : string} option -> unit)
  | UsePlan of {transfer : theory_plan_transfer,
                checkpoint_targets : string list -> string list,
                check_only_targets : string list -> string list,
                run_targets : {staged : (HolbuildSourceIndex.t -> string list) option,
                               empty : HolbuildProject.t -> string -> unit} option,
                run : HolbuildProject.t -> HolbuildBuildExecProofSetup.build_options -> BP.t -> string ->
                      (string, string) Binarymap.dict ->
                      {entry_plan : BP.t option, generated : HolbuildCliMachinePlan.generated option} -> unit}
  | RemoteExec of HolbuildRemoteBuild.request

fun remote_prebuild_mode url remote_only priority =
  RemoteExec {url = url, remote_only = remote_only, detach = false, attach = NONE, priority = priority,
              batch_deadline = BuildOptions.default_batch_deadline (),
              speculative_loading = NONE, probe = NONE, resubmit_args = "prebuild" :: CommandLine.arguments (),
              wait_for_heaps = false}

fun default_tactic_timeout (project : HolbuildProject.t) = Option.getOpt (#build_tactic_timeout project, SOME 2.5)

fun default_node_timeouts proof_scope project index entry_plan plan =
  let
    val selected =
      HolbuildTacticTimeoutPolicy.combine_timeouts
        (HolbuildTacticTimeoutPolicy.plan_timeouts proof_scope project plan (default_tactic_timeout project))
        (HolbuildTacticTimeoutPolicy.entry_timeouts project index plan)
  in
    HolbuildTacticTimeoutPolicy.combine_timeouts selected
      (case entry_plan of
           NONE => HolbuildTacticTimeoutPolicy.no_timeouts
         | SOME explicit => HolbuildTacticTimeoutPolicy.entry_timeouts project index explicit)
  end

fun explicit_entry_plan project index make_plan =
  case map #2 (HolbuildTacticTimeoutPolicy.explicit_entries project index) of
      [] => NONE
    | entries => SOME (make_plan entries)

fun plan_entries (tc : HolbuildToolchain.t) components index entries =
  time "entry_timeout.plan"
    (fn () => HolbuildBuildPlan.plan_targets components (#holdir tc) index entries)

fun run_once mode tc cli_jobs prepared
    (flags as {dry_run, watch, force, use_cache, skip_checkpoints,
      no_checkpoint_saves, checkpoint_seconds, fail_fast, all_checkpoints,
      proof_steps, proof_scope, tactic_timeout, tactic_timeout_set,
      heavy_tactic_timeout, scan_failures, trace_steps, repl_on_failure, retain_debug_artifacts,
      reachability, library_warnings, emit_output_hashes, allow_cache_timeout_discrepancy,
      promote_preload, check_only, goal_differences, probes_may_follow, late_targets}, targets) =
  let
    val project =
      case prepared of
          SOME {project, index = _, components = _} => project
        | NONE => time "project.discover" Project.load
    val resolution = Project.resolution_for_toolchain tc
    (* A record is found by the targets asked for, without the late ones. *)
    val saves_plan_record = null late_targets andalso (case mode of UsePlan _ => false | _ => true)
    val trknl = HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc)
    val {skip_checkpoints, proof_steps, options = build_options} =
      BuildOptions.plan_options
        {trknl = trknl, restore_only = (case mode of RemoteExec {remote_only, ...} => remote_only | _ => false)} flags
    val _ = HolbuildStatus.set_retain_debug_artifacts retain_debug_artifacts
    val _ = HolbuildBuildExecBase.show_probe_handles := probes_may_follow
    val jobs = if repl_on_failure then 1 else Project.effective_jobs project cli_jobs
    val _ = HolbuildDependencies.set_analyser_jobs jobs
    val _ =
      if HolbuildStatus.json_mode () andalso dry_run then
        raise Error "--json does not support build --dry-run yet"
      else if HolbuildStatus.json_mode () andalso trace_steps then
        raise Error "--json does not support --trace-steps until structured proof-step trace events exist"
      else if dry_run andalso trace_steps then
        raise Error "--trace-steps requires build execution; remove --dry-run"
      else if dry_run andalso repl_on_failure then
        raise Error "--repl-on-failure requires build execution"
      else if HolbuildStatus.json_mode () andalso repl_on_failure then
        raise Error "--json does not support --repl-on-failure"
      else if skip_checkpoints andalso repl_on_failure then
        raise Error "--repl-on-failure requires checkpoints; remove --skip-checkpoints"
      else if no_checkpoint_saves andalso repl_on_failure then
        raise Error "--repl-on-failure starts from the checkpoints a failure saves; remove --no-checkpoint-saves"
      else if isSome scan_failures andalso (not proof_steps orelse repl_on_failure orelse trknl) then
        raise Error "--scan-failures requires standard-kernel proof steps without --repl-on-failure"
      else if isSome scan_failures andalso isSome (!HolbuildBuildExecBase.tool_cache_dir) then
        raise Error "--scan-failures cannot be combined with --tool-cache: a scan cannot write to a persistent tool cache"
      else if not proof_steps andalso tactic_timeout_set then
        raise Error "--tactic-timeout requires proof steps; remove --skip-proof-steps"
      else if not proof_steps andalso Option.isSome heavy_tactic_timeout then
        raise Error "--heavy-tactic-timeout requires proof steps; remove --skip-proof-steps"
      else if not proof_steps andalso proof_scope = HolbuildTacticTimeoutPolicy.ProofAll then
        raise Error "--proof-scope=all requires proof steps; remove --skip-proof-steps"
      else if not proof_steps andalso trace_steps then
        raise Error "--trace-steps requires proof steps; remove --skip-proof-steps"
      else if not proof_steps andalso repl_on_failure then
        raise Error "--repl-on-failure requires proof steps; remove --skip-proof-steps"
      else if probes_may_follow andalso trknl then
        raise Error "--probes-may-follow needs the standard kernel, not the tracing one"
      else if probes_may_follow andalso not proof_steps then
        raise Error "--probes-may-follow requires proof steps; remove --skip-proof-steps"
      else if probes_may_follow andalso no_checkpoint_saves then
        raise Error "--probes-may-follow saves the states it reports; remove --no-checkpoint-saves"
      else if check_only andalso emit_output_hashes then
        raise Error "--check-only writes no outputs to hash; remove --emit-output-hashes"
      else if check_only andalso trknl then
        raise Error "--check-only writes no proof traces; remove --trknl"
      else if check_only andalso repl_on_failure then
        raise Error "--check-only saves no checkpoints for a REPL to start from; remove --repl-on-failure"
      else ()
    val _ =
      if proof_scope = HolbuildTacticTimeoutPolicy.ProofAll andalso
         (force <> HolbuildBuildExecProofSetup.ForceAll orelse use_cache) then
        HolbuildBuildExecBase.warn "proof-scope=all only checks actions that execute; up-to-date and cache-restored actions are not checked; use --force=full --no-cache for a full audit"
      else ()
    fun resolve_node_timeouts index entry_plan plan =
      let
        (* CLI overrides still validate manifest timeout entries. *)
        val node_local = HolbuildTacticTimeoutPolicy.theory_timeouts project index plan
      in
        if not proof_steps then HolbuildTacticTimeoutPolicy.no_timeouts
        else if tactic_timeout_set then
          HolbuildTacticTimeoutPolicy.plan_timeouts proof_scope project plan tactic_timeout
        else HolbuildTacticTimeoutPolicy.replace_timeouts
               (default_node_timeouts proof_scope project index entry_plan plan) node_local
      end
    fun build_options_with_timeouts already_ran force_targets checkpoint_targets check_only_targets node_tactic_timeouts =
      build_options {force_targets = force_targets, already_ran = already_ran, checkpoint_targets = checkpoint_targets,
                     check_only_targets = check_only_targets, node_tactic_timeouts = node_tactic_timeouts}
    fun build_options_for already_ran index entry_plan plan targets checkpoints check_only_targets =
      build_options_with_timeouts already_ran targets checkpoints check_only_targets
        (resolve_node_timeouts index entry_plan plan)
    val prepared_stale = ref false
    fun reset_extra_output_roots () =
      if Project.reset_extra_output_roots resolution project then prepared_stale := true else ()
    fun with_build_lock label f =
      HolbuildBuildExecCheckpointStorage.with_project_lock project label
        (fn () => (reset_extra_output_roots (); f ()))
    fun prepared_sources () =
      case (prepared, !prepared_stale) of
          (SOME {index, components, ...}, false) => {index = index, components = components}
        | _ => Project.prepare_source_index "build" resolution project
    fun entry_plan index make_plan =
      if proof_steps then explicit_entry_plan project index make_plan else NONE
    fun prepare_plan targets {index, components} =
      let
        val late = List.filter (Project.discovered resolution project index) late_targets
        val {targets, plan} =
          Project.prepare_targets resolution components (#holdir tc) project index (targets @ late)
          handle error as HolbuildSourceIndex.Error msg =>
            (case mode of UsePlan _ => raise Error msg | _ => raise error)
        val entry_plan = entry_plan index (plan_entries tc components index)
        val toolchain_key = time "toolchain.key" (fn () => HolbuildToolchain.toolchain_key tc)
      in
        {index = index, targets = targets, entry_plan = entry_plan, plan = plan,
         toolchain_key = toolchain_key, components = SOME components}
      end
    fun checkpoint_targets_for index targets =
      if null targets then HolbuildSourceIndex.root_package_targets index project else targets
    (* Under --check-only, the targets no other target depends on: the
       others are built in full, as what those load. *)
    fun check_only_targets_for index plan targets =
      if not check_only then []
      else
        let
          val targets = checkpoint_targets_for index targets
          val named = Binaryset.addList (Binaryset.empty String.compare, targets)
          fun selected node = Binaryset.member (named, BP.logical_name node)
          val deps = List.concat (map (BP.direct_project_deps plan)
                                      (List.filter selected (BP.selected_nodes plan)))
          val needed =
            Binaryset.addList (Binaryset.empty String.compare, map BP.logical_name (BP.selected_closure plan deps))
        in
          List.filter (fn target => not (Binaryset.member (needed, target))) targets
        end
    (* Generated extra inputs may be missing until their owners build. *)
    fun with_plan_options timeouts (planned as {index, targets, entry_plan, plan, toolchain_key, ...} : HolbuildRemoteBuild.planned) =
      let
        val _ =
          case mode of
              UsePlan _ =>
                if !HolbuildSourceIndex.generated_inputs then ()
                else
                  (case BP.generated_source_owners plan of
                       [] =>
                         Option.app (fn node =>
                           raise Error ("machine plan cannot key theory-generated extra inputs for " ^ BP.logical_name node))
                           (BP.generated_extra_input_consumer plan)
                     | names => raise Error ("machine plan cannot include theories that generate SML sources: " ^
                                             String.concatWith ", " names))
            | _ => ()
        val checkpoints = checkpoint_targets_for index targets
        val checkpoints =
          case mode of UsePlan {checkpoint_targets, ...} => checkpoint_targets checkpoints | _ => checkpoints
        val checked = check_only_targets_for index plan targets
        val checked =
          case mode of UsePlan {check_only_targets, ...} => check_only_targets checked | _ => checked
        val options =
          time "build.options"
            (fn () => build_options_with_timeouts (Binaryset.empty String.compare) targets checkpoints checked
                        (timeouts index entry_plan plan))
        val known = ref NONE
        fun keys () =
          case !known of
              SOME keys => keys
            | NONE => let val keys = HolbuildRemoteBuild.build_input_keys tc project options plan toolchain_key
                        in known := SOME keys; keys end
      in
        (planned, options, keys)
      end
    val with_options = with_plan_options resolve_node_timeouts
    fun check_reachability deny packages ({index, plan, ...} : HolbuildRemoteBuild.planned) =
      let
        val rooted_packages = map HolbuildProject.package_name
          (List.filter HolbuildSourceIndex.package_has_default_targets packages)
      in
        if null rooted_packages then ()
        else report_unreachable deny (unreachable_scripts rooted_packages index plan)
      end
    fun with_unreachable_warning (planned as (prepared, _, _)) =
      (if reachability = BuildOptions.WarnUnreachable andalso null targets then
         check_reachability false (Project.resolved_packages resolution project) prepared
       else ();
       planned)
    fun deny_unreachable (prepared, _, _) =
      if reachability = BuildOptions.DenyUnreachable andalso null targets then
        check_reachability true [HolbuildProject.project_package project] prepared
      else ()
    fun after_success plan =
      if library_warnings then HolbuildCliLibraryWarnings.run tc project plan else ()
    fun stale_input_owner ({plan, toolchain_key, ...} : HolbuildRemoteBuild.planned, options, keys) =
      let
        val owners = HolbuildBuildPlan.generated_input_owner_nodes plan
        fun outputs_exist owner =
          List.all (fn declaration => OS.FileSys.access (HolbuildBuildPlan.extra_output_path owner declaration, []))
            (#extra_outputs (HolbuildBuildPlan.dependencies plan owner))
      in
        case List.find (not o outputs_exist) owners of
            SOME owner => SOME owner
          | NONE =>
              List.find (not o HolbuildBuildExecLocalBuild.node_is_up_to_date options project plan (keys ()) toolchain_key)
                owners
      end
    val pending_plan_write = ref (fn () => ())
    val last_plan_record = ref (NONE : HolbuildPlanRecord.t option)
    val last_checkout = ref (NONE : HolbuildResubmit.snapshot option)
    val plan_dropped = ref false
    val planning_ahead = ref false
    fun write_pending_plan () =
      let val write = !pending_plan_write
      in pending_plan_write := (fn () => ()); if !plan_dropped then () else write () end
    fun plan_with_record defer_write after_owners =
      let
        val start_ns = Time.toNanoseconds (Time.now ())
        (* A generator that runs while planning can rewrite a file planning
           already read, so such a plan is neither restored nor recorded. *)
        val generator_runs = ref 0
        fun record_generator_runs runs = generator_runs := !generator_runs + runs
        fun generator_ran () = !generator_runs > 0
        val record_mode = HolbuildPlanRecord.mode ()
        val _ = last_plan_record := NONE
        val graph = time "build.graph.resolve"
                      (fn () => HolbuildProjectGraph.resolve {project = project, resolution = resolution})
        val record_dir = HolbuildPlanRecord.record_dir project
        val fingerprint = HolbuildPlanRecord.fingerprint
                            {project = project, graph = graph, holdir = #holdir tc,
                             kernel_variant = #kernel_variant tc, targets = targets}
        fun say text = if HolbuildStatus.verbose_mode () then HolbuildStatus.message_stderr ("holbuild: plan: " ^ text ^ "\n") else ()
        val attempt =
          case (record_mode, HolbuildManifestUtil.checkout_reads ()) of
              (HolbuildPlanRecord.Off, _) => HolbuildPlanRecord.Fallback "plan record is off"
            | (_, HolbuildManifestUtil.ConflictingRead path) =>
                HolbuildPlanRecord.Fallback ("read different versions of " ^ path)
            | _ =>
              if after_owners then HolbuildPlanRecord.Fallback "theories that write files planning reads ran"
              else time "plan.record" (fn () =>
                     HolbuildPlanRecord.restore
                       {dir = record_dir, graph = graph, tc = tc, fingerprint = fingerprint, start_ns = start_ns,
                        record_generator_runs = record_generator_runs,
                        targets_of = if null targets then NONE
                                     else SOME (fn index =>
                                                  let val expanded = Project.default_build_targets resolution project index targets
                                                  in Project.reject_object_targets expanded handle Error msg => raise HolbuildSourceIndex.Error msg;
                                                     expanded
                                                  end)})
        fun context {members, dirs, stamps, index, targets, toolchain_key} : HolbuildPlanRecord.context =
          {fingerprint = fingerprint, start_ns = start_ns,
           toolchain = {hol = HolbuildToolchain.hol tc, state = HolbuildToolchain.base_state tc, key = toolchain_key},
           action_toolchain_key = HolbuildRemoteBuild.action_toolchain_key tc toolchain_key,
           graph = graph, members = members, dirs = dirs, stamps = stamps, index = index, targets = targets}
        fun write runs context prior plan keys =
          let
            val (built, written) =
              time "plan.record.build" (fn () => HolbuildPlanRecord.writer record_dir context prior plan keys)
            fun write_now () =
              case time "plan.record.write" written of
                  HolbuildPlanRecord.Written => ()
                | HolbuildPlanRecord.NotWritten reason => say ("plan record not written: " ^ reason)
          in
            case HolbuildManifestUtil.checkout_reads () of
                HolbuildManifestUtil.ConflictingRead path => say ("plan record not written: read different versions of " ^ path)
              | _ =>
                  if runs <> !generator_runs then say "plan record not written: a generator ran"
                  else
                    (last_plan_record := built;
                     if record_mode = HolbuildPlanRecord.Off then ()
                     else if defer_write andalso (record_mode <> HolbuildPlanRecord.Check orelse !planning_ahead)
                     then pending_plan_write := write_now
                     else write_now ())
          end
        fun full {reason, record} =
          let
            val _ = say ("full (" ^ reason ^ ")")
            val members = if record then HolbuildPlanRecord.member_kinds graph else []
            fun prepare () =
              let
                val {sources, dirs} = Project.prepare_source_index_with
                  {observe_dirs = record, record_generator_runs = record_generator_runs} "build" resolution project
                val planned = with_options (prepare_plan targets sources)
              in
                (planned, dirs)
              end
            val initial = prepare ()
            val ((planned as ({index, targets, plan, toolchain_key, ...}, _, keys), dirs), members, plan_runs) =
              if probes_may_follow andalso generator_ran () then
                let
                  val runs = !generator_runs
                  val members = if record then HolbuildPlanRecord.member_kinds graph else []
                in (prepare (), members, runs) end
              else (initial, members, 0)
            fun record_plan () =
              case stale_input_owner planned of
                  SOME owner =>
                    say ("plan record not written: " ^ HolbuildBuildPlan.logical_name owner ^
                         " writes files planning reads and is not up to date")
              | NONE =>
                  write plan_runs (context {members = members,
                                  dirs = HolbuildPlanRecord.watched_dirs graph dirs,
                                  stamps = Binarymap.mkDict String.compare, index = index,
                                  targets = targets, toolchain_key = toolchain_key})
                    NONE plan (keys ())
            val _ = if record then record_plan () else ()
          in
            planned
          end
        fun restored {index, targets, plan, toolchain_key, changed, reresolved, sliced, record, stamps, rehashed} =
          let
            val entry_plan =
              entry_plan index (fn entries =>
                if List.all (fn target => List.exists (fn node => HolbuildBuildPlan.logical_name node = target)
                                                     (HolbuildBuildPlan.selected_nodes plan)) entries
                then plan
                else raise HolbuildPlanRecord.Fall "a root with its own tactic timeout is not selected")
            val planned =
              with_options {index = index, targets = targets, entry_plan = entry_plan, plan = plan,
                            toolchain_key = toolchain_key, components = NONE}
            val keys = #3 planned ()
            val _ =
              case stale_input_owner planned of
                  SOME owner =>
                    raise HolbuildPlanRecord.Fall (HolbuildBuildPlan.logical_name owner ^
                                                   " writes files planning reads and is not up to date")
                | NONE => ()
            val _ = if generator_ran () then raise HolbuildPlanRecord.Fall "a generator ran" else ()
            val changed_keys = HolbuildPlanRecord.changed_keys record index plan keys
            val _ = say ("from record (" ^ Int.toString rehashed ^ " files rehashed, " ^
                         Int.toString changed_keys ^ " keys changed" ^
                         (if reresolved then ", dependencies re-resolved" else "") ^
                         (if sliced then ", sliced from other targets' plan)" else ")"))
            val _ =
              if not saves_plan_record then ()
              else if changed orelse changed_keys > 0 orelse sliced then
                write 0 (context {members = #members record,
                                dirs = map (fn {path, entries, ...} =>
                                              (path, Binarymap.peek(stamps, path), entries)) (#dirs record),
                                stamps = stamps, index = index, targets = targets,
                                toolchain_key = toolchain_key})
                  (if reresolved orelse sliced then NONE else SOME record) plan keys
              else last_plan_record := SOME record
          in
            case record_mode of
                HolbuildPlanRecord.Check =>
                  let val from_full = full {reason = "checking the plan record", record = false}
                  in HolbuildPlanRecord.compare ((#1 planned, keys), (#1 from_full, #3 from_full ())) end
              | _ => ();
            planned
          end
        val planned = case attempt of
            HolbuildPlanRecord.Fallback reason =>
              full {reason = reason, record = saves_plan_record andalso
                      (probes_may_follow orelse record_mode <> HolbuildPlanRecord.Off)}
          | HolbuildPlanRecord.Restored restored_plan =>
              restored restored_plan
              handle HolbuildPlanRecord.Fall reason => full {reason = reason, record = saves_plan_record}
        val _ = if probes_may_follow andalso saves_plan_record then
                  (last_checkout := NONE;
                   Option.app (fn (record : HolbuildPlanRecord.t) =>
                     HolbuildResubmit.recording () (fn () =>
                       last_checkout := SOME (HolbuildResubmit.capture project tc targets
                         {toolchain_key = #toolchain_key (#1 planned),
                          action_toolchain_key = #action_toolchain_key record}))) (!last_plan_record))
                else ()
      in
        planned
      end
    val prepared_or_watch = Option.isSome prepared orelse watch
    val use_prepared = prepared_or_watch andalso not probes_may_follow
    fun plan_build_with defer_write =
      with_unreachable_warning (if use_prepared then with_options (prepare_plan targets (prepared_sources ()))
                                else plan_with_record defer_write false)
    fun plan_after_input_owners defer_write build_owners initial =
      let
        fun view ({components, index, plan, ...} : HolbuildRemoteBuild.planned, _, _) =
          {components = components, index = index, plan = plan}
        fun keys_of ({toolchain_key, ...} : HolbuildRemoteBuild.planned, options, _) part =
          HolbuildRemoteBuild.build_input_keys tc project options part toolchain_key
        fun build ({index, entry_plan, toolchain_key, ...} : HolbuildRemoteBuild.planned,
                   options : HolbuildBuildExecProofSetup.build_options, _) round keys already_ran =
          build_owners (build_options_for already_ran index entry_plan round
                          (#force_targets options) (#checkpoint_targets options) [],
                        round, toolchain_key, keys)
        fun replan () =
          with_unreachable_warning
            (if use_prepared then with_options (prepare_plan targets (Project.prepare_source_index "build" resolution project))
             else plan_with_record defer_write true)
        val (actual as (planned as {plan, ...}, options, keys), already_ran, rebuilt) =
          Project.build_generated_input_owners project (#holdir tc)
            {view = view, plan_keys = fn (_, _, keys) => keys (), keys_of = keys_of, build = build, replan = replan}
            initial
        val options =
          if rebuilt then
            build_options_with_timeouts (already_ran plan (keys ())) (#force_targets options)
              (#checkpoint_targets options) (#check_only_targets options) (#node_tactic_timeouts options)
          else options
      in
        deny_unreachable actual;
        ((planned, options, keys), rebuilt)
      end
    fun describe_dry_run () =
      let
        val planned as ({plan, toolchain_key, ...}, build_options, _) = plan_build_with false
        val _ = deny_unreachable planned
      in
        time "dry_run.describe"
          (fn () => HolbuildBuildPlan.describe (HolbuildBuildExecTheoryActions.build_config_lines_for_node build_options project)
                      (HolbuildRemoteBuild.action_toolchain_key tc toolchain_key) plan)
      end
    fun execute_local options plan toolchain_key keys =
      let
        val prepare = HolbuildBuildExecRemoteClient.prepare_local_replay HolbuildCommandSummary.observe_local_action
          options tc project plan keys toolchain_key
      in
        time "build.execute" (fn () =>
          HolbuildBuildExecScheduling.build_checked NONE [] options tc project plan keys toolchain_key jobs prepare)
      end
    fun execute options plan toolchain_key =
      execute_local options plan toolchain_key (HolbuildBuildPlan.input_keys
        (HolbuildBuildExecTheoryActions.build_config_lines_for_node options project)
        (HolbuildRemoteBuild.action_toolchain_key tc toolchain_key) plan)
    fun build_theory_locally (build_options : HolbuildBuildExecProofSetup.build_options) toolchain_key logical =
      let
        val {index, components} = Project.prepare_source_index "build" resolution project
        val theory_plan = HolbuildBuildPlan.plan_targets components (#holdir tc) index [logical]
        val entry_plan = entry_plan index (HolbuildBuildPlan.plan_targets components (#holdir tc) index)
      in
        execute (build_options_for (#already_ran build_options) index entry_plan theory_plan targets
                   (#checkpoint_targets build_options) (#check_only_targets build_options)) theory_plan toolchain_key
      end
    fun execute_build before_execute () =
      let
        val initial as ({plan, ...}, _, _) = plan_build_with false
        val (({plan = actual, toolchain_key = actual_key, ...}, actual_options, actual_keys), _) =
          plan_after_input_owners false (fn (options, plan, key, keys) => execute_local options plan key keys) initial
          handle e => (HolbuildCommandSummary.observe_plan project plan; raise e)
        val _ = HolbuildCommandSummary.observe_plan project actual
        val keys = actual_keys ()
        val _ = before_execute (actual_options, actual, keys)
      in
        let fun run () = execute_local actual_options actual actual_key keys
        in
          (if not probes_may_follow then run ()
          else
            let val write =
              HolbuildResubmit.prepare_checkout project tc (CommandLine.arguments ()) targets (!last_plan_record) (!last_checkout)
                actual_options actual keys actual_key
            in HolbuildResubmit.on_local_failure actual write run; write () end;
           after_success actual)
        end
      end
    fun export_action_specs upload () =
      let val ({plan, toolchain_key, ...}, build_options, keys) = plan_build_with false
      in
        time "action_spec.export"
          (fn () => HolbuildBoundedOutput.print (#batch (HolbuildBuildExecRemoteClient.export_action_specs build_options tc project plan (keys ()) toolchain_key jobs
                             {upload = upload, keep_specs = true, local_resumable = false, forced = [], skip = [], defer = false,
                              publish = [], ledger = false, named_targets = not (null targets), submit = []})))
      end
    fun planned_runs () =
      if null targets then NONE
      else
        let val ({plan, toolchain_key, ...}, options, _) = plan_build_with false
        in SOME {options = options, plan = plan, toolchain_key = toolchain_key} end
  in
    case mode of
        UsePlan {transfer, run_targets, run, ...} =>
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
            fun finish_with generated
                  (({index, plan, entry_plan, toolchain_key, ...} : HolbuildRemoteBuild.planned), options, keys) =
              let
                val keys = keys ()
                val _ = write_handoff toolchain_key
                  (SOME {index = index, plan = plan, entry_plan = entry_plan,
                         timeouts = #node_tactic_timeouts options})
              in fn () => run project options plan toolchain_key keys {entry_plan = entry_plan, generated = generated} end
            fun finish (planned as ({plan, ...} : HolbuildRemoteBuild.planned, _, _)) =
              if not (!HolbuildSourceIndex.generated_inputs) then finish_with NONE planned
              else
                let
                  val {generators, missing} = BP.generators plan
                  val names = map BP.logical_name
                  val ready = BP.unblocked_generators generators missing
                  fun is_ready owner = List.exists (fn {node, ...} => BP.key node = BP.key owner) ready
                in
                  (* The reader of an extra input not written yet has no key, so plan only the
                     theories that can write it. *)
                  if null missing then finish_with (SOME {complete = true, generators = generators}) planned
                  else if List.exists is_ready missing then
                    finish_with (SOME {complete = false, generators = ready})
                      (with_options (prepare_plan (names (map #node ready)) (prepared_sources ())))
                  else raise Error ("theories wait for each other's generated extra inputs: " ^
                                    String.concatWith ", " (names missing))
                end
            fun empty_plan empty =
              let
                val toolchain_key = time "toolchain.key" (fn () => HolbuildToolchain.toolchain_key tc)
                val _ = write_handoff toolchain_key NONE
              in fn () => empty project toolchain_key end
            fun plan_targets () =
              (reset_extra_output_roots ();
               case transfer of
                   ReadPlan {path, target} =>
                     (let
                       val {preparation, discovery, ...} = Project.prepare_source_inventory
                         {observe_dirs = false, record_generator_runs = ignore} "theory_handoff" resolution project
                       val index = HolbuildSourceIndex.sources_of discovery
                       val toolchain_key = time "toolchain.key" (fn () => HolbuildToolchain.toolchain_key tc)
                       val (plan, timeouts) = time "theory_handoff.read" (fn () => Handoff.read path
                         {project = project, preparation = preparation, index = index, holdir = #holdir tc,
                          toolchain_key = toolchain_key, options = handoff_options, target = target})
                       val _ = HolbuildDependencies.configure_analyser_for_holdir (#holdir tc)
                     in
                       finish_with NONE (with_plan_options (fn _ => fn _ => fn _ => timeouts)
                         {index = index, targets = [target], entry_plan = NONE, plan = plan,
                          toolchain_key = toolchain_key, components = NONE})
                     end
                     handle HolbuildSourceIndex.Error msg => raise Error msg
                          | HolbuildProject.Error msg => raise Error msg
                          | BP.Error msg => raise Error msg)
                 | _ => finish (plan_build_with false))
            fun prepare () =
              case run_targets of
                  NONE => plan_targets ()
                | SOME {staged = NONE, empty} =>
                    if null targets then empty_plan empty else plan_targets ()
                | SOME {staged = SOME select, empty} =>
                    let
                      val _ = reset_extra_output_roots ()
                      val sources = prepared_sources ()
                      val selected = BP.unique_strings (targets @ select (#index sources))
                    in
                      if null selected then empty_plan empty
                      else finish (with_options (prepare_plan selected sources))
                    end
          in
            HolbuildProjectLock.with_machine_plan project prepare (fn complete => complete ())
            handle Handoff.Error msg => raise Error msg
          end
      | ExportActionSpecs {upload} =>
          with_build_lock "action-spec" (export_action_specs upload)
      | UseRunPlan run =>
          HolbuildProjectLock.with_machine_plan project planned_runs (run project)
      | RunAction (HolbuildCliRunAction.Export request) =>
          with_build_lock "run-action" (HolbuildCliRunAction.export tc project jobs planned_runs request)
      | RunAction (HolbuildCliRunAction.Remote request) =>
          if HolbuildCliRunAction.uses_coordinator_or_remote_cache request then
            HolbuildCliRunAction.remote tc project jobs planned_runs (with_build_lock "run-action") request
          else HolbuildCliRunAction.run_local tc project planned_runs (with_build_lock "run-action") request
      | BuildTargets =>
          with_build_lock (if dry_run then "dry-run" else "build")
            (if dry_run then describe_dry_run else execute_build ignore)
      | RemoteExec remote =>
          with_build_lock "build" (fn () =>
            HolbuildRemoteBuild.after_remote_build write_pending_plan (fn () =>
              HolbuildRemoteBuild.build
                {tc = tc, project = project, resolution = resolution, jobs = jobs, targets = targets,
                 fail_fast = fail_fast, check_only = check_only, skip_checkpoints = skip_checkpoints,
                 prepared_or_watch = prepared_or_watch,
                 planning_ahead = planning_ahead, plan_dropped = plan_dropped, pending_plan_write = pending_plan_write,
                 last_plan_record = last_plan_record, last_checkout = last_checkout,
                 plan_build_with = plan_build_with,
                 plan_after_input_owners = plan_after_input_owners, build_theory_locally = build_theory_locally,
                 write_pending_plan = write_pending_plan, execute_build = execute_build, after_success = after_success} remote))
  end

fun prebuild mode tc cli_jobs parsed = run_once mode tc cli_jobs NONE parsed

fun with_theory_plan transfer run {checkpoint_target, check_only} tc jobs parsed =
  run_once (UsePlan {transfer = transfer, run = fn project => fn options => fn plan => fn key => fn keys => fn _ =>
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
    val timeout = if tactic_timeout_set then tactic_timeout else default_tactic_timeout project
  in
    options
      {force_targets = root_names, already_ran = Binaryset.empty String.compare, checkpoint_targets = root_names,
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
    val args = Options.split_switches [("--generated-inputs", HolbuildSourceIndex.generated_inputs)] args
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
          run_once mode tc cli_jobs (SOME {project = project, index = index, components = components}) (flags, targets)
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
    val _ = HolbuildWatch.ensure_inotifywait ()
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
    val parsed as ({dry_run, watch, repl_on_failure, trace_steps, check_only, no_checkpoint_saves,
                    probes_may_follow, library_warnings, ...}, _) =
      BuildOptions.split_build_flags args
    val _ =
      if library_warnings andalso (dry_run orelse watch orelse detach orelse Option.isSome attach orelse check_only)
      then raise Error "--library-warnings requires a completed build; remove --dry-run, --watch, --detach, --attach or --check-only"
      else ()
    val _ = if probes_may_follow then
              (HolbuildResubmit.track_executable (); HolbuildHolSharedCache.track_poly_selection ();
               HolbuildManifestUtil.track_checkout_reads ()) else ()
    val tc = toolchain ()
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
      else if not (Option.isSome url) andalso (remote_only orelse detach orelse Option.isSome attach) then
        raise Error "--remote-only, --detach and --attach need --remote-exec URL"
      else if Option.isSome url andalso
              (watch orelse dry_run orelse repl_on_failure) then
        raise Error "--remote-exec does not support --watch, --dry-run or --repl-on-failure"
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
    fun execute mode =
      ((prebuild mode tc cli_jobs parsed;
        HolbuildBuildExecScheduling.print_probe_logs ())
       handle Thread.Interrupt => raise Thread.Interrupt
            | e => ((HolbuildBuildExecScheduling.print_probe_logs () handle Thread.Interrupt => raise Thread.Interrupt | _ => ());
                    raise e);
       if gc_after andalso not detach then HolbuildCliGc.automatic (SOME o Project.load) else ())
  in
    case url of
        SOME url =>
          let
            val deadline =
              case (detach, batch_deadline) of
                  (true, _) => NONE
                | (false, SOME seconds) => SOME seconds
                | (false, NONE) => BuildOptions.default_batch_deadline ()
          in
            execute (RemoteExec {url = url, remote_only = remote_only, detach = detach, attach = attach,
                                 priority = priority, batch_deadline = deadline, speculative_loading = speculative_loading,
                                 probe = probe, resubmit_args = resubmit_args, wait_for_heaps = !wait_for_heaps})
          end
      | NONE => if watch then build_watch tc cli_jobs parsed else execute BuildTargets
  end

(* Input keys a plain `holbuild build` uses for PLAN's nodes; they name the
   cache entries and checkpoints that build leaves behind. *)
fun default_build_input_keys tc project index components plan =
  let
    val entry_plan = explicit_entry_plan project index (plan_entries tc components index)
    val action_toolchain_key = HolbuildToolchain.action_toolchain_key tc HolbuildToolchain.toolchain_key
    val trknl = HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc)
    val node_tactic_timeouts =
      HolbuildTacticTimeoutPolicy.replace_timeouts
        (default_node_timeouts HolbuildTacticTimeoutPolicy.ProofRoot project index entry_plan plan)
        (HolbuildTacticTimeoutPolicy.theory_timeouts project index plan)
    val options = BuildOptions.execution_defaults
      {proof_steps = true, already_ran = Binaryset.empty String.compare,
       node_tactic_timeouts = node_tactic_timeouts, trknl = trknl}
  in
    HolbuildBuildPlan.input_keys (HolbuildBuildExecTheoryActions.build_config_lines_for_node options project)
      action_toolchain_key plan
  end

end

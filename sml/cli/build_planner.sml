structure HolbuildCliBuildPlanner :> sig
  type t
  type sources = {index : HolbuildSourceIndex.t, components : HolbuildComponentProvider.project_components}
  type prepared = {project : HolbuildProject.t, index : HolbuildSourceIndex.t,
                   components : HolbuildComponentProvider.project_components}
  datatype purpose =
      Build
    | MachinePlan of {checkpoint_targets : string list -> string list,
                      check_only_targets : string list -> string list}
  type result =
    {planned : HolbuildRemoteBuild.planned, options : HolbuildBuildExecProofSetup.build_options,
     keys : unit -> (string, string) Binarymap.dict, record : HolbuildPlanRecord.t option,
     checkout : HolbuildResubmit.snapshot option, write_later : (unit -> unit) option}
  type owner_build = HolbuildBuildExecProofSetup.build_options * HolbuildBuildPlan.t * string -> unit

  val create :
    {project : HolbuildProject.t, resolution : HolbuildProject.resolution, tc : HolbuildToolchain.t,
     flags : HolbuildCliBuildOptions.flags, targets : string list, prepared : prepared option,
     purpose : purpose, effective : HolbuildCliBuildOptions.plan_options} -> t
  val reset_outputs : t -> unit
  val sources : t -> sources
  val plan : t -> {defer_write : bool} -> result
  val after_owners : t -> {defer_write : bool} -> owner_build -> result -> result * bool
  val plan_targets : t -> string list -> sources -> result
  val adopt : t -> HolbuildRemoteBuild.planned -> HolbuildTacticTimeoutPolicy.timeouts -> result
  val deny_unreachable : t -> result -> unit
  val plan_theory : t -> HolbuildBuildExecProofSetup.build_options -> string ->
                    HolbuildBuildExecProofSetup.build_options * HolbuildBuildPlan.t
  val default_tactic_timeout : HolbuildProject.t -> real option
  val default_node_timeouts : HolbuildTacticTimeoutPolicy.proof_scope -> HolbuildProject.t ->
      HolbuildSourceIndex.t -> HolbuildBuildPlan.t option -> HolbuildBuildPlan.t -> HolbuildTacticTimeoutPolicy.timeouts
  val explicit_entry_plan : HolbuildProject.t -> HolbuildSourceIndex.t ->
                             (string list -> HolbuildBuildPlan.t) -> HolbuildBuildPlan.t option
  val plan_entries : HolbuildToolchain.t -> HolbuildComponentProvider.project_components ->
                     HolbuildSourceIndex.t -> string list -> HolbuildBuildPlan.t
end =
struct

structure BuildOptions = HolbuildCliBuildOptions
structure Project = HolbuildCliProjectContext
structure BP = HolbuildBuildPlan
structure Record = HolbuildPlanRecord
exception Error = HolbuildCliOptions.Error

val time = HolbuildToolchain.time_phase

type sources = {index : HolbuildSourceIndex.t, components : HolbuildComponentProvider.project_components}
type prepared = {project : HolbuildProject.t, index : HolbuildSourceIndex.t,
                 components : HolbuildComponentProvider.project_components}
datatype purpose =
    Build
  | MachinePlan of {checkpoint_targets : string list -> string list,
                    check_only_targets : string list -> string list}
type result =
  {planned : HolbuildRemoteBuild.planned, options : HolbuildBuildExecProofSetup.build_options,
   keys : unit -> (string, string) Binarymap.dict, record : HolbuildPlanRecord.t option,
   checkout : HolbuildResubmit.snapshot option, write_later : (unit -> unit) option}
type owner_build = HolbuildBuildExecProofSetup.build_options * HolbuildBuildPlan.t * string -> unit

type t =
  {project : HolbuildProject.t, resolution : HolbuildProject.resolution, tc : HolbuildToolchain.t,
   flags : BuildOptions.flags, targets : string list, prepared : prepared option,
   purpose : purpose, effective : BuildOptions.plan_options, prepared_stale : bool ref}

fun create {project, resolution, tc, flags, targets, prepared, purpose, effective} : t =
  {project = project, resolution = resolution, tc = tc, flags = flags, targets = targets,
   prepared = prepared, purpose = purpose, effective = effective, prepared_stale = ref false}

fun saves_record ({purpose, ...} : t) =
  case purpose of Build => true | MachinePlan _ => false

fun use_prepared ({prepared, flags = {watch, probes_may_follow, ...}, ...} : t) =
  (Option.isSome prepared orelse watch) andalso not probes_may_follow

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

fun resolve_node_timeouts ({project, flags = {proof_scope, tactic_timeout, tactic_timeout_set, ...},
                            effective = {proof_steps, ...}, ...} : t) index entry_plan plan =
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

fun build_options_for (planner as {effective = {options, ...}, ...} : t)
                      index entry_plan plan targets checkpoints checked strict_cache_timeout_targets =
  options {force_targets = targets, checkpoint_targets = checkpoints, check_only_targets = checked,
           strict_cache_timeout_targets = strict_cache_timeout_targets,
           node_tactic_timeouts = resolve_node_timeouts planner index entry_plan plan}

fun reset_outputs ({resolution, project, prepared_stale, ...} : t) =
  if Project.reset_extra_output_roots resolution project then prepared_stale := true else ()

fun sources ({prepared, prepared_stale, resolution, project, ...} : t) =
  case (prepared, !prepared_stale) of
      (SOME {index, components, ...}, false) => {index = index, components = components}
    | _ => Project.prepare_source_index "build" resolution project

fun entry_plan ({effective = {proof_steps, ...}, project, ...} : t) index make_plan =
  if proof_steps then explicit_entry_plan project index make_plan else NONE

fun prepare_plan (planner as {resolution, tc, project, purpose, ...} : t) targets
                 ({index, components} : sources) : HolbuildRemoteBuild.planned =
  let
    val {targets, plan} =
      Project.prepare_targets resolution components (#holdir tc) project index targets
      handle error as HolbuildSourceIndex.Error msg =>
        (case purpose of MachinePlan _ => raise Error msg | Build => raise error)
    val entry_plan = entry_plan planner index (plan_entries tc components index)
    val toolchain_key = time "toolchain.key" (fn () => HolbuildToolchain.toolchain_key tc)
  in
    {index = index, targets = targets, entry_plan = entry_plan, plan = plan,
     toolchain_key = toolchain_key, components = SOME components}
  end

fun checkpoint_targets_for project index targets =
  if null targets then HolbuildSourceIndex.root_package_targets index project else targets

(* Under --check-only, the targets no other target depends on: the
   others are built in full, as what those load. *)
fun check_only_targets_for project check_only index plan targets =
  if not check_only then []
  else
    let
      val targets = checkpoint_targets_for project index targets
      val named = Binaryset.addList (Binaryset.empty String.compare, targets)
      fun selected node = Binaryset.member (named, BP.logical_name node)
      val deps = List.concat (map (BP.direct_project_deps plan)
                                  (List.filter selected (BP.selected_nodes plan)))
      val needed =
        Binaryset.addList (Binaryset.empty String.compare, map BP.logical_name (BP.selected_closure plan deps))
    in
      List.filter (fn target => not (Binaryset.member (needed, target))) targets
    end

fun with_plan_options ({purpose, project, tc, targets = requested,
                        flags = {check_only, allow_cache_timeout_discrepancy, strict_target_cache_timeouts, ...},
                        effective = {options, ...}, ...} : t)
                      timeouts (planned as {index, targets, entry_plan, plan, toolchain_key, ...} : HolbuildRemoteBuild.planned) : result =
  let
    val _ =
      case purpose of
          MachinePlan _ =>
            if HolbuildSourceIndex.takes_generated_inputs () then ()
            else HolbuildGeneratedInputs.refuse_named {root = #root project, plan = plan}
        | Build => ()
    val checkpoints = checkpoint_targets_for project index targets
    val checkpoints =
      case purpose of MachinePlan {checkpoint_targets, ...} => checkpoint_targets checkpoints | _ => checkpoints
    val checked = check_only_targets_for project check_only index plan targets
    val checked =
      case purpose of MachinePlan {check_only_targets, ...} => check_only_targets checked | _ => checked
    val strict_cache_timeout_targets =
      if strict_target_cache_timeouts andalso allow_cache_timeout_discrepancy andalso not (null requested) then
        SOME (Binaryset.addList (Binaryset.empty String.compare, map BP.key (BP.root_nodes plan)))
      else NONE
    val options =
      time "build.options"
        (fn () => options {force_targets = targets, checkpoint_targets = checkpoints, check_only_targets = checked,
                     strict_cache_timeout_targets = strict_cache_timeout_targets,
                     node_tactic_timeouts = timeouts index entry_plan plan})
    val known = ref NONE
    fun keys () =
      case !known of
          SOME keys => keys
        | NONE => let val keys = HolbuildRemoteBuild.build_input_keys tc project options plan toolchain_key
                    in known := SOME keys; keys end
  in
    {planned = planned, options = options, keys = keys, record = NONE, checkout = NONE, write_later = NONE}
  end

fun plan_targets planner targets sources =
  with_plan_options planner (resolve_node_timeouts planner) (prepare_plan planner targets sources)

fun adopt planner planned timeouts =
  with_plan_options planner (fn _ => fn _ => fn _ => timeouts) planned

fun check_reachability deny packages ({index, plan, ...} : HolbuildRemoteBuild.planned) =
  let
    val rooted_packages = map HolbuildProject.package_name
      (List.filter HolbuildSourceIndex.package_has_default_targets packages)
  in
    if null rooted_packages then ()
    else report_unreachable deny (unreachable_scripts rooted_packages index plan)
  end

fun with_unreachable_warning ({flags = {reachability, ...}, targets, resolution, project, ...} : t)
                             (result as {planned, ...} : result) =
  (if reachability = BuildOptions.WarnUnreachable andalso null targets then
     check_reachability false (Project.resolved_packages resolution project) planned
   else ();
   result)

fun deny_unreachable ({flags = {reachability, ...}, targets, project, ...} : t) ({planned, ...} : result) =
  if reachability = BuildOptions.DenyUnreachable andalso null targets then
    check_reachability true [HolbuildProject.project_package project] planned
  else ()

fun stale_source_owner ({tc, project, ...} : t) ({planned = {plan, toolchain_key, ...}, options, ...} : result) =
  let
    val owners = HolbuildBuildPlan.generated_source_owner_nodes plan
    fun outputs_exist owner =
      List.all (fn declaration => OS.FileSys.access (HolbuildBuildPlan.extra_output_path owner declaration, []))
        (#extra_outputs (HolbuildBuildPlan.dependencies plan owner))
  in
    case List.find (not o outputs_exist) owners of
        SOME owner => SOME owner
      | NONE =>
          (* A theory above an owner may lack an input until the owner is built, so it has no key yet. *)
          let val keys = HolbuildRemoteBuild.closure_input_keys tc project options plan toolchain_key owners
          in List.find (not o HolbuildBuildExecLocalBuild.node_is_up_to_date options project plan keys toolchain_key) owners end
  end

fun say text =
  if HolbuildStatus.verbose_mode () then HolbuildStatus.message_stderr ("holbuild: plan: " ^ text ^ "\n") else ()

type record_attempt =
  {start_ns : IntInf.int, graph : HolbuildProjectGraph.t, record_dir : string,
   fingerprint : string, mode : Record.mode, defer_write : bool, generator_runs : int ref}

fun record_context ({tc, ...} : t) ({fingerprint, start_ns, graph, ...} : record_attempt)
                   {members, dirs, stamps, index, targets, toolchain_key} : Record.context =
  {fingerprint = fingerprint, start_ns = start_ns,
   toolchain = {hol = HolbuildToolchain.hol tc, state = HolbuildToolchain.base_state tc, key = toolchain_key},
   action_toolchain_key = HolbuildRemoteBuild.action_toolchain_key tc toolchain_key,
   graph = graph, members = members, dirs = dirs, stamps = stamps, index = index, targets = targets}

fun with_record ({planned, options, keys, checkout, ...} : result) record write_later : result =
  {planned = planned, options = options, keys = keys, checkout = checkout,
   record = record, write_later = write_later}

fun write_record ({record_dir, mode, defer_write, generator_runs, ...} : record_attempt)
                 runs context prior (result as {planned = {plan, ...}, ...} : result) keys =
  let
    val (built, written) =
      time "plan.record.build" (fn () => Record.writer record_dir context prior plan keys)
    fun write_now () =
      case time "plan.record.write" written of
          Record.Written => ()
        | Record.NotWritten reason => say ("plan record not written: " ^ reason)
  in
    case HolbuildManifestUtil.checkout_reads () of
        HolbuildManifestUtil.ConflictingRead path =>
          (say ("plan record not written: read different versions of " ^ path); result)
      | _ =>
          if runs <> !generator_runs then (say "plan record not written: a generator ran"; result)
          else if mode = Record.Off then with_record result built NONE
          else if defer_write then with_record result built (SOME write_now)
          else (write_now (); with_record result built NONE)
  end

fun full_plan (planner as {project, resolution, targets, flags = {probes_may_follow, ...}, ...} : t)
              (attempt as {graph, generator_runs, ...} : record_attempt) {reason, record} =
  let
    val _ = say ("full (" ^ reason ^ ")")
    val members = if record then Record.member_kinds graph else []
    fun prepare () =
      let
        val {sources, dirs} = Project.prepare_source_index_with
          {observe_dirs = record, record_generator_runs = fn runs => generator_runs := !generator_runs + runs}
          "build" resolution project
        val planned = plan_targets planner targets sources
      in
        (planned, dirs)
      end
    val initial = prepare ()
    val ((result as {planned = {index, targets, toolchain_key, ...}, keys, ...}, dirs), members, plan_runs) =
      if probes_may_follow andalso !generator_runs > 0 then
        let
          val runs = !generator_runs
          val members = if record then Record.member_kinds graph else []
        in (prepare (), members, runs) end
      else (initial, members, 0)
  in
    if not record then result
    else
      case stale_source_owner planner result of
          SOME owner =>
            (say ("plan record not written: " ^ BP.logical_name owner ^
                  " writes SML sources and is not up to date"); result)
        | NONE =>
            write_record attempt plan_runs (record_context planner attempt
              {members = members, dirs = Record.watched_dirs graph dirs,
               stamps = Binarymap.mkDict String.compare, index = index,
               targets = targets, toolchain_key = toolchain_key}) NONE result (keys ())
  end

fun restore_plan planner
                 (attempt as {mode, generator_runs, ...} : record_attempt)
                 {index, targets, plan, toolchain_key, changed, reresolved, sliced,
                  record : Record.t, stamps, rehashed} =
  let
    val entry_plan =
      entry_plan planner index (fn entries =>
        if List.all (fn target => List.exists (fn node => BP.logical_name node = target)
                                             (BP.selected_nodes plan)) entries
        then plan
        else raise Record.Fall "a root with its own tactic timeout is not selected")
    val result = with_plan_options planner (resolve_node_timeouts planner)
      {index = index, targets = targets, entry_plan = entry_plan, plan = plan,
       toolchain_key = toolchain_key, components = NONE}
    val _ =
      case stale_source_owner planner result of
          SOME owner => raise Record.Fall (BP.logical_name owner ^ " writes SML sources and is not up to date")
        | NONE => ()
    val keys = #keys result ()
    val _ = if !generator_runs > 0 then raise Record.Fall "a generator ran" else ()
    val changed_keys = Record.changed_keys record index plan keys
    val _ = say ("from record (" ^ Int.toString rehashed ^ " files rehashed, " ^
                 Int.toString changed_keys ^ " keys changed" ^
                 (if reresolved then ", dependencies re-resolved" else "") ^
                 (if sliced then ", sliced from other targets' plan)" else ")"))
    val result =
      if not (saves_record planner) then result
      else if changed orelse changed_keys > 0 orelse sliced then
        write_record attempt 0 (record_context planner attempt
          {members = #members record,
           dirs = map (fn {path, entries, ...} => (path, Binarymap.peek(stamps, path), entries)) (#dirs record),
           stamps = stamps, index = index, targets = targets, toolchain_key = toolchain_key})
          (if reresolved orelse sliced then NONE else SOME record) result keys
      else with_record result (SOME record) NONE
  in
    (case mode of
         Record.Check =>
           let val from_full = full_plan planner attempt {reason = "checking the plan record", record = false}
           in Record.compare ((#planned result, keys), (#planned from_full, #keys from_full ())) end
       | _ => ());
    result
  end

fun plan_with_record (planner as {project, resolution, tc, targets, flags = {probes_may_follow, ...}, ...} : t)
                     defer_write after_owners =
  let
    val start_ns = Time.toNanoseconds (Time.now ())
    val generator_runs = ref 0
    val mode = Record.mode ()
    val graph = time "build.graph.resolve"
                  (fn () => HolbuildProjectGraph.resolve {project = project, resolution = resolution})
    val record_dir = Record.record_dir project
    val fingerprint = Record.fingerprint
      {project = project, graph = graph, holdir = #holdir tc, kernel_variant = #kernel_variant tc, targets = targets}
    val attempt =
      {start_ns = start_ns, graph = graph, record_dir = record_dir, fingerprint = fingerprint,
       mode = mode, defer_write = defer_write, generator_runs = generator_runs}
    val restored =
      case (mode, HolbuildManifestUtil.checkout_reads ()) of
          (Record.Off, _) => Record.Fallback "plan record is off"
        | (_, HolbuildManifestUtil.ConflictingRead path) =>
            Record.Fallback ("read different versions of " ^ path)
        | _ =>
            if after_owners then Record.Fallback "theories that write SML sources ran"
            else time "plan.record" (fn () =>
                   Record.restore
                     {dir = record_dir, graph = graph, tc = tc, fingerprint = fingerprint, start_ns = start_ns,
                      record_generator_runs = fn runs => generator_runs := !generator_runs + runs,
                      targets_of = if null targets then NONE
                                   else SOME (fn index =>
                                     let val expanded = Project.default_build_targets resolution project index targets
                                     in Project.reject_object_targets expanded handle Error msg => raise HolbuildSourceIndex.Error msg;
                                        expanded
                                     end)})
    val saves = saves_record planner
    val {planned, options, keys, record, write_later, ...} =
      case restored of
          Record.Fallback reason =>
            full_plan planner attempt {reason = reason, record = saves andalso (probes_may_follow orelse mode <> Record.Off)}
        | Record.Restored restored_plan =>
            restore_plan planner attempt restored_plan
            handle Record.Fall reason => full_plan planner attempt {reason = reason, record = saves}
    val checkout =
      if probes_may_follow andalso saves then
        Option.mapPartial (fn record =>
          HolbuildResubmit.recording NONE (fn () =>
            SOME (HolbuildResubmit.capture project tc targets
              {toolchain_key = #toolchain_key planned, action_toolchain_key = #action_toolchain_key record}))) record
      else NONE
  in
    {planned = planned, options = options, keys = keys, record = record,
     checkout = checkout, write_later = write_later}
  end

fun plan (planner as {targets, ...} : t) {defer_write} =
  with_unreachable_warning planner
    (if use_prepared planner then plan_targets planner targets (sources planner)
     else plan_with_record planner defer_write false)

fun after_owners (planner as {tc, project, resolution, targets, ...} : t) {defer_write}
                 build_owners (initial as {planned = {index, entry_plan, plan, components, toolchain_key, ...},
                                            options, ...} : result) =
  let
    fun build_owner owner_plan =
      build_owners (build_options_for planner index entry_plan owner_plan [] (#checkpoint_targets options) []
                      (#strict_cache_timeout_targets options),
                    owner_plan, toolchain_key)
    val rebuilt =
      case components of
          SOME components => Project.build_generated_source_owners build_owner components (#holdir tc) index plan
        | NONE => false
    val actual =
      if rebuilt then with_unreachable_warning planner
        (if use_prepared planner then plan_targets planner targets (Project.prepare_source_index "build" resolution project)
         else plan_with_record planner defer_write true)
      else initial
  in
    (actual, rebuilt)
  end

fun plan_theory (planner as {tc, project, resolution, targets, ...} : t) build_options logical =
  let
    val {index, components} = Project.prepare_source_index "build" resolution project
    val theory_plan = BP.plan_targets components (#holdir tc) index [logical]
    val entry_plan = entry_plan planner index (BP.plan_targets components (#holdir tc) index)
  in
    (build_options_for planner index entry_plan theory_plan targets (#checkpoint_targets build_options)
       (#check_only_targets build_options) (#strict_cache_timeout_targets build_options), theory_plan)
  end

end

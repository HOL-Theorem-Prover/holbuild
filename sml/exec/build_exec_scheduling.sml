structure HolbuildBuildExecScheduling =
struct
local
  structure Base = HolbuildBuildExecBase
  structure Checkpoints = HolbuildBuildExecCheckpointStorage
  structure TheoryCache = HolbuildBuildExecTheoryCache
  structure ProofSetup = HolbuildBuildExecProofSetup
  structure TheoryActions = HolbuildBuildExecTheoryActions
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure Schedule = HolbuildBuildSchedule
  structure Progress = HolbuildBuildAttemptProgress
in
fun prepare_ahead_child tc root loads {stage, dir, share} =
  let
    val preload = OS.Path.concat (stage, "holbuild-ahead-preload.sml")
    val _ = LocalBuild.write_ahead_preload
      {load_lines = map (Base.theory_load_line root) loads, dir = dir, share = share, path = preload}
    val files =
      map (fn name => OS.Path.concat (stage, name))
        ["holbuild-child-policy.sml", "holbuild-ahead-preload.sml", "holbuild-preload.sml",
         Base.script_start_file, "holbuild-export-theory.sml"]
    val observation = ref TheoryCache.unstarted_child
    fun launch outcome context =
      outcome :=
        SOME ((let val {load_context, base_context, log} = context ()
               in
                 TheoryCache.run_hol_files_to_log observation tc load_context TheoryCache.ahead_child_oom_score stage stage base_context
                   files Base.script_build_log_file (SOME log) "hol run failed while building theory script";
                 NONE
               end)
              handle e => SOME e)
  in
    {launch = launch, observation = observation}
  end

fun drop_ahead_marker marker name = Base.write_text (marker name) ""

fun publish_ahead_stand_ins marker make parents =
  let val base = LocalBuild.read_base_report (marker "base-loaded")
      val memo = ref (Binarymap.mkDict String.compare)
  in
    List.app (make base memo) parents;
    drop_ahead_marker marker "stand-ins"
  end

fun ahead_manifests f = List.app f [".ui", ".uo"]

fun deliver_ahead_parent marker stem name =
  (ahead_manifests (fn suffix => Base.copy_binary (stem ^ suffix) (marker (name ^ suffix)));
   drop_ahead_marker marker ("arrived-" ^ name))

fun ahead_child_done outcome = Option.isSome (!outcome)
fun ahead_pause () = OS.Process.sleep (Time.fromMilliseconds 50)
fun await_ahead_child outcome = while not (ahead_child_done outcome) do ahead_pause ()

fun ahead_abandonment marker =
  let val path = marker "abandoned"
  in if Checkpoints.file_exists path then SOME (Base.read_text path) else NONE end

fun stopped_ahead_child marker outcome what =
  case (ahead_abandonment marker, !outcome) of
      (SOME reason, _) => reason
    | (NONE, SOME (SOME e)) => "the child stopped " ^ what ^ ": " ^ General.exnMessage e
    | _ => "the child stopped " ^ what

fun wait_for_ahead {ready, outcome, check, stopped, pause} =
  let
    fun wait () =
      (check ();
       if ready () then ()
       else if ahead_child_done outcome then stopped ()
       else (pause (); wait ()))
  in wait () end

fun finish_ahead_child marker outcome parents {replace, released, joined, abandon} =
  (List.app (ahead_manifests o replace) parents;
   drop_ahead_marker marker "ready";
   released ();
   await_ahead_child outcome;
   joined ();
   case (ahead_abandonment marker, !outcome) of
       (SOME reason, _) => abandon reason
     | (NONE, SOME (SOME e)) => raise e
     | _ => ())

(* The local scheduler cancels the caller thread's children. *)
fun load_ahead_with_parent_wait parent_wait {tc, root, plan, base_context, view, dir, late, stand_in, arrived, check, observe_child}
                       (action : Base.theory_action) stage log_dir run =
  let
    val _ = (TheoryActions.prepare_theory_stage true false false tc root action; Base.remove_tree dir; Base.ensure_dir dir)
    fun marker name = OS.Path.concat (dir, name)
    val {launch, observation} = prepare_ahead_child tc root (#loads action) {stage = stage, dir = dir, share = false}
    val _ = observe_child observation
    val child : exn option option ref = ref NONE
    val result = ref NONE
    val owner = Thread.self ()
    fun child_done () = ahead_child_done child
    fun stop_child () =
      if child_done () then () else (HolbuildProcessGroup.kill_thread_children owner; ahead_pause (); stop_child ())
    fun abandon reason = raise LocalBuild.AheadAbandoned reason
    fun abandon_stopped () = abandon (stopped_ahead_child marker child "before its parents arrived")
    fun wait_until ready =
      wait_for_ahead {ready = ready, outcome = child, check = check, stopped = abandon_stopped, pause = ahead_pause}
    fun resolve name = Option.map (fn (stem, order) => (LocalBuild.view_stem view stem, order)) (TheoryCache.plan_load_stem plan name)
    fun load (Base.LoadObject stem) = Base.LoadObject (LocalBuild.view_stem view (Base.in_root root stem))
      | load other = other
    fun write_parent_stand_in base parents_memo parent =
      let
        val stem = stand_in parent
        val predicted =
          LocalBuild.predicted_theory_loads
            {root = root, cwd = OS.FileSys.fullPath stage, holdir = OS.FileSys.fullPath (#holdir tc), base = base,
             resolve = resolve, parents_memo = parents_memo,
             parent = {logical = Base.logical_name parent, loads = map load (Base.preload_loads root plan parent),
                       lib_manifests = []},
             source_text = Base.read_text (Base.source_file parent)}
      in
        LocalBuild.write_stand_in {dir = dir, name = OS.Path.file stem, stem = stem, predicted = predicted}
      end
      handle e as LocalBuild.AheadAbandoned _ => raise e
           | e => raise LocalBuild.AheadAbandoned ("cannot predict the load manifest of " ^ Base.logical_name parent ^ ": " ^
                                        General.exnMessage e)
    fun arrive (parent, from) =
      (deliver_ahead_parent marker from (OS.Path.file (stand_in parent));
       parent_wait (Base.logical_name parent) false)
    val seen_waiting = ref ([] : string list)
    fun note_waiting parent =
      let val name = OS.Path.file (stand_in parent)
      in
        if List.exists (fn n => n = name) (!seen_waiting) orelse not (Checkpoints.file_exists (marker ("waiting-" ^ name))) then ()
        else (seen_waiting := name :: !seen_waiting;
              LocalBuild.pipeline_trace ("ahead waiting: " ^ #logical action ^ " for " ^ Base.logical_name parent);
              parent_wait (Base.logical_name parent) true)
      end
    fun poll [] = check ()
      | poll pending =
          let
            val _ = check ()
            val came = List.mapPartial (fn parent => Option.map (fn from => (parent, from)) (arrived parent)) pending
            fun has_come parent = List.exists (fn (p, _) => HolbuildBuildPlan.key p = HolbuildBuildPlan.key parent) came
          in
            List.app arrive came;
            if not (null came) then ()
            else if child_done () then abandon_stopped ()
            else (List.app note_waiting pending; ahead_pause ());
            poll (List.filter (not o has_come) pending)
          end
    fun replace parent =
      let val stem = stand_in parent
          val name = OS.Path.file stem
      in fn suffix => Base.write_object_manifest (stem ^ suffix) (LocalBuild.lines_of (Base.read_text (marker (name ^ suffix))))
      end
    fun join () =
      (wait_until (fn () => Checkpoints.file_exists (marker "finishing"));
       finish_ahead_child marker child late
         {replace = replace,
          released = fn () => (), joined = fn () => (), abandon = abandon})
    fun ahead () =
      (wait_until (fn () => Checkpoints.file_exists (marker "base-loaded"));
       publish_ahead_stand_ins marker write_parent_stand_in late;
       poll late;
       TheoryActions.set_attached_child (SOME join);
       run ())
    val _ =
      Thread.fork
        (fn () =>
            let val value = ahead ()
            in result := SOME (fn () => value) end
            handle e => (stop_child (); result := SOME (fn () => raise e)),
         [])
    val _ = launch child (fn () =>
      {load_context = TheoryCache.source_load_context false "cold", base_context = base_context, log = Checkpoints.current_build_log log_dir})
    fun await_result () = case !result of SOME value => value () | NONE => (ahead_pause (); await_result ())
  in
    await_result ()
  end

fun load_ahead_locally setup action stage log_dir run =
  load_ahead_with_parent_wait (fn _ => fn _ => ()) setup action stage log_dir run

fun build_speculative_observed (watch as {progress, ...})
    {check, observe_child, current_log_dir, make_action} options tc project base_context plan keys toolchain_key run_dir view name on_outline ahead node =
  let
    val root = Base.project_artifact_root project
    val policy = LocalBuild.speculative_policy (TheoryActions.checkpoint_policy_for_node options project node)
    val key = HolbuildBuildPlan.input_key_for keys node ^ ".spec" ^ name
    val action = LocalBuild.speculative_action make_action root plan keys toolchain_key view key node
    val stage = TheoryActions.action_stage root action
    val checkpoint_root = OS.Path.concat(run_dir, "checkpoints/" ^ name)
    val log_dir = getOpt (current_log_dir, OS.Path.concat (run_dir, "logs/" ^ name))
    val source = Base.source_file node
    val source_text = Base.read_text source
    val deferred =
      if ProofSetup.proof_steps_enabled policy then source_text
      else LocalBuild.deferred_source (ProofSetup.has_suspension_pruning tc) source_text
             (ProofSetup.discover_theorem_boundaries_strict source source_text)
    fun observe observation =
      (observe_child observation; Option.app (fn progress => Progress.observe_child progress stage observation) progress)
    fun publish_outline () = on_outline stage
    fun run () =
      let
        fun run_child () =
          LocalBuild.run_theory_action_checkpoints
            {action = action, tc = tc, root = root, checkout = #root project, checkpoint_root = checkpoint_root,
             base_context = base_context, cache_allowed = false,
             speculative_log = SOME {log_dir = log_dir, time_steps = isSome current_log_dir, caller_cleans_stage = true},
             sources = {original_source = source_text, script_source = deferred, completion_checkout = NONE},
             checkpoints = LocalBuild.action_checkpoints tc policy checkpoint_root action deferred}
            {check_cancelled = check, inputs_stand = #inputs_stand TheoryActions.no_hooks,
             retrying = #retrying TheoryActions.no_hooks, observe_child = observe,
             observe_checked = NONE, on_verdict = NONE}
            {resume = NONE, policy = policy, early_failure = NONE}
        val generated_metadata =
          case progress of
              NONE => LocalBuild.with_outline_watch_poll watch stage publish_outline run_child
            | SOME _ => run_child ()
        val _ =
          if Checkpoints.path_exists (Base.stage_finalized_marker stage) then ()
          else raise Base.Error (Base.logical_name node ^ ": the pipelined build ended before its deferred proofs were finalized")
      in
        {stage_root = Checkpoints.stage_root_at root key, stage = stage, log_dir = log_dir,
         progress = progress, generated_metadata = generated_metadata}
      end
    fun execute () = case ahead of NONE => run () | SOME start => start action stage log_dir run
  in
    (case progress of
         NONE => execute ()
       | SOME _ => LocalBuild.with_outline_watch_poll watch stage publish_outline execute)
    handle e => (Base.remove_tree (Checkpoints.stage_root_at root key); raise e)
  end

fun build_speculative setup options tc project base_context plan keys toolchain_key run_dir view name on_outline ahead node =
  build_speculative_observed {progress = NONE, report_after_failure = true} setup options tc project base_context plan keys toolchain_key run_dir view name on_outline ahead node

fun build_failure e =
  case e of
      Base.BuildFailure failure => failure
    | Base.Error msg => HolbuildStatus.inferred_failure msg HolbuildStatus.no_debug_artifacts
    | HolbuildToolchain.Error msg => HolbuildStatus.inferred_failure msg HolbuildStatus.no_debug_artifacts
    | HolbuildOffline.Error msg => HolbuildStatus.inferred_failure msg HolbuildStatus.no_debug_artifacts
    | HolbuildGenerators.Forbidden msg => HolbuildStatus.inferred_failure msg HolbuildStatus.no_debug_artifacts
    | _ => HolbuildStatus.inferred_failure (General.exnMessage e) HolbuildStatus.no_debug_artifacts

fun build_error_message e = #message (build_failure e)
fun build_error_debug_artifacts e = #artifacts (build_failure e)

fun report_build_failure status node e =
  HolbuildStatus.fail status (Base.status_identity node) (build_failure e)

(* After printing the full diagnostic, propagate a brief error to avoid printing it twice. *)
fun reported_failure e =
  if HolbuildStatus.failure_printed () then
    case e of
        Base.Error msg => Base.Error (HolbuildStatus.failure_brief msg)
      | Base.BuildFailure {message, artifacts, confirmed} =>
          Base.BuildFailure {message = HolbuildStatus.failure_brief message, artifacts = artifacts, confirmed = confirmed}
      | _ => e
  else e

fun raise_build_failures failures =
  case failures of
      [] => ()
    | [(_, e)] => raise e
    | (first_name, first_error) :: rest =>
        let
          val first = build_failure first_error
          val details = (first_name, first) :: map (fn (name, e) => (name, build_failure e)) rest
          fun combined failures = String.concatWith "\n\n" (map (fn (name, failure : HolbuildStatus.failure) =>
            name ^ ": " ^ #message failure) failures)
          val msg = Int.toString (length failures) ^ " build failures:\n\n" ^
                    combined details
          val artifacts = {log = #log (#artifacts first), scan = NONE}
          val confirmed =
            case List.mapPartial (Option.map #kind o #confirmed o #2) details of
                [] => NONE
              | kinds =>
                  let val unclassified = combined (List.filter (not o isSome o #confirmed o #2) details)
                  in SOME {kind = HolbuildStatus.combined_failure_kind kinds unclassified artifacts, source_file = NONE} end
        in
          if not (isSome confirmed) andalso HolbuildStatus.debug_artifacts_empty artifacts then raise Base.Error msg
          else raise Base.BuildFailure {message = msg, artifacts = artifacts, confirmed = confirmed}
        end

fun build_serial build_one is_failed status (options : ProofSetup.build_options) project plan budget_state =
  let
    val blocked = ref (Redblackmap.mkDict String.compare)
    val failures = ref []
    fun one node =
      let
        val key = HolbuildBuildPlan.key node
        val name = HolbuildBuildPlan.logical_name node
        val reason = List.mapPartial (fn dep => Redblackmap.peek (!blocked, HolbuildBuildPlan.key dep))
                       (HolbuildBuildPlan.direct_project_deps plan node)
      in
        case reason of
            cause :: _ =>
              (blocked := Redblackmap.insert (!blocked, key, cause);
               HolbuildStatus.skip status (Base.status_identity node) cause;
               SOME HolbuildStatus.UpToDate)
          | [] =>
              SOME (build_one NONE node)
              handle Thread.Interrupt => raise Thread.Interrupt
                   | e =>
                       (report_build_failure status node e;
                        if #fail_fast options then raise reported_failure e
                        else (blocked := Redblackmap.insert (!blocked, key, name);
                              if is_failed node then () else failures := (name, reported_failure e) :: !failures;
                              NONE))
      end
    fun loop [] = ()
      | loop (node :: rest) =
          (case one node of
               SOME outcome =>
                 if LocalBuild.outcome_may_create_checkpoints options project node outcome then
                   Option.app (fn state => LocalBuild.refresh_checkpoint_budget_after_node state project node []) budget_state
                 else ()
             | NONE => ();
           loop rest)
  in
    loop (HolbuildBuildPlan.selected_nodes plan);
    raise_build_failures (rev (!failures))
  end

local
fun run_workers jobs worker =
  let
    val mutex = Mutex.mutex ()
    val exited = ConditionVar.conditionVar ()
    val active = ref jobs
    fun leave () =
      (Mutex.lock mutex; active := !active - 1; ConditionVar.broadcast exited; Mutex.unlock mutex)
    fun run () = (worker () handle e => (leave (); raise e); leave ())
    val threads = List.tabulate (jobs, fn _ => Thread.fork (run, []))
    fun wait () = if !active = 0 then () else (ConditionVar.wait (exited, mutex); wait ())
    fun join () =
      if List.exists Thread.isActive threads then (OS.Process.sleep (Time.fromReal 0.05); join ()) else ()
  in
    Mutex.lock mutex; wait (); Mutex.unlock mutex;
    join ()
  end

fun set_proof_threads jobs =
  Base.pipeline_proof_threads :=
    (case Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_PROOF_THREADS") of
         SOME n => if n > 0 then n
                   else raise Base.Error ("HOLBUILD_PROOF_THREADS must be a positive integer, not " ^ Int.toString n)
       | NONE => Int.min (4, jobs))

fun create_schedule is_settled dat_hash_cache status (options : ProofSetup.build_options) tc project plan keys
                    toolchain_key jobs nodes =
  let
    val root = Base.project_artifact_root project
    val pipelining = LocalBuild.pipeline_enabled options
    val context_tactics = pipelining andalso HolbuildToolchain.has_context_tactics tc
    val key_index = HolbuildBuildPlan.build_key_index (Vector.foldr op:: [] nodes)
    fun node_id node = HolbuildBuildPlan.indexed_key_id key_index (HolbuildBuildPlan.key node)
    fun node id = Vector.sub (nodes, id)
    fun input_key id = HolbuildBuildPlan.input_key_for keys (node id)
    val outline_skips =
      ref (Binaryset.addList (Binaryset.empty String.compare, if pipelining then LocalBuild.read_outline_skips root else []))
    fun may_pipeline id =
      context_tactics andalso #kind (HolbuildBuildPlan.source_of (node id)) = HolbuildSourceIndex.TheoryScript andalso
      not (is_settled (node id)) andalso HolbuildBuildPlan.inputs_stand plan (node id) andalso
      LocalBuild.pipelinable options project plan (node id) andalso
      not (Binaryset.member (!outline_skips, input_key id))
    (* Before parents finish, the scheduler probes with private hashes so it never
       memoizes digests of outputs that another worker might replace. *)
    fun cuts_off {final} id =
      let
        val (deps_key, hashes) =
          if final then (ProofSetup.deps_output_key, dat_hash_cache)
          else (ProofSetup.probe_deps_output_key, Checkpoints.new_file_hash_cache ())
      in
        not (TheoryActions.force_node options project (node id)) andalso
        Option.isSome
          (LocalBuild.early_cutoff_metadata deps_key hashes (TheoryActions.allow_cache_timeout_discrepancy options (node id))
             (TheoryActions.checkpoint_policy_for_node options project (node id)) project plan (input_key id) toolchain_key (node id))
      end
      handle _ => false
    fun emit effect =
      case effect of
          Schedule.Discard {result = {stage_root, progress, ...} : LocalBuild.speculative_result, reason, ...} =>
            (Option.app (fn p => Progress.finish p (Progress.Discarded reason)) progress;
             Base.remove_tree stage_root)
        | Schedule.CommitReady (_, {progress, ...}) => Option.app Progress.commit_ready progress
        | Schedule.Skip {id, cause} => HolbuildStatus.skip status (Base.status_identity (node id)) cause
        | Schedule.NeverPipeline id =>
            (outline_skips := Binaryset.add (!outline_skips, input_key id);
             LocalBuild.add_outline_skip root (input_key id))
        | Schedule.Trace line => LocalBuild.pipeline_trace line
  in
    Schedule.create
      {deps = Vector.map (map node_id o HolbuildBuildPlan.direct_project_deps plan) nodes,
       name = HolbuildBuildPlan.logical_name o node, jobs = jobs,
       ranked = not (#restore_only options), fail_fast = #fail_fast options, pipelining = pipelining,
       (* Under machine memory admission a child waiting ahead would hold a
          lease its late parent's build may need. *)
       allow_ahead = not (Option.isSome (!HolbuildMachineMemory.settings)),
       is_theory = fn id => #kind (HolbuildBuildPlan.source_of (node id)) = HolbuildSourceIndex.TheoryScript,
       has_failed_prefix = fn id =>
         not (is_settled (node id)) andalso
         (Checkpoints.node_has_failed_prefix_checkpoint project (node id) handle _ => false),
       may_pipeline = may_pipeline, cuts_off = cuts_off, emit = emit}
  end
in
fun build_parallel build_one is_settled is_failed dat_hash_cache status (options : ProofSetup.build_options)
                   tc project base_context plan keys toolchain_key jobs budget_state =
  let
    (* A serial up-to-date scan would repeat the unchanged prefix before workers can start. *)
    val selected = HolbuildBuildPlan.selected_nodes plan
    val nodes = Vector.fromList selected
    fun node id = Vector.sub (nodes, id)
    val root = Base.project_artifact_root project
    val pipelining = LocalBuild.pipeline_enabled options
    val outlines_dir = OS.Path.concat (root, ".holbuild/outline")
    val run_dir =
      OS.Path.concat (outlines_dir, LargeInt.toString (SysWord.toLargeInt (Posix.Process.pidToWord (Posix.ProcEnv.getpid ()))))
    val _ = if pipelining then Base.remove_tree outlines_dir else ()
    val _ = set_proof_threads jobs
    val checkpoints_possible = List.exists (LocalBuild.node_may_create_checkpoints options project) selected

    val mutex = Mutex.mutex ()
    val changed = ConditionVar.conditionVar ()
    (* The mutex guards these three. *)
    val schedule = create_schedule is_settled dat_hash_cache status options tc project plan keys toolchain_key jobs nodes
    val failures = ref ([] : (string * exn) list)
    (* Built nodes refreshing the checkpoint budget, one at a time: the head has
       its turn. No work starts between its look at what is building and the end
       of its eviction. *)
    val refreshing = ref ([] : int list)

    fun locked f =
      (Mutex.lock mutex; f () before Mutex.unlock mutex)
      handle e => (Mutex.unlock mutex; raise e)
    fun update f = locked (fn () => f () before ConditionVar.broadcast changed)
    fun wait_until ready = if ready () then () else (ConditionVar.wait (changed, mutex); wait_until ready)

    fun next_work () =
      let
        val worker = Thread.self ()
        fun next () =
          (wait_until (fn () => Schedule.stopped schedule orelse null (!refreshing));
           case Schedule.next schedule (fn () => HolbuildProcessGroup.kill_thread_children worker) of
               Schedule.Work work => SOME work
             | Schedule.Finished => NONE
             | Schedule.Wait => (ConditionVar.wait (changed, mutex); next ()))
      in locked next end

    fun outline_base gen = OS.Path.concat (run_dir, Int.toString gen)
    fun load_view view = LocalBuild.outline_view root (map (fn (id, base) => (node id, base)) view)
    fun error_of run = (run (); NONE) handle e => SOME (build_error_message e)

    fun run_outline (run as {id, gen}) view =
      let
        val base = outline_base gen
        val error = error_of (fn () => LocalBuild.build_outline project plan (load_view view) base (node id))
      in
        update (fn () => Schedule.outline_finished schedule run {base = base, error = error})
      end

    fun publish_theory_outline (run as {id, gen}) stage =
      let
        val base = outline_base gen
        fun publish view =
          case error_of (fn () => LocalBuild.install_theory_outline root plan (load_view view) stage base (node id)) of
              SOME error => update (fn () => Schedule.outline_not_published schedule run error)
            | NONE =>
                let val unchanged = not (Option.isSome (LocalBuild.outline_mismatch root run_dir base (node id)))
                in update (fn () => Schedule.outline_published schedule run {base = base, unchanged = unchanged}) end
      in
        Option.app publish (locked (fn () => Schedule.attempt_view schedule run))
      end

    (* The first call for a theory checks whether it would build from source,
       outside the lock: the check may copy a remote cache entry. *)
    fun is_cold id =
      case locked (fn () => Schedule.known_cold schedule id) of
          SOME cold => cold
        | NONE =>
            let val cold = LocalBuild.builds_from_source options project keys (node id)
            in locked (fn () => Schedule.note_cold schedule id cold); cold end

    (* Where the attempt loads a late parent from, once it is there. *)
    fun arrived run (late as {parent, ...} : Schedule.late_parent) =
      let val stem = Base.load_stem (node parent)
      in
        case update (fn () => Schedule.late_parent_arrived schedule run late) of
            Schedule.Built => SOME stem
          | Schedule.Outlined base => SOME (LocalBuild.outline_path root base stem)
          | Schedule.Pending => NONE
          | Schedule.Gone reason => raise LocalBuild.AheadAbandoned reason
      end

    fun load_ahead (run as {gen, ...}) progress outlines late =
      let
        val dir = OS.Path.concat (run_dir, "ahead-" ^ Int.toString gen)
        val parents = map (fn late as {parent, ...} : Schedule.late_parent => (node parent, late)) late
        fun late_node stem = List.find (fn (parent, _) => Base.load_stem parent = stem) parents
        fun stand_in parent = LocalBuild.outline_path root dir (Base.load_stem parent)
        fun view stem = case late_node stem of SOME (parent, _) => SOME (stand_in parent) | NONE => outlines stem
        fun arrived_node parent = arrived run (#2 (valOf (late_node (Base.load_stem parent))))
        fun note_wait parent waiting = Option.app (fn p => Progress.parent_wait p parent waiting) progress
        fun load action stage =
          load_ahead_with_parent_wait note_wait
            {tc = tc, root = root, plan = plan, base_context = base_context, view = view, dir = dir,
             late = map #1 parents, stand_in = stand_in, check = fn () => (),
             observe_child = fn observation => Option.app (fn p => Progress.observe_child p stage observation) progress,
             arrived = arrived_node} action stage
      in {view = view, load = SOME load, clean = fn () => Base.remove_tree dir} end

    fun run_attempt (run as {id, gen}) view late =
      let
        val progress =
          if HolbuildStatus.show_build_attempts status then SOME (Progress.create status (Base.status_identity (node id)) gen)
          else NONE
        val outlines = load_view view
        val {view, load, clean} =
          if null late then {view = outlines, load = NONE, clean = fn () => ()}
          else load_ahead run progress outlines late
        fun build () =
          (if #use_cache options then LocalBuild.write_proof_runtime_module tc else ();
          build_speculative_observed {progress = progress, report_after_failure = false}
            {check = fn () => (), observe_child = fn _ => (), current_log_dir = NONE,
             make_action = TheoryActions.theory_action} options tc project
            base_context plan keys toolchain_key run_dir view (Int.toString gen) (publish_theory_outline run) load (node id))
        val outcome =
          (if not (is_cold id) then Schedule.NotCold
           else
             let val result = build ()
             in Schedule.Succeeded {result = result, withheld_outline = Base.withheld_outline (#stage result)} end)
          handle LocalBuild.AheadAbandoned reason => Schedule.Abandoned reason
               | e => Schedule.Failed (build_error_message e)
        fun report p accepted =
          case (accepted, outcome) of
              (_, Schedule.Succeeded _) => ()
            | (_, Schedule.NotCold) => ()
            | (false, _) => Progress.finish p (Progress.Discarded "attempt no longer needed")
            | (true, Schedule.Failed error) => Progress.finish p (Progress.Failed (HolbuildStatus.failure_error error))
            | (true, Schedule.Abandoned reason) => Progress.finish p (Progress.Abandoned reason)
      in
        Option.app Progress.execution_finished progress;
        clean ();
        update (fn () =>
          let val accepted = Schedule.attempt_finished schedule run outcome
          in Option.app (fn p => report p accepted) progress end)
      end

    fun check_gate id =
      let
        fun mismatch base =
          if #kind (HolbuildBuildPlan.source_of (node id)) = HolbuildSourceIndex.TheoryScript
          then LocalBuild.outline_mismatch root run_dir base (node id)
          else NONE
        fun check base =
          let val mismatch = mismatch base
          in update (fn () => Schedule.gate_checked schedule id {mismatch = mismatch}) end
      in
        Option.app check (locked (fn () => Schedule.open_gate schedule id))
      end

    (* A child resumes only its own heap, so only what is building needs its
       checkpoints. That includes this node and those waiting for their turn. *)
    fun refresh_checkpoints id =
      let
        fun wait_for_turn () = (refreshing := !refreshing @ [id]; wait_until (fn () => hd (!refreshing) = id))
        fun end_turn () = refreshing := List.filter (fn other => other <> id) (!refreshing)
        fun protected_bases () =
          Binaryset.listItems
            (Binaryset.addList (Binaryset.empty String.compare,
                                map (Checkpoints.checkpoint_base project o node) (Schedule.building schedule)))
        fun refresh () =
          let val protected = locked (fn () => (wait_for_turn (); protected_bases ()))
          in
            Option.app (fn state => LocalBuild.refresh_checkpoint_budget_after_node state project (node id) protected)
              budget_state;
            update (fn () => (Schedule.built schedule id; end_turn ()))
          end
      in
        refresh () handle e => (update end_turn; raise e)
      end

    fun complete_build id saves_checkpoints =
      (if pipelining then check_gate id else ();
       if saves_checkpoints then refresh_checkpoints id
       else update (fn () => (wait_until (fn () => null (!refreshing)); Schedule.built schedule id)))

    fun add_failure name e = failures := (name, e) :: !failures
    fun fail record =
      if update (fn () => null (!failures) before record ()) andalso #fail_fast options
      then HolbuildToolchain.cleanup_active_children () else ()

    fun fail_build id e =
      let val known = is_failed (node id)
      in
        fail (fn () =>
            (if known then () else add_failure (HolbuildBuildPlan.logical_name (node id)) e;
             Schedule.failed schedule {id = id, known = known}))
      end

    (* The build says whether it saves checkpoints. *)
    fun build_node id build =
      case SOME (build ())
           handle e =>
             (report_build_failure status (node id) e handle IO.Io _ => ();
              fail_build id (reported_failure e);
              NONE) of
          SOME saves_checkpoints => complete_build id saves_checkpoints
        | NONE => ()

    fun run work =
      case work of
          Schedule.Outline (run, view) => run_outline run view
        | Schedule.Attempt (run, view, late) => run_attempt run view late
        | Schedule.Commit ({id, ...}, result) =>
            let
              val progress = #progress result
              fun discard reason = Option.app (fn p => Progress.finish p (Progress.Discarded reason)) progress
              fun commit () =
                (Option.app Progress.commit_started progress;
                 ignore (build_one (SOME result) (node id));
                 discard "staged result was bypassed";
                 Base.remove_tree (#stage_root result);
                 false)
                handle e => (discard "publication failed"; raise e)
            in
              (* A pipelined commit saves no checkpoints. *)
              build_node id commit
            end
        | Schedule.Build id =>
            build_node id
              (fn () =>
                  let val outcome = build_one NONE (node id)
                  in
                    checkpoints_possible andalso
                    LocalBuild.outcome_may_create_checkpoints options project (node id) outcome
                  end)

    (* An error outside a node's own build may leave the schedule half updated. *)
    fun worker () =
      let fun loop () = case next_work () of NONE => () | SOME work => (run work; loop ())
      in loop () handle e => fail (fn () => (Schedule.abort schedule; add_failure "build scheduler" e)) end
  in
    run_workers jobs worker;
    if pipelining then
      let val summary = Schedule.close schedule
      in Base.remove_tree run_dir; LocalBuild.pipeline_trace summary end
    else ();
    raise_build_failures (rev (!failures))
  end
end

fun dump_key_label key =
  String.translate (fn #"\000" => "\\0" | c => str c) key

fun dump_key_row toolchain_key plan keys node =
  let
    val key = HolbuildBuildPlan.key node
    val input_key = HolbuildBuildPlan.input_key_for keys node
    val dependency_key =
      case #kind (HolbuildBuildPlan.source_of node) of
          HolbuildSourceIndex.TheoryScript =>
            SOME (ProofSetup.dependency_input_context_key toolchain_key plan keys node)
        | _ => NONE
    val line =
      case dependency_key of
          SOME deps_key => String.concat [dump_key_label key, "\t", input_key, "\t", deps_key]
        | NONE => String.concat [dump_key_label key, "\t", input_key]
  in
    (key, line)
  end

fun compare_dump_rows ((left, _), (right, _)) = String.compare(left, right)

(* Tests fix the toolchain identity so the dump is portable across platform-built HOL binaries.
   Execution and cache lookup still use the real keys. *)
fun dump_toolchain_key () =
  case OS.Process.getEnv "HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY" of
      SOME key => if key = "" then NONE else SOME key
    | NONE => NONE

fun dump_keys_if_requested config_lines_for_node toolchain_key plan keys =
  case OS.Process.getEnv "HOLBUILD_DUMP_KEYS" of
      NONE => ()
    | SOME path =>
        let
          val (dump_toolchain, dump_keys) =
            case dump_toolchain_key () of
                NONE => (toolchain_key, keys)
              | SOME key => (key, HolbuildBuildPlan.input_keys config_lines_for_node key plan)
          val rows =
            HolbuildBuildPlan.sort_pairs compare_dump_rows
              (map (dump_key_row dump_toolchain plan dump_keys)
                   (HolbuildBuildPlan.selected_nodes plan))
          val text = String.concat (map (fn (_, line) => line ^ "\n") rows)
        in
          Base.write_text path text
        end

(* A node whose metadata already records its input key is most likely up to
   date, so fetching its entry would only download what the build won't use. *)
fun prefetch_key (options : ProofSetup.build_options) project keys node =
  let val input_key = HolbuildBuildPlan.input_key_for keys node
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.TheoryScript =>
          if Base.cache_enabled node andalso not (TheoryActions.force_node options project node) andalso
             not (LocalBuild.built_here_for project node input_key) then
            SOME input_key
          else NONE
      | _ => NONE
  end

fun transfer_all work items = ProofSetup.parallel_all 4 work items

val remote_probe_width = 16

fun prefetch_limit jobs =
  Option.getOpt (!HolbuildRemoteCacheConfig.prefetch_concurrency, Int.max (50, 2 * jobs))

(* Demand restores bypass the background prefetch queue. *)
fun start_remote_cache_prefetch (options : ProofSetup.build_options) project plan keys jobs no_entry =
  case HolbuildRemoteCacheConfig.url () of
      SOME url =>
        if not (#use_cache options) then (fn () => ())
        else
          let
            val root = TheoryCache.cache_root ()
            val nodes = List.filter (not o no_entry) (HolbuildBuildPlan.selected_nodes plan)
            fun prefetch node =
              case prefetch_key options project keys node of
                  SOME key => TheoryCache.prefetch_remote_cache_key (TheoryActions.node_cache_usable options project node) root url key
                | NONE => ()
            val limit = prefetch_limit jobs
            val _ = TheoryCache.cache_trace ("remote cache prefetch threads: " ^ Int.toString (Int.min (limit, length nodes)))
            val {add, stop, ...} = ProofSetup.start_background_pool limit prefetch
          in
            List.app add nodes;
            stop
          end
    | NONE => (fn () => ())

(* Stop drops pending copies and joins in-flight ones; the build will prefetch the rest. *)
fun start_remote_exec_prefetch (options : ProofSetup.build_options) project node_of jobs keys =
  let val none = {add = fn _ => (), drain = fn () => (), stop = fn () => ()}
  in
    case HolbuildRemoteCacheConfig.url () of
        SOME url =>
          if not (#use_cache options) then none
          else
            let
              fun usable key =
                case node_of key of
                    SOME node => TheoryActions.node_cache_usable options project node
                  | NONE => (fn _ => true)
              val pool as {add, ...} =
                ProofSetup.start_background_pool (prefetch_limit jobs)
                  (fn key => TheoryCache.prefetch_remote_cache_key (usable key) (TheoryCache.cache_root ()) url key)
            in
              List.app add keys;
              pool
            end
      | NONE => none
  end

type settled = {nodes : (string, string) Binarymap.dict, dat_hash_cache : Checkpoints.file_hash_cache}

(* Skip nodes whose outputs the batch or deferred settlement can change, and their dependents.
   A checked node is only settled if its dependencies were also up to date. *)
fun start_settled_check (options : ProofSetup.build_options) tc project plan keys toolchain_key jobs batch_keys deferred =
  let
    fun input_key node = HolbuildBuildPlan.input_key_for keys node
    val key = HolbuildBuildPlan.key
    val in_batch = Binaryset.addList (Binaryset.empty String.compare, batch_keys)
    val deferred = Binaryset.addList (Binaryset.empty String.compare, deferred)
    val (outside, cone) =
      List.foldl
        (fn (node, (outside, cone)) =>
            if Binaryset.member (in_batch, input_key node) orelse Binaryset.member (deferred, key node) orelse
               List.exists (fn dep => Binaryset.member (cone, key dep)) (HolbuildBuildPlan.direct_project_deps plan node)
            then (outside, Binaryset.add (cone, key node))
            else (node :: outside, cone))
        ([], Binaryset.empty String.compare) (HolbuildBuildPlan.selected_nodes plan)
    val outside = rev outside
    val dat_hash_cache = Checkpoints.new_file_hash_cache ()
    val passed = ref (Binarymap.mkDict String.compare)
    val passed_mutex = Mutex.mutex ()
    fun check node =
      let val policy = LocalBuild.node_policy options project node
      in
        if not (TheoryActions.force_node options project node) andalso not (Base.always_reexecute node) andalso
           not (ProofSetup.trace_steps policy) andalso
           (case TheoryActions.up_to_date_metadata dat_hash_cache (TheoryActions.allow_cache_timeout_discrepancy options node) policy
                   project plan (input_key node) node of
                SOME text => not (TheoryActions.metadata_needs_rewrite (#emit_output_hashes options) node text)
              | NONE => false)
        then
          (Mutex.lock passed_mutex;
           passed := Binarymap.insert (!passed, key node, input_key node);
           Mutex.unlock passed_mutex)
        else ()
      end
    val batch_ancestors =
      List.filter (fn node => not (Binaryset.member (cone, key node)))
        (HolbuildBuildPlan.selected_closure plan
           (List.filter (fn node => Binaryset.member (in_batch, input_key node)) (HolbuildBuildPlan.selected_nodes plan)))
    fun chunks [] = []
      | chunks nodes =
          let val n = Int.min (64, length nodes)
          in List.take (nodes, n) :: chunks (List.drop (nodes, n)) end
    val {add, drain, stop} = ProofSetup.start_background_pool (Int.max (1, jobs)) (fn work => work ())
    fun settled () =
      let
        val _ = stop ()
        val passed = !passed
        fun up_to_date (node, settled) =
          case Binarymap.peek (passed, key node) of
              SOME checked_key =>
                if List.all (fn dep => Option.isSome (Binarymap.peek (settled, key dep)))
                     (HolbuildBuildPlan.direct_project_deps plan node)
                then Binarymap.insert (settled, key node, checked_key)
                else settled
            | NONE => settled
        val nodes = List.foldl up_to_date (Binarymap.mkDict String.compare) outside
        (* The restore may replace the other nodes' data, so it gets only these hashes. *)
        val hashes = Checkpoints.new_file_hash_cache ()
        fun keep_hash node =
          if Option.isSome (Binarymap.peek (nodes, key node)) andalso
             #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript
          then
            let val path = #data_path (Base.theory_outputs node)
            in
              case Binarymap.peek (!(#entries dat_hash_cache), path) of
                  SOME hash => #entries hashes := Binarymap.insert (!(#entries hashes), path, hash)
                | NONE => ()
            end
          else ()
      in
        List.app keep_hash outside;
        TheoryCache.cache_trace ("up to date during the batch: " ^ Int.toString (Binarymap.numItems nodes) ^ " of " ^
                     Int.toString (length outside) ^ " nodes outside it");
        {nodes = nodes, dat_hash_cache = hashes}
      end
  in
    (List.app (fn node => add (fn () => check node)) outside;
     List.app (fn nodes => add (fn () => ignore (ProofSetup.remember_output_digests project toolchain_key plan nodes))) (chunks batch_ancestors);
     {drain = drain, settled = settled})
    handle e => (stop (); raise e)
  end

(* Linux PSI reports system-wide CPU wait in microseconds. *)
fun cpu_pressure_total_us () =
  let
    val input = TextIO.openIn "/proc/pressure/cpu"
    val line = Option.getOpt (TextIO.inputLine input, "") before TextIO.closeIn input
  in
    Option.mapPartial (fn field => LargeInt.fromString (String.extract (field, size "total=", NONE)))
      (List.find (String.isPrefix "total=") (String.tokens Char.isSpace line))
  end
  handle IO.Io _ => NONE

fun trace_cpu_pressure_delta start =
  case (start, cpu_pressure_total_us ()) of
      (SOME before_us, SOME after_us) =>
        TheoryCache.cache_trace ("system cpu pressure some delta: " ^ LargeInt.toString (after_us - before_us) ^ "us")
    | _ => ()

(* Remote failures skip dependents. The caller reports the remote errors. *)
fun build_checked (settled : settled option) failed (options : ProofSetup.build_options) tc project plan keys toolchain_key jobs prepare_probe =
  let
    val cpu_pressure_start =
      if HolbuildStatus.cache_trace_enabled () then cpu_pressure_total_us () else NONE
    val budget_state =
      if #no_checkpoint_saves options then NONE
      else SOME (LocalBuild.create_checkpoint_budget_state project)
    val _ =
      Option.app
        (fn state =>
            (LocalBuild.register_checkpoint_budget_bases state
               (map (Checkpoints.checkpoint_base project) (HolbuildBuildPlan.selected_nodes plan));
             LocalBuild.enforce_checkpoint_budget_state_excluding state []))
        budget_state
    val _ = if #restore_only options orelse #no_checkpoint_saves options then () else LocalBuild.sweep_local_heap_store ()
    val base_context = TheoryCache.toolchain_base_context tc
    val _ = dump_keys_if_requested (TheoryActions.build_config_lines_for_node options project) toolchain_key plan keys
    (* Only for the input key it was checked for. *)
    fun is_settled node =
      case settled of
          SOME {nodes, ...} =>
            Binarymap.peek (nodes, HolbuildBuildPlan.key node) = SOME (HolbuildBuildPlan.input_key_for keys node)
        | NONE => false
    val failed = Binaryset.addList (Binaryset.empty String.compare, failed)
    fun is_failed node = Binaryset.member (failed, HolbuildBuildPlan.input_key_for keys node)
    val failed_cone =
      List.foldl
        (fn (node, cone) =>
            if is_failed node orelse
               List.exists (fn dep => Binaryset.member (cone, HolbuildBuildPlan.key dep))
                 (HolbuildBuildPlan.direct_project_deps plan node)
            then Binaryset.add (cone, HolbuildBuildPlan.key node)
            else cone)
        (Binaryset.empty String.compare) (HolbuildBuildPlan.selected_nodes plan)
    fun no_entry node =
      is_settled node orelse Binaryset.member (failed_cone, HolbuildBuildPlan.key node) orelse
      TheoryActions.check_only_node options node
    val dat_hash_cache =
      case settled of
          SOME {dat_hash_cache, ...} => dat_hash_cache
        | NONE => Checkpoints.new_file_hash_cache ()
    val _ =
      case settled of
          SOME _ =>
            List.app (fn node => if is_settled node then () else HolbuildBuildPlan.forget_output_digest plan node)
              (HolbuildBuildPlan.selected_nodes plan)
        | NONE => HolbuildBuildPlan.forget_output_digests plan
  in
    let
      val status = HolbuildStatus.create {total = length (HolbuildBuildPlan.selected_nodes plan), jobs = jobs}
      fun run () =
        let
          val stop_prefetch = start_remote_cache_prefetch options project plan keys jobs no_entry
          fun build_one speculated node =
            LocalBuild.build_one prepare_probe is_settled is_failed speculated dat_hash_cache status options tc project
              base_context plan keys toolchain_key node
          fun build_nodes () =
            if jobs <= 1 then build_serial build_one is_failed status options project plan budget_state
            else
              build_parallel build_one is_settled is_failed dat_hash_cache status options tc project base_context plan keys
                toolchain_key jobs budget_state
        in
          (build_nodes (); stop_prefetch ())
          handle e => (stop_prefetch (); raise e)
        end
    in
      (run (); HolbuildStatus.finish status;
       trace_cpu_pressure_delta cpu_pressure_start;
       Option.app
         (fn state =>
             (LocalBuild.finalize_checkpoint_budget_state_excluding state (!(#refreshed state)) [];
              LocalBuild.clear_checkpoint_index_dirty state))
         budget_state)
      handle e => (HolbuildStatus.finish status;
                   trace_cpu_pressure_delta cpu_pressure_start;
                   Option.app
                     (fn state =>
                         (LocalBuild.finalize_checkpoint_budget_state_excluding state true [];
                          LocalBuild.clear_checkpoint_index_dirty state))
                     budget_state;
                   raise e)
    end
  end

fun build options tc project plan toolchain_key jobs =
  build_checked NONE [] options tc project plan
    (HolbuildBuildPlan.input_keys (TheoryActions.build_config_lines_for_node options project)
       (HolbuildToolchain.action_toolchain_key tc (fn _ => toolchain_key)) plan)
    toolchain_key jobs (fn _ => NONE)

fun remote_restore_options restore_only ({use_cache, force_targets, checkpoint_targets, skip_checkpoints, no_checkpoint_saves, checkpoint_seconds, proof_steps,
                           proof_scope, node_tactic_timeouts, heavy_tactic_timeout, repl_on_failure, scan_failures,
                           emit_output_hashes, allow_cache_timeout_discrepancy, strict_cache_timeout_targets,
                           trknl, fail_fast, all_checkpoints, promote_preload,
                           check_only_targets, probes_may_follow, goal_differences, ...} : ProofSetup.build_options)
    : ProofSetup.build_options =
  {use_cache = use_cache, force = ProofSetup.ForceNone, force_targets = force_targets,
   checkpoint_targets = checkpoint_targets, check_only_targets = check_only_targets, skip_checkpoints = skip_checkpoints,
   no_checkpoint_saves = no_checkpoint_saves, checkpoint_seconds = checkpoint_seconds,
   proof_steps = proof_steps, proof_scope = proof_scope,
   node_tactic_timeouts = node_tactic_timeouts, heavy_tactic_timeout = heavy_tactic_timeout,
   trace_steps = false, repl_on_failure = repl_on_failure, scan_failures = scan_failures,
   emit_output_hashes = emit_output_hashes,
   allow_cache_timeout_discrepancy = allow_cache_timeout_discrepancy,
   strict_cache_timeout_targets = strict_cache_timeout_targets, trknl = trknl,
   restore_only = restore_only, fail_fast = if restore_only then false else fail_fast,
   all_checkpoints = all_checkpoints, promote_preload = promote_preload,
   probes_may_follow = probes_may_follow, goal_differences = goal_differences}

(* Settle only after all dependencies have their final outputs; publish reused entries at the next export. *)
fun settle_deferred (settled : settled option) (options : ProofSetup.build_options) tc project plan keys toolchain_key deferred =
  let
    val options = remote_restore_options true options
    val base_context = TheoryCache.toolchain_base_context tc
    val {nodes = checked, dat_hash_cache} =
      Option.getOpt (settled, {nodes = Binarymap.mkDict String.compare, dat_hash_cache = Checkpoints.new_file_hash_cache ()})
    fun is_checked node =
      Binarymap.peek (checked, HolbuildBuildPlan.key node) = SOME (HolbuildBuildPlan.input_key_for keys node)
    val passed = ref checked
    val deferred = Binaryset.addList (Binaryset.empty String.compare, deferred)
    val nodes = List.filter (fn node => Binaryset.member (deferred, HolbuildBuildPlan.key node))
                  (HolbuildBuildPlan.selected_nodes plan)
    val needed =
      Binaryset.addList (deferred, map HolbuildBuildPlan.key (List.concat
        (map (HolbuildBuildPlan.transitive_project_deps plan) nodes)))
    val unsettled = ref (Binaryset.empty String.compare)
    val local_build_needed = !HolbuildHolSharedCache.local_build_needed
    fun settle node =
      let val key = HolbuildBuildPlan.key node
      in
        if not (Binaryset.member (needed, key)) orelse is_checked node then false
        else if not (HolbuildBuildPlan.inputs_stand plan node) orelse
                List.exists (fn dep => Binaryset.member (!unsettled, HolbuildBuildPlan.key dep))
                  (HolbuildBuildPlan.direct_project_deps plan node) then
          (unsettled := Binaryset.add (!unsettled, key); false)
        else
          (ignore (LocalBuild.build_node NONE dat_hash_cache options tc project base_context plan keys toolchain_key node);
           HolbuildBuildPlan.forget_output_digest plan node;
           passed := Binarymap.insert (!passed, key, HolbuildBuildPlan.input_key_for keys node);
           Binaryset.member (deferred, key))
          handle Base.Error _ => (unsettled := Binaryset.add (!unsettled, key); false)
               | Base.BuildFailure _ => (unsettled := Binaryset.add (!unsettled, key); false)
      end
    fun forget_unchecked_digests () =
      List.app (fn node => if is_checked node then () else HolbuildBuildPlan.forget_output_digest plan node)
        (HolbuildBuildPlan.selected_nodes plan)
    val _ = forget_unchecked_digests ()
    val _ = LocalBuild.publish_aliases := false
    val reused = length (List.filter settle (HolbuildBuildPlan.selected_nodes plan))
                 handle e => (LocalBuild.publish_aliases := true; raise e)
  in
    LocalBuild.publish_aliases := true;
    (* Digests taken here go stale once the next batch's outputs land. *)
    forget_unchecked_digests ();
    HolbuildHolSharedCache.local_build_needed := local_build_needed;
    (reused, {nodes = !passed, dat_hash_cache = dat_hash_cache})
  end

(* When two selected nodes share an input key, choose the first in plan order. *)
fun node_with_input_key plan keys =
  let
    val index = ref NONE
    fun build () =
      List.foldl
        (fn (node, dict) =>
            let val key = HolbuildBuildPlan.input_key_for keys node
            in if Option.isSome (Binarymap.peek (dict, key)) then dict
               else Binarymap.insert (dict, key, node)
            end)
        (Binarymap.mkDict String.compare) (HolbuildBuildPlan.selected_nodes plan)
  in
    fn input_key =>
      let
        val dict = case !index of
                       SOME dict => dict
                     | NONE => let val dict = build () in index := SOME dict; dict end
      in Binarymap.peek (dict, input_key) end
  end

(* A marked build's handles are in the logs of its actions. A log fetched on
   more than one path (restore, diagnosis) prints its handles once, when the
   build ends; a log that must hold a block and doesn't fails the build at once,
   before anything falls back to a local build. *)
val printed_probe_handles = ref (Redblackset.empty String.compare)
val held_probe_blocks : string list list ref = ref []
val probe_mutex = Mutex.mutex ()
fun hold_probe_log required path =
  case Base.probe_handle_block (Base.read_text path) of
      SOME block =>
        (Mutex.lock probe_mutex;
         held_probe_blocks := block :: !held_probe_blocks;
         Mutex.unlock probe_mutex)
    | NONE =>
        if required then raise Base.Error ("the build log of a marked action has no probe-points block: " ^ path)
        else ()
fun print_probe_logs () =
  let
    val blocks = rev (!held_probe_blocks) before held_probe_blocks := []
    fun print line =
      if Redblackset.member (!printed_probe_handles, line) then ()
      else (printed_probe_handles := Redblackset.add (!printed_probe_handles, line);
            HolbuildStatus.message_stdout (line ^ "\n"))
  in
    List.app (List.app print) blocks
  end

(* A failure's log its batch event carried (log_inline) is in the local
   blob store already. *)
fun download_remote_log log trace log_sha256 =
  if HolbuildCache.is_regular_entry log andalso
     (HolbuildFileUtil.hash_regular log = log_sha256 handle IO.Io _ => false)
  then SOME log
  else
    (Base.ensure_parent log;
     Base.remove_file log;
     Option.app Base.remove_file trace;
     (if HolbuildHash.valid_sha256 log_sha256 andalso
         HolbuildCache.fetch_blob (HolbuildCache.cache_root ()) {hash = log_sha256, dst = log} = HolbuildCacheBackend.Hit
      then SOME log
      else
        case HolbuildRemoteCacheConfig.url () of
            NONE => NONE
          | SOME url =>
              case HolbuildRemoteCache.required (fn () =>
                     HolbuildRemoteCache.fetch_unlisted_blob (HolbuildRemoteCache.remote url)
                       {hash = log_sha256, dst = log}) of
                  HolbuildCacheBackend.Hit => SOME log
                | _ => (Base.remove_file log; NONE))
     handle e => (Base.remove_file log; raise e))

fun retain_log_probes required path =
  (if required orelse !Base.show_probe_handles then hold_probe_log required path else (); path)

fun fetch_remote_log log trace log_sha256 =
  Option.map (retain_log_probes false) (download_remote_log log trace log_sha256)

fun current_log_dir project node =
  Checkpoints.current_log_dir (Base.project_artifact_root project) (Base.package node) (Base.logical_name node)

fun build_log_path project node = Checkpoints.current_build_log (current_log_dir project node)

fun proof_trace_log_path project node = Checkpoints.current_proof_trace_log (current_log_dir project node)

fun remove_current_build_log project node =
  (Base.remove_file (build_log_path project node);
   Base.remove_file (proof_trace_log_path project node))

fun fetch_remote_build_log_in dir sha =
  fetch_remote_log (Checkpoints.current_build_log dir) (SOME (Checkpoints.current_proof_trace_log dir)) sha

fun fetch_remote_build_log project node = fetch_remote_build_log_in (current_log_dir project node)

(* Name an unassigned batch log by its validated hash, leaving theory logs alone. *)
fun fetch_remote_batch_log project log_sha256 =
  if not (HolbuildHash.valid_sha256 log_sha256)
  then raise Base.Error ("the coordinator named a malformed log hash: " ^ log_sha256)
  else
    fetch_remote_log
      (OS.Path.concat(OS.Path.concat(Base.project_artifact_root project, ".holbuild/logs/remote"), log_sha256 ^ ".log"))
      NONE log_sha256

fun report_batch_log project theory log_sha256 =
  let
    fun warn_log reason = Base.warn ("remote execution: could not fetch the build log of " ^ theory ^ ": " ^ reason)
  in
    (case fetch_remote_batch_log project log_sha256 of
         SOME path => HolbuildStatus.message_stderr (TheoryCache.child_log_detail path ^ "\n")
       | NONE => warn_log "the remote cache doesn't hold it")
    handle HolbuildRemoteCache.Unavailable reason => warn_log reason
         | Base.Error reason => warn_log reason
         | OS.SysErr (reason, _) => warn_log reason
         | e as IO.Io _ => warn_log (General.exnMessage e)
  end

fun marked_node options project node =
  ProofSetup.probe_points_enabled (TheoryActions.checkpoint_policy_for_node options project node)

fun build_log_theory node = Base.package node ^ ":" ^ Base.logical_name node

local
  val empty = Redblackmap.mkDict String.compare : (string, string) Redblackmap.dict
  val pending = ref (SOME empty)
  val mutex = Mutex.mutex ()
  fun with_pending f =
    (Mutex.lock mutex; (f () before Mutex.unlock mutex)
     handle e => (Mutex.unlock mutex; raise e))
in
  fun clear_pending_remote_logs () =
    with_pending (fn () => pending := Option.map (fn _ => empty) (!pending))

  fun finish_pending_remote_log key =
    with_pending (fn () => pending := Option.map
      (fn logs => #1 (Redblackmap.remove (logs, key)) handle Redblackmap.NotFound => logs) (!pending))

  fun accept_remote_completion (key, theory, sha) =
    with_pending (fn () =>
      case !pending of
          NONE => false
        | SOME logs =>
            (Option.app (fn _ => pending := SOME (Redblackmap.insert (logs, key, theory))) sha; true))

  (* Close the tracker with the snapshot, and release its mutex before printing. *)
  fun warn_interrupted_remote_logs () =
    let val logs = with_pending (fn () => !pending before pending := NONE)
    in
      Option.app (Redblackmap.app (fn (_, theory) =>
        Base.warn ("could not fetch the remote build log for " ^ theory ^ " (interrupted before log recovery finished)")))
        logs
    end
end

fun fetch_completed_build_log {required, marked} project node key sha =
  let
    val log = build_log_path project node
    val missing = "could not fetch the remote build log for " ^ build_log_theory node
    fun failed e =
      (Base.warn missing; finish_pending_remote_log key; if required then raise e else NONE)
    val downloaded =
      (case download_remote_log log (SOME (proof_trace_log_path project node)) sha of
           path as SOME _ => path
         | NONE => raise Base.Error missing)
      handle e as HolbuildRemoteCache.Unavailable _ => failed e
           | e as Base.Error _ => failed e
           | e as OS.SysErr _ => failed e
           | e as IO.Io _ => failed e
  in
    Option.map (fn path => (finish_pending_remote_log key; retain_log_probes marked path)) downloaded
  end

exception RequiredMarkedLog of exn

fun is_required_marked_log_error (RequiredMarkedLog _) = true
  | is_required_marked_log_error _ = false

fun check_marked_log marked restore =
  if not marked then restore ()
  else restore ()
    handle e as Base.Error _ => raise RequiredMarkedLog e
         | HolbuildRemoteCache.Unavailable reason => raise RequiredMarkedLog (Base.Error reason)
         | e as OS.SysErr _ => raise RequiredMarkedLog e
         | e as IO.Io _ => raise RequiredMarkedLog e

fun attempt_log_restores restore items =
  let
    val results = Array.array (length items, (NONE, NONE))
    val indexed = ListPair.zip (List.tabulate (length items, fn i => i), items)
    fun attempt item =
      (restore item, NONE)
      handle e as RequiredMarkedLog _ => (NONE, SOME e)
           | e as Base.Error _ => (NONE, SOME e)
           | e as HolbuildRemoteCache.Unavailable _ => (NONE, SOME e)
           | e as OS.SysErr _ => (NONE, SOME e)
           | e as IO.Io _ => (NONE, SOME e)
  in
    ProofSetup.parallel_all remote_probe_width (fn (i, item) => Array.update (results, i, attempt item)) indexed;
    Array.foldr op:: [] results
  end

fun completed_log_restores (results : ('a option * exn option) list) =
  case List.mapPartial #2 results of
      e :: _ => raise e
    | [] => List.mapPartial #1 results

fun missing_required_log node reported =
  (if reported then "remote batch reported no log hash for required theory "
   else "remote batch did not execute the required theory ") ^ build_log_theory node

(* A passing theory's log can still report a proof step that needed a retry. *)
fun restore_finished_build_logs {require_marked} (options : ProofSetup.build_options) project plan keys logs =
  let
    val theories = List.filter
      (fn node => #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript)
      (HolbuildBuildPlan.selected_nodes plan)
    val nodes = List.foldl
      (fn (node, table) => Redblackmap.insert (table, HolbuildBuildPlan.input_key_for keys node, node))
      (Redblackmap.mkDict String.compare) theories
    fun reported (key, sha) =
      Option.map (fn node => (node, key, sha)) (Redblackmap.peek (nodes, key))
    fun restore (node, key, log) =
      let
        val policy = TheoryActions.checkpoint_policy_for_node options project node
        val _ = if ProofSetup.trace_steps policy then Base.remove_file (proof_trace_log_path project node) else ()
        (* A marked target that passed has its handles in this log only. *)
        val marked = require_marked key andalso ProofSetup.probe_points_enabled policy
      in
        check_marked_log marked (fn () => case log of
            NONE => (remove_current_build_log project node;
                     if marked then raise Base.Error (missing_required_log node true) else NONE)
          | SOME sha => fetch_completed_build_log {required = marked, marked = marked} project node key sha)
      end
  in
    Base.detail_time_phase "build.remote_failure.finished_logs"
      (fn () => ignore (completed_log_restores (attempt_log_restores restore (List.mapPartial reported logs))))
  end

fun requires_remote_log options project node marked =
  marked orelse TheoryActions.force_node options project node orelse
  ProofSetup.trace_steps (TheoryActions.checkpoint_policy_for_node options project node)

(* Logs belong to this execution, not the cached theory entry. *)
fun restore_remote_build_logs (options : ProofSetup.build_options) tc project plan keys toolchain_key logs runs executed_log echo_once =
  let
    val log_table = List.foldl
      (fn ((key, sha), table) => Redblackmap.insert (table, key, sha))
      (Redblackmap.mkDict String.compare) logs
    fun marked node = executed_log (HolbuildBuildPlan.input_key_for keys node) andalso marked_node options project node
    (* A marked target served whole from a cache ran nothing and has no log. *)
    fun required_log node = requires_remote_log options project node (marked node)
    fun restore node =
      let
        val traced = ProofSetup.trace_steps (TheoryActions.checkpoint_policy_for_node options project node)
        val marked = marked node
        val required = requires_remote_log options project node marked
        val key = HolbuildBuildPlan.input_key_for keys node
        val reported = Redblackmap.peek (log_table, key)
      in
        check_marked_log marked (fn () => case Option.join reported of
            NONE =>
              (if required orelse Option.isSome reported then remove_current_build_log project node else ();
               if required then
                 raise Base.Error (missing_required_log node (Option.isSome reported))
               else NONE)
          | SOME sha =>
              let
                val ran = if required andalso List.exists (fn run => run = (key, sha)) runs then SOME sha else NONE
              in
                Option.map (fn path => (node, traced, path, ran))
                  (fetch_completed_build_log {required = required, marked = marked} project node key sha)
              end)
      end
    (* Check all required logs before printing any trace: a missing one may
       send the whole build back to local execution. *)
    val theories = List.filter
      (fn node => #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript)
      (HolbuildBuildPlan.selected_nodes plan)
    (* A retry must only publish traces from logs validated in this restore. *)
    val required_theories = List.filter required_log theories
    val _ = List.app (Base.remove_file o proof_trace_log_path project) required_theories
    (* Fetch required logs first so an optional outage cannot put the transport into cooldown.
       Retain failures until both passes have accounted for their logs. *)
    fun optional_log node =
      not (required_log node) andalso
      Redblackmap.inDomain (log_table, HolbuildBuildPlan.input_key_for keys node)
    val required_results = attempt_log_restores restore required_theories
    val optional_results = attempt_log_restores restore (List.filter optional_log theories)
    val restored = completed_log_restores (required_results @ optional_results)
    fun note_run (node, _, path, ran) =
      let val key = HolbuildBuildPlan.input_key_for keys node
      in
        case ran of
            SOME sha =>
              (TheoryCache.note_remote_run key;
               if HolbuildStatus.json_mode () andalso TheoryCache.echo_child_logs () andalso echo_once (key, sha)
               then HolbuildStatus.message_stdout (Base.echoed_log (Base.read_text path)) else ())
          | NONE => TheoryCache.forget_remote_run key
      end
    fun report (node, traced, path, _) =
      if not traced then ()
      else
        case HolbuildTheoryDiagnostics.summarize_trace_steps path of
            NONE => ()
          | SOME summary =>
              let val trace = proof_trace_log_path project node
              in
                ignore (TheoryCache.preserve_log path trace);
                HolbuildStatus.message_stdout summary;
                HolbuildStatus.message_stdout ("proof step trace log: " ^ trace ^ "\n")
              end
  in
    List.app note_run restored;
    List.app report restored
  end

end
end

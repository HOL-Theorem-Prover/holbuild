structure HolbuildBuildExecScheduling =
struct
local
  structure Base = HolbuildBuildExecBase
  structure Checkpoints = HolbuildBuildExecCheckpointStorage
  structure TheoryCache = HolbuildBuildExecTheoryCache
  structure ProofSetup = HolbuildBuildExecProofSetup
  structure TheoryActions = HolbuildBuildExecTheoryActions
  structure LocalBuild = HolbuildBuildExecLocalBuild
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
fun load_ahead_locally {tc, root, base_context, view, dir, late, stand_in, arrived, check, observe_child,
                        load_stem, node_key, logical, literal_mldeps, preload_loads}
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
    fun resolve name = Option.map (fn (stem, order) => (LocalBuild.view_stem view stem, order)) (load_stem name)
    fun load (Base.LoadObject stem) = Base.LoadObject (LocalBuild.view_stem view (Base.in_root root stem))
      | load other = other
    fun write_parent_stand_in base parents_memo parent =
      let
        val stem = stand_in parent
        val predicted =
          LocalBuild.predicted_theory_loads
            {root = root, cwd = OS.FileSys.fullPath stage, holdir = OS.FileSys.fullPath (#holdir tc), base = base,
             resolve = resolve, parents_memo = parents_memo,
             parent = {logical = logical parent, loads = map load (preload_loads parent),
                       lib_manifests = []},
             literal_mldeps = literal_mldeps parent}
      in
        LocalBuild.write_stand_in {dir = dir, name = OS.Path.file stem, stem = stem, predicted = predicted}
      end
      handle e as LocalBuild.AheadAbandoned _ => raise e
           | e => raise LocalBuild.AheadAbandoned ("cannot predict the load manifest of " ^ logical parent ^ ": " ^
                                        General.exnMessage e)
    fun arrive (parent, from) = deliver_ahead_parent marker from (OS.Path.file (stand_in parent))
    val seen_waiting = ref ([] : string list)
    fun note_waiting parent =
      let val name = OS.Path.file (stand_in parent)
      in
        if List.exists (fn n => n = name) (!seen_waiting) orelse not (Checkpoints.file_exists (marker ("waiting-" ^ name))) then ()
        else (seen_waiting := name :: !seen_waiting;
              LocalBuild.pipeline_trace ("ahead waiting: " ^ #logical action ^ " for " ^ logical parent))
      end
    fun poll [] = check ()
      | poll pending =
          let
            val _ = check ()
            val came = List.mapPartial (fn parent => Option.map (fn from => (parent, from)) (arrived parent)) pending
            fun has_come parent = List.exists (fn (p, _) => node_key p = node_key parent) came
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

fun build_speculative {check, observe_child, current_log_dir, tc, root, checkout, base_context, policy}
                      run_dir view name on_outline ahead {action = original_action, source_text} =
  let
    val policy = LocalBuild.speculative_policy policy
    val key = #input_key (original_action : Base.theory_action) ^ ".spec" ^ name
    val action = LocalBuild.speculative_action root view key original_action
    val stage = TheoryActions.action_stage root action
    val checkpoint_root = OS.Path.concat(run_dir, "checkpoints/" ^ name)
    val log_dir = getOpt (current_log_dir, OS.Path.concat (run_dir, "logs/" ^ name))
    val snapshot_dir = OS.Path.concat (run_dir, "sources/" ^ name)
    val snapshot = OS.Path.concat (snapshot_dir, OS.Path.file (#source_file action))
    fun run deferred () =
      let
        val generated_metadata =
          LocalBuild.with_outline_watch stage (fn () => on_outline stage)
            (fn () =>
                LocalBuild.run_theory_action_checkpoints check (fn () => ()) observe_child NONE NONE NONE
                  (SOME {log_dir = log_dir, time_steps = isSome current_log_dir}) false policy tc root checkout checkpoint_root base_context NONE
                  action {original_source = source_text, script_source = deferred, completion_checkout = NONE}
                  (LocalBuild.action_checkpoints_at snapshot NONE tc policy checkpoint_root action deferred))
        val _ =
          if Checkpoints.path_exists (Base.stage_finalized_marker stage) then ()
          else raise Base.Error ( #logical action ^ ": the pipelined build ended before its deferred proofs were finalized")
      in
        {stage_root = Checkpoints.stage_root_at root key, stage = stage, log_dir = log_dir,
         generated_metadata = generated_metadata}
      end
    fun build () =
      let
        val _ = Base.ensure_dir snapshot_dir
        val _ = Base.write_text snapshot source_text
        val deferred =
          if ProofSetup.proof_steps_enabled policy then source_text
          else LocalBuild.deferred_source (ProofSetup.has_suspension_pruning tc) source_text
                 (ProofSetup.discover_theorem_boundaries_strict snapshot (#source_file action) source_text)
        val _ = if ProofSetup.proof_steps_enabled policy orelse not (ProofSetup.timed_declarations policy)
                then () else Base.write_text snapshot deferred
      in
        case ahead of
            NONE => run deferred ()
          | SOME start => start action stage log_dir (run deferred)
      end
  in
    (build () before Base.remove_tree snapshot_dir)
    handle e => (Base.remove_tree snapshot_dir; Base.remove_tree (Checkpoints.stage_root_at root key); raise e)
  end

fun build_failure e =
  case e of
      Base.BuildFailure failure => failure
    | Base.Error msg => HolbuildStatus.inferred_failure msg HolbuildStatus.no_debug_artifacts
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

fun build_serial prepare_probe is_settled is_failed dat_hash_cache status (options : ProofSetup.build_options)
                 tc project base_context plan keys toolchain_key budget_state =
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
              SOME (LocalBuild.build_one prepare_probe is_settled is_failed NONE dat_hash_cache status options tc project base_context plan keys toolchain_key node)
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
fun register_dependencies plan nodes node_id {remaining_deps, dependents, deps_of} =
  Vector.appi
    (fn (id, node) =>
        let val deps = map node_id (HolbuildBuildPlan.direct_project_deps plan node)
        in
          Array.update (remaining_deps, id, length deps);
          Array.update (deps_of, id, deps);
          List.app (fn dep => Array.update (dependents, dep, id :: Array.sub (dependents, dep))) deps
        end)
    nodes

(* Restore-only builds take ready nodes in list order and skip the O(N * E / 8) descendant counts. *)
fun rank_dependencies ranked node_count dependents =
  let
    val critical_depth = Array.array (node_count, ~1)
    fun depth id =
      if Array.sub (critical_depth, id) >= 0 then Array.sub (critical_depth, id)
      else
        let val d = List.foldl (fn (c, m) => Int.max (m, 1 + depth c)) 0 (Array.sub (dependents, id))
        in Array.update (critical_depth, id, d); d end
    val descendant_count = Array.array (node_count, 0)
    val _ =
      if not ranked then ()
      else
      let
        val width = (node_count + 7) div 8
        val sets = Array.array (node_count, NONE : Word8Array.array option)
        fun mark set id =
          Word8Array.update (set, id div 8,
                             Word8.orb (Word8Array.sub (set, id div 8), Word8.<< (0w1, Word.fromInt (id mod 8))))
        fun descendants id =
          case Array.sub (sets, id) of
              SOME set => set
            | NONE =>
                let val set = Word8Array.array (width, 0w0)
                in
                  List.app (fn c => let val below = descendants c
                                    in Word8Array.modifyi (fn (i, w) => Word8.orb (w, Word8Array.sub (below, i))) set;
                                       mark set c
                                    end)
                    (Array.sub (dependents, id));
                  Array.update (sets, id, SOME set);
                  set
                end
        fun bits w = if w = 0w0 then 0 else Word8.toInt (Word8.andb (w, 0w1)) + bits (Word8.>> (w, 0w1))
      in
        List.app (fn id => Array.update (descendant_count, id,
                                         Word8Array.foldl (fn (w, n) => n + bits w) 0 (descendants id)))
          (List.tabulate (node_count, fn id => id))
      end
    fun outranks (a, b) =
      depth a > depth b orelse (depth a = depth b andalso Array.sub (descendant_count, a) > Array.sub (descendant_count, b))

    fun first_matching matches skipped ids =
      case ids of
          [] => NONE
        | id :: rest =>
            if matches id then SOME (id, List.revAppend (skipped, rest))
            else first_matching matches (id :: skipped) rest

    fun best_matching matches ids =
      if not ranked then first_matching matches [] ids
      else
      case List.filter matches ids of
          [] => NONE
        | first :: rest =>
            let val best = List.foldl (fn (id, b) => if outranks (id, b) then id else b) first rest
            in SOME (best, List.filter (fn id => id <> best) ids) end
  in
    {depth = depth, best_matching = best_matching}
  end

fun failure_priority project is_settled nodes deps_of =
  let
    val node_count = Vector.length nodes
    val failed_prefix_priority = Array.array (node_count, false)
    val priority_focus = Array.array (node_count, false)
    val priority_focus_remaining = ref 0
    val priority_mode = ref false

    fun mark_priority_focus id =
      if Array.sub (priority_focus, id) then ()
      else
        (Array.update (priority_focus, id, true);
         priority_focus_remaining := !priority_focus_remaining + 1;
         List.app mark_priority_focus (Array.sub (deps_of, id)))

    fun mark_priority_root (id, node) =
      let val has = not (is_settled node) andalso
                    (Checkpoints.node_has_failed_prefix_checkpoint project node handle _ => false)
      in
        Array.update (failed_prefix_priority, id, has);
        if has then (priority_mode := true; mark_priority_focus id) else ()
      end

    val _ = Vector.appi mark_priority_root nodes
  in
    {failed_prefix_priority = failed_prefix_priority, priority_focus = priority_focus,
     priority_focus_remaining = priority_focus_remaining, priority_mode = priority_mode}
  end

datatype work =
    PlainWork of int
  | CommitWork of int * LocalBuild.speculative_result
  | OutlineWork of int * int * (HolbuildBuildPlan.node * string) list
  (* Each late parent's producer is its attempt generation or NONE for a plain build. *)
  | AttemptWork of int * int * (HolbuildBuildPlan.node * string) list * (int * int option) list

fun parallel_worker {next_work, worker_exit, run_outline, run_attempt, build_node, complete_build, finish_failure,
                     nodes, status} () =
  let
    fun loop () =
      case next_work () of
          NONE => worker_exit ()
        | SOME (OutlineWork (id, gen, view)) => (run_outline id gen view; loop ())
        | SOME (AttemptWork (id, gen, view, late)) => (run_attempt id gen view late; loop ())
        | SOME (CommitWork (id, result)) =>
            (* A pipelined commit saves no checkpoints. *)
            build id false (fn node => build_node (SOME result) node before Base.remove_tree (#stage_root result))
        | SOME (PlainWork id) => build id true (build_node NONE)
    and build id may_checkpoint run =
      let val node = Vector.sub (nodes, id)
      in
        ((complete_build id may_checkpoint node (run node);
          loop ())
         handle e =>
           ((report_build_failure status node e
             handle IO.Io _ => ());
            finish_failure id (reported_failure e);
            loop ()))
      end
  in
    loop ()
  end

fun run_workers jobs worker wait_workers_result =
  let
    val threads = List.tabulate (jobs, fn _ => Thread.fork (worker, []))
    val result = wait_workers_result ()
    fun join () =
      if List.exists Thread.isActive threads then (OS.Process.sleep (Time.fromReal 0.05); join ())
      else ()
  in
    join ();
    result
  end
in
fun build_parallel prepare_probe is_settled is_failed dat_hash_cache status options tc project base_context plan keys toolchain_key jobs budget_state =
  let
    (* A serial up-to-date scan would repeat the unchanged prefix before workers can start. *)
    val selected = HolbuildBuildPlan.selected_nodes plan
    val node_count = length selected
    val nodes = Vector.fromList selected
    val key_index = HolbuildBuildPlan.build_key_index selected
    val remaining_deps = Array.array (node_count, 0)
    val dependents = Array.array (node_count, [] : int list)
    val ready = ref ([] : int list)
    val priority_ready_count = ref 0
    val mutex = Mutex.mutex ()
    val cv = ConditionVar.conditionVar ()
    val running = ref 0
    val priority_running = ref 0
    val completed = ref 0
    val active = ref jobs
    val active_nodes = Array.array (node_count, false)
    fun int_compare (left : int, right : int) =
      if left < right then LESS else if left > right then GREATER else EQUAL
    val active_ids : int Binaryset.set ref = ref (Binaryset.empty int_compare)
    (* Keep dispatch closed from the protected-family snapshot through eviction.
       Consecutive refreshes hand off directly to avoid a dispatch gap. *)
    val checkpoint_maintenance_owner = ref (NONE : int option)
    val checkpoint_maintenance_queue = ref ([] : int list)
    val failures = ref ([] : (string * exn) list)
    val skipped = Array.array (node_count, false)

    (* Each outline or attempt has a run-wide generation and its transitive outline dependencies. *)
    val pipelining = LocalBuild.pipeline_enabled options
    val root = Base.project_artifact_root project
    val run_dir =
      OS.Path.concat(root, ".holbuild/outline/" ^
                        LargeInt.toString (SysWord.toLargeInt (Posix.Process.pidToWord (Posix.ProcEnv.getpid ()))))
    datatype outline_state =
        ONone | OOff
      | ORunning of int * int Binaryset.set
      | OReady of int * string * int Binaryset.set
    datatype attempt_state =
        ANone | AOff
      | AQueued of int * int Binaryset.set
      | ARunning of int * int Binaryset.set
      | ADone of int * int Binaryset.set * LocalBuild.speculative_result
    datatype 'a speculation = Succeeded of 'a | NotCold | Failed of string | Abandoned of string
    val deps_of = Array.array (node_count, [] : int list)
    val committed = Array.array (node_count, false)
    val plain_started = Array.array (node_count, false)
    val outline = Array.array (node_count, ONone)
    val attempt = Array.array (node_count, ANone)
    val outline_owner = Array.array (node_count, NONE : (int * Thread.thread) option)
    val attempt_owner = Array.array (node_count, NONE : (int * Thread.thread) option)
    val cold = Array.array (node_count, NONE : bool option)
    val outline_unchanged = Array.array (node_count, false)
    val waiting_ahead = ref ([] : (int * int) list)
    val started_ahead = Array.array (node_count, false)
    val no_ahead = Array.array (node_count, false)
    (* A late parent's outline cannot tell whether its current on-disk outputs will cut off. *)
    val ahead_cuts_off = Array.array (node_count, NONE : bool option)
    val ahead_cap = Int.min (6, jobs div 3)
    val ahead_candidates = ref ([] : int list)
    val ahead_listed = Array.array (node_count, false)
    val outline_skips = ref (Binaryset.addList (Binaryset.empty String.compare,
                                          if pipelining then LocalBuild.read_outline_skips root else []))
    val next_gen = ref 0
    val outline_queue = ref ([] : (int * int) list)
    val attempt_queue = ref ([] : (int * int) list)
    val commit_queue = ref ([] : (int * LocalBuild.speculative_result) list)
    val counts = {outlines = ref 0, outline_failures = ref 0, gate_failures = ref 0,
                  attempt_failures = ref 0, withheld = ref 0}
    val _ = if pipelining then Base.remove_tree (OS.Path.concat(root, ".holbuild/outline")) else ()
    val _ = Base.pipeline_proof_threads :=
              (case Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_PROOF_THREADS") of
                   SOME n => if n > 0 then n
                             else raise Base.Error ("HOLBUILD_PROOF_THREADS must be a positive integer, not " ^ Int.toString n)
                 | NONE => Int.min (4, jobs))
    val context_tactics = pipelining andalso LocalBuild.has_context_tactics tc

    fun node_name id = HolbuildBuildPlan.logical_name (Vector.sub (nodes, id))

    fun node_id node = HolbuildBuildPlan.indexed_key_id key_index (HolbuildBuildPlan.key node)

    val checkpoints_possible = List.exists (LocalBuild.node_may_create_checkpoints options project) selected

    val empty_protected_bases : string Binaryset.set = Binaryset.empty String.compare

    fun mark_active_node id =
      (Array.update (active_nodes, id, true);
       active_ids := Binaryset.add (!active_ids, id))

    fun clear_active_node id =
      (Array.update (active_nodes, id, false);
       active_ids := (Binaryset.delete (!active_ids, id) handle Binaryset.NotFound => !active_ids))

    val _ = register_dependencies plan nodes node_id
      {remaining_deps = remaining_deps, dependents = dependents, deps_of = deps_of}
    val {depth, best_matching} = rank_dependencies (not (#restore_only options)) node_count dependents
    val {failed_prefix_priority, priority_focus, priority_focus_remaining, priority_mode} =
      failure_priority project is_settled nodes deps_of

    fun failed_prefix_priority_node id = Array.sub (failed_prefix_priority, id)

    fun add_ready id =
      (if failed_prefix_priority_node id then
         priority_ready_count := !priority_ready_count + 1
       else ();
       ready := id :: !ready)

    fun signal () = ConditionVar.broadcast cv
    fun lock () = Mutex.lock mutex
    fun unlock () = Mutex.unlock mutex

    fun priority_focus_node id = Array.sub (priority_focus, id)

    fun note_ready_pop priority =
      if priority then priority_ready_count := !priority_ready_count - 1 else ()

    fun pop_ready () =
      let
        fun take matches priority =
          case best_matching matches (!ready) of
              SOME (id, remaining) => (ready := remaining; note_ready_pop (priority id); SOME (id, priority id))
            | NONE => NONE
      in
        if null (!ready) then NONE
        else if !priority_mode andalso !priority_focus_remaining > 0 then
          take priority_focus_node failed_prefix_priority_node
        else
          (priority_mode := false;
           if !priority_ready_count > 0 andalso List.exists failed_prefix_priority_node (!ready) then
             take failed_prefix_priority_node (fn _ => true)
           else if !priority_running > 0 then NONE
           else take (fn _ => true) (fn _ => false))
      end

    fun is_theory id =
      #kind (HolbuildBuildPlan.source_of (Vector.sub (nodes, id))) = HolbuildSourceIndex.TheoryScript

    fun speculable id =
      let val node = Vector.sub (nodes, id)
      in
        context_tactics andalso is_theory id andalso not (is_settled node) andalso Array.sub (cold, id) <> SOME false andalso
        LocalBuild.pipelinable options project plan node andalso
        not (failed_prefix_priority_node id) andalso
        not (Binaryset.member (!outline_skips, HolbuildBuildPlan.input_key_for keys node))
      end

    fun outlinable id =
      not (null (Array.sub (dependents, id))) andalso (not (is_theory id) orelse speculable id)

    (* Before parents finish, the scheduler probes with private hashes so it never
       memoizes digests of outputs that another worker might replace. *)
    fun cuts_off id =
      let
        val node = Vector.sub (nodes, id)
        val (deps_key, hashes) =
          if Array.sub (remaining_deps, id) = 0 then (ProofSetup.deps_output_key, dat_hash_cache)
          else (ProofSetup.probe_deps_output_key, Checkpoints.new_file_hash_cache ())
      in
        not (TheoryActions.force_node options project node) andalso
        Option.isSome
          (LocalBuild.early_cutoff_metadata deps_key hashes (#allow_cache_timeout_discrepancy options)
             (TheoryActions.checkpoint_policy_for_node options project node) project plan toolchain_key node)
      end
      handle _ => false

    fun new_gen () = (next_gen := !next_gen + 1; !next_gen)

    fun view_of consumed =
      map (fn id =>
              case Array.sub (outline, id) of
                  OReady (_, base, _) => (Vector.sub (nodes, id), base)
                | _ => raise Base.Error ("internal error: the outline of " ^ node_name id ^ " is gone"))
          (Binaryset.listItems consumed)

    fun pop_outline () =
      case !outline_queue of
          [] => NONE
        | (id, gen) :: rest =>
            (outline_queue := rest;
             case Array.sub (outline, id) of
                 ORunning (current, consumed) =>
                   if current = gen andalso not (Array.sub (committed, id)) andalso not (Array.sub (skipped, id)) then
                     (Array.update (outline_owner, id, SOME (gen, Thread.self ()));
                      SOME (OutlineWork (id, gen, view_of consumed)))
                   else pop_outline ()
               | _ => pop_outline ())

    fun available id =
      Array.sub (committed, id) orelse (case Array.sub (outline, id) of OReady _ => true | _ => false)

    fun consumed_by deps =
      List.foldl
        (fn (dep, acc) =>
            if Array.sub (committed, dep) then acc
            else case Array.sub (outline, dep) of
                     OReady (_, _, consumed) => Binaryset.add (Binaryset.union (acc, consumed), dep)
                   | _ => acc)
        (Binaryset.empty int_compare) deps

    fun producing id =
      Array.sub (active_nodes, id) orelse Option.isSome (Array.sub (outline_owner, id)) orelse
      (case Array.sub (attempt, id) of ARunning _ => true | ADone _ => true | _ => false)

    (* A plain or committing parent uses NONE; an attempt uses its generation. *)
    fun producer id =
      case Array.sub (attempt, id) of ARunning (gen, _) => SOME gen | ADone (gen, _, _) => SOME gen | _ => NONE

    fun late_parent id =
      not (available id) andalso is_theory id andalso producing id andalso
      not (case producer id of SOME g => List.exists (fn (w, _) => w = g) (!waiting_ahead) | NONE => false) andalso
      List.all available (Array.sub (deps_of, id))

    fun has_eligible_child id =
      List.exists (fn c => List.all (fn d => d = id orelse available d orelse producing d) (Array.sub (deps_of, c)))
        (Array.sub (dependents, id))

    fun note_ahead_candidate id =
      if Array.sub (ahead_listed, id) then ()
      else (Array.update (ahead_listed, id, true); ahead_candidates := id :: !ahead_candidates)

    fun dispatched id = List.app note_ahead_candidate (Array.sub (dependents, id))

    fun start_attempt id gen consumed late =
      (Array.update (attempt, id, ARunning (gen, consumed));
       if outlinable id then Array.update (outline, id, ORunning (gen, consumed)) else ();
       Array.update (attempt_owner, id, SOME (gen, Thread.self ()));
       dispatched id;
       SOME (AttemptWork (id, gen, view_of consumed, late)))

    fun pop_commit () =
      case !commit_queue of
          [] => NONE
        | (id, result) :: rest =>
            (commit_queue := rest; mark_active_node id; dispatched id; SOME (CommitWork (id, result)))

    fun best_attempt () =
      let
        fun current (id, gen) =
          not (Array.sub (committed, id)) andalso not (Array.sub (skipped, id)) andalso
          (case Array.sub (attempt, id) of AQueued (g, _) => g = gen | _ => false)
        val _ = attempt_queue := List.filter current (!attempt_queue)
      in
        Option.map #1 (best_matching (fn _ => true) (map #1 (!attempt_queue)))
      end

    fun take_attempt id =
      case (List.find (fn (queued, _) => queued = id) (!attempt_queue), Array.sub (attempt, id)) of
          (SOME (_, gen), AQueued (_, consumed)) =>
            (attempt_queue := List.filter (fn (queued, _) => queued <> id) (!attempt_queue);
             start_attempt id gen consumed [])
        | _ => NONE

    (* An attempt may wait on a parent only after that parent's own late inputs arrive. *)
    fun ahead_of id =
      let val deps = Array.sub (deps_of, id)
      in
        if Array.sub (no_ahead, id) orelse not (List.all (fn d => available d orelse late_parent d) deps) then NONE
        else
          case List.filter (not o available) deps of
              [] => NONE
            | late =>
                if not (speculable id) then NONE
                else
                  let
                    val cut =
                      case Array.sub (ahead_cuts_off, id) of
                          SOME known => known
                        | NONE => let val known = cuts_off id in Array.update (ahead_cuts_off, id, SOME known); known end
                  in
                    if cut then NONE else SOME late
                  end
      end

    fun best_ahead () =
      (* Under machine memory admission a child waiting ahead would hold a
         lease its late parent's build may need. *)
      if not pipelining orelse Option.isSome (!HolbuildMachineMemory.settings) orelse
         length (!waiting_ahead) >= ahead_cap orelse jobs - !running <= 1 then NONE
      else
        let
          fun waits id =
            not (Array.sub (committed, id)) andalso not (Array.sub (skipped, id)) andalso
            not (Array.sub (plain_started, id)) andalso Array.sub (remaining_deps, id) > 0 andalso
            (case Array.sub (attempt, id) of ANone => true | _ => false)
          val (kept, gone) = List.partition waits (!ahead_candidates)
          val _ = List.app (fn id => Array.update (ahead_listed, id, false)) gone
          val _ = ahead_candidates := kept
        in
          Option.map #1 (best_matching (Option.isSome o ahead_of) kept)
        end

    fun start_ahead id =
      case ahead_of id of
          NONE => NONE
        | SOME late =>
            let
              val gen = new_gen ()
              (* A late parent's new outline can add transitive outline dependencies. *)
              fun consumed_of p =
                case Array.sub (attempt, p) of
                    ARunning (_, consumed) => consumed
                  | _ => Binaryset.empty int_compare
              val consumed =
                List.foldl (fn (p, acc) => Binaryset.union (acc, consumed_of p))
                  (consumed_by (Array.sub (deps_of, id))) late
            in
              waiting_ahead := (gen, length late) :: !waiting_ahead;
              Array.update (started_ahead, id, true);
              LocalBuild.pipeline_trace ("dispatch ahead: " ^ node_name id ^ " (late " ^
                              String.concatWith ", " (map node_name late) ^ ")");
              start_attempt id gen consumed (map (fn p => (p, producer p)) late)
            end

    (* Pipelining must leave a worker after serving every equally deep ready node. *)
    fun dispatch_ready (id, priority) =
      if pipelining andalso speculable id then
        let
          val free = jobs - !running
          val ahead_of_it = length (List.filter (fn r => depth r >= depth id) (!ready))
          val pipelined = outlinable id andalso has_eligible_child id andalso 1 + ahead_of_it < free
        in
          LocalBuild.pipeline_trace ("dispatch " ^ (if pipelined then "pipelined" else "plain") ^ ": " ^
                          node_name id ^ " (ranked ahead " ^ Int.toString ahead_of_it ^
                          ", free " ^ Int.toString free ^ ")");
          if pipelined then
            (Array.update (plain_started, id, false);
             start_attempt id (new_gen ()) (Binaryset.empty int_compare) [])
          else (mark_active_node id; dispatched id;
                SOME (PlainWork id))
        end
      else
        (mark_active_node id;
         dispatched id;
         if priority then priority_running := !priority_running + 1 else ();
         SOME (PlainWork id))

    (* After commits and outlines, depth ties favor ready builds, then attempts, then load-ahead. *)
    fun pop_work () =
      case pop_commit () of
          SOME work => SOME work
        | NONE =>
            case pop_outline () of
                SOME work => SOME work
              | NONE =>
                  let
                    (* A retained failure's focus prerequisites go before any speculation. *)
                    val focused = !priority_mode andalso !priority_focus_remaining > 0
                    val ready_pick = pop_ready ()
                    val first = case ready_pick of SOME (_, priority) => priority orelse focused | NONE => false
                    val attempt_pick = best_attempt ()
                    val ahead_pick = if first then NONE else best_ahead ()
                    fun beats (SOME a) (SOME b) = depth a > depth b
                      | beats (SOME _) NONE = true
                      | beats NONE _ = false
                    fun put_back () = Option.app (fn (id, _) => add_ready id) ready_pick
                    val ready_id = Option.map #1 ready_pick
                  in
                    if first then dispatch_ready (valOf ready_pick)
                    else if beats attempt_pick ready_id andalso not (beats ahead_pick attempt_pick) then
                      (put_back (); take_attempt (valOf attempt_pick))
                    else if beats ahead_pick ready_id andalso beats ahead_pick attempt_pick then
                      (put_back (); start_ahead (valOf ahead_pick))
                    else
                      case ready_pick of
                          SOME pick => dispatch_ready pick
                        | NONE => NONE
                  end

    fun next_work_locked () =
            if #fail_fast options andalso not (null (!failures)) then NONE
            else if Option.isSome (!checkpoint_maintenance_owner) then
              (ConditionVar.wait (cv, mutex); next_work_locked ())
            else
              case pop_work () of
                  SOME work => (running := !running + 1; SOME work)
                | NONE =>
                    if !completed = node_count andalso !running = 0 then NONE
                    else (ConditionVar.wait (cv, mutex); next_work_locked ())

    fun with_lock f =
      (lock (); f () before unlock ())
      handle e => (unlock (); raise e)

    fun next_work () = with_lock next_work_locked

    fun stop_owner owners id gen =
      case Array.sub (owners, id) of
          SOME (owner_gen, thread) =>
            if owner_gen = gen then
              (HolbuildProcessGroup.kill_thread_children thread; Array.update (owners, id, NONE))
            else ()
        | NONE => ()

    (* While dependencies are provisional, withhold speculation on an expected cutoff
       only when their outlines agree with the outputs currently on disk. *)
    fun consider_locked id =
      if Array.sub (committed, id) orelse Array.sub (skipped, id) then ()
      else
        let
          (* A parent's outline or commit can change whether it cuts off. *)
          val _ = Array.update (ahead_cuts_off, id, NONE)
          val deps = Array.sub (deps_of, id)
          val all_available = pipelining andalso List.all available deps
          val _ =
            case Array.sub (outline, id) of
                ONone =>
                  if all_available andalso not (is_theory id) andalso outlinable id then
                    let val gen = new_gen ()
                    in
                      Array.update (outline, id, ORunning (gen, consumed_by deps));
                      outline_queue := !outline_queue @ [(id, gen)]
                    end
                  else ()
              | _ => ()
          val _ =
            case Array.sub (attempt, id) of
                ANone =>
                  if not (Array.sub (plain_started, id)) andalso Array.sub (remaining_deps, id) > 0 andalso
                     all_available andalso speculable id then
                    let
                      val consumed = consumed_by deps
                      fun unchanged p = not (is_theory p) orelse Array.sub (outline_unchanged, p)
                    in
                      if List.all unchanged (Binaryset.listItems consumed) andalso cuts_off id then
                        (Array.update (attempt, id, AOff);
                         LocalBuild.pipeline_trace ("cutoff expected: " ^ node_name id))
                      else
                        let val gen = new_gen ()
                        in
                          Array.update (attempt, id, AQueued (gen, consumed));
                          attempt_queue := !attempt_queue @ [(id, gen)]
                        end
                    end
                  else if pipelining andalso Array.sub (remaining_deps, id) > 0 then note_ahead_candidate id
                  else ()
              | _ => ()
          fun make_ready () =
            (if speculable id andalso cuts_off id then Array.update (cold, id, SOME false) else ();
             Array.update (plain_started, id, true);
             add_ready id)
        in
          if Array.sub (plain_started, id) orelse Array.sub (remaining_deps, id) > 0 then ()
          else
            case Array.sub (attempt, id) of
                ADone (_, _, result) =>
                  (Array.update (plain_started, id, true);
                   commit_queue := !commit_queue @ [(id, result)])
              | ARunning _ => ()
              | AQueued (gen, _) =>
                  (* An attempt on the spine stays queued, on built parents. *)
                  if outlinable id andalso not (cuts_off id) then
                    Array.update (attempt, id, AQueued (gen, Binaryset.empty int_compare))
                  else (Array.update (attempt, id, ANone); make_ready ())
              | _ => make_ready ()
        end

    (* Anything that transitively loaded the invalid outline must be dropped. *)
    fun drop_consumers_locked p =
      let
        fun uses consumed = Binaryset.member (consumed, p)
        fun drop id =
          let
            val outline_hit =
              case Array.sub (outline, id) of
                  ORunning (gen, consumed) =>
                    uses consumed andalso (stop_owner outline_owner id gen; true)
                | OReady (_, _, consumed) => uses consumed
                | _ => false
            val attempt_hit =
              case Array.sub (attempt, id) of
                  AQueued (_, consumed) => uses consumed
                | ARunning (gen, consumed) =>
                    uses consumed andalso (stop_owner attempt_owner id gen; true)
                | ADone (_, consumed, {stage_root, ...}) =>
                    uses consumed andalso (Base.remove_tree stage_root; true)
                | _ => false
          in
            if outline_hit then
              (Array.update (outline, id, ONone); LocalBuild.pipeline_trace ("dropped outline: " ^ node_name id))
            else ();
            if attempt_hit then
              (Array.update (attempt, id, ANone);
               (* An attempt started ahead doesn't start ahead again. *)
               if Array.sub (started_ahead, id) then Array.update (no_ahead, id, true) else ();
               LocalBuild.pipeline_trace ("dropped attempt: " ^ node_name id))
            else ();
            outline_hit orelse attempt_hit
          end
      in
        List.app consider_locked (List.filter drop (List.tabulate (node_count, fn id => id)))
      end

    fun release_dependent child_id =
      (Array.update (remaining_deps, child_id, Array.sub (remaining_deps, child_id) - 1);
       consider_locked child_id)

    fun finish_priority_focus id =
      if priority_focus_node id then priority_focus_remaining := !priority_focus_remaining - 1 else ()

    fun finish_priority id =
      (finish_priority_focus id;
       if failed_prefix_priority_node id then priority_running := !priority_running - 1 else ())

    fun active_node_ids_snapshot_locked () =
      Binaryset.listItems (!active_ids)

    fun protected_bases_for_ids ids =
      Binaryset.listItems
        (List.foldl
           (* Children resume only their own heap. Deps load from .uo/.dat and need no checkpoint protection. *)
           (fn (id, acc) =>
               Binaryset.add
                 (acc, Checkpoints.checkpoint_base project (Vector.sub (nodes, id))))
           empty_protected_bases
           ids)

    fun finish_success_transition_locked id =
      (running := !running - 1;
       clear_active_node id;
       finish_priority id;
       completed := !completed + 1;
       Array.update (committed, id, true);
       List.app release_dependent (Array.sub (dependents, id)))

    fun wait_for_no_checkpoint_maintenance_locked () =
      case !checkpoint_maintenance_owner of
          NONE => ()
        | SOME _ =>
            (ConditionVar.wait (cv, mutex);
             wait_for_no_checkpoint_maintenance_locked ())

    fun finish_success id =
      with_lock
        (fn () =>
            (wait_for_no_checkpoint_maintenance_locked ();
             finish_success_transition_locked id;
             signal ()))

    fun enqueue_checkpoint_maintenance_locked id =
      case !checkpoint_maintenance_owner of
          NONE => checkpoint_maintenance_owner := SOME id
        | SOME _ =>
            checkpoint_maintenance_queue := !checkpoint_maintenance_queue @ [id]

    fun wait_for_checkpoint_maintenance_turn_locked id =
      case !checkpoint_maintenance_owner of
          SOME owner =>
            if owner = id then ()
            else
              (ConditionVar.wait (cv, mutex);
               wait_for_checkpoint_maintenance_turn_locked id)
        | NONE => raise Base.Error "checkpoint maintenance owner disappeared"

    fun begin_checkpoint_maintenance id =
      with_lock
        (fn () =>
            let
              val _ = enqueue_checkpoint_maintenance_locked id
              val _ = wait_for_checkpoint_maintenance_turn_locked id
            in
              (* The completing node is still active here.  So are workers that
                 completed during an earlier pass and are waiting their turn. *)
              protected_bases_for_ids (active_node_ids_snapshot_locked ())
            end)

    fun advance_checkpoint_maintenance_locked id =
      case !checkpoint_maintenance_owner of
          SOME owner =>
            if owner <> id then raise Base.Error "checkpoint maintenance owner mismatch"
            else
              (case !checkpoint_maintenance_queue of
                   [] => checkpoint_maintenance_owner := NONE
                 | next :: rest =>
                     (checkpoint_maintenance_owner := SOME next;
                      checkpoint_maintenance_queue := rest))
        | NONE => raise Base.Error "checkpoint maintenance finished without an owner"

    fun finish_checkpoint_maintenance id =
      with_lock
        (fn () =>
            (finish_success_transition_locked id;
             advance_checkpoint_maintenance_locked id;
             signal ()))

    fun skip_descendants cause id =
      if Array.sub (skipped, id) then ()
      else
        let val node = Vector.sub (nodes, id)
        in
          Array.update (skipped, id, true);
          completed := !completed + 1;
          finish_priority_focus id;
          (case Array.sub (attempt, id) of ARunning (gen, _) => stop_owner attempt_owner id gen | _ => ());
          (case Array.sub (outline, id) of ORunning (gen, _) => stop_owner outline_owner id gen | _ => ());
          HolbuildStatus.skip status (Base.status_identity node) cause;
          List.app (skip_descendants cause) (Array.sub (dependents, id))
        end

    fun finish_failure id e =
      let
        val first_failure =
          with_lock
            (fn () =>
                let
                  val _ = running := !running - 1
                  val _ = clear_active_node id
                  val _ = finish_priority id
                  val _ = completed := !completed + 1
                  val first = null (!failures)
                  val node = Vector.sub (nodes, id)
                  val name = HolbuildBuildPlan.logical_name node
                  val _ = if is_failed node then () else failures := (name, e) :: !failures
                  val _ = if #fail_fast options then ()
                          else List.app (skip_descendants name) (Array.sub (dependents, id))
                in
                  signal ();
                  first
                end)
      in
        if first_failure andalso #fail_fast options then HolbuildToolchain.cleanup_active_children () else ()
      end

    fun worker_exit () =
      with_lock (fn () => (active := !active - 1; signal ()))

    fun speculation_stopped_locked () =
      #fail_fast options andalso not (null (!failures))

    (* The first call for a theory checks whether it would build from source,
       outside the lock: the check may copy a remote cache entry. *)
    fun cold_node id =
      case with_lock (fn () => Array.sub (cold, id)) of
          SOME value => value
        | NONE =>
            let val value = LocalBuild.builds_from_source options project keys (Vector.sub (nodes, id))
            in with_lock (fn () => Array.update (cold, id, SOME value)); value end

    fun speculate run =
      run () handle LocalBuild.AheadAbandoned msg => Abandoned msg | e => Failed (build_error_message e)

    fun finish_outline_locked id gen base outcome =
      (running := !running - 1;
       (case Array.sub (outline, id) of
            ORunning (current, consumed) =>
              if current <> gen orelse speculation_stopped_locked () orelse Array.sub (skipped, id) then ()
              else
                (Array.update (outline_owner, id, NONE);
                 case outcome of
                     Succeeded () =>
                       (Array.update (outline, id, OReady (gen, base, consumed));
                        #outlines counts := !(#outlines counts) + 1;
                        LocalBuild.pipeline_trace ("outline ready: " ^ node_name id);
                        List.app consider_locked (Array.sub (dependents, id)))
                   | NotCold => Array.update (outline, id, OOff)
                   | Abandoned _ => Array.update (outline, id, OOff)
                   | Failed msg =>
                       (Array.update (outline, id, OOff);
                        #outline_failures counts := !(#outline_failures counts) + 1;
                        LocalBuild.pipeline_trace ("outline failed: " ^ node_name id ^ "\n" ^ msg)))
          | _ => ());
       signal ())

    fun finish_attempt_locked id gen outcome =
      let
        fun drop () = case outcome of Succeeded {stage_root, ...} => Base.remove_tree stage_root | _ => ()
      in
        running := !running - 1;
        waiting_ahead := List.filter (fn (g, _) => g <> gen) (!waiting_ahead);
        (case Array.sub (attempt, id) of
             ARunning (current, consumed) =>
               if current <> gen orelse speculation_stopped_locked () orelse Array.sub (skipped, id) then drop ()
               else
                 (Array.update (attempt_owner, id, NONE);
                  (* An outline it never published won't come, unless the
                     theory starts over. *)
                  (case Array.sub (outline, id) of
                       ORunning (g, _) =>
                         if g <> gen then ()
                         else Array.update (outline, id, case outcome of Abandoned _ => ONone | _ => OOff)
                     | _ => ());
                  case outcome of
                      Succeeded result =>
                        (Array.update (attempt, id, ADone (gen, consumed, result));
                         (case Base.withheld_outline (#stage result) of
                              SOME reason =>
                                (#withheld counts := !(#withheld counts) + 1;
                                 LocalBuild.pipeline_trace ("outline withheld: " ^ node_name id ^ " (" ^ reason ^ ")"))
                            | NONE => ());
                         LocalBuild.pipeline_trace ("attempt done: " ^ node_name id))
                    | NotCold => (Array.update (cold, id, SOME false); Array.update (attempt, id, AOff))
                    | Failed msg =>
                        (* It builds again without deferring its proofs, now
                           and in later builds of the same input. *)
                        (Array.update (attempt, id, AOff);
                         #attempt_failures counts := !(#attempt_failures counts) + 1;
                         let val key = HolbuildBuildPlan.input_key_for keys (Vector.sub (nodes, id))
                         in outline_skips := Binaryset.add (!outline_skips, key); LocalBuild.add_outline_skip root key end;
                         LocalBuild.pipeline_trace ("attempt failed: " ^ node_name id ^ "\n" ^ msg))
                    | Abandoned msg =>
                        (Array.update (attempt, id, ANone);
                         Array.update (no_ahead, id, true);
                         LocalBuild.pipeline_trace ("ahead abandoned: " ^ node_name id ^ " (" ^ msg ^ ")"));
                  consider_locked id)
           | _ => drop ());
        signal ()
      end

    fun run_outline id gen view =
      let
        val base = OS.Path.concat(run_dir, Int.toString gen)
        val outcome =
          speculate
            (fn () => (LocalBuild.outline_plan_library root plan (LocalBuild.outline_view root view) base (Vector.sub (nodes, id));
                       Succeeded ()))
      in
        with_lock (fn () => finish_outline_locked id gen base outcome)
      end

    fun publish_theory_outline id gen stage =
      let
        val base = OS.Path.concat(run_dir, Int.toString gen)
        fun current () =
          not (speculation_stopped_locked ()) andalso
          (case Array.sub (outline, id) of ORunning (g, _) => g = gen | _ => false)
        fun loaded () =
          if current () then (case Array.sub (outline, id) of ORunning (_, consumed) => SOME (view_of consumed) | _ => NONE)
          else NONE
      in
        case with_lock loaded of
          NONE => ()
        | SOME view =>
          case speculate (fn () => (LocalBuild.install_theory_outline root plan (LocalBuild.outline_view root view) stage base
                                      (Vector.sub (nodes, id));
                                    Succeeded ())) of
              Succeeded () =>
                let val unchanged = LocalBuild.outline_mismatch root run_dir base (Base.load_stem (Vector.sub (nodes, id))) = NONE
                in
                  with_lock
                    (fn () =>
                        if not (current ()) then ()
                        else
                          case Array.sub (outline, id) of
                              ORunning (_, consumed) =>
                                (Array.update (outline_unchanged, id, unchanged);
                                 Array.update (outline, id, OReady (gen, base, consumed));
                                 #outlines counts := !(#outlines counts) + 1;
                                 LocalBuild.pipeline_trace ("outline ready: " ^ node_name id);
                                 List.app consider_locked (Array.sub (dependents, id));
                                 signal ())
                            | _ => ())
                end
            | outcome =>
                with_lock
                  (fn () =>
                      (if current () then Array.update (outline, id, OOff) else ();
                       #outline_failures counts := !(#outline_failures counts) + 1;
                       LocalBuild.pipeline_trace ("outline failed: " ^ node_name id ^
                                       (case outcome of Failed msg => "\n" ^ msg | _ => ""))))
      end

    (* Abandon load-ahead if the parent switches producers before the attempt loads it. *)
    fun arrived id gen (p, p_producer) =
      with_lock
        (fn () =>
            let
              fun gone why = raise LocalBuild.AheadAbandoned why
              val stem = Base.load_stem (Vector.sub (nodes, p))
              val same_build =
                case p_producer of
                    SOME _ => producer p = p_producer
                  | NONE => Array.sub (active_nodes, p) andalso producer p = NONE
              fun note consumed =
                (Array.update (attempt, id, ARunning (gen, consumed));
                 (case Array.sub (outline, id) of
                      ORunning (g, _) => if g = gen then Array.update (outline, id, ORunning (gen, consumed)) else ()
                    | _ => ());
                 waiting_ahead :=
                   List.mapPartial (fn (g, n) => if g <> gen then SOME (g, n) else if n > 1 then SOME (g, n - 1) else NONE)
                     (!waiting_ahead);
                 LocalBuild.pipeline_trace ("ahead arrived: " ^ node_name p ^ " for " ^ node_name id);
                 signal ())
              fun other consumed =
                if Array.sub (committed, p) then (note consumed; SOME stem)
                else if same_build then NONE
                else gone ("the build of " ^ node_name p ^ " it started ahead of stopped")
            in
              case Array.sub (attempt, id) of
                  ARunning (current, consumed) =>
                    if current <> gen orelse speculation_stopped_locked () orelse Array.sub (skipped, id) then
                      gone "the attempt was dropped"
                    else
                      (* An outline is what the attempt predicted P's
                         manifest from; a built P comes only without one. *)
                      (case Array.sub (outline, p) of
                           OReady (g, base, outlined) =>
                             if p_producer = SOME g then
                               (note (Binaryset.add (Binaryset.union (consumed, outlined), p));
                                SOME (LocalBuild.outline_path root base stem))
                             else other consumed
                         | _ => other consumed)
                | _ => gone "the attempt was dropped"
            end)

    fun run_attempt id gen view late =
      let
        val node = Vector.sub (nodes, id)
        val outlines = LocalBuild.outline_view root view
        val dir = OS.Path.concat(run_dir, "ahead-" ^ Int.toString gen)
        fun stand_in parent = LocalBuild.outline_path root dir (Base.load_stem parent)
        val late_nodes = map (fn (p, _) => Vector.sub (nodes, p)) late
        val ahead_view =
          fn stem => case List.find (fn parent => Base.load_stem parent = stem) late_nodes of
                         SOME parent => SOME (stand_in parent)
                       | NONE => outlines stem
        val ahead =
          if null late then NONE
          else
            SOME (load_ahead_locally
                    {tc = tc, root = root, base_context = base_context, view = ahead_view, dir = dir,
                     load_stem = TheoryCache.plan_load_stem plan, node_key = HolbuildBuildPlan.key,
                     logical = Base.logical_name, preload_loads = Base.preload_loads root plan,
                     literal_mldeps = LocalBuild.literal_ml_dependencies o Base.read_text o Base.source_file,
                     late = late_nodes, stand_in = stand_in, check = fn () => (), observe_child = fn _ => (),
                     arrived = fn parent =>
                       arrived id gen (valOf (List.find (fn (p, _) => p = node_id parent) late))})
        val outcome =
          speculate
            (fn () =>
                if not (cold_node id) then NotCold
                else
                  Succeeded
                    (build_speculative
                       {check = fn () => (), observe_child = fn _ => (), current_log_dir = NONE, tc = tc,
                        root = root, checkout = #root project, base_context = base_context,
                        policy = TheoryActions.checkpoint_policy_for_node options project node}
                       run_dir (if null late then outlines else ahead_view) (Int.toString gen)
                       (publish_theory_outline id gen) ahead
                       {action = TheoryActions.theory_action root plan keys toolchain_key
                          (ProofSetup.dependency_input_context_key toolchain_key plan keys node) node,
                        source_text = Base.read_text (Base.source_file node)}))
        val _ = if null late then () else Base.remove_tree dir
      in
        with_lock (fn () => finish_attempt_locked id gen outcome)
      end

    (* A mismatching final export invalidates everything that consumed its outline. *)
    fun check_gate id =
      let
        val base =
          with_lock
            (fn () =>
                case Array.sub (outline, id) of
                    OReady (_, base, _) => SOME base
                  | ORunning (gen, _) =>
                      (stop_owner outline_owner id gen; Array.update (outline, id, OOff); NONE)
                  | _ => (Array.update (outline, id, OOff); NONE))
        val node = Vector.sub (nodes, id)
      in
        case base of
            NONE => ()
          | SOME base =>
              case if is_theory id then LocalBuild.outline_mismatch root run_dir base (Base.load_stem node) else NONE of
                  NONE => LocalBuild.pipeline_trace ("gate passed: " ^ node_name id)
                | SOME reason =>
                (LocalBuild.pipeline_trace ("gate failed: " ^ node_name id ^ " (" ^ reason ^ ")");
                 LocalBuild.add_outline_skip root (HolbuildBuildPlan.input_key_for keys node);
                 with_lock
                   (fn () =>
                       (#gate_failures counts := !(#gate_failures counts) + 1;
                        outline_skips := Binaryset.add (!outline_skips, HolbuildBuildPlan.input_key_for keys node);
                        Array.update (outline, id, OOff);
                        drop_consumers_locked id;
                        signal ())))
      end

    fun complete_build id may_checkpoint node outcome =
      (if pipelining then check_gate id else ();
       if may_checkpoint andalso checkpoints_possible andalso
          LocalBuild.outcome_may_create_checkpoints options project node outcome then
         let val protected = begin_checkpoint_maintenance id
         in
           Option.app (fn state => LocalBuild.refresh_checkpoint_budget_after_node state project node protected)
             budget_state;
           finish_checkpoint_maintenance id
         end
       else finish_success id)

    fun build_node speculated node =
      LocalBuild.build_one prepare_probe is_settled is_failed speculated dat_hash_cache status options tc project base_context
        plan keys toolchain_key node

    fun wait_workers_locked () =
      if !active = 0 then ()
      else (ConditionVar.wait (cv, mutex); wait_workers_locked ())

    fun wait_workers_result () =
      (lock (); wait_workers_locked (); rev (!failures) before unlock ())
      handle e => (unlock (); raise e)

    fun remove_speculation () =
      (Array.app (fn ADone (_, _, {stage_root, ...}) => Base.remove_tree stage_root | _ => ()) attempt;
       Base.remove_tree run_dir)

    val _ = List.app consider_locked (List.tabulate (node_count, fn id => id))
  in
    let
      val worker =
        parallel_worker
          {next_work = next_work, worker_exit = worker_exit, run_outline = run_outline, run_attempt = run_attempt,
           build_node = build_node, complete_build = complete_build, finish_failure = finish_failure,
           nodes = nodes, status = status}
      val result = run_workers jobs worker wait_workers_result
      val {outlines, outline_failures, gate_failures, attempt_failures, withheld} = counts
    in
      if pipelining then
        (remove_speculation ();
         LocalBuild.pipeline_trace ("summary: outlines=" ^ Int.toString (!outlines) ^
                         " outline_failures=" ^ Int.toString (!outline_failures) ^
                         " gate_failures=" ^ Int.toString (!gate_failures) ^
                         " attempt_failures=" ^ Int.toString (!attempt_failures) ^
                         " withheld=" ^ Int.toString (!withheld)))
      else ();
      raise_build_failures result
    end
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
           (case TheoryActions.up_to_date_metadata dat_hash_cache (#allow_cache_timeout_discrepancy options) policy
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
          fun build_nodes () =
            if jobs <= 1 then build_serial prepare_probe is_settled is_failed dat_hash_cache status options tc project base_context plan keys toolchain_key budget_state
            else build_parallel prepare_probe is_settled is_failed dat_hash_cache status options tc project base_context plan keys toolchain_key jobs budget_state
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
                           emit_output_hashes, allow_cache_timeout_discrepancy, trknl, fail_fast, all_checkpoints, promote_preload,
                           check_only_targets, probes_may_follow, goal_differences, ...} : ProofSetup.build_options)
    : ProofSetup.build_options =
  {use_cache = use_cache, force = ProofSetup.ForceNone, force_targets = force_targets,
   checkpoint_targets = checkpoint_targets, check_only_targets = check_only_targets, skip_checkpoints = skip_checkpoints,
   no_checkpoint_saves = no_checkpoint_saves, checkpoint_seconds = checkpoint_seconds,
   proof_steps = proof_steps, proof_scope = proof_scope,
   node_tactic_timeouts = node_tactic_timeouts, heavy_tactic_timeout = heavy_tactic_timeout,
   trace_steps = false, repl_on_failure = repl_on_failure, scan_failures = scan_failures,
   emit_output_hashes = emit_output_hashes,
   allow_cache_timeout_discrepancy = allow_cache_timeout_discrepancy, trknl = trknl,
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
        else if List.exists (fn dep => Binaryset.member (!unsettled, HolbuildBuildPlan.key dep))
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

structure HolbuildBuildExecScheduling =
struct
local
  open HolbuildBuildExecBase
       HolbuildBuildExecCheckpointStorage
       HolbuildBuildExecTheoryCache
       HolbuildBuildExecProofSetup
       HolbuildBuildExecTheoryActions
       HolbuildBuildExecLocalBuild
in
fun prepare_ahead_child tc root loads {stage, dir, share} =
  let
    val preload = Path.concat (stage, "holbuild-ahead-preload.sml")
    val _ = write_ahead_preload
      {load_lines = map (theory_load_line root) loads, dir = dir, share = share, path = preload}
    val files =
      map (fn name => Path.concat (stage, name))
        ["holbuild-child-policy.sml", "holbuild-ahead-preload.sml", "holbuild-preload.sml",
         script_start_file, "holbuild-export-theory.sml"]
  in
    fn outcome => fn context =>
      outcome :=
        SOME ((let val {load_context, base_context, log} = context ()
               in
                 run_hol_files_to_log tc load_context ahead_child_oom_score stage stage base_context
                   files "holbuild-build.log" (SOME log) "hol run failed while building theory script";
                 NONE
               end)
              handle e => SOME e)
  end

fun drop_ahead_marker marker name = write_text (marker name) ""

fun publish_ahead_stand_ins marker make parents =
  let val base = read_base_report (marker "base-loaded")
      val memo = ref (Binarymap.mkDict String.compare)
  in
    List.app (make base memo) parents;
    drop_ahead_marker marker "stand-ins"
  end

fun ahead_manifests f = List.app f [".ui", ".uo"]

fun deliver_ahead_parent marker stem name =
  (ahead_manifests (fn suffix => copy_binary (stem ^ suffix) (marker (name ^ suffix)));
   drop_ahead_marker marker ("arrived-" ^ name))

fun ahead_child_done outcome = Option.isSome (!outcome)
fun ahead_pause () = OS.Process.sleep (Time.fromMilliseconds 50)
fun await_ahead_child outcome = while not (ahead_child_done outcome) do ahead_pause ()

fun ahead_abandonment marker =
  let val path = marker "abandoned"
  in if file_exists path then SOME (read_text path) else NONE end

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
fun load_ahead_locally {tc, root, plan, base_context, view, dir, late, stand_in, arrived}
                       (action : theory_action) stage log_dir run =
  let
    val _ = (prepare_theory_stage true false tc root action; remove_tree dir; ensure_dir dir)
    fun marker name = Path.concat (dir, name)
    val launch = prepare_ahead_child tc root (#loads action) {stage = stage, dir = dir, share = false}
    val child : exn option option ref = ref NONE
    val result = ref NONE
    val owner = Thread.self ()
    fun child_done () = ahead_child_done child
    fun stop_child () =
      if child_done () then () else (HolbuildProcessGroup.kill_thread_children owner; ahead_pause (); stop_child ())
    fun abandon reason = raise AheadAbandoned reason
    fun abandon_stopped () = abandon (stopped_ahead_child marker child "before its parents arrived")
    fun wait_until ready =
      wait_for_ahead {ready = ready, outcome = child, check = fn () => (), stopped = abandon_stopped, pause = ahead_pause}
    fun resolve name = Option.map (fn (stem, order) => (view_stem view stem, order)) (plan_load_stem plan name)
    fun load (LoadObject stem) = LoadObject (view_stem view (in_root root stem))
      | load other = other
    fun write_parent_stand_in base parents_memo parent =
      let
        val stem = stand_in parent
        val predicted =
          predicted_theory_loads
            {root = root, cwd = FS.fullPath stage, holdir = FS.fullPath (#holdir tc), base = base,
             resolve = resolve, parents_memo = parents_memo,
             parent = {logical = logical_name parent, loads = map load (preload_loads root plan parent),
                       lib_manifests = []},
             source_text = read_text (source_file parent)}
      in
        write_stand_in {dir = dir, name = Path.file stem, stem = stem, predicted = predicted}
      end
      handle e as AheadAbandoned _ => raise e
           | e => raise AheadAbandoned ("cannot predict the load manifest of " ^ logical_name parent ^ ": " ^
                                        General.exnMessage e)
    fun arrive (parent, from) = deliver_ahead_parent marker from (Path.file (stand_in parent))
    val seen_waiting = ref ([] : string list)
    fun note_waiting parent =
      let val name = Path.file (stand_in parent)
      in
        if List.exists (fn n => n = name) (!seen_waiting) orelse not (file_exists (marker ("waiting-" ^ name))) then ()
        else (seen_waiting := name :: !seen_waiting;
              pipeline_trace ("ahead waiting: " ^ #logical action ^ " for " ^ logical_name parent))
      end
    fun poll [] = ()
      | poll pending =
          let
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
          val name = Path.file stem
      in fn suffix => write_object_manifest (stem ^ suffix) (lines_of (read_text (marker (name ^ suffix))))
      end
    fun join () =
      (wait_until (fn () => file_exists (marker "finishing"));
       finish_ahead_child marker child late
         {replace = replace,
          released = fn () => (), joined = fn () => (), abandon = abandon})
    fun ahead () =
      (wait_until (fn () => file_exists (marker "base-loaded"));
       publish_ahead_stand_ins marker write_parent_stand_in late;
       poll late;
       set_attached_child (SOME join);
       run ())
    val _ =
      Thread.fork
        (fn () =>
            let val value = ahead ()
            in result := SOME (fn () => value) end
            handle e => (stop_child (); result := SOME (fn () => raise e)),
         [])
    val _ = launch child (fn () =>
      {load_context = source_load_context false "cold", base_context = base_context, log = current_build_log log_dir})
    fun await_result () = case !result of SOME value => value () | NONE => (ahead_pause (); await_result ())
  in
    await_result ()
  end

(* Proves theory NODE with its dependencies loaded through VIEW, staged
   under run name NAME, and leaves its outputs in the stage: in one HOL
   process that defers its proofs, publishes its outline once the script
   has run (ON_OUTLINE is then called with the stage), and proves them on
   several threads.  AHEAD, if given, starts the child ahead of the theory's
   late parents (load_ahead_locally). *)
fun build_speculative options tc project base_context plan keys toolchain_key run_dir view name on_outline ahead node =
  let
    val root = project_artifact_root project
    val policy = speculative_policy (checkpoint_policy_for_node options project node)
    val key = HolbuildBuildPlan.input_key_for keys node ^ ".spec" ^ name
    val action = speculative_action root plan keys toolchain_key view key node
    val stage = action_stage root action
    val checkpoint_root = Path.concat(run_dir, "checkpoints/" ^ name)
    val log_dir = Path.concat(run_dir, "logs/" ^ name)
    val source = source_file node
    val source_text = read_text source
    (* With proof steps on, the instrumented script defers the proofs. *)
    val deferred =
      if proof_steps_enabled policy then source_text
      else deferred_source (has_suspension_pruning tc) source_text (discover_theorem_boundaries_strict source source_text)
    fun run () =
      let
        val generated_metadata =
          with_outline_watch stage (fn () => on_outline stage)
            (fn () =>
                run_theory_action_checkpoints (fn () => ()) (fn () => ()) NONE (SOME log_dir) false policy tc root checkpoint_root base_context
                  action {original_source = source_text, script_source = deferred}
                  (action_checkpoints policy checkpoint_root action deferred))
        val _ =
          if path_exists (stage_finalized_marker stage) then ()
          else raise Error (logical_name node ^ ": the pipelined build ended before its deferred proofs were finalized")
      in
        {stage_root = stage_root_at root key, stage = stage, log_dir = log_dir,
         generated_metadata = generated_metadata}
      end
  in
    (case ahead of
         NONE => run ()
       | SOME start => start action stage log_dir run)
    handle e => (remove_tree (stage_root_at root key); raise e)
  end

fun build_error_message e =
  case e of
      Error msg => msg
    | ErrorWithDebugArtifacts (msg, _) => msg
    | _ => General.exnMessage e

fun build_error_debug_artifacts e =
  case e of
      ErrorWithDebugArtifacts (_, artifacts) => artifacts
    | _ => HolbuildStatus.no_debug_artifacts

(* E once fail_with_debug_artifacts has reported it: when that printed its
   diagnostic in full, the error names it in one line, so that the diagnostic
   is printed once, as for a theory that failed on a remote worker. *)
fun reported_failure e =
  if HolbuildStatus.failure_printed () then
    case e of
        Error msg => Error (HolbuildStatus.failure_brief msg)
      | ErrorWithDebugArtifacts (msg, artifacts) => ErrorWithDebugArtifacts (HolbuildStatus.failure_brief msg, artifacts)
      | _ => e
  else e

fun raise_build_failures failures =
  case failures of
      [] => ()
    | [(_, e)] => raise e
    | (_, first) :: _ =>
        let
          val msg = Int.toString (length failures) ^ " build failures:\n\n" ^
                    String.concatWith "\n\n" (map (fn (name, e) => name ^ ": " ^ build_error_message e) failures)
          val artifacts = build_error_debug_artifacts first
        in
          if HolbuildStatus.debug_artifacts_empty artifacts then raise Error msg
          else raise ErrorWithDebugArtifacts (msg, artifacts)
        end

fun build_serial is_settled is_failed dat_hash_cache status (options : build_options) tc project base_context plan keys toolchain_key budget_state =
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
               HolbuildStatus.skip status key name cause;
               SOME HolbuildStatus.UpToDate)
          | [] =>
              SOME (build_one is_settled is_failed NONE dat_hash_cache status options tc project base_context plan keys toolchain_key node)
              handle Thread.Interrupt => raise Thread.Interrupt
                   | e =>
                       (HolbuildStatus.fail_with_debug_artifacts status key name
                          (build_error_message e) (build_error_debug_artifacts e);
                        if #fail_fast options then raise reported_failure e
                        else (blocked := Redblackmap.insert (!blocked, key, name);
                              if is_failed node then () else failures := (name, reported_failure e) :: !failures;
                              NONE))
      end
    fun loop [] = ()
      | loop (node :: rest) =
          (case one node of
               SOME outcome =>
                 if outcome_may_create_checkpoints options project node outcome then
                   Option.app (fn state => refresh_checkpoint_budget_after_node state project node []) budget_state
                 else ()
             | NONE => ();
           loop rest)
  in
    loop (HolbuildBuildPlan.selected_nodes plan);
    raise_build_failures (rev (!failures))
  end

fun build_parallel is_settled is_failed dat_hash_cache status options tc project base_context plan keys toolchain_key jobs budget_state =
  let
    (* Keep scheduler state explicit and reusable: precompute reverse dependency
       edges once, then release dependents by decrementing remaining_dep counts.
       Do not add a serial all-up-to-date preflight in front of this path; that
       duplicates the unchanged-prefix work before any parallel worker can run. *)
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
    (* A checkpoint refresh may unlink whole Poly/ML saved-state families.  Keep
       dispatch closed from the protected-family snapshot through eviction, and
       hand consecutive refreshes directly to the next completing worker so
       there is no dispatch window between them. *)
    val checkpoint_maintenance_owner = ref (NONE : int option)
    val checkpoint_maintenance_queue = ref ([] : int list)
    val failures = ref ([] : (string * exn) list)
    val skipped = Array.array (node_count, false)
    val failed_prefix_priority = Array.array (node_count, NONE : bool option)

    (* Pipelining state; see "Pipelined builds" above.  A node is committed
       once its outputs are final.  Each outline and attempt carries a
       generation number, unique in the run, and the set of nodes whose
       outlines it loaded, transitively; an owner is the worker thread
       running it.  An attempt is AQueued while it waits in attempt_queue
       and ARunning once a worker has it. *)
    val pipelining = pipeline_enabled options
    val root = project_artifact_root project
    val run_dir =
      Path.concat(root, ".holbuild/outline/" ^
                        LargeInt.toString (SysWord.toLargeInt (Posix.Process.pidToWord (Posix.ProcEnv.getpid ()))))
    datatype outline_state =
        ONone | OOff
      | ORunning of int * int Binaryset.set
      | OReady of int * string * int Binaryset.set
    datatype attempt_state =
        ANone | AOff
      | AQueued of int * int Binaryset.set
      | ARunning of int * int Binaryset.set
      | ADone of int * int Binaryset.set * speculative_result
    datatype work =
        PlainWork of int
      | CommitWork of int * speculative_result
      | OutlineWork of int * int * (HolbuildBuildPlan.node * string) list
      (* An attempt's late parents, each with its producer when the
         attempt started: the generation of its attempt, or NONE for its
         plain build. *)
      | AttemptWork of int * int * (HolbuildBuildPlan.node * string) list * (int * int option) list
    datatype 'a speculation = Succeeded of 'a | NotCold | Failed of string | Abandoned of string
    val deps_of = Array.array (node_count, [] : int list)
    val committed = Array.array (node_count, false)
    val plain_started = Array.array (node_count, false)
    val outline = Array.array (node_count, ONone)
    val attempt = Array.array (node_count, ANone)
    val outline_owner = Array.array (node_count, NONE : (int * Thread.thread) option)
    val attempt_owner = Array.array (node_count, NONE : (int * Thread.thread) option)
    (* The worker that took each node's plain build. *)
    val cold = Array.array (node_count, NONE : bool option)
    (* Whether a theory's ready outline exports what its outputs on disk do. *)
    val outline_unchanged = Array.array (node_count, false)
    (* Attempts started ahead of late parents: each one's generation and
       how many of its late parents have yet to arrive; and the theories
       whose attempt ahead was abandoned. *)
    val waiting_ahead = ref ([] : (int * int) list)
    val started_ahead = Array.array (node_count, false)
    val no_ahead = Array.array (node_count, false)
    (* Whether a theory would cut off on its dependencies' outputs on disk
       when first considered to start ahead: a late parent's outline can't
       show whether it will. *)
    val ahead_cuts_off = Array.array (node_count, NONE : bool option)
    val ahead_cap = Int.min (6, jobs div 3)
    val ahead_candidates = ref ([] : int list)
    val ahead_listed = Array.array (node_count, false)
    val outline_skips = ref (Binaryset.addList (Binaryset.empty String.compare,
                                          if pipelining then read_outline_skips root else []))
    val next_gen = ref 0
    val outline_queue = ref ([] : (int * int) list)
    val attempt_queue = ref ([] : (int * int) list)
    val commit_queue = ref ([] : (int * speculative_result) list)
    val counts = {outlines = ref 0, outline_failures = ref 0, gate_failures = ref 0,
                  attempt_failures = ref 0, withheld = ref 0}
    val _ = if pipelining then remove_tree (Path.concat(root, ".holbuild/outline")) else ()
    val _ = pipeline_proof_threads :=
              (case Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_PROOF_THREADS") of
                   SOME n => if n > 0 then n
                             else raise Error ("HOLBUILD_PROOF_THREADS must be a positive integer, not " ^ Int.toString n)
                 | NONE => Int.min (4, jobs))
    val context_tactics = pipelining andalso has_context_tactics tc

    fun node_name id = HolbuildBuildPlan.logical_name (Vector.sub (nodes, id))

    fun node_id node = HolbuildBuildPlan.indexed_key_id key_index (HolbuildBuildPlan.key node)

    fun node_may_create_checkpoints node =
      case #kind (HolbuildBuildPlan.source_of node) of
          HolbuildSourceIndex.TheoryScript =>
            let val policy = checkpoint_policy_for_node options project node
            in checkpoint_enabled policy andalso checkpoint_saves_enabled policy end
        | _ => false

    val checkpoints_possible = List.exists node_may_create_checkpoints selected

    val empty_protected_bases : string Binaryset.set = Binaryset.empty String.compare

    fun mark_active_node id =
      (Array.update (active_nodes, id, true);
       active_ids := Binaryset.add (!active_ids, id))

    fun clear_active_node id =
      (Array.update (active_nodes, id, false);
       active_ids := (Binaryset.delete (!active_ids, id) handle Binaryset.NotFound => !active_ids))

    fun failed_prefix_priority_node id =
      case Array.sub (failed_prefix_priority, id) of
          SOME value => value
        | NONE =>
            let val value =
                  (node_has_failed_prefix_checkpoint project (Vector.sub (nodes, id))
                   handle _ => false)
            in Array.update (failed_prefix_priority, id, SOME value); value end

    fun add_ready id =
      (if failed_prefix_priority_node id then
         priority_ready_count := !priority_ready_count + 1
       else ();
       ready := id :: !ready)

    fun register_node (id, node) =
      let val deps = HolbuildBuildPlan.direct_project_deps plan node
      in
        Array.update (remaining_deps, id, length deps);
        Array.update (deps_of, id, map node_id deps);
        List.app
          (fn dep =>
              let val dep_id = node_id dep
              in Array.update (dependents, dep_id, id :: Array.sub (dependents, dep_id)) end)
          deps
      end

    fun register_nodes id =
      if id >= node_count then ()
      else (register_node (id, Vector.sub (nodes, id)); register_nodes (id + 1))

    val _ = register_nodes 0

    (* A node's rank: the longest chain of selected dependents below it,
       then its count of descendants.  A restore-only build runs no theory,
       so ranking it would only cost time (the descendant counts take
       O(N * E / 8) up front): it takes ready nodes in ready-list order
       (most recently readied first). *)
    val ranked = not (#restore_only options)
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

    (* The best-ranked of IDS that MATCHES, and the others. *)
    fun best_matching matches ids =
      if not ranked then first_matching matches [] ids
      else
      case List.filter matches ids of
          [] => NONE
        | first :: rest =>
            let val best = List.foldl (fn (id, b) => if outranks (id, b) then id else b) first rest
            in SOME (best, List.filter (fn id => id <> best) ids) end

    val priority_focus = Array.array (node_count, false)
    val priority_focus_remaining = ref 0
    val priority_mode = ref false

    fun mark_priority_focus id =
      if Array.sub (priority_focus, id) then ()
      else
        let
          val node = Vector.sub (nodes, id)
          val deps = HolbuildBuildPlan.direct_project_deps plan node
          val _ = Array.update (priority_focus, id, true)
          val _ = priority_focus_remaining := !priority_focus_remaining + 1
        in
          List.app (mark_priority_focus o node_id) deps
        end

    fun mark_priority_root id =
      let val node = Vector.sub (nodes, id)
          val has = not (is_settled node) andalso
                    (node_has_failed_prefix_checkpoint project node handle _ => false)
      in
        Array.update (failed_prefix_priority, id, SOME has);
        if has then (priority_mode := true; mark_priority_focus id) else ()
      end

    fun mark_priority_roots id =
      if id >= node_count then ()
      else (mark_priority_root id; mark_priority_roots (id + 1))

    (* Replay retained failures before unrelated ready work.  This scheduling
       policy is independent of whether a post-failure REPL was requested. *)
    val _ = mark_priority_roots 0

    fun signal () = ConditionVar.broadcast cv
    fun lock () = Mutex.lock mutex
    fun unlock () = Mutex.unlock mutex

    fun priority_focus_node id = Array.sub (priority_focus, id)

    fun note_ready_pop priority =
      if priority then priority_ready_count := !priority_ready_count - 1 else ()

    (* The best-ranked ready node, retained failures' first. *)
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

    (* A theory that can't pipeline builds only from its committed parents. *)
    fun speculable id =
      let val node = Vector.sub (nodes, id)
      in
        context_tactics andalso is_theory id andalso not (is_settled node) andalso Array.sub (cold, id) <> SOME false andalso
        pipelinable options project plan node andalso
        not (failed_prefix_priority_node id) andalso
        not (Binaryset.member (!outline_skips, HolbuildBuildPlan.input_key_for keys node))
      end

    fun outlinable id =
      not (null (Array.sub (dependents, id))) andalso (not (is_theory id) orelse speculable id)

    (* Whether theory ID would cut off early (build_theory_node) if it built
       now, on the outputs its dependencies have on disk.  Only scheduling
       reads it: its build checks again, and reports what fails here.  Until
       its dependencies have built, their outputs can change under the check,
       so it then remembers no digest or hash of them. *)
    fun cuts_off id =
      let
        val node = Vector.sub (nodes, id)
        val (deps_key, hashes) =
          if Array.sub (remaining_deps, id) = 0 then (deps_output_key, dat_hash_cache)
          else (probe_deps_output_key, new_file_hash_cache ())
      in
        not (force_node options project node) andalso
        Option.isSome
          (early_cutoff_metadata deps_key hashes (#allow_cache_timeout_discrepancy options)
             (checkpoint_policy_for_node options project node) project plan toolchain_key node)
      end
      handle _ => false

    fun new_gen () = (next_gen := !next_gen + 1; !next_gen)

    fun view_of consumed =
      map (fn id =>
              case Array.sub (outline, id) of
                  OReady (_, base, _) => (Vector.sub (nodes, id), base)
                | _ => raise Error ("internal error: the outline of " ^ node_name id ^ " is gone"))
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

    (* Whether node ID is being built: a worker has its build, its commit,
       its attempt or its outline, or its attempt is done and waits to
       commit. *)
    fun producing id =
      Array.sub (active_nodes, id) orelse Option.isSome (Array.sub (outline_owner, id)) orelse
      (case Array.sub (attempt, id) of ARunning _ => true | ADone _ => true | _ => false)

    (* Which build of a late parent ID an attempt waits for: its attempt's
       generation, or NONE for its plain build. *)
    fun producer id =
      case Array.sub (attempt, id) of ARunning (gen, _) => SOME gen | ADone (gen, _, _) => SOME gen | _ => NONE

    (* A parent an attempt can start ahead of: a theory being built on
       parents that are all available, and not itself still waiting for
       late parents of its own, whose outlines it hasn't loaded yet. *)
    fun late_parent id =
      not (available id) andalso is_theory id andalso producing id andalso
      not (case producer id of SOME g => List.exists (fn (w, _) => w = g) (!waiting_ahead) | NONE => false) andalso
      List.all available (Array.sub (deps_of, id))

    (* Whether a dependent of ID could start on its outline. *)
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

    (* The best-ranked queued attempt still current. *)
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

    (* The late parents of theory ID, if it can start its attempt ahead of
       them now. *)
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

    (* The best-ranked theory that can start its attempt ahead of its late
       parents, if one may start. *)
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
              (* The outlines a late parent's outline will load; one with
                 no attempt running comes built, loading none. *)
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
              pipeline_trace ("dispatch ahead: " ^ node_name id ^ " (late " ^
                              String.concatWith ", " (map node_name late) ^ ")");
              start_attempt id gen consumed (map (fn p => (p, producer p)) late)
            end

    (* A ready node, pipelined if a child could start on its outline and a
       worker would still be left over once every ready node ranked as high
       had one.  The commit and outline queues are empty here, and running
       doesn't count this worker yet. *)
    fun dispatch_ready (id, priority) =
      if pipelining andalso speculable id then
        let
          val free = jobs - !running
          val ahead_of_it = length (List.filter (fn r => depth r >= depth id) (!ready))
          val pipelined = outlinable id andalso has_eligible_child id andalso 1 + ahead_of_it < free
        in
          pipeline_trace ("dispatch " ^ (if pipelined then "pipelined" else "plain") ^ ": " ^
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

    (* Commits, then outlines, then the deepest of the best-ranked ready
       node, queued attempt and attempt that can start ahead, in that order
       on equal depth.  A retained failure's replay goes first. *)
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

    (* Starts what node ID can do now, once its dependencies are committed
       or outlined: a library's outline; while some are only outlined, a
       theory's speculative attempt, queued.  Once they are all committed,
       its build: a commit of its attempt, if it has one, or the ready
       queue, where dispatch_ready decides whether to pipeline it.  An
       attempt still queued then stays queued if a child could load its
       outline, on its built parents; otherwise it is withdrawn.

       A theory that would cut off early runs no HOL, so it gets no attempt:
       not while every theory outline it would load exports what that
       theory's outputs on disk do and it cuts off on those (they are its
       real parents' unless a gate then fails, and it builds plain once they
       commit), and not once its dependencies are committed and it cuts off
       on them. *)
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
                         pipeline_trace ("cutoff expected: " ^ node_name id))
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

    (* Drops every outline and attempt that loaded node P's outline, which
       failed its gate, and starts them again. *)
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
                    uses consumed andalso (remove_tree stage_root; true)
                | _ => false
          in
            if outline_hit then
              (Array.update (outline, id, ONone); pipeline_trace ("dropped outline: " ^ node_name id))
            else ();
            if attempt_hit then
              (Array.update (attempt, id, ANone);
               (* An attempt started ahead doesn't start ahead again. *)
               if Array.sub (started_ahead, id) then Array.update (no_ahead, id, true) else ();
               pipeline_trace ("dropped attempt: " ^ node_name id))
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
           (* A child resumes only from a heap in its own checkpoint family.
              Project dependencies are loaded from ordinary .uo/.dat artifacts,
              so protecting their checkpoint families pins completed, unused
              state and can defeat the configured budget on a wide/deep graph. *)
           (fn (id, acc) =>
               Binaryset.add
                 (acc, checkpoint_base project (Vector.sub (nodes, id))))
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
        | NONE => raise Error "checkpoint maintenance owner disappeared"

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
            if owner <> id then raise Error "checkpoint maintenance owner mismatch"
            else
              (case !checkpoint_maintenance_queue of
                   [] => checkpoint_maintenance_owner := NONE
                 | next :: rest =>
                     (checkpoint_maintenance_owner := SOME next;
                      checkpoint_maintenance_queue := rest))
        | NONE => raise Error "checkpoint maintenance finished without an owner"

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
          (* Its speculative work can never commit. *)
          (case Array.sub (attempt, id) of ARunning (gen, _) => stop_owner attempt_owner id gen | _ => ());
          (case Array.sub (outline, id) of ORunning (gen, _) => stop_owner outline_owner id gen | _ => ());
          HolbuildStatus.skip status (HolbuildBuildPlan.key node) (HolbuildBuildPlan.logical_name node) cause;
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
            let val value = builds_from_source options project keys (Vector.sub (nodes, id))
            in with_lock (fn () => Array.update (cold, id, SOME value)); value end

    fun speculate run =
      run () handle AheadAbandoned msg => Abandoned msg | e => Failed (build_error_message e)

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
                        pipeline_trace ("outline ready: " ^ node_name id);
                        List.app consider_locked (Array.sub (dependents, id)))
                   | NotCold => Array.update (outline, id, OOff)
                   | Abandoned _ => Array.update (outline, id, OOff)
                   | Failed msg =>
                       (Array.update (outline, id, OOff);
                        #outline_failures counts := !(#outline_failures counts) + 1;
                        pipeline_trace ("outline failed: " ^ node_name id ^ "\n" ^ msg)))
          | _ => ());
       signal ())

    fun finish_attempt_locked id gen outcome =
      let
        fun drop () = case outcome of Succeeded {stage_root, ...} => remove_tree stage_root | _ => ()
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
                         (case withheld_outline (#stage result) of
                              SOME reason =>
                                (#withheld counts := !(#withheld counts) + 1;
                                 pipeline_trace ("outline withheld: " ^ node_name id ^ " (" ^ reason ^ ")"))
                            | NONE => ());
                         pipeline_trace ("attempt done: " ^ node_name id))
                    | NotCold => (Array.update (cold, id, SOME false); Array.update (attempt, id, AOff))
                    | Failed msg =>
                        (* It builds again without deferring its proofs, now
                           and in later builds of the same input. *)
                        (Array.update (attempt, id, AOff);
                         #attempt_failures counts := !(#attempt_failures counts) + 1;
                         let val key = HolbuildBuildPlan.input_key_for keys (Vector.sub (nodes, id))
                         in outline_skips := Binaryset.add (!outline_skips, key); add_outline_skip root key end;
                         pipeline_trace ("attempt failed: " ^ node_name id ^ "\n" ^ msg))
                    | Abandoned msg =>
                        (Array.update (attempt, id, ANone);
                         Array.update (no_ahead, id, true);
                         pipeline_trace ("ahead abandoned: " ^ node_name id ^ " (" ^ msg ^ ")"));
                  consider_locked id)
           | _ => drop ());
        signal ()
      end

    fun run_outline id gen view =
      let
        val base = Path.concat(run_dir, Int.toString gen)
        val outcome =
          speculate
            (fn () => (build_outline project plan (outline_view root view) base (Vector.sub (nodes, id));
                       Succeeded ()))
      in
        with_lock (fn () => finish_outline_locked id gen base outcome)
      end

    (* The outline the pipelined build GEN of theory ID published in STAGE,
       installed for its dependents unless that build has been dropped. *)
    fun publish_theory_outline id gen stage =
      let
        val base = Path.concat(run_dir, Int.toString gen)
        fun current () =
          not (speculation_stopped_locked ()) andalso
          (case Array.sub (outline, id) of ORunning (g, _) => g = gen | _ => false)
        (* What the attempt loaded: its late parents' too, once arrived. *)
        fun loaded () =
          if current () then (case Array.sub (outline, id) of ORunning (_, consumed) => SOME (view_of consumed) | _ => NONE)
          else NONE
      in
        case with_lock loaded of
          NONE => ()
        | SOME view =>
          case speculate (fn () => (install_theory_outline root plan (outline_view root view) stage base
                                      (Vector.sub (nodes, id));
                                    Succeeded ())) of
              Succeeded () =>
                let val unchanged = outline_mismatch root run_dir base (Vector.sub (nodes, id)) = NONE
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
                                 pipeline_trace ("outline ready: " ^ node_name id);
                                 List.app consider_locked (Array.sub (dependents, id));
                                 signal ())
                            | _ => ())
                end
            | outcome =>
                with_lock
                  (fn () =>
                      (if current () then Array.update (outline, id, OOff) else ();
                       #outline_failures counts := !(#outline_failures counts) + 1;
                       pipeline_trace ("outline failed: " ^ node_name id ^
                                       (case outcome of Failed msg => "\n" ^ msg | _ => ""))))
      end

    (* For attempt GEN of theory ID, started ahead of its late parent P
       while P's build PRODUCER (producer) ran: P's load stem once that
       build has outlined P or P is built, after which the attempt has
       loaded it.  Raises AheadAbandoned once the attempt is dropped or
       that build of P is no longer running. *)
    fun arrived id gen (p, p_producer) =
      with_lock
        (fn () =>
            let
              fun gone why = raise AheadAbandoned why
              val stem = load_stem (Vector.sub (nodes, p))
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
                 pipeline_trace ("ahead arrived: " ^ node_name p ^ " for " ^ node_name id);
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
                                SOME (outline_path root base stem))
                             else other consumed
                         | _ => other consumed)
                | _ => gone "the attempt was dropped"
            end)

    fun run_attempt id gen view late =
      let
        val node = Vector.sub (nodes, id)
        val outlines = outline_view root view
        val dir = Path.concat(run_dir, "ahead-" ^ Int.toString gen)
        fun stand_in parent = outline_path root dir (load_stem parent)
        val late_nodes = map (fn (p, _) => Vector.sub (nodes, p)) late
        val ahead_view =
          fn stem => case List.find (fn parent => load_stem parent = stem) late_nodes of
                         SOME parent => SOME (stand_in parent)
                       | NONE => outlines stem
        val ahead =
          if null late then NONE
          else
            SOME (load_ahead_locally
                    {tc = tc, root = root, plan = plan, base_context = base_context, view = ahead_view, dir = dir,
                     late = late_nodes, stand_in = stand_in, arrived = fn parent =>
                       arrived id gen (valOf (List.find (fn (p, _) => p = node_id parent) late))})
        val outcome =
          speculate
            (fn () =>
                if not (cold_node id) then NotCold
                else
                  Succeeded
                    (build_speculative options tc project base_context plan keys toolchain_key run_dir
                       (if null late then outlines else ahead_view) (Int.toString gen)
                       (publish_theory_outline id gen) ahead node))
        val _ = if null late then () else remove_tree dir
      in
        with_lock (fn () => finish_attempt_locked id gen outcome)
      end

    (* Once node ID has built, its outline is final: one still running is
       stopped, and a ready one must pass the gate, or everything that loaded
       it is dropped and its input key goes on the skip list. *)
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
              case if is_theory id then outline_mismatch root run_dir base node else NONE of
                  NONE => pipeline_trace ("gate passed: " ^ node_name id)
                | SOME reason =>
                (pipeline_trace ("gate failed: " ^ node_name id ^ " (" ^ reason ^ ")");
                 add_outline_skip root (HolbuildBuildPlan.input_key_for keys node);
                 with_lock
                   (fn () =>
                       (#gate_failures counts := !(#gate_failures counts) + 1;
                        outline_skips := Binaryset.add (!outline_skips, HolbuildBuildPlan.input_key_for keys node);
                        Array.update (outline, id, OOff);
                        drop_consumers_locked id;
                        signal ())))
      end

    fun worker () =
      let
        fun loop () =
          case next_work () of
              NONE => worker_exit ()
            | SOME (OutlineWork (id, gen, view)) => (run_outline id gen view; loop ())
            | SOME (AttemptWork (id, gen, view, late)) => (run_attempt id gen view late; loop ())
            | SOME (CommitWork (id, result)) =>
                build id false
                  (fn node =>
                      build_one is_settled is_failed (SOME result) dat_hash_cache status options tc project base_context plan keys
                        toolchain_key node
                      before remove_tree (#stage_root result))
            | SOME (PlainWork id) =>
                build id true (fn node => build_one is_settled is_failed NONE dat_hash_cache status options tc project base_context plan keys toolchain_key node)
        (* A pipelined build's commit saves no checkpoints, so it needs no
           checkpoint maintenance. *)
        and build id may_checkpoint run =
                let val node = Vector.sub (nodes, id)
                in
                  ((let
                      val outcome = run node
                      val _ = if pipelining then check_gate id else ()
                      val collect_protected =
                        may_checkpoint andalso checkpoints_possible andalso
                        outcome_may_create_checkpoints options project node outcome
                    in
                      if collect_protected then
                        let
                          val protected = begin_checkpoint_maintenance id
                          val _ = Option.app (fn state => refresh_checkpoint_budget_after_node state project node protected)
                                    budget_state
                        in
                          finish_checkpoint_maintenance id
                        end
                      else finish_success id
                    end;
                    loop ())
                   handle e =>
                     let
                       val msg = build_error_message e
                       val artifacts = build_error_debug_artifacts e
                     in
                       (HolbuildStatus.fail_with_debug_artifacts
                         status (HolbuildBuildPlan.key node) (HolbuildBuildPlan.logical_name node)
                         msg artifacts
                        handle IO.Io _ => ());
                       finish_failure id (reported_failure e);
                       loop ()
                     end)
                end
      in
        loop ()
      end

    fun wait_workers_locked () =
      if !active = 0 then ()
      else (ConditionVar.wait (cv, mutex); wait_workers_locked ())

    fun wait_workers_result () =
      (lock (); wait_workers_locked (); rev (!failures) before unlock ())
      handle e => (unlock (); raise e)

    fun wait_worker_threads threads =
      if List.exists Thread.isActive threads then
        (OS.Process.sleep (Time.fromReal 0.05); wait_worker_threads threads)
      else ()

    fun remove_speculation () =
      (Array.app (fn ADone (_, _, {stage_root, ...}) => remove_tree stage_root | _ => ()) attempt;
       remove_tree run_dir)

    val _ = List.app consider_locked (List.tabulate (node_count, fn id => id))
  in
    let
      val threads = List.tabulate (jobs, fn _ => Thread.fork (worker, []))
      val result = wait_workers_result ()
      val _ = wait_worker_threads threads
      val {outlines, outline_failures, gate_failures, attempt_failures, withheld} = counts
    in
      if pipelining then
        (remove_speculation ();
         pipeline_trace ("summary: outlines=" ^ Int.toString (!outlines) ^
                         " outline_failures=" ^ Int.toString (!outline_failures) ^
                         " gate_failures=" ^ Int.toString (!gate_failures) ^
                         " attempt_failures=" ^ Int.toString (!attempt_failures) ^
                         " withheld=" ^ Int.toString (!withheld)))
      else ();
      raise_build_failures result
    end
  end

fun write_text_atomic path text =
  let
    val tmp = path ^ ".tmp"
    val out = TextIO.openOut tmp
      handle e => raise Error ("could not write " ^ tmp ^ ": " ^ General.exnMessage e)
    fun close () = TextIO.closeOut out handle _ => ()
    fun remove_tmp () = FS.remove tmp handle _ => ()
  in
    (HolbuildBoundedOutput.text (out, text);
     TextIO.closeOut out;
     FS.rename {old = tmp, new = path}
       handle e => (remove_tmp ();
                    raise Error ("could not replace " ^ path ^ ": " ^ General.exnMessage e)))
    handle e => (close (); remove_tmp (); raise e)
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
            SOME (dependency_input_context_key toolchain_key plan keys node)
        | _ => NONE
    val line =
      case dependency_key of
          SOME deps_key => String.concat [dump_key_label key, "\t", input_key, "\t", deps_key]
        | NONE => String.concat [dump_key_label key, "\t", input_key]
  in
    (key, line)
  end

fun compare_dump_rows ((left, _), (right, _)) = String.compare(left, right)

(* Key dumps are normally a faithful view of the build's cache keys.  Tests may
   supply a fixed toolchain identity: real toolchain keys hash platform-built
   HOL binaries, so using them in a checked-in golden fixture would make that
   fixture host-specific.  The fixed identity stands for both the theory
   toolchain key and the exact toolchain key.  This affects only the
   diagnostic dump; execution and cache lookup continue to use the real keys. *)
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
          write_text_atomic path text
        end

(* A node whose metadata already records its input key is most likely up to
   date, so fetching its entry would only download what the build won't use. *)
fun prefetch_key (options : build_options) project keys node =
  let val input_key = HolbuildBuildPlan.input_key_for keys node
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.TheoryScript =>
          if cache_enabled node andalso not (force_node options project node) andalso
             not (built_here_for project node input_key) then
            SOME input_key
          else NONE
      | _ => NONE
  end

(* For a worker's transfers. *)
fun transfer_all work items = parallel_all 4 work items

(* For remote cache lookups, which are mostly latency. *)
val remote_probe_width = 16

fun prefetch_limit jobs =
  Option.getOpt (!HolbuildRemoteCacheConfig.prefetch_concurrency, Int.max (50, 2 * jobs))

(* Starts --prefetch-concurrency (default max(50, 2 * jobs)) background
   threads that hydrate the plan's remote theory cache entries into the local
   cache, in build order, while the build runs; returns a function that drops
   the nodes not yet started and waits for the copies in flight.  The build
   workers keep their own demand restore, so they never wait behind a
   prefetch. *)
fun start_remote_cache_prefetch (options : build_options) project plan keys jobs no_entry =
  case HolbuildRemoteCacheConfig.url () of
      SOME url =>
        if not (#use_cache options) then (fn () => ())
        else
          let
            val root = cache_root ()
            (* NO_ENTRY says a node has no entry to fetch: one found up to
               date, or a remote worker failed it or one it depends on. *)
            val nodes = List.filter (not o no_entry) (HolbuildBuildPlan.selected_nodes plan)
            fun prefetch node =
              case prefetch_key options project keys node of
                  SOME key => prefetch_remote_cache_key (node_cache_usable options project node) root url key
                | NONE => ()
            val limit = prefetch_limit jobs
            val _ = cache_trace ("remote cache prefetch threads: " ^ Int.toString (Int.min (limit, length nodes)))
            val {add, stop, ...} = start_background_pool limit prefetch
          in
            List.app add nodes;
            stop
          end
    | NONE => (fn () => ())

(* For build --remote-exec while it follows its batch: starts copying into
   the local cache the remote entries of KEYS, the keys of the plan's
   theories outside the batch that export found missing here, which the
   remote cache may hold, as start_remote_cache_prefetch does.  Returns
   {add, drain, stop}: add copies the entry of one more key, as the batch
   finishes its action; drain waits for the copies added so far; stop drops
   the copies not yet started, which the build's own prefetch makes, and
   waits for those in flight.  NODE_OF gives the plan's node of a key, whose
   timeout contract the copy must serve. *)
fun start_remote_exec_prefetch (options : build_options) project node_of jobs keys =
  let val none = {add = fn _ => (), drain = fn () => (), stop = fn () => ()}
  in
    case HolbuildRemoteCacheConfig.url () of
        SOME url =>
          if not (#use_cache options) then none
          else
            let
              fun usable key =
                case node_of key of
                    SOME node => node_cache_usable options project node
                  | NONE => (fn _ => true)
              val pool as {add, ...} =
                start_background_pool (prefetch_limit jobs)
                  (fn key => prefetch_remote_cache_key (usable key) (cache_root ()) url key)
            in
              List.app add keys;
              pool
            end
      | NONE => none
  end

(* The nodes a check during a batch found up to date, each with the input
   key it checked, and the hashes of their theories' data it read. *)
type settled = {nodes : (string, string) Binarymap.dict, dat_hash_cache : file_hash_cache}

(* For build --remote-exec while it follows a batch: checks on JOBS
   background threads, writing nothing, which selected nodes are up to date
   as the restore after the batch, with OPTIONS, would find them.  Nodes in
   the batch (their input keys in BATCH_KEYS) or deferred (their node keys in
   DEFERRED), and the nodes that depend on them, aren't checked: the restore
   replaces their outputs.  Then it remembers the output digests of the
   checked nodes the batch's theories depend on, which their restore takes.
   Returns {drain, settled}: drain waits for the checks; settled drops those
   that haven't started, waits for the others, and gives the nodes found up
   to date whose dependencies all were too. *)
fun start_settled_check (options : build_options) tc project plan keys toolchain_key jobs batch_keys deferred =
  let
    fun input_key node = HolbuildBuildPlan.input_key_for keys node
    val key = HolbuildBuildPlan.key
    val in_batch = Binaryset.addList (Binaryset.empty String.compare, batch_keys)
    val deferred = Binaryset.addList (Binaryset.empty String.compare, deferred)
    (* In plan order, so a node's dependencies come before it. *)
    val (outside, cone) =
      List.foldl
        (fn (node, (outside, cone)) =>
            if Binaryset.member (in_batch, input_key node) orelse Binaryset.member (deferred, key node) orelse
               List.exists (fn dep => Binaryset.member (cone, key dep)) (HolbuildBuildPlan.direct_project_deps plan node)
            then (outside, Binaryset.add (cone, key node))
            else (node :: outside, cone))
        ([], Binaryset.empty String.compare) (HolbuildBuildPlan.selected_nodes plan)
    val outside = rev outside
    val dat_hash_cache = new_file_hash_cache ()
    val passed = ref (Binarymap.mkDict String.compare)
    val passed_mutex = Mutex.mutex ()
    fun check node =
      let val policy = node_policy options project node
      in
        if not (force_node options project node) andalso not (always_reexecute node) andalso
           not (trace_steps policy) andalso
           (case up_to_date_metadata dat_hash_cache (#allow_cache_timeout_discrepancy options) policy
                   project plan (input_key node) node of
                SOME text => not (metadata_needs_rewrite (#emit_output_hashes options) node text)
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
    val {add, drain, stop} = start_background_pool (Int.max (1, jobs)) (fn work => work ())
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
        val hashes = new_file_hash_cache ()
        fun keep_hash node =
          if Option.isSome (Binarymap.peek (nodes, key node)) andalso
             #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript
          then
            let val path = #data_path (theory_outputs node)
            in
              case Binarymap.peek (!(#entries dat_hash_cache), path) of
                  SOME hash => #entries hashes := Binarymap.insert (!(#entries hashes), path, hash)
                | NONE => ()
            end
          else ()
      in
        List.app keep_hash outside;
        cache_trace ("up to date during the batch: " ^ Int.toString (Binarymap.numItems nodes) ^ " of " ^
                     Int.toString (length outside) ^ " nodes outside it");
        {nodes = nodes, dat_hash_cache = hashes}
      end
  in
    (List.app (fn node => add (fn () => check node)) outside;
     List.app (fn nodes => add (fn () => ignore (remember_output_digests toolchain_key plan nodes))) (chunks batch_ancestors);
     {drain = drain, settled = settled})
    handle e => (stop (); raise e)
  end

(* Linux PSI: total microseconds runnable tasks, machine-wide, waited for a CPU.
   NONE where /proc/pressure/cpu doesn't exist (e.g. macOS). *)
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
        cache_trace ("system cpu pressure some delta: " ^ LargeInt.toString (after_us - before_us) ^ "us")
    | _ => ()

(* Builds the plan; SETTLED, from start_settled_check, holds the nodes a
   check during the batch found up to date, and FAILED the input keys of the
   theories the batch's workers failed: those fail and their dependents are
   skipped, but only another node's failure is raised. *)
fun build_checked (settled : settled option) failed (options : build_options) tc project plan keys toolchain_key jobs =
  let
    val cpu_pressure_start =
      if HolbuildStatus.cache_trace_enabled () then cpu_pressure_total_us () else NONE
    (* A build under --no-checkpoint-saves evicts no checkpoints. *)
    val budget_state =
      if #no_checkpoint_saves options then NONE
      else SOME (create_checkpoint_budget_state project)
    val _ =
      Option.app
        (fn state =>
            (register_checkpoint_budget_bases state
               (map (checkpoint_base project) (HolbuildBuildPlan.selected_nodes plan));
             enforce_checkpoint_budget_state_excluding state []))
        budget_state
    (* A build that only restores adds nothing to the store; it leaves
       sweeping it to the builds that do. *)
    val _ = if #restore_only options orelse #no_checkpoint_saves options then () else sweep_local_heap_store ()
    val base_context = toolchain_base_context tc
    val _ = dump_keys_if_requested (build_config_lines_for_node options project) toolchain_key plan keys
    (* Only for the input key it was checked for. *)
    fun is_settled node =
      case settled of
          SOME {nodes, ...} =>
            Binarymap.peek (nodes, HolbuildBuildPlan.key node) = SOME (HolbuildBuildPlan.input_key_for keys node)
        | NONE => false
    val failed = Binaryset.addList (Binaryset.empty String.compare, failed)
    fun is_failed node = Binaryset.member (failed, HolbuildBuildPlan.input_key_for keys node)
    (* The failed nodes and those depending on them, in plan order, so a
       node's dependencies come before it. *)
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
      check_only_node options node
    val dat_hash_cache =
      case settled of
          SOME {dat_hash_cache, ...} => dat_hash_cache
        | NONE => new_file_hash_cache ()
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
            if jobs <= 1 then build_serial is_settled is_failed dat_hash_cache status options tc project base_context plan keys toolchain_key budget_state
            else build_parallel is_settled is_failed dat_hash_cache status options tc project base_context plan keys toolchain_key jobs budget_state
        in
          (build_nodes (); stop_prefetch ())
          handle e => (stop_prefetch (); raise e)
        end
    in
      (run (); HolbuildStatus.finish status;
       trace_cpu_pressure_delta cpu_pressure_start;
       Option.app
         (fn state =>
             (finalize_checkpoint_budget_state_excluding state (!(#refreshed state)) [];
              clear_checkpoint_index_dirty state))
         budget_state)
      handle e => (HolbuildStatus.finish status;
                   trace_cpu_pressure_delta cpu_pressure_start;
                   Option.app
                     (fn state =>
                         (finalize_checkpoint_budget_state_excluding state true [];
                          clear_checkpoint_index_dirty state))
                     budget_state;
                   raise e)
    end
  end

fun build options tc project plan toolchain_key jobs =
  build_checked NONE [] options tc project plan
    (HolbuildBuildPlan.input_keys (build_config_lines_for_node options project)
       (HolbuildToolchain.action_toolchain_key tc (fn _ => toolchain_key)) plan)
    toolchain_key jobs

(* After remote execution, force and tracing have already been fulfilled. *)
fun remote_restore_options restore_only ({use_cache, verify_cache, force_targets, checkpoint_targets, skip_checkpoints, no_checkpoint_saves, checkpoint_seconds, proof_steps,
                           new_ir, proof_scope, node_tactic_timeouts, heavy_tactic_timeout, repl_on_failure,
                           emit_output_hashes, allow_cache_timeout_discrepancy, trknl, fail_fast, all_checkpoints, promote_preload,
                           check_only_targets, ...} : build_options)
    : build_options =
  {use_cache = use_cache, verify_cache = verify_cache, force = ForceNone, force_targets = force_targets,
   checkpoint_targets = checkpoint_targets, check_only_targets = check_only_targets, skip_checkpoints = skip_checkpoints,
   no_checkpoint_saves = no_checkpoint_saves, checkpoint_seconds = checkpoint_seconds,
   proof_steps = proof_steps, new_ir = new_ir, proof_scope = proof_scope,
   node_tactic_timeouts = node_tactic_timeouts, heavy_tactic_timeout = heavy_tactic_timeout,
   trace_steps = false, repl_on_failure = repl_on_failure,
   emit_output_hashes = emit_output_hashes,
   allow_cache_timeout_discrepancy = allow_cache_timeout_discrepancy, trknl = trknl,
   restore_only = restore_only, fail_fast = if restore_only then false else fail_fast,
   all_checkpoints = all_checkpoints, promote_preload = promote_preload}

(* Early cutoff for the theories export_action_specs deferred, once what they
   depend on is in the cache: restores (or builds, if not theories) the
   nodes they depend on, and runs each deferred theory's early cutoff, as
   restore_only does, without reporting progress.  As in build, a node is
   tried only when every dependency settled, so its dependencies' outputs
   are final; the rest are left for the next batch.  SETTLED, from
   start_settled_check, holds nodes already found up to date, which are
   not checked again.  The entries it reuses stay local for the next export
   to publish.  Returns how many deferred theories settled, and SETTLED
   with the nodes settled here added, for the build that follows. *)
fun settle_deferred (settled : settled option) (options : build_options) tc project plan keys toolchain_key deferred =
  let
    val options = remote_restore_options true options
    val base_context = toolchain_base_context tc
    val {nodes = checked, dat_hash_cache} =
      Option.getOpt (settled, {nodes = Binarymap.mkDict String.compare, dat_hash_cache = new_file_hash_cache ()})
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
    (* The checked nodes are neither deferred nor depend on a deferred node. *)
    fun settle node =
      let val key = HolbuildBuildPlan.key node
      in
        if not (Binaryset.member (needed, key)) orelse is_checked node then false
        else if List.exists (fn dep => Binaryset.member (!unsettled, HolbuildBuildPlan.key dep))
                  (HolbuildBuildPlan.direct_project_deps plan node) then
          (unsettled := Binaryset.add (!unsettled, key); false)
        else
          (ignore (build_node NONE dat_hash_cache options tc project base_context plan keys toolchain_key node);
           HolbuildBuildPlan.forget_output_digest plan node;
           passed := Binarymap.insert (!passed, key, HolbuildBuildPlan.input_key_for keys node);
           Binaryset.member (deferred, key))
          handle Error _ => (unsettled := Binaryset.add (!unsettled, key); false)
               | ErrorWithDebugArtifacts _ => (unsettled := Binaryset.add (!unsettled, key); false)
      end
    (* As in build_checked, the checked nodes keep their digests. *)
    fun forget_unchecked_digests () =
      List.app (fn node => if is_checked node then () else HolbuildBuildPlan.forget_output_digest plan node)
        (HolbuildBuildPlan.selected_nodes plan)
    val _ = forget_unchecked_digests ()
    val _ = publish_aliases := false
    val reused = length (List.filter settle (HolbuildBuildPlan.selected_nodes plan))
                 handle e => (publish_aliases := true; raise e)
  in
    publish_aliases := true;
    (* Digests taken here go stale once the next batch's outputs land. *)
    forget_unchecked_digests ();
    HolbuildHolSharedCache.local_build_needed := local_build_needed;
    (reused, {nodes = !passed, dat_hash_cache = dat_hash_cache})
  end

(* The plan's node whose action has input key `input_key`. *)
(* A lookup of PLAN's selected node with an input key, its index built on
   first use.  Where two nodes share a key, the first selected one wins. *)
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

(* Fetch a worker's log to LOG, replacing what was there.  The worker reported
   it, so it is read as required. *)
fun fetch_remote_log log log_sha256 =
  (ensure_parent log;
   remove_file log;
   (case HolbuildRemoteCacheConfig.url () of
        NONE => NONE
      | SOME url =>
          case HolbuildRemoteCache.required (fn () =>
                 HolbuildRemoteCache.fetch_unlisted_blob (HolbuildRemoteCache.remote url)
                   {hash = log_sha256, dst = log}) of
              HolbuildCacheBackend.Hit => SOME log
            | _ => (remove_file log; NONE))
   handle e => (remove_file log; raise e))

(* Fetch a worker's log to the same location as a local theory build. *)
fun fetch_remote_build_log project node log_sha256 =
  fetch_remote_log (current_build_log (current_log_dir (project_artifact_root project) (package node) (logical_name node)))
    log_sha256

(* Fetch a worker's log that no theory of the plan is known to own to a path
   named for its hash, leaving the theories' own logs alone.  The hash comes
   from the coordinator, so a malformed one touches no file. *)
fun fetch_remote_batch_log project log_sha256 =
  if not (HolbuildHash.valid_sha256 log_sha256)
  then raise Error ("the coordinator named a malformed log hash: " ^ log_sha256)
  else
    fetch_remote_log
      (Path.concat(Path.concat(project_artifact_root project, ".holbuild/logs/remote"), log_sha256 ^ ".log"))
      log_sha256

(* Print THEORY's worker log, which no theory of the plan is known to own; one
   that can't be fetched is warned of. *)
fun report_batch_log project theory log_sha256 =
  let
    fun warn_log reason = warn ("remote execution: could not fetch the build log of " ^ theory ^ ": " ^ reason)
  in
    (case fetch_remote_batch_log project log_sha256 of
         SOME path => HolbuildStatus.message_stderr (child_log_detail path ^ "\n")
       | NONE => warn_log "the remote cache doesn't hold it")
    handle HolbuildRemoteCache.Unavailable reason => warn_log reason
         | Error reason => warn_log reason
         | OS.SysErr (reason, _) => warn_log reason
         | e as IO.Io _ => warn_log (General.exnMessage e)
  end

(* The logs of the theories a failed batch finished, for what they report
   (such as a proof step that passed on its retry).  They are optional: one
   that can't be fetched is skipped. *)
fun restore_finished_build_logs (options : build_options) tc project plan keys toolchain_key logs =
  let
    val theories = List.filter
      (fn node => #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript)
      (HolbuildBuildPlan.selected_nodes plan)
    val nodes = List.foldl
      (fn (node, table) => Redblackmap.insert (table, HolbuildBuildPlan.input_key_for keys node, node))
      (Redblackmap.mkDict String.compare) theories
    fun restore (key, SOME sha) =
          ((case Redblackmap.peek (nodes, key) of
                SOME node => ignore (fetch_remote_build_log project node sha)
              | NONE => ())
           handle Thread.Interrupt => raise Thread.Interrupt
                | _ => ())
      | restore (_, NONE) = ()
  in
    detail_time_phase "build.remote_failure.finished_logs"
      (fn () => parallel_all remote_probe_width restore logs)
  end

(* Logs belong to this execution, not the cached theory entry. *)
fun restore_remote_build_logs (options : build_options) tc project plan keys toolchain_key logs =
  let
    val log_table = List.foldl
      (fn ((key, sha), table) => Redblackmap.insert (table, key, sha))
      (Redblackmap.mkDict String.compare) logs
    fun required_log node =
      force_node options project node orelse trace_steps (checkpoint_policy_for_node options project node)
    fun restore node =
      let
        val traced = trace_steps (checkpoint_policy_for_node options project node)
        val required = required_log node
        val key = HolbuildBuildPlan.input_key_for keys node
        val reported = Redblackmap.peek (log_table, key)
        val log =
          Option.mapPartial (fetch_remote_build_log project node) (Option.join reported)
          handle e as HolbuildRemoteCache.Unavailable _ => if required then raise e else NONE
        val reason =
          (if Option.isSome reported then "could not fetch the remote build log for "
           else "remote batch did not execute the required theory ") ^ package node ^ ":" ^ logical_name node
      in
        case log of
            NONE =>
              if required then raise Error reason
              else (if Option.isSome (Option.join reported) then warn reason else (); NONE)
          | SOME path => SOME (node, traced, path)
      end
    (* Check all required logs before printing any trace: a missing one may
       send the whole build back to local execution. *)
    val theories = List.filter
      (fn node => #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript)
      (HolbuildBuildPlan.selected_nodes plan)
    (* Clear every required target first, even if an earlier log is missing. *)
    val _ = List.app (fn node =>
      if force_node options project node orelse trace_steps (checkpoint_policy_for_node options project node) then
        let val dir = current_log_dir (project_artifact_root project) (package node) (logical_name node)
        in remove_file (current_build_log dir); remove_file (current_proof_trace_log dir) end
      else ()) theories
    (* Fetched in parallel, keeping the order of the theories.  An optional
       log outage must not put the transport into cooldown before the
       required logs have been fetched, so those go first. *)
    fun restore_all nodes =
      let
        val results = Array.array (length nodes, NONE)
        val indexed = ListPair.zip (List.tabulate (length nodes, fn i => i), nodes)
      in
        parallel_all remote_probe_width (fn (i, node) => Array.update (results, i, restore node)) indexed;
        Array.foldr (fn (SOME r, acc) => r :: acc | (NONE, acc) => acc) [] results
      end
    (* An optional log the batch didn't report has nothing to fetch. *)
    fun optional_log node =
      not (required_log node) andalso
      Redblackmap.inDomain (log_table, HolbuildBuildPlan.input_key_for keys node)
    val restored = restore_all (List.filter required_log theories)
    val restored = restored @ restore_all (List.filter optional_log theories)
    fun report (node, traced, path) =
      if not traced then ()
      else
        let val trace = current_proof_trace_log
                          (current_log_dir (project_artifact_root project) (package node) (logical_name node))
        in
          ignore (preserve_log path trace);
          Option.app HolbuildStatus.message_stdout (HolbuildTheoryDiagnostics.summarize_trace_steps path);
          HolbuildStatus.message_stdout ("proof step trace log: " ^ trace ^ "\n")
        end
  in
    List.app report restored
  end

end
end

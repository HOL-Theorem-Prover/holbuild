structure HolbuildBuildExecLocalBuild =
struct
local
  structure Progress = HolbuildBuildAttemptProgress
  structure Base = HolbuildBuildExecBase
  structure Checkpoints = HolbuildBuildExecCheckpointStorage
  structure TheoryCache = HolbuildBuildExecTheoryCache
  structure ProofSetup = HolbuildBuildExecProofSetup
  structure TheoryActions = HolbuildBuildExecTheoryActions

  fun current_input_metadata project node input_key =
    case Checkpoints.current_metadata (TheoryCache.metadata_path project node) of
        SOME text => if TheoryActions.metadata_input_key_matches input_key text then SOME text else NONE
      | NONE => NONE
in
(* The session loads the current theory on top of its ancestor heap. *)
datatype run_from_state =
  DepsLoadedState of {path : string, load : string option}
| NoRunFromState of string

fun built_here_for project node input_key =
  Option.isSome (current_input_metadata project node input_key)

(* Run holds no project lock. If eviction wins, loading the chosen checkpoint fails safely. *)
fun run_from_state tc project plan keys node =
  let
    val name = Base.logical_name node
    val toolchain_key = HolbuildToolchain.toolchain_key tc
    val dat_hash_cache = Checkpoints.new_file_hash_cache ()
    fun built_for_current_source dep =
      case current_input_metadata project dep (HolbuildBuildPlan.input_key_for keys dep) of
          SOME text => TheoryActions.installed_output_matches dat_hash_cache dep text
        | NONE => false
    val deps_key =
      if List.all built_for_current_source (HolbuildBuildPlan.transitive_project_deps plan node)
      then ProofSetup.dependency_context_key project toolchain_key plan keys node
      else ProofSetup.dependency_input_context_key toolchain_key plan keys node
    val base = Checkpoints.checkpoint_base project node
    fun heap_path dir = OS.Path.concat(dir, "deps_loaded.save")
    fun deps_loaded_current dir =
      HolbuildCheckpointStore.ok_current (heap_path dir)
        [("kind", "deps_loaded"), ("deps_key", OS.Path.file dir)]
    val deps_root = Checkpoints.deps_checkpoint_root base
    fun deps_dir root = OS.Path.concat(root, deps_key)
    fun ready dir =
      DepsLoadedState {path = heap_path dir,
                       load = if built_for_current_source node then SOME (Base.load_stem node) else NONE}
    fun search_tool_cache_checkpoints () =
      let
        val scoped_roots = map Checkpoints.deps_checkpoint_root
          (Checkpoints.tool_cache_checkpoint_families base)
        fun deps_changed root =
          List.exists (fn dir => OS.Path.file dir <> deps_key andalso deps_loaded_current dir)
            (Checkpoints.children root)
      in
        case List.find deps_loaded_current (map deps_dir scoped_roots) of
            SOME dir => ready dir
          | NONE =>
              if List.exists deps_changed (deps_root :: scoped_roots) then
                NoRunFromState ("the dependencies or HOL toolchain of " ^ name ^
                                " changed since its checkpoints were saved")
              else
                NoRunFromState (name ^ " has no current checkpoint (not built yet, restored from the cache " ^
                                "without a local build, " ^
                                "built with --skip-checkpoints, or removed by gc)")
      end
  in
    if not (TheoryActions.root_package_node project node) then
      NoRunFromState (name ^ " is in dependency package " ^ Base.package node ^
                      "; holbuild keeps checkpoints only for root-package theories")
    else if deps_loaded_current (deps_dir deps_root) then ready (deps_dir deps_root)
    else search_tool_cache_checkpoints ()
  end

type proof_ir_input = {name : string, tactic_start : int, tactic_end : int, tactic_text : string}

fun analyser_proof_ir_plan_sml (inputs : proof_ir_input list) =
  case HolbuildDependencies.current_analyser_path () of
      NONE => raise Base.Error "internal error: HOL analyser is not configured"
    | SOME analyser =>
        let
          fun proof_line (i, {name, tactic_start, tactic_end, tactic_text} : proof_ir_input) =
            HolbuildAnalysisProtocol.join ["theorem", Int.toString i, name,
                                           Int.toString tactic_start, Int.toString tactic_end, tactic_text]
          val request = String.concatWith "\n"
            ([HolbuildAnalysisProtocol.join ["version", HolbuildAnalysisProtocol.protocol_version],
              HolbuildAnalysisProtocol.join ["command", "proof-ir-plan"]] @
             map proof_line (ListPair.zip (List.tabulate(length inputs, fn i => i), inputs)) @
             [HolbuildAnalysisProtocol.join ["end"]]) ^ "\n"
          val text = case HolbuildDependencies.analyser_response analyser request of
                         SOME text => text
                       | NONE => raise Base.Error "holbuild-hol-analyser failed"
          val expected = length inputs
          val result = Array.array(expected, NONE : (string * string) option)
          fun store id expr =
            case Int.fromString id of
                SOME i => if i >= 0 andalso i < expected then Array.update(result, i, SOME expr)
                          else raise Base.Error ("bad proof-IR response id: " ^ id)
              | NONE => raise Base.Error ("bad proof-IR response id: " ^ id)
          fun loop rest =
            case rest of
                [] => ()
              | line :: more =>
                  (case HolbuildAnalysisProtocol.split line of
                       ["begin-proof-ir", id, _, _, _, expr, factories] => (store id (expr, factories); loop more)
                     | _ => loop more)
          val _ = loop (String.tokens (fn c => c = #"\n") text)
          fun require i =
            case Array.sub(result, i) of
                SOME expr => SOME expr
              | NONE => raise Base.Error ("missing proof-IR plan for theorem boundary " ^ Int.toString i)
        in List.tabulate(expected, require) end

fun reject_unenforced_tactic_timeout policy (action : Base.theory_action) detail =
  case ProofSetup.tactic_timeout policy of
      NONE => ()
    | SOME seconds =>
        raise Base.Error ("cannot enforce requested tactic timeout of " ^
                     TheoryCache.timeout_text (SOME seconds) ^ "s while building " ^
                     #logical action ^ " because theorem instrumentation is unavailable\n" ^
                     detail)

fun source_boundaries_for_action policy (action : Base.theory_action) source_text =
  SOME (Base.detail_time_phase "build.exec.node.analyse_boundaries"
          (fn () => ProofSetup.discover_theorem_boundaries_recovering (#source_file action) source_text))
  handle Base.Error msg =>
    (reject_unenforced_tactic_timeout policy action msg;
     Base.warn ("could not safely instrument theorem boundaries for " ^ #logical action ^
           "; building without proof steps/checkpoints for this theory\n" ^ msg);
     NONE)

fun fallback_theory_checkpoints (action : Base.theory_action) msg =
  (Base.warn ("could not safely instrument theorem boundaries for " ^ #logical action ^
         "; building without proof steps/checkpoints for this theory\n" ^ msg);
   [])

fun theory_checkpoints_for_action policy checkpoint_root (action : Base.theory_action) source_text boundaries errors plans =
  if not (ProofSetup.proof_steps_enabled policy) andalso not (ProofSetup.checkpoint_enabled policy) then []
  else
    let
      val proof_ir_plans =
        if null boundaries then []
        else if ProofSetup.proof_steps_enabled policy then
          case plans of
              SOME plans => plans
            | NONE =>
                Base.detail_time_phase "build.exec.node.proof_ir_plan"
                  (fn () => analyser_proof_ir_plan_sml
                    (map (fn {name, tactic_start, tactic_end, tactic_text, ...} =>
                             {name = name, tactic_start = tactic_start,
                              tactic_end = tactic_end, tactic_text = tactic_text})
                         boundaries))
        else map (fn _ => NONE) boundaries
      val _ =
        case errors of
            [] => ()
          | _ => Base.warn ("HOL source parser recovered while instrumenting theorem boundaries for " ^
                       #logical action ^ "; using recovered theorem boundaries\n" ^
                       String.concatWith "\n" errors)
    in
      Base.detail_time_phase "build.exec.node.checkpoint_specs" (fn () =>
        ProofSetup.theorem_checkpoint_specs (TheoryActions.proof_engine policy) (ProofSetup.tactic_timeout policy)
          (TheoryActions.action_checkpoint_base checkpoint_root action) (#deps_key action)
          (#inputs_key action) (ProofSetup.nondefault_source_name action) source_text proof_ir_plans boundaries)
    end
    handle Base.Error msg =>
      (reject_unenforced_tactic_timeout policy action msg;
       if ProofSetup.proof_steps_enabled policy then raise Base.Error msg
       else fallback_theory_checkpoints action msg)

fun termination_proof_plans_for_action policy (action : Base.theory_action) plans terminations =
  if null terminations orelse not (ProofSetup.proof_steps_enabled policy) then terminations
  else
    let
      val plans =
        case plans of
            SOME plans => plans
          | NONE =>
              Base.detail_time_phase "build.exec.node.proof_ir_plan_terminations"
                (fn () => analyser_proof_ir_plan_sml
                  (map (fn ({name, tactic_start, tactic_end, tactic_text, ...} : HolbuildTheoryCheckpoints.termination) =>
                           {name = name, tactic_start = tactic_start,
                            tactic_end = tactic_end, tactic_text = tactic_text})
                       terminations))
      fun attach (termination, plan) =
        let
          val {name, safe_name, in_local, definition_start, definition_stop, boundary, induction, scope,
               quote_start, quote_end, quote_text, tactic_start, tactic_end, proof_body,
               tactic_text, ...} = termination
        in
          {name = name, safe_name = safe_name, in_local = in_local, induction = induction, scope = scope,
           definition_start = definition_start, definition_stop = definition_stop,
           boundary = boundary, quote_start = quote_start, quote_end = quote_end,
           quote_text = quote_text, tactic_start = tactic_start,
           tactic_end = tactic_end, tactic_text = tactic_text,
           proof_body = proof_body, proof_ir_plan = plan}
        end
    in
      if length plans = length terminations then ListPair.map attach (terminations, plans)
      else raise Base.Error "internal error: proof-IR plan count does not match termination count"
    end
    handle Base.Error msg =>
      (reject_unenforced_tactic_timeout policy action msg;
       raise Base.Error ("could not create termination proof plans for " ^ #logical action ^ "\n" ^ msg))

fun require_scan_instrumentation policy logical kind msg =
  if isSome (ProofSetup.scan_failures policy)
  then raise Base.Error ("cannot scan failures while building " ^ logical ^
                         " because " ^ kind ^ " instrumentation is unavailable\n" ^ msg)
  else ()

(* The analyser's span request failed, or was killed: build the theory
   without proof steps rather than run the analyser over the whole source
   again, which would fail or be killed the same way. *)
fun source_spans_unavailable policy (action : Base.theory_action) msg =
  (reject_unenforced_tactic_timeout policy action msg;
   require_scan_instrumentation policy (#logical action) "theorem" msg;
   if ProofSetup.probe_points_enabled policy
   then raise Base.Error ("cannot report probe points while building " ^ #logical action ^
                          " because theorem instrumentation is unavailable\n" ^ msg)
   else ();
   Base.warn ("could not safely instrument theorem boundaries for " ^ #logical action ^
         "; building without proof steps/checkpoints for this theory\n" ^ msg);
   {source_boundaries = NONE, termination_diagnostics = []})

fun available_termination_diagnostics policy (action : Base.theory_action) error terminations =
  case error of
      NONE => terminations
    | SOME msg =>
      (require_scan_instrumentation policy (#logical action) "termination" msg;
       Base.warn ("could not safely instrument termination diagnostics for " ^ #logical action ^
             "; building without termination goal diagnostics for this theory\n" ^ msg);
       [])

fun source_spans_for_action policy (action : Base.theory_action) source_text =
  if ProofSetup.proof_steps_enabled policy then
    let
      val combined =
        Base.detail_time_phase "build.exec.node.analyse_boundaries"
          (fn () =>
              Base.detail_time_phase "build.exec.node.analyse_terminations"
                (fn () => ProofSetup.discover_boundaries_and_terminations (#source_file action) source_text))
    in
      {source_boundaries = SOME {boundaries = #boundaries combined, errors = #errors combined},
       termination_diagnostics =
         available_termination_diagnostics policy action (#termination_error combined) (#terminations combined)}
    end
    handle Base.Error msg => source_spans_unavailable policy action msg
  else
    {source_boundaries = source_boundaries_for_action policy action source_text,
     termination_diagnostics = []}

fun declaration_checkpoints_for_action policy checkpoint_root (action : Base.theory_action) source_text terminations =
  if not (ProofSetup.checkpoint_enabled policy) orelse not (ProofSetup.theorem_checkpoints_enabled policy) orelse
     not (ProofSetup.proof_steps_enabled policy) then []
  else
    ProofSetup.declaration_checkpoint_specs (TheoryActions.proof_engine policy) (ProofSetup.tactic_timeout policy)
      (TheoryActions.action_checkpoint_base checkpoint_root action) (#deps_key action)
       (#inputs_key action) (ProofSetup.nondefault_source_name action) source_text
       (List.filter (not o #in_local) terminations)
    handle Base.Error msg =>
      (Base.warn ("could not safely create termination-definition checkpoints for " ^ #logical action ^
             "; building without termination-definition checkpoints for this theory\n" ^ msg);
       [])

fun declaration_scan (action : Base.theory_action) source_text =
  HolbuildTheorySpans.scan_declarations (#source_file action) source_text
  handle HolbuildTheoryCheckpoints.Error _ => {spans = [], names = [], line_pragmas = []}

fun action_checkpoints_with early tc policy checkpoint_root (action : Base.theory_action) source_text =
  let
    (* On a failed combined scan, retrying either request would reread the same source. *)
    val (scanned, source_spans) =
      if ProofSetup.proof_steps_enabled policy then
        let
          val scanned as {boundaries, errors, terminations, termination_error, ...} =
            Base.detail_time_phase "build.exec.node.analyse_boundaries"
              (fn () =>
                  Base.detail_time_phase "build.exec.node.analyse_terminations"
                    (fn () =>
                        Base.detail_time_phase "build.exec.node.proof_ir_plan"
                          (fn () =>
                              case early of
                                  SOME wait => wait ()
                                | NONE => HolbuildTheorySpans.scan_with_proof_ir_plans
                                    (ProofSetup.timed_declarations policy)
                                    (#source_file action) source_text)))
        in
          (SOME scanned,
           {source_boundaries = SOME {boundaries = boundaries, errors = errors},
            termination_diagnostics = available_termination_diagnostics policy action termination_error terminations})
        end
        handle HolbuildTheoryCheckpoints.Error msg => (NONE, source_spans_unavailable policy action msg)
      else (NONE, source_spans_for_action policy action source_text)
    val theorem_checkpoints =
      case #source_boundaries source_spans of
          NONE => []
        | SOME {boundaries, errors} =>
            theory_checkpoints_for_action policy checkpoint_root action source_text boundaries errors
              (Option.map #boundary_plans scanned)
    val termination_diagnostics =
      termination_proof_plans_for_action policy action (Option.map #termination_plans scanned)
        (#termination_diagnostics source_spans)
    val declaration_checkpoints =
      declaration_checkpoints_for_action policy checkpoint_root action source_text termination_diagnostics
    val declarations =
      case scanned of SOME scan => #declarations scan
      | NONE =>
          if ProofSetup.proof_steps_enabled policy orelse not (ProofSetup.timed_declarations policy) then
            {spans = [], names = [], line_pragmas = []}
          else declaration_scan action source_text
    val termination_checkpoints =
      if null declaration_checkpoints orelse not (ProofSetup.has_staged_termination tc) then []
      else ProofSetup.termination_checkpoint_specs (TheoryActions.proof_engine policy) (ProofSetup.tactic_timeout policy)
        (TheoryActions.action_checkpoint_base checkpoint_root action) (#deps_key action)
        (#inputs_key action) (ProofSetup.nondefault_source_name action) source_text termination_diagnostics
  in
    {boundaries = Option.getOpt (Option.map #boundaries (#source_boundaries source_spans), []),
     theorem_checkpoints = theorem_checkpoints @ termination_checkpoints,
     declaration_checkpoints = declaration_checkpoints,
     termination_diagnostics = termination_diagnostics,
     declarations = declarations,
     deps = Option.mapPartial #deps scanned}
  end

fun action_checkpoints tc policy checkpoint_root action source_text =
  action_checkpoints_with NONE tc policy checkpoint_root action source_text

(* Failed-prefix checkpoints can have descendants created by a successful resume. *)
fun run_theory_action_checkpoints
      (request as {checkpoints = {theorem_checkpoints, declaration_checkpoints, ...}, ...} : TheoryActions.theory_run)
      (hooks as {retrying, ...} : TheoryActions.run_hooks)
      ({resume, policy, early_failure} : TheoryActions.attempt) =
  let
    fun run_attempt resume failure policy =
      TheoryActions.run_theory_action request hooks {resume = resume, early_failure = failure, policy = policy}
    fun run resume retries_left =
      run_attempt resume early_failure policy
      handle Base.RetryInvalidCheckpoint =>
        if not (ProofSetup.checkpoint_saves_enabled policy) then
          (retrying ();
           run_attempt NONE NONE (ProofSetup.without_checkpoints policy))
        else if retries_left <= 0 then raise Base.RetryInvalidCheckpoint
        else (retrying (); run (Option.map (fn _ => TheoryActions.ReplayEdit) resume) (retries_left - 1))
  in
    run resume (length theorem_checkpoints + length declaration_checkpoints + 1)
  end

(* Before a local build's child: writing the module costs about what the
   child then saves, and later children load it too. *)
fun write_proof_runtime_module tc =
  HolbuildProofRuntimeModule.write_if_missing tc (Time.+ (Time.now (), Time.fromSeconds 60))

fun completion_checkout root = SOME ("run-theory:" ^ root)

fun build_theory_action inputs_stand cache_allowed policy tc root checkout checkpoint_root base_context (action : Base.theory_action) =
  let
    val source_text = Base.read_text (#source_file action)
    val checkpoints = action_checkpoints tc policy checkpoint_root action source_text
    val generated_metadata =
      run_theory_action_checkpoints
        {action = action, tc = tc, root = root, checkout = checkout, checkpoint_root = checkpoint_root,
         base_context = base_context, cache_allowed = cache_allowed, speculative_log = NONE,
         sources = {original_source = source_text, script_source = source_text, completion_checkout = completion_checkout root},
         checkpoints = checkpoints}
        {check_cancelled = #check_cancelled TheoryActions.no_hooks, inputs_stand = inputs_stand,
         retrying = #retrying TheoryActions.no_hooks, observe_child = #observe_child TheoryActions.no_hooks,
         observe_checked = NONE, on_verdict = NONE}
        {resume = NONE, policy = policy, early_failure = NONE}
  in
    if ProofSetup.checkpoint_saves_enabled policy then ProofSetup.remove_failed_prefix_checkpoints (#theorem_checkpoints checkpoints) else ();
    generated_metadata
  end

(* Host heap keys can be shared across worktrees with the same inputs. *)
fun local_heap_context dat_hash_cache toolchain_key plan keys node =
  let
    fun is_theory dep = #kind (HolbuildBuildPlan.source_of dep) = HolbuildSourceIndex.TheoryScript
    fun line dep =
      let val {data_path, sml_path, ...} = Base.theory_outputs dep
      in
        case (Checkpoints.cached_file_hash dat_hash_cache data_path, Checkpoints.cached_file_hash dat_hash_cache sml_path) of
            (SOME dat, SOME sml) => SOME (HolbuildBuildPlan.key dep ^ " " ^ dat ^ " " ^ sml)
          | _ => NONE
      end
    val lines = map line (List.filter is_theory (HolbuildBuildPlan.transitive_project_deps plan node))
  in
    if List.all Option.isSome lines then
      SOME (HolbuildKVCodec.join (("inputs " ^ ProofSetup.dependency_input_context_key toolchain_key plan keys node) :: map valOf lines))
    else NONE
  end

fun local_heap_key ({tool_cache, ...} : TheoryCache.script_inputs) tc heap_context (action : Base.theory_action) =
  let
    val tools =
      case Checkpoints.local_tool_cache_key (Option.map #dir tool_cache) of
          SOME key => ["tool-cache-dir=" ^ key]
        | NONE => []
  in
    HolbuildHash.string_sha256
      (HolbuildKVCodec.render
         (["holbuild-local-heap-v1",
           "deps=" ^ HolbuildHash.string_sha256 heap_context,
           "loads=" ^ HolbuildHash.string_sha256 (HolbuildKVCodec.render (map Base.theory_load_key_line (#loads action))),
           "toolchain-exact=" ^ Base.exact_toolchain_key tc,
           "holdir=" ^ OS.FileSys.fullPath (#holdir tc),
           "runtime=" ^ ProofSetup.heap_runtime_identity ()] @ tools))
  end

fun host_heap_location store heap =
  {store = store, heap = heap, stored = TheoryActions.store_path store heap "deps_loaded.save"}

(* An inode can be reused after a discard. Use mtime as well, since ctime
   changes when other worktrees link the heap. *)
fun file_stamp path =
  let val st = Posix.FileSys.stat path
  in SOME (Posix.FileSys.ST.dev st, Posix.FileSys.ST.ino st, Posix.FileSys.ST.mtime st) end
  handle OS.SysErr _ => NONE

fun stamp_id stamp = Option.map (fn (dev, ino, _) => (dev, ino)) stamp

(* A run that never touched the heap may have started from an older runtime. *)
fun publish_local_heap {store, heap, stored} deps_key deps_loaded prior placed =
  let
    val now = file_stamp deps_loaded
  in
    if now = prior orelse stamp_id now = Checkpoints.file_id stored then ()
    else if ProofSetup.deps_checkpoint_exists deps_loaded deps_key then
      let val tmp = TheoryActions.store_temp stored
      in
        (* rename leaves tmp in place when both name one file. *)
        Checkpoints.with_store_family_lease store heap (fn () =>
          (Base.ensure_parent tmp; Base.link_or_copy_file deps_loaded tmp; OS.FileSys.rename {old = tmp, new = stored};
           Base.remove_file tmp)
          handle e => (Base.remove_file tmp; raise e))
      end
    else if List.exists (fn id => Option.isSome id andalso Checkpoints.file_id stored = id) [stamp_id prior, placed] then
      Base.remove_file stored
    else ()
  end
  handle e => Base.warn ("could not add a deps heap to the host store: " ^ General.exnMessage e)

(* Unlinked store heaps can outlive a removed worktree; evict them by age and budget. *)
fun sweep_local_heap_store () =
  let
    val store = Checkpoints.share_store (HolbuildCache.cache_root ())
    val cutoff = Time.-(Time.now (), Time.fromSeconds 86400)
    val max_bytes = Checkpoints.gb_to_bytes Checkpoints.default_max_checkpoints_gb
    fun step (dir, remaining) =
      if not (Checkpoints.unlinked_store_family dir) then remaining
      else
        let val mtime = Checkpoints.modified_time dir
        in
          if Time.<(Checkpoints.modified_time dir, cutoff) andalso Option.isSome (Checkpoints.try_evict_unlinked_store_family dir) then
            remaining
          else if Checkpoints.unlinked_store_family dir then
            {dir = dir, mtime = mtime, bytes = Checkpoints.tree_bytes dir} :: remaining
          else remaining
        end
    val _ = Checkpoints.reclaim_store_leases false store
    val remaining = List.foldl step [] (Checkpoints.evictable_store_families false store)
    val total =
      List.foldl (fn ({bytes, ...}, sum) => sum + bytes) (0 : Position.int) remaining
  in
    if total <= max_bytes then ()
    else ignore (Checkpoints.evict_to_budget (fn bytes => bytes > max_bytes)
                   (fn {dir, ...} => Checkpoints.try_evict_unlinked_store_family dir)
                   total (Checkpoints.sort_by_mtime_ascending #mtime remaining))
  end
  handle e => Base.warn ("could not sweep the host deps heap store: " ^ General.exnMessage e)

fun has_local_checkpoint checkpoint_root (action : Base.theory_action) =
  let
    val base = TheoryActions.action_checkpoint_base checkpoint_root action
    val deps_key = #deps_key action
  in
    ProofSetup.deps_checkpoint_exists (Checkpoints.deps_loaded_path base deps_key) deps_key orelse
    Checkpoints.contains_failed_prefix_ok (Checkpoints.theorem_checkpoints_for_deps_root base deps_key)
  end

fun restore_local_heap_with {update_store, module_rejected} (location as {stored, ...})
                            base_context checkpoint_root (action : Base.theory_action) =
  let
    val base = TheoryActions.action_checkpoint_base checkpoint_root action
    val deps_key = #deps_key action
    val deps_loaded = Checkpoints.deps_loaded_path base deps_key
    fun parent_ok () =
      case TheoryActions.saved_parent deps_loaded of
          SOME parent =>
            (OS.FileSys.fullPath parent = OS.FileSys.fullPath (TheoryCache.hol_context_path base_context) handle OS.SysErr _ => false)
        | NONE => false
    val module_missing = ref false
    val rejected = ref NONE
    fun modules_ok () =
      case TheoryActions.missing_saved_modules deps_loaded of
          [] => true
        | module :: _ =>
            (Base.warn ("the host store's deps heap needs a missing or changed theory module: " ^ module);
             module_missing := true;
             module_rejected ();
             false)
    fun place_leased {store, heap, stored} =
      ((* Checkpoints on an earlier deps_loaded aren't children of this one. *)
       Checkpoints.remove_deps_checkpoint_descendants base deps_key;
       Checkpoints.with_store_family_lease store heap (fn () =>
         let val placed = Checkpoints.file_id stored
         in
           (* A copy across file systems: a symbolic link would follow the
              store entry when another tree replaces it, under this tree's .ok. *)
           Base.link_or_copy_file stored deps_loaded;
           if parent_ok () andalso modules_ok () then
             (Base.write_text (Base.checkpoint_ok_path deps_loaded) (ProofSetup.deps_checkpoint_ok_text deps_key);
              if update_store then TheoryActions.touch_dir (OS.Path.concat(store, heap)) else ();
              placed)
           else
             (if update_store andalso !module_missing then rejected := placed else ();
              Base.remove_checkpoint deps_loaded;
              NONE)
         end))
      handle e =>
        (Base.remove_checkpoint deps_loaded;
         Base.warn ("could not restore a deps heap from the host store: " ^ General.exnMessage e);
         NONE)
    (* Avoid placing a heap again if its saved module has gone away. *)
    fun place location =
      let val dir = OS.Path.concat(#store location, #heap location)
      in
        place_leased location before
        (case !rejected of
             SOME id =>
               ignore (Checkpoints.try_evict_store_family_if
                         (fn () => Checkpoints.store_heap_links dir = 1 andalso
                                   Checkpoints.file_id (OS.Path.concat(dir, "deps_loaded.save")) = SOME id)
                         dir)
           | NONE => ())
      end
  in
    (* Placing a heap can delete a failed prefix that resumes farther than the heap. *)
    if has_local_checkpoint checkpoint_root action orelse not (Checkpoints.file_exists stored) then NONE
    else place location
  end

fun restore_local_heap module_rejected =
  restore_local_heap_with {update_store = true, module_rejected = module_rejected}

val fill_modules_before_child =
  ref (fn (_ : {root : string, tc : HolbuildToolchain.t,
                wanted : {deps : {target : string, stem : string, key : string} list,
                          loads : Base.theory_load list}}) => ())

fun finish_theory project plan node (action : Base.theory_action) policy generated_metadata =
  let
    val root = Base.project_artifact_root project
    val stage = TheoryActions.action_stage root action
    val extra_output_paths = Base.source_extra_output_paths plan node
  in
    if ProofSetup.checks_only policy then () else
    (Base.claim_extra_outputs project plan node extra_output_paths;
     Base.materialize_extra_outputs project plan node extra_output_paths (fn () =>
       List.app
         (fn declaration =>
           Base.install_staged_extra_output (#input_key action) (Base.staged_extra_output_path stage declaration)
             (HolbuildBuildPlan.extra_output_path node declaration))
         (#extra_outputs action));
     TheoryCache.write_local_theory_manifests plan node generated_metadata)
  end

fun build_theory_from inputs_stand dat_hash_cache cache_allowed policy tc project base_context plan keys toolchain_key node
      (action : Base.theory_action) =
  let
    val root = Base.project_artifact_root project
    val checkpoint_root = Checkpoints.default_checkpoint_root root
    (* Placing a stored heap writes the checkpoint tree, and publishing
       one replaces the store's: neither under --no-checkpoint-saves. *)
    val heap_location =
      if cache_allowed andalso ProofSetup.checkpoint_enabled policy andalso ProofSetup.checkpoint_saves_enabled policy then
        (Option.map (fn context => host_heap_location (Checkpoints.share_store (HolbuildCache.cache_root ()))
                        (local_heap_key (TheoryCache.script_inputs ()) tc context action))
           (local_heap_context dat_hash_cache toolchain_key plan keys node)
         handle e => (Base.warn ("could not find the host store's deps heap: " ^ General.exnMessage e); NONE))
      else NONE
    val placed =
      Option.mapPartial (fn location => restore_local_heap (fn () => ()) location base_context checkpoint_root action) heap_location
    (* A fresh preload loads theory modules directly instead of importing their .dat files. *)
    fun fill () =
      !fill_modules_before_child
        {root = root, tc = tc,
         wanted = {deps = map (fn dep => {target = Base.package dep ^ ":" ^ Base.logical_name dep, stem = Base.load_stem dep,
                                          key = HolbuildBuildPlan.input_key_for keys dep})
                              (TheoryActions.project_theory_deps plan node),
                   loads = #loads action}}
    fun run_action () =
      (Thread.setLocal (TheoryActions.fresh_preload_fill_tag, if cache_allowed then SOME fill else NONE);
       build_theory_action inputs_stand cache_allowed policy tc root (#root project) checkpoint_root base_context action
       before Thread.setLocal (TheoryActions.fresh_preload_fill_tag, NONE))
      handle e => (Thread.setLocal (TheoryActions.fresh_preload_fill_tag, NONE); raise e)
    val _ = if cache_allowed then write_proof_runtime_module tc else ()
    val deps_loaded = Checkpoints.deps_loaded_path (TheoryActions.action_checkpoint_base checkpoint_root action) (#deps_key action)
    val prior = file_stamp deps_loaded
    (* Also after a failure: a stored heap HOL couldn't resume from was
       replaced here by a fresh one, which the store takes in its place. *)
    fun publish_heap () =
      if inputs_stand () then
        Option.app (fn location => publish_local_heap location (#deps_key action) deps_loaded prior placed) heap_location
      else ()
    val generated_metadata = run_action () handle e => (publish_heap (); raise e)
    val _ = publish_heap ()
  in
    finish_theory project plan node action policy generated_metadata;
    Base.remove_tree (Checkpoints.stage_root_at root (#input_key action))
  end

fun discard_run_state policy root action =
  let val base = TheoryActions.action_checkpoint_base (Checkpoints.default_checkpoint_root root) action
  in
    Base.remove_tree (TheoryActions.probe_points_path base);
    if ProofSetup.checkpoint_saves_enabled policy then Checkpoints.remove_checkpoint_family base else ();
    if isSome (ProofSetup.scan_failures policy)
    then Base.remove_tree (TheoryActions.completed_proofs_path (completion_checkout root) action) else ()
  end

(* False if another theory's install replaced this one's inputs before it had
   read them: the result is then not the one its key stands for, and only this
   build uses it. *)
fun build_theory dat_hash_cache cache_allowed policy tc project base_context plan keys toolchain_key node =
  let
    val root = Base.project_artifact_root project
    fun inputs_stand () = HolbuildBuildPlan.inputs_stand plan node
    fun action_with make =
      make root plan keys toolchain_key (ProofSetup.dependency_context_key project toolchain_key plan keys node) node
    fun build inputs_stand cache_allowed policy action =
      build_theory_from inputs_stand dat_hash_cache cache_allowed policy tc project base_context plan keys toolchain_key node action
    fun build_unkept () =
      (build (fn () => true) false (ProofSetup.without_probes (ProofSetup.without_checkpoints policy))
         (action_with TheoryActions.unkeyed_theory_action);
       false)
    fun build_keyed () =
      let val action = action_with TheoryActions.theory_action
      in
        (build inputs_stand cache_allowed policy action; true)
        handle e => (if inputs_stand () then () else discard_run_state policy root action; raise e)
      end
  in
    if inputs_stand () then build_keyed () handle TheoryActions.InputsReplaced => build_unkept ()
    else build_unkept ()
  end

(* Deferred settlement leaves aliases for the next export to publish in parallel. *)
val publish_aliases = ref true

(* Early cutoff aliases the old entry so export can find it by the current input key. *)
fun alias_cache_entry old_key new_key =
  let
    val root = TheoryCache.cache_root ()
    fun alias () =
      case (HolbuildCache.get_action root new_key, HolbuildCache.get_action root old_key) of
          (NONE, SOME old_text) =>
            if TheoryCache.cache_entry_usable root old_key old_text then
              (TheoryCache.require_portable_cache_entry root old_key old_text;
               TheoryCache.alias_theory_cache root {old_key = old_key, new_key = new_key, manifest = old_text};
               true)
            else false
        | _ => false
  in
    if HolbuildCache.with_action_publish_lock false root new_key alias (fn () => false) andalso !publish_aliases
    then TheoryCache.publish_remote_cache_key_if_usable root new_key
    else ()
  end
  handle e => Base.warn ("could not alias cache entry: " ^ General.exnMessage e)

type speculative_result =
  {stage_root : string, stage : string, log_dir : string, progress : Progress.t option,
   generated_metadata : {parents : string list, mldeps : string list}}

fun commit_speculative dat_hash_cache (options : ProofSetup.build_options) project plan keys toolchain_key node
      ({stage_root, stage, log_dir, generated_metadata, ...} : speculative_result) =
  let
    val policy = TheoryActions.checkpoint_policy_for_node options project node
    val input_key = HolbuildBuildPlan.input_key_for keys node
    val root = Base.project_artifact_root project
    val logical = Base.logical_name node
    val current_log = Checkpoints.current_log_dir root (Base.package node) logical
    val {sig_path, sml_path, data_path, ...} = Base.theory_outputs node
  in
    TheoryActions.install_theory_stage (fn () => ()) (#use_cache options andalso Base.cache_enabled node) policy
      {stage = stage, logical = logical, source_file = Base.source_file node, input_key = input_key,
       outputs = {sig_path = sig_path, sml_path = sml_path, data_path = data_path},
       staged_extra_outputs = [], generated_metadata = generated_metadata, log_dir = current_log};
    if Checkpoints.file_exists (Checkpoints.current_build_log log_dir) then
      (Base.ensure_dir current_log; Base.copy_binary (Checkpoints.current_build_log log_dir) (Checkpoints.current_build_log current_log))
    else ();
    TheoryCache.write_local_theory_manifests plan node generated_metadata;
    Base.remove_tree stage_root;
    Checkpoints.invalidate_cached_file_hash dat_hash_cache data_path;
    TheoryActions.write_metadata (#emit_output_hashes options) policy (ProofSetup.tactic_timeout policy) project plan keys
      input_key toolchain_key node;
    TheoryCache.cache_trace ("pipeline: committed: " ^ logical)
  end

fun early_cutoff_own_metadata dat_hash_cache allow_timeout_discrepancy policy project plan input_key toolchain_key node =
  if List.all (TheoryActions.output_exists_for_node node) (TheoryActions.output_paths policy plan node) andalso
     Base.extra_outputs_stand plan input_key node then
    case Checkpoints.current_metadata (TheoryCache.metadata_path project node) of
        NONE => NONE
      | SOME text =>
          if TheoryActions.metadata_serves text andalso
             HolbuildKVCodec.find "self_input_key" (HolbuildKVCodec.lines text) =
               SOME (TheoryActions.node_self_input_key policy plan toolchain_key node) andalso
             TheoryActions.metadata_timeout_satisfies allow_timeout_discrepancy policy node text andalso
             TheoryActions.installed_output_matches dat_hash_cache node text
          then SOME text
          else NONE
  else NONE

fun early_cutoff_metadata deps_key dat_hash_cache allow_timeout_discrepancy policy project plan input_key toolchain_key node =
  case early_cutoff_own_metadata dat_hash_cache allow_timeout_discrepancy policy project plan input_key toolchain_key node of
      NONE => NONE
    | SOME text =>
        if (case deps_key project toolchain_key plan node of
                SOME key => HolbuildKVCodec.find "deps_output_key" (HolbuildKVCodec.lines text) = SOME key
              | NONE => false) andalso
           TheoryActions.theory_parent_hashes_match dat_hash_cache plan node text
        then SOME text
        else NONE

fun entry_satisfies (options : ProofSetup.build_options) project plan node input_key blob_present text =
  let
    val lines = TheoryCache.cache_manifest_lines text
    val {extra_hashes, ...} = TheoryCache.cache_manifest_blobs_from_lines input_key lines
    val requested = ProofSetup.tactic_timeout (TheoryActions.checkpoint_policy_for_node options project node)
  in
    not (Option.isSome (TheoryCache.transient_stage_mldep_in_manifest text)) andalso
    map #1 extra_hashes = Base.source_extra_output_declarations plan node andalso
    TheoryCache.cache_timeout_satisfies (TheoryActions.allow_cache_timeout_discrepancy options node) requested
      (TheoryCache.cache_manifest_proof_timeout lines) andalso
    List.all blob_present (HolbuildCacheTransfer.unique_blobs text)
  end
  handle _ => false

fun local_entry_satisfies options project plan node input_key =
  let val root = TheoryCache.cache_root ()
  in
    case HolbuildCache.get_action root input_key of
        NONE => false
      | SOME text => entry_satisfies options project plan node input_key (HolbuildCache.verify_blob root) text
  end

(* A restore miss distinguishes a missing entry from incompatible parent outputs. *)
val restore_misses = ref ([] : (string * bool) list)
val restore_misses_mutex = Mutex.mutex ()

fun not_in_remote_cache name = name ^ " is not in the remote cache, and --remote-only builds nothing locally"

fun take_restore_misses () =
  (Mutex.lock restore_misses_mutex;
   (!restore_misses before (restore_misses := []; Mutex.unlock restore_misses_mutex)))

(* Why the theory .dat at PATH can't stand for NODE under PLAN's current
   parents, with true when the parents differ rather than can't be read. *)
fun parent_rejection dat_hash_cache plan node path =
  (if TheoryActions.dat_parent_hashes_match dat_hash_cache plan node path then NONE
   else SOME (true, "parent outputs differ"))
  handle TheoryActions.DatParentHeaderError msg => SOME (false, msg)

(* parent_rejection for the .dat of the cache entry TEXT for INPUT_KEY, when
   the cache holds that blob. *)
fun cached_parent_rejection dat_hash_cache plan node input_key text =
  let
    val root = TheoryCache.cache_root ()
    val {dat_hash, ...} = TheoryCache.cache_manifest_blobs_from_lines input_key (TheoryCache.cache_manifest_lines text)
  in
    if HolbuildCache.verify_blob root dat_hash then parent_rejection dat_hash_cache plan node (HolbuildCache.blob_path root dat_hash)
    else NONE
  end
  handle _ => NONE

fun build_theory_node speculated dat_hash_cache (options : ProofSetup.build_options) tc project base_context plan keys toolchain_key node input_key =
  let
    val started = Time.toMicroseconds (Time.now ())
    val policy = TheoryActions.checkpoint_policy_for_node options project node
    val stage = Checkpoints.stage_dir project input_key
    val forced = TheoryActions.force_node options project node orelse ProofSetup.trace_steps policy
    val cache_allowed = #use_cache options andalso Base.cache_enabled node
    val cache_restore_allowed = cache_allowed andalso not forced
    val allow_timeout_discrepancy = TheoryActions.allow_cache_timeout_discrepancy options node
    val _ = if ProofSetup.checks_only policy then () else Base.claim_extra_outputs project plan node (Base.source_extra_output_paths plan node)
    fun invalidate_node_dat_hash () =
      Checkpoints.invalidate_cached_file_hash dat_hash_cache (#data_path (Base.theory_outputs node))
    val parents_differ = ref false
    fun materialize_valid_cache () =
      let
        val root = TheoryCache.cache_root ()
        val parent_rejection = parent_rejection dat_hash_cache plan node
        val cached_parent_rejection = cached_parent_rejection dat_hash_cache plan node input_key
        (* A local manifest can be unreadable or differ from a replica. Revalidate
           the remote copy after dropping it, unless a concurrent build has already replaced it. *)
        val usable = TheoryCache.manifest_timeout_satisfies allow_timeout_discrepancy (ProofSetup.tactic_timeout policy)
        fun materialize retry existing =
          let
            fun hydrate_remote () = TheoryCache.hydrate_remote_cache_key_using usable root input_key
            fun hydrate () =
              let
                val hydrated = hydrate_remote ()
              in
                (* The manifest can stay identical while hydration repairs its blobs. *)
                case HolbuildCache.get_action root input_key of
                    SOME text => if hydrated orelse text <> existing then materialize false text else TheoryCache.CacheMiss
                  | NONE => TheoryCache.CacheMiss
              end
            fun discard () = TheoryCache.drop_cache_manifest_if_unchanged root HolbuildCacheBackend.Rejected input_key existing
            fun reject (misfit, reason) =
              (TheoryCache.cache_trace ("cache miss: " ^ Base.logical_name node ^ " " ^ TheoryCache.cache_key_role ^ "=" ^
                            input_key ^ " (" ^ reason ^ ")");
               parents_differ := (!parents_differ orelse misfit);
               TheoryCache.remove_failed_cache_outputs (#no_checkpoint_saves options) project node;
               ignore (discard ());
               if not retry then TheoryCache.CacheMiss
               else
                 let
                   val candidate =
                     case HolbuildCache.get_action root input_key of
                         NONE => (ignore (HolbuildRemoteCache.revalidating hydrate_remote);
                                  HolbuildCache.get_action root input_key)
                       | current => current
                   val latest =
                     if not misfit andalso candidate = SOME existing andalso not (discard ())
                     then HolbuildCache.get_action root input_key
                     else candidate
                 in
                   case latest of
                       SOME text => if text <> existing then materialize false text else TheoryCache.CacheMiss
                     | NONE => TheoryCache.CacheMiss
                 end)
          in
            (case TheoryCache.materialize_theory_cache (#no_checkpoint_saves options) allow_timeout_discrepancy
                    project plan input_key (ProofSetup.tactic_timeout policy) (ProofSetup.trknl_enabled policy) node of
                 (* A replica may have a stronger timeout contract; keep the usable local entry while checking. *)
                 TheoryCache.CacheMiss =>
                   (case cached_parent_rejection existing of
                        SOME rejection => reject rejection
                      | NONE => if retry andalso usable existing then hydrate () else TheoryCache.CacheMiss)
               | restored as TheoryCache.CacheRestored _ =>
                   (case Base.detail_time_phase "build.exec.node.parent_hash_check"
                           (fn () => parent_rejection (#data_path (Base.theory_outputs node))) of
                        NONE => restored
                      | SOME rejection => reject rejection))
            handle TheoryCache.NonportableTheorySml msg =>
              (Base.warn ("cache entry unusable for " ^ Base.logical_name node ^ ": " ^ msg);
               reject (false, msg))
          end
      in
        case TheoryCache.ensure_local_cache_entry_using usable root input_key of
            NONE => (TheoryCache.cache_trace ("cache miss: " ^ Base.logical_name node ^ " " ^ TheoryCache.cache_key_role ^ "=" ^
                                  input_key ^ " (no manifest)"); TheoryCache.CacheMiss)
          | SOME text => materialize true text
      end
    fun restore_from_cache built_timeout =
      (Base.remove_tree stage;
       invalidate_node_dat_hash ();
       TheoryActions.write_metadata (#emit_output_hashes options) policy
         (if allow_timeout_discrepancy then built_timeout else ProofSetup.tactic_timeout policy)
         project plan keys input_key toolchain_key node;
       if TheoryCache.copied_from_remote input_key then HolbuildStatus.RestoredRemote else HolbuildStatus.Restored)
    fun build_from_source () =
      if #restore_only options then
        (HolbuildHolSharedCache.local_build_needed := true;
         raise Base.Error (not_in_remote_cache (Base.logical_name node)))
      else
        let
          fun build () =
            let val keyed = build_theory dat_hash_cache cache_allowed policy tc project base_context plan keys toolchain_key node
            in
              invalidate_node_dat_hash ();
              if keyed then
                TheoryActions.write_metadata (#emit_output_hashes options) policy (ProofSetup.tactic_timeout policy)
                  project plan keys input_key toolchain_key node
              else ()
            end
        in
          (case speculated of
               SOME result =>
                 if HolbuildBuildPlan.inputs_stand plan node then
                   let fun install () = commit_speculative dat_hash_cache options project plan keys toolchain_key node result
                   in case #progress result of SOME progress => Progress.publish progress install | NONE => install () end
                 else
                   (Option.app (fn p => Progress.finish p (Progress.Discarded "build inputs changed")) (#progress result);
                    Base.remove_tree (#stage_root result); build ())
             | NONE => build ());
          HolbuildStatus.Built
        end
    (* The metadata goes before the outputs are replaced, so outputs of an
       interrupted restore or build are never taken for those of the last one
       (by the up-to-date check or early cutoff). *)
    fun restore_or_build () =
      TheoryCache.with_demand_key input_key (fn () =>
      (Base.remove_file (TheoryCache.metadata_path project node);
       if not cache_restore_allowed then build_from_source ()
       else
         case materialize_valid_cache () of
             TheoryCache.CacheRestored {proof_timeout, ...} => restore_from_cache proof_timeout
           | TheoryCache.CacheMiss =>
               (if #restore_only options then
                  (Mutex.lock restore_misses_mutex;
                   restore_misses := (input_key, !parents_differ) :: !restore_misses;
                   Mutex.unlock restore_misses_mutex)
                else ();
                build_from_source ())))
    fun reuse_outputs text =
      (Base.remove_tree stage;
       if HolbuildBuildPlan.inputs_stand plan node then
         (if cache_allowed then
            case HolbuildKVCodec.find "input_key" (HolbuildKVCodec.lines text) of
                SOME old_key => alias_cache_entry old_key input_key
              | NONE => ()
          else ();
          TheoryActions.write_metadata (#emit_output_hashes options) policy
            (if allow_timeout_discrepancy then TheoryActions.metadata_proof_timeout text else ProofSetup.tactic_timeout policy)
            project plan keys input_key toolchain_key node)
       else ();
       TheoryCache.cache_trace ("early cutoff: " ^ Base.logical_name node ^ " (dependency outputs unchanged)");
       HolbuildStatus.UpToDate)
    (* Check-only leaves outputs and metadata intact. A worker handles remote-only cache entries. *)
    fun check_only_verdict () =
      let
        fun cached_entry_fits () =
          let val root = TheoryCache.cache_root ()
          in
            local_entry_satisfies options project plan node input_key andalso
            (case HolbuildCache.get_action root input_key of
                 SOME text =>
                   TheoryActions.dat_parent_hashes_match dat_hash_cache plan node
                     (HolbuildCache.blob_path root
                        (#dat_hash (TheoryCache.cache_manifest_blobs_from_lines input_key (TheoryCache.cache_manifest_lines text))))
               | NONE => false)
          end
          handle _ => false
      in
        case (if forced then NONE else TheoryCache.checked_verdict input_key) of
            SOME outcome => outcome
          | NONE =>
              if not forced andalso not (Base.always_reexecute node) andalso
                 (Option.isSome (TheoryActions.up_to_date_metadata dat_hash_cache allow_timeout_discrepancy policy project plan
                                   input_key node) orelse
                  Option.isSome (early_cutoff_metadata ProofSetup.deps_output_key dat_hash_cache allow_timeout_discrepancy policy
                                   project plan input_key toolchain_key node))
              then (TheoryCache.note_checked_verdict input_key HolbuildStatus.UpToDate; HolbuildStatus.UpToDate)
              else if cache_restore_allowed andalso cached_entry_fits () then HolbuildStatus.Restored
              else if #restore_only options then
                (Mutex.lock restore_misses_mutex;
                 restore_misses := (input_key, false) :: !restore_misses;
                 Mutex.unlock restore_misses_mutex;
                 HolbuildHolSharedCache.local_build_needed := true;
                 raise Base.Error (not_in_remote_cache (Base.logical_name node)))
              else
                (ignore (build_theory dat_hash_cache cache_allowed policy tc project base_context plan keys toolchain_key node);
                 HolbuildStatus.Built)
      end
    val status =
      if ProofSetup.checks_only policy then (Base.remove_tree stage; check_only_verdict ())
      else if forced orelse Base.always_reexecute node then restore_or_build ()
      else if TheoryActions.up_to_date dat_hash_cache (#emit_output_hashes options) allow_timeout_discrepancy
                policy project plan keys input_key toolchain_key node then
        (Base.remove_tree stage;
         HolbuildStatus.UpToDate)
      else
        case early_cutoff_metadata ProofSetup.deps_output_key dat_hash_cache allow_timeout_discrepancy policy project plan
               input_key toolchain_key node of
            SOME text => reuse_outputs text
          | NONE => restore_or_build ()
  in
    TheoryActions.record_local_scan_verdict project node started;
    status
  end

fun build_node speculated dat_hash_cache options tc project base_context plan keys toolchain_key node =
  let
    val input_key = HolbuildBuildPlan.input_key_for keys node
    fun build_module suffix =
      if not (TheoryActions.force_node options project node) andalso not (Base.always_reexecute node) andalso
         TheoryActions.up_to_date dat_hash_cache (#emit_output_hashes options) (#allow_cache_timeout_discrepancy options)
           ProofSetup.no_checkpoint_policy project plan keys input_key toolchain_key node then
        HolbuildStatus.UpToDate
      else
        (TheoryActions.build_sml_like plan node suffix;
         if HolbuildBuildPlan.inputs_stand plan node then
           TheoryActions.write_metadata (#emit_output_hashes options) ProofSetup.no_checkpoint_policy
             (ProofSetup.tactic_timeout ProofSetup.no_checkpoint_policy) project plan keys input_key toolchain_key node
         else ();
         HolbuildStatus.Built)
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.TheoryScript =>
          build_theory_node speculated dat_hash_cache options tc project base_context plan keys toolchain_key node input_key
      | HolbuildSourceIndex.Sml => build_module ".uo"
      | HolbuildSourceIndex.Sig => build_module ".ui"
  end

fun node_policy options project node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => TheoryActions.checkpoint_policy_for_node options project node
    | _ => ProofSetup.no_checkpoint_policy

fun node_is_up_to_date options project plan keys toolchain_key node =
  not (TheoryActions.force_node options project node) andalso not (Base.always_reexecute node) andalso
  not (ProofSetup.trace_steps (node_policy options project node)) andalso
  TheoryActions.up_to_date (Checkpoints.new_file_hash_cache ()) (#emit_output_hashes options)
             (TheoryActions.allow_cache_timeout_discrepancy options node)
             (node_policy options project node) project plan keys (HolbuildBuildPlan.input_key_for keys node)
             toolchain_key node

fun report_up_to_date_node status project keys node =
  let
    val started = Time.toMicroseconds (Time.now ())
    val input_key = HolbuildBuildPlan.input_key_for keys node
    val identity = Base.status_identity node
  in
    HolbuildStatus.start_node status identity;
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.TheoryScript =>
          (Base.remove_tree (Checkpoints.stage_dir project input_key);
           TheoryActions.record_local_scan_verdict project node started)
      | _ => ();
    HolbuildStatus.finish_node status identity HolbuildStatus.UpToDate (TheoryCache.ran_remotely input_key)
  end

(* Previously settled nodes keep their digests; the caller reports remote failures. *)
fun build_one prepare_probe is_settled is_failed speculated dat_hash_cache status options tc project base_context plan keys toolchain_key node =
  let
    fun build () =
      if is_settled node then
        ((case #kind (HolbuildBuildPlan.source_of node) of
              HolbuildSourceIndex.TheoryScript => Base.claim_extra_outputs project plan node (Base.source_extra_output_paths plan node)
            | _ => ());
         report_up_to_date_node status project keys node;
         HolbuildStatus.UpToDate)
      else
        let
          val identity = Base.status_identity node
          val _ = HolbuildStatus.start_node status identity
          val outcome = build_node speculated dat_hash_cache options tc project base_context plan keys toolchain_key node
        in
          (* Its outputs are final now; a digest taken earlier may be stale. *)
          HolbuildBuildPlan.forget_output_digest plan node;
          if Option.map Progress.published (Option.mapPartial #progress speculated) = SOME true then
            HolbuildStatus.finish_published_node status identity
          else
            HolbuildStatus.finish_node status identity outcome
              (TheoryCache.ran_remotely (HolbuildBuildPlan.input_key_for keys node));
          outcome
        end
  in
    if is_failed node then raise Base.Error (HolbuildBuildPlan.logical_name node ^ " failed on a remote worker")
    else Base.with_local_probe_attempt (prepare_probe node) build
  end

fun node_may_create_checkpoints options project node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        let val policy = TheoryActions.checkpoint_policy_for_node options project node
        in ProofSetup.checkpoint_enabled policy andalso ProofSetup.checkpoint_saves_enabled policy end
    | _ => false

fun outcome_may_create_checkpoints options project node outcome =
  case outcome of
      HolbuildStatus.Built => node_may_create_checkpoints options project node
    | _ => false

fun project_checkpoint_limit_gb project =
  Option.getOpt(HolbuildProject.checkpoint_limit_gb project, Checkpoints.default_max_checkpoints_gb)

type checkpoint_watch = (string, Time.time option) Binarymap.dict

type checkpoint_budget_state =
  {checkpoint_dir : string,
   checkpoint_limit_gb : int,
   max_bytes : Position.int,
   index : Checkpoints.checkpoint_index ref,
   watch : checkpoint_watch ref,
   watch_paths : string list ref,
   index_bases : (string, unit) Binarymap.dict ref,
   index_finalized : bool ref,
   refreshed : bool ref,
   mutex : Mutex.mutex}

fun checkpoint_dir_mtime path = SOME (OS.FileSys.modTime path) handle OS.SysErr _ => NONE

fun same_mtime pair =
    case pair of
        (NONE, NONE) => true
      | (SOME a, SOME b) =>
          (case Time.compare(a, b) of
               EQUAL => true
             | _ => false)
      | _ => false

fun family_base_ancestors dir base =
  let
    val start = OS.Path.dir base
    fun loop current acc =
      if current = dir then current :: acc
      else if Checkpoints.path_under_dir current dir then
        let val parent = OS.Path.dir current
        in if parent = current then acc else loop parent (current :: acc) end
      else acc
  in
    loop start []
  end

fun binarymap_in_domain (dict, key) =
  case Binarymap.peek (dict, key) of
      SOME _ => true
    | NONE => false

fun watch_insert_dir path watch =
  if binarymap_in_domain (watch, path) then watch
  else Binarymap.insert (watch, path, checkpoint_dir_mtime path)

(* A new family in an unwatched, existing directory may wait for the full rebuild. *)
fun watch_from_families dir families =
  let
    val empty = Binarymap.mkDict String.compare
    val with_root = watch_insert_dir dir empty
    fun add_family ({base, ...} : Checkpoints.checkpoint_family, watch) =
      List.foldl (fn (path, acc) => watch_insert_dir path acc) watch (family_base_ancestors dir base)
  in
    List.foldl add_family with_root families
  end

fun watch_with_paths paths dir families =
  List.foldl (fn (path, watch) => watch_insert_dir path watch)
             (watch_from_families dir families)
             paths

fun bases_set_of families =
  List.foldl
    (fn ({base, ...} : Checkpoints.checkpoint_family, acc) => Binarymap.insert (acc, base, ()))
    (Binarymap.mkDict String.compare)
    families

fun changed_watch_dirs (watch : checkpoint_watch) =
  Binarymap.foldl
    (fn (path, previous, changed) =>
        if same_mtime (previous, checkpoint_dir_mtime path) then changed else path :: changed)
    []
    watch

fun shallow_family_bases root = Checkpoints.checkpoint_family_bases_on_disk root

fun checkpoint_budget_warnings checkpoint_limit_gb
      (eviction as {before_bytes, after_bytes, max_bytes, evicted} : Checkpoints.checkpoint_eviction) =
  (if before_bytes > max_bytes orelse evicted > 0 then
     Base.warn ("checkpoint budget: " ^ Checkpoints.checkpoint_eviction_text eviction ^
           " checkpoint_limit_gb=" ^ Int.toString checkpoint_limit_gb)
   else ();
   if after_bytes > max_bytes then
     Base.warn ("checkpoint budget still exceeds limit after eviction; check permissions or oversized live families")
   else ())

fun create_checkpoint_budget_state project =
  let
    val checkpoint_dir = Checkpoints.project_state_dir project "checkpoints"
    val checkpoint_limit_gb = project_checkpoint_limit_gb project
    val dirty_path = Checkpoints.checkpoint_index_dirty_path checkpoint_dir
    (* If the previous build was hard-killed mid-flight the marker is still
       present and the persisted index may under-count on-disk families; rebuild
       from disk in that case so the budget is enforced against ground truth. *)
    val index =
      if Checkpoints.path_exists dirty_path then Checkpoints.rebuild_checkpoint_index checkpoint_dir
      else Checkpoints.load_or_rebuild_checkpoint_index checkpoint_dir
    (* If the dirty marker cannot be installed, discard the trusted index.  A
       crash during this build must make the next process rescan rather than
       accept state that this process could not mark as in-flight. *)
    val _ =
      (Base.ensure_parent dirty_path; Base.write_text dirty_path "building\n")
      handle e =>
        (Base.warn ("could not mark checkpoint index dirty: " ^ General.exnMessage e);
         Base.remove_file (Checkpoints.checkpoint_index_path checkpoint_dir))
  in
    {checkpoint_dir = checkpoint_dir,
     checkpoint_limit_gb = checkpoint_limit_gb,
     max_bytes = Checkpoints.gb_to_bytes checkpoint_limit_gb,
     index = ref index,
     watch_paths = ref [checkpoint_dir],
     watch = ref (watch_with_paths [checkpoint_dir] checkpoint_dir (#families index)),
     index_bases = ref (bases_set_of (#families index)),
     index_finalized = ref false,
     refreshed = ref false,
     mutex = Mutex.mutex ()}
  end

fun clear_checkpoint_index_dirty (state : checkpoint_budget_state) =
  if !(#index_finalized state) then
    Base.remove_file (Checkpoints.checkpoint_index_dirty_path (#checkpoint_dir state))
  else ()

fun warn_checkpoint_budget_error e =
  Base.warn ("checkpoint budget maintenance failed: " ^ General.exnMessage e)

fun with_checkpoint_budget_lock (state : checkpoint_budget_state) f =
  (Mutex.lock (#mutex state); f () before Mutex.unlock (#mutex state))
  handle e => (Mutex.unlock (#mutex state); raise e)

(* A new family in an existing source directory may not change any watched ancestor. *)
fun register_checkpoint_budget_bases state bases =
  with_checkpoint_budget_lock state
    (fn () =>
        let
          val dir = #checkpoint_dir state
          val paths = Base.unique_strings
                        (!(#watch_paths state) @
                         List.concat (map (family_base_ancestors dir) bases))
        in
          #watch_paths state := paths;
          #watch state := watch_with_paths paths dir (#families (!(#index state)))
        end)

fun enforce_checkpoint_index_locked (state : checkpoint_budget_state) index protected_bases =
  let
    val (evicted_index, eviction) =
      Checkpoints.evict_from_index_excluding index (#max_bytes state) protected_bases
    val _ = checkpoint_budget_warnings (#checkpoint_limit_gb state) eviction
    val {after_bytes, max_bytes, evicted, ...} = eviction
    val final_index =
      if evicted > 0 andalso after_bytes > max_bytes then
        Checkpoints.rebuild_checkpoint_index (#checkpoint_dir state)
      else evicted_index
  in
    final_index
  end

fun install_checkpoint_index_locked (state : checkpoint_budget_state) final_index =
  (#index state := final_index;
   #index_bases state := bases_set_of (#families final_index);
   #watch state := watch_with_paths (!(#watch_paths state))
                                     (#checkpoint_dir state) (#families final_index))

fun enforce_checkpoint_budget_state_excluding state protected_bases =
  Base.detail_time_phase "build.exec.checkpoint_budget"
    (fn () =>
        (with_checkpoint_budget_lock state
          (fn () =>
              let
                val final_index = enforce_checkpoint_index_locked state (!(#index state)) protected_bases
              in
                install_checkpoint_index_locked state final_index
              end))
        handle e => warn_checkpoint_budget_error e)

(* Mid-build passes update only the in-memory index.  The dirty marker already
   guarantees a recovery scan after a crash, so rewriting the full index after
   every completed theory provides no safety and is expensive on large graphs.
   Only this final pass may authorize removal of the dirty marker. *)
fun finalize_checkpoint_budget_state_excluding state rebuild protected_bases =
  Base.detail_time_phase "build.exec.checkpoint_budget"
    (fn () =>
        (with_checkpoint_budget_lock state
          (fn () =>
              let
                val _ = #index_finalized state := false
                val index' =
                  if rebuild then Checkpoints.rebuild_checkpoint_index (#checkpoint_dir state)
                  else !(#index state)
                val final_index = enforce_checkpoint_index_locked state index' protected_bases
                val _ = install_checkpoint_index_locked state final_index
                val _ = Checkpoints.write_checkpoint_index_atomically final_index
              in
                #index_finalized state := true
              end))
        handle e => Base.warn ("could not finalize checkpoint index: " ^ General.exnMessage e))

fun mark_checkpoint_budget_refresh_needed state =
  with_checkpoint_budget_lock state (fn () => #refreshed state := true)

(* Tests hold eviction here to coordinate with the scheduler without depending on scan time. *)
fun checkpoint_budget_test_gate () =
  case OS.Process.getEnv "HOLBUILD_TEST_CHECKPOINT_BUDGET_GATE" of
      NONE => ()
    | SOME base =>
        let
          val active = base ^ ".active"
          val release = base ^ ".release"
          fun wait 0 = Base.warn "checkpoint budget test gate timed out"
            | wait remaining =
                if Checkpoints.path_exists release then ()
                else
                  (OS.Process.sleep (Time.fromReal 0.01);
                   wait (remaining - 1))
          val _ = Base.write_text active "active\n"
          val _ = wait 3000
        in
          Base.remove_file active
        end

fun refresh_checkpoint_budget_after_node state project node protected_bases =
  Base.detail_time_phase "build.exec.checkpoint_budget"
    (fn () =>
        (let
           (* Mark this before any filesystem operation.  If discovery fails,
              finalization must rebuild rather than persist the old in-memory
              index and clear the dirty marker. *)
           val _ = mark_checkpoint_budget_refresh_needed state
           val _ = checkpoint_budget_test_gate ()
           val dir = #checkpoint_dir state
           val base = Checkpoints.checkpoint_base project node
           val changed = changed_watch_dirs (!(#watch state))
           val known = !(#index_bases state)
           val discovered =
             List.filter
               (fn candidate =>
                   not (binarymap_in_domain (known, candidate)) orelse
                   Checkpoints.string_member candidate protected_bases)
               (List.concat (map shallow_family_bases changed))
           val measure_bases = Base.unique_strings (base :: discovered)
           val measurements = map (fn candidate => (candidate, Checkpoints.collect_checkpoint_family candidate)) measure_bases
         in
           with_checkpoint_budget_lock state
             (fn () =>
                 let
                   val index' = Checkpoints.merge_checkpoint_family_measurements (!(#index state)) measurements
                   val final_index = enforce_checkpoint_index_locked state index' protected_bases
                 in
                   install_checkpoint_index_locked state final_index
                 end)
         end)
        handle e => warn_checkpoint_budget_error e)

(* Speculative builds load outlines, so only a commit whose parents passed the
   outline gate can install outputs or publish cache entries. A failed gate
   invalidates attempts that loaded the outline and records its key for plain builds. *)

fun pipeline_trace line = TheoryCache.cache_trace ("pipeline: " ^ line)

fun pipeline_switched_on () = OS.Process.getEnv "HOLBUILD_PIPELINE" <> SOME "off"

fun pipeline_enabled (options : ProofSetup.build_options) =
  pipeline_switched_on () andalso
  not (#restore_only options) andalso not (#trknl options) andalso not (#trace_steps options) andalso
  not (#repl_on_failure options)

fun pipeline_compatible policy plan node =
  not (ProofSetup.trace_steps policy) andalso not (ProofSetup.probe_points_enabled policy) andalso
  not (ProofSetup.repl_on_failure policy) andalso not (ProofSetup.trknl_enabled policy) andalso not (ProofSetup.checks_only policy) andalso
  null (Base.source_extra_output_declarations plan node) andalso not (Base.always_reexecute node)

fun pipelinable (options : ProofSetup.build_options) project plan node =
  let val policy = TheoryActions.checkpoint_policy_for_node options project node
  in
    (not (ProofSetup.theorem_checkpoints_enabled policy) orelse
     not (#all_checkpoints options orelse TheoryActions.force_target_node (#force_targets options) node)) andalso
    pipeline_compatible policy plan node
  end

fun pipelinable_machine_theory policy plan node =
  (not (ProofSetup.theorem_saves_enabled policy) orelse
   not (ProofSetup.checkpoint_target_enabled policy)) andalso
  pipeline_compatible policy plan node

fun outline_skip_path root = OS.Path.concat(root, ".holbuild/plan/outline-skip")

fun read_outline_skips root =
  String.tokens Char.isSpace (Base.read_text (outline_skip_path root))
  handle IO.Io _ => []

fun add_outline_skip root input_key =
  let
    val path = outline_skip_path root
    val _ = Base.ensure_parent path
    val out = TextIO.openAppend path
  in
    TextIO.output (out, input_key ^ "\n") before TextIO.closeOut out
    handle e => (TextIO.closeOut out; raise e)
  end

fun outline_path root base path = OS.Path.concat(base, Base.root_relative root path)

fun unoutline_path root run_dir path =
  let val prefix = run_dir ^ "/"
  in
    if not (String.isPrefix prefix path) then path
    else
      case String.fields (fn c => c = #"/") (String.extract (path, size prefix, NONE)) of
          _ :: rest => OS.Path.concat(root, String.concatWith "/" rest)
        | [] => path
  end

(* Defer proofs as a group when their Resume and Finalise commands share a theorem. *)
fun deferred_source groups source_text (boundaries : HolbuildTheoryCheckpoints.boundary list) =
  let
    val deferral =
      ProofSetup.proof_deferrals groups source_text
         (map (fn {kind, name, theorem_start, tactic_start, tactic_text, in_local, ...} =>
                 {kind = kind, name = name, theorem_start = theorem_start, tactic_start = tactic_start,
                  tactic_text = tactic_text, in_local = in_local, ok = not in_local})
             boundaries)
    fun str s = HolbuildToolchain.sml_string s
    fun splice [] _ pos acc = String.concat (rev (String.extract (source_text, pos, NONE) :: acc))
      | splice ({name, theorem_start, tactic_start, tactic_end, ...} :: rest) k pos acc =
          if tactic_start < pos orelse tactic_end < tactic_start then
            raise Base.Error "theorem spans out of order"
          else
            let
              val tactic = String.substring (source_text, tactic_start, tactic_end - tactic_start)
              fun wrap k' call =
                splice rest k' tactic_end
                  (String.concat [call, " (fn () => (", tactic, "))"] ::
                   String.substring (source_text, pos, tactic_start - pos) :: acc)
            in
              case deferral theorem_start of
                  HolbuildTheoryCheckpoints.Inline => splice rest k pos acc
                | HolbuildTheoryCheckpoints.Defer =>
                    wrap (k + 1) (String.concat ["HolbuildDeferred.defer ", Int.toString k, " ", str name])
                | HolbuildTheoryCheckpoints.DeferGroup {labels, resumes} =>
                    wrap (k + 1)
                      (String.concat ["HolbuildDeferred.defer_group ", Int.toString k, " ", str name, " ",
                                      HolbuildToolchain.sml_list labels, " ", Int.toString resumes])
                | HolbuildTheoryCheckpoints.DeferResume {theorem, label} =>
                    wrap k (String.concat ["HolbuildDeferred.defer_resume ", str theorem, " ", str label])
            end
  in
    splice boundaries 0 0 []
  end

(* Compare HOLsexp's printed atom spelling rather than interpreting its escapes. *)
datatype sexp = SSymbol of string | SString of string | SInteger of string | SCons of sexp * sexp

exception BadTheoryData

fun parse_sexp text =
  let
    val n = size text
    fun sub i = String.sub (text, i)
    fun skip i = if i < n andalso Char.isSpace (sub i) then skip (i + 1) else i
    fun atom_end i =
      if i < n andalso not (Char.isSpace (sub i)) andalso sub i <> #"(" andalso sub i <> #")"
      then atom_end (i + 1) else i
    fun string_end i =
      if i >= n then raise BadTheoryData
      else if sub i = #"\\" then string_end (i + 2)
      else if sub i = #"\"" then i
      else string_end (i + 1)
    fun symbol_end i =
      if i >= n then raise BadTheoryData
      else if sub i = #"\\" then symbol_end (i + 2)
      else if sub i = #"|" then i
      else symbol_end (i + 1)
    fun close tail items = List.foldl SCons tail items
    fun item i =
      let val i = skip i
      in
        if i >= n then raise BadTheoryData
        else
          case sub i of
              #"(" => list (i + 1) []
            | #")" => raise BadTheoryData
            | #"\"" =>
                let val j = string_end (i + 1)
                in (SString (String.substring (text, i + 1, j - i - 1)), j + 1) end
            | #"|" =>
                (* Keep the printed spelling, as with escaped strings. *)
                let val j = symbol_end (i + 1)
                in (SSymbol (String.substring (text, i, j - i + 1)), j + 1) end
            | c =>
                let val j = atom_end i
                    val atom = String.substring (text, i, j - i)
                in (if Char.isDigit c orelse (c = #"-" andalso size atom > 1) then SInteger atom
                    else SSymbol atom, j)
                end
      end
    and list i items =
      let val i = skip i
      in
        if i >= n then raise BadTheoryData
        else if sub i = #")" then (close (SSymbol "nil") items, i + 1)
        else if sub i = #"." andalso i + 1 < n andalso Char.isSpace (sub (i + 1)) then
          let
            val (tail, j) = item (i + 1)
            val j = skip j
          in
            if j < n andalso sub j = #")" then (close tail items, j + 1) else raise BadTheoryData
          end
        else
          let val (x, j) = item i in list j (x :: items) end
      end
  in
    #1 (item 0)
  end

fun sexp_text (SSymbol s) = s
  | sexp_text (SString s) = "\"" ^ s ^ "\""
  | sexp_text (SInteger i) = i
  | sexp_text (SCons (a, b)) = "(" ^ sexp_text a ^ " . " ^ sexp_text b ^ ")"

(* The gate compares self-indices and tagged theorem data beyond the digest. *)
fun theory_numbering data =
  let
    fun items (SSymbol "nil") = []
      | items (SCons (a, b)) = a :: items b
      | items _ = raise BadTheoryData
    fun tagged tag (SCons (SSymbol t, rest)) = if t = tag then rest else raise BadTheoryData
      | tagged _ _ = raise BadTheoryData
    val (core, loadable) =
      case items data of
          [SSymbol "theory", _, core, _, loadable] => (core, loadable)
        | _ => raise BadTheoryData
    val (tables, exports) =
      case tagged "core-data" core of SCons (tables, exports) => (tables, exports) | _ => raise BadTheoryData
    val strings =
      case items (tagged "tables" tables) of
          table :: _ => Vector.fromList (items (tagged "string-table" table))
        | [] => raise BadTheoryData
    fun str (SInteger i) =
          (case Int.fromString i of
               SOME k => sexp_text (Vector.sub (strings, k))
             | NONE => raise BadTheoryData)
      | str _ = raise BadTheoryData
    val theorems =
      case items (tagged "exports" exports) of [_, _, theorems] => items theorems | _ => raise BadTheoryData
    (* (name ((theory self-index) dependencies...) oracles...) info terms) *)
    fun theorem (SCons (name, SCons (SCons (SCons (SCons (thy, SCons (SInteger self, _)), _), _), _))) =
          String.concatWith " " ["thm", str name, str thy, self]
      | theorem _ = raise BadTheoryData
    (* (tag-th (theory save-index dependencies oracles) terms saved anonymous-index) *)
    fun tagged_theorems (SCons (SSymbol "tag-th",
                                SCons (SCons (thy, SCons (SInteger save, _)),
                                       SCons (_, SCons (saved, SCons (SInteger anon, _)))))) acc =
          String.concatWith " " ["tag-th", sexp_text thy, save, sexp_text saved, anon] :: acc
      | tagged_theorems (SCons (a, b)) acc = tagged_theorems b (tagged_theorems a acc)
      | tagged_theorems _ acc = acc
  in
    map theorem theorems @ rev (tagged_theorems loadable [])
  end
  handle Subscript => raise BadTheoryData

val lines_of = HolbuildKVCodec.lines

fun export_mismatch (real : {sig_path : string, sml_path : string, data_path : string, uo_lines : unit -> string list})
                    (outline : {sig_path : string, sml_path : string, data_path : string, uo_lines : unit -> string list}) =
  let val digest = Checkpoints.theory_sml_hash_literal (Base.read_text (#sml_path real))
  in
    if not (Option.isSome digest) orelse digest <> Checkpoints.theory_sml_hash_literal (Base.read_text (#sml_path outline)) then
      SOME "digest differs"
    else if Base.read_text (#sig_path real) <> Base.read_text (#sig_path outline) then SOME "signature differs"
    else if #uo_lines real () <> #uo_lines outline () then SOME "load manifest differs"
    else if theory_numbering (parse_sexp (Base.read_text (#data_path real))) <>
            theory_numbering (parse_sexp (Base.read_text (#data_path outline))) then
      SOME "theorem numbering differs"
    else NONE
  end
  handle BadTheoryData => SOME "theory data unreadable"
       | IO.Io {name, ...} => SOME ("cannot read " ^ name)

fun outline_mismatch root run_dir base node =
  let
    val {sig_path, sml_path, data_path, theory_uo, ...} = Base.theory_outputs node
    fun outlined path = outline_path root base path
  in
    export_mismatch {sig_path = sig_path, sml_path = sml_path, data_path = data_path,
                     uo_lines = fn () => lines_of (Base.read_text theory_uo)}
      {sig_path = outlined sig_path, sml_path = outlined sml_path, data_path = outlined data_path,
       uo_lines = fn () => map (unoutline_path root run_dir) (lines_of (Base.read_text (outlined theory_uo)))}
  end

fun builds_from_source (options : ProofSetup.build_options) project keys node =
  let val input_key = HolbuildBuildPlan.input_key_for keys node
  in
    TheoryActions.force_node options project node orelse
    (not (built_here_for project node input_key) andalso
     not (#use_cache options andalso Base.cache_enabled node andalso
          let val usable = TheoryActions.node_cache_usable options project node
          in
            (* A weak local entry no replica could replace leaves the theory
               to build. *)
            case TheoryCache.ensure_local_cache_entry_using usable (TheoryCache.cache_root ()) input_key of
                SOME text => usable text
              | NONE => false
          end))
  end

fun view_stem view stem = getOpt (view stem, stem)

fun outline_view root (outlined : (HolbuildBuildPlan.node * string) list) =
  let
    (* A signature shares its library's load stem, and the library's
       outline has both manifests. *)
    fun is_signature (node, _) = #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.Sig
    val (signatures, others) = List.partition is_signature outlined
    val table =
      map (fn (node, base) => (Base.load_stem node, outline_path root base (Base.load_stem node)))
          (others @ signatures)
  in
    fn stem => Option.map #2 (List.find (fn (s, _) => s = stem) table)
  end

fun ahead_runtime_path () = OS.Path.concat (HolbuildRuntimePaths.runtime_root (), "sml/ahead_load_runtime.sml")

(* Computed add_ML_dependency arguments cannot be predicted from the source. *)
fun literal_ml_dependencies text =
  let
    val call = "add_ML_dependency"
    fun scan rest names =
      let val (_, found) = Substring.position call rest
      in
        if Substring.isEmpty found then rev names
        else
          let val after = Substring.dropl Char.isSpace (Substring.triml (size call) found)
          in
            if Substring.first after = SOME #"\"" then
              let val (name, _) = Substring.splitl (fn c => c <> #"\"") (Substring.triml 1 after)
              in scan after (Substring.string name :: names) end
            else scan after names
          end
      end
  in
    Base.unique_strings (scan (Substring.full text) [])
  end

(* Predict the exact load lines: the child checks them against the arriving manifests. *)
fun predicted_theory_loads {root, cwd, holdir, base = {loaded, path}, resolve, parents_memo,
                            parent : {logical : string, loads : Base.theory_load list,
                                      lib_manifests : (string * string list) list},
                            source_text} =
  let
    fun subst entry =
      if String.isPrefix "$(HOLDIR)" entry then holdir ^ String.extract (entry, size "$(HOLDIR)", NONE) else entry
    val lib_manifests = #lib_manifests parent
    (* HOL's loader reads <dir>/x.ui from <dir>/.hol/objs/x.ui (HOL's
       HFS_NameMunge); a toolchain built by recent HOL has it only there. *)
    fun find module ext =
      let
        fun at dir =
          let val file = OS.Path.mkAbsolute {path = module ^ ext, relativeTo = OS.Path.mkAbsolute {path = dir, relativeTo = cwd}}
          in List.find Checkpoints.file_exists [file, Base.hfs_remapped_path file] end
        fun first [] = NONE
          | first (dir :: dirs) = case at dir of SOME file => SOME file | NONE => first dirs
      in
        if OS.Path.isAbsolute module then at "." else first ("." :: path)
      end
    fun manifest module ext =
      case List.find (fn (file, _) => file = module ^ ext) lib_manifests of
          SOME (_, lines) => lines
        | NONE =>
            case find module ext of
                SOME file => String.tokens (fn c => c = #"\n") (Base.read_text file)
              | NONE => raise Base.Error ("no load manifest " ^ module ^ ext)
    fun is_file entry = Base.has_suffix ".sml" entry orelse Base.has_suffix ".sig" entry
    val base = Binaryset.addList (Binaryset.empty String.compare, loaded)
    val visited = ref (Binarymap.mkDict String.compare)
    fun visit entry =
      if is_file entry then ()
      else
        let
          val module = subst entry
          val name = OS.Path.file module
        in
          if Binaryset.member (base, name) orelse Option.isSome (Binarymap.peek (!visited, name)) then ()
          else (visited := Binarymap.insert (!visited, name, module);
                List.app visit (manifest module ".ui" @ manifest module ".uo"))
        end
    fun load_arg (Base.LoadTheory name) = name
      | load_arg (Base.LoadLibrary name) = name
      | load_arg (Base.LoadObject stem) = Base.in_root root stem
    val _ = List.app (visit o load_arg) (#loads parent)
    fun parents name =
      case Binarymap.peek (!parents_memo, name) of
          SOME known => known
        | NONE =>
            let
              val module = Option.getOpt (Binarymap.peek (!visited, name), name)
              val found =
                if not (Base.has_suffix "Theory" name) then []
                else
                  case find module ".uo" of
                      NONE => []
                    | SOME uo =>
                        let val dat = OS.Path.base (OS.FileSys.realPath uo) ^ ".dat"
                        in
                          if Checkpoints.file_exists dat then
                            map (fn (p, _) => p ^ "Theory") (Binarymap.listItems (TheoryActions.read_dat_parent_hashes dat))
                          else []
                        end
            in
              parents_memo := Binarymap.insert (!parents_memo, name, found);
              found
            end
    val ancestors_memo = ref (Binarymap.mkDict String.compare)
    fun ancestors name =
      case Binarymap.peek (!ancestors_memo, name) of
          SOME known => known
        | NONE =>
            let
              val ps = parents name
              val all = List.foldl (fn (p, set) => Binaryset.union (set, ancestors p))
                                   (Binaryset.addList (Binaryset.empty String.compare, ps)) ps
            in
              ancestors_memo := Binarymap.insert (!ancestors_memo, name, all);
              all
            end
    val theories =
      List.filter (fn name => Base.has_suffix "Theory" name andalso not (null (parents name)))
                  (loaded @ map #1 (Binarymap.listItems (!visited)))
    val inherited =
      List.foldl (fn (name, set) => Binaryset.union (set, ancestors name)) (Binaryset.empty String.compare) theories
    val fringe = List.filter (fn name => not (Binaryset.member (inherited, name))) theories
    val _ = parents_memo := Binarymap.insert (!parents_memo, #logical parent, fringe)
  in
    TheoryCache.generated_theory_loads resolve
      {parents = map (Base.drop_suffix "Theory") fringe, mldeps = literal_ml_dependencies source_text}
  end

fun read_base_report path =
  let
    val lines = HolbuildKVCodec.lines (Base.read_text path)
    fun field prefix = List.mapPartial (HolbuildKVCodec.strip_prefix prefix) lines
  in
    {loaded = field "loaded ", path = field "path "}
  end

fun write_stand_in {dir, name, stem, predicted} =
  let
    fun marker file = OS.Path.concat (dir, file)
    val enter = marker (name ^ "-enter.sml")
    val wait = marker (name ^ "-wait.sml")
  in
    Base.write_text enter ("val _ = HolbuildAheadLoad.enter " ^ HolbuildToolchain.sml_string name ^ ";\n");
    Base.write_text wait
      ("val _ = HolbuildAheadLoad.wait {parent = " ^ HolbuildToolchain.sml_string name ^
       ", ui = " ^ HolbuildToolchain.sml_string (marker (name ^ ".ui")) ^
       ", uo = " ^ HolbuildToolchain.sml_string (marker (name ^ ".uo")) ^ "};\n");
    Base.ensure_dir (OS.Path.dir (Base.hfs_remapped_path stem));
    Base.write_object_manifest (stem ^ ".ui") [];
    Base.write_object_manifest (stem ^ ".uo") (enter :: predicted @ [wait])
  end

fun write_ahead_preload {load_lines, dir, share, path} =
  let
    val no_loader = HolbuildToolchain.sml_string "this toolchain's HOL has no Meta.loadPlan"
    val lines =
      Base.runtime_line () ::
      "val _ = if (case #lookupStruct PolyML.globalNameSpace \"Meta\" of NONE => false | SOME meta => " ^
        "Option.isSome (#lookupVal (PolyML.NameSpace.Structures.contents meta) \"loadPlan\")) then () " ^
        "else (HolbuildRuntime.write_text " ^ HolbuildToolchain.sml_string (OS.Path.concat (dir, "abandoned")) ^
        " " ^ no_loader ^ "; OS.Process.exit OS.Process.failure);" ::
      "HolbuildRuntime.use " ^ HolbuildToolchain.sml_string (ahead_runtime_path ()) ^ ";" ::
      Base.if_structure_has "Meta" ["moduleSourceLoader"]
        ("val _ = let val loader = !Meta.moduleSourceLoader in " ^
         "Meta.moduleSourceLoader := (fn use => fn file => (HolbuildAheadLoad.record file; loader use file)); " ^
         "HolbuildAheadLoad.loader := HolbuildRuntime.load; " ^
         "HolbuildAheadLoad.restore := (fn () => Meta.moduleSourceLoader := loader) end;") ::
      (* The normal preload adds every project directory to the load path. *)
      "val _ = Meta.loadPath := List.filter (fn dir => not (String.isSubstring \"/.holbuild/checkpoints/\" (dir ^ \"/\") " ^
        "orelse String.isSubstring \"/.holbuild/logs/\" (dir ^ \"/\"))) (!Meta.loadPath);" ::
      "val _ = HolbuildAheadLoad.start " ^ HolbuildToolchain.sml_string dir ^ " " ^ Bool.toString share ^ " " ^
        Bool.toString Base.module_heaps_read ^ ";" ::
      "structure HolbuildAheadPlainRuntime = HolbuildRuntime;" ::
      "structure HolbuildRuntime = struct open HolbuildRuntime val load = HolbuildAheadLoad.load end;" ::
      (load_lines @
       ["val _ = HolbuildAheadLoad.finish ();",
        (* The plain preload saves the heap later actions resume from. *)
        "structure HolbuildRuntime = HolbuildAheadPlainRuntime;"])
  in
    Base.write_text path (String.concatWith "\n" lines ^ "\n")
  end

fun speculative_action make_action root plan keys toolchain_key view key node : Base.theory_action =
  let
    val action : Base.theory_action = make_action root plan keys toolchain_key
                   (ProofSetup.dependency_input_context_key toolchain_key plan keys node) node
    fun load (Base.LoadObject stem) = Base.LoadObject (view_stem view (Base.in_root root stem))
      | load other = other
  in
    {input_key = key, deps_key = #deps_key action, inputs_key = #inputs_key action,
     package = #package action, logical = #logical action, relative_path = #relative_path action,
     source_file = #source_file action, source_name = #source_name action,
     script_dir = #script_dir action, inputs = #inputs action, loads = map load (#loads action),
     outputs = #outputs action, extra_outputs = #extra_outputs action}
  end

(* A pipelined attempt keeps promote_preload: under check, a theory built
   ahead or outlined first loads the same ancestors as its plain build. *)
fun speculative_policy (ProofSetup.CheckpointPolicy {proof_steps, tactic_timeout, heavy_tactic_timeout, promote_preload, checkpoint_saves, goal_differences, ...}) =
  ProofSetup.CheckpointPolicy {checkpoint = false, theorem_checkpoints = false, checkpoint_saves = checkpoint_saves, checkpoint_target = false,
                    checkpoint_seconds = ProofSetup.default_checkpoint_seconds, proof_steps = proof_steps,
                    tactic_timeout = tactic_timeout,
                    heavy_tactic_timeout = heavy_tactic_timeout,
                    scan_failures = NONE,
                    trace_steps = false, repl_on_failure = false, trknl = false,
                    promote_preload = promote_preload, check_only = false, probe_points = false, goal_differences = goal_differences}

(* An exec-action's checkpoint tree starts empty and is emptied after it,
   so a checkpoint nothing shares would only cost the child time: under
   --share-deps-heap it saves the deps heap alone (SAVE_HEAP), and without
   sharing nothing.  Proof steps and their timeouts stay as the spec says. *)
fun unshared_checkpoints_policy save_heap
      (ProofSetup.CheckpointPolicy {checkpoint, checkpoint_saves, checkpoint_target, checkpoint_seconds,
         proof_steps, tactic_timeout, heavy_tactic_timeout, scan_failures, trace_steps, repl_on_failure,
         trknl, promote_preload, check_only, probe_points, goal_differences, ...}) =
  ProofSetup.CheckpointPolicy {checkpoint = checkpoint andalso save_heap, theorem_checkpoints = false,
                    checkpoint_saves = checkpoint_saves, checkpoint_target = checkpoint_target,
                    checkpoint_seconds = checkpoint_seconds, proof_steps = proof_steps,
                    tactic_timeout = tactic_timeout,
                    heavy_tactic_timeout = heavy_tactic_timeout,
                    scan_failures = scan_failures,
                    trace_steps = trace_steps, repl_on_failure = repl_on_failure, trknl = trknl,
                    promote_preload = promote_preload, check_only = check_only, probe_points = probe_points, goal_differences = goal_differences}

fun signature_companion plan node =
  List.find
    (fn candidate => TheoryActions.same_package_logical candidate node andalso
                     #kind (HolbuildBuildPlan.source_of candidate) = HolbuildSourceIndex.Sig)
    (HolbuildBuildPlan.lookup plan (HolbuildBuildPlan.logical_name node))

fun build_outline project plan view base node =
  let
    val place = outline_path (Base.project_artifact_root project) base
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.Sig => TheoryActions.write_sml_like_manifest plan node ".ui" place (view_stem view)
      | HolbuildSourceIndex.Sml =>
          (TheoryActions.write_sml_like_manifest plan node ".uo" place (view_stem view);
           case signature_companion plan node of
               NONE => Base.write_object_manifest (place (Base.one_with_suffix ".ui" (#objects (Base.source_artifacts node)))) []
             | SOME companion =>
                 let val ui = Base.one_with_suffix ".ui" (#objects (Base.source_artifacts companion))
                     val from = view_stem view (Base.drop_suffix ".ui" ui) ^ ".ui"
                 in Base.write_object_manifest (place ui) (lines_of (Base.read_text from)) end)
      | HolbuildSourceIndex.TheoryScript =>
          raise Base.Error ("internal error: theory " ^ Base.logical_name node ^ " outlined on its own")
  end

fun install_theory_outline root plan view stage base node =
  let
    val place = outline_path root base
    val logical = Base.logical_name node
    val published = Base.stage_outline_dir stage
    val {sig_path, sml_path, data_path, theory_ui, theory_uo, ...} = Base.theory_outputs node
    fun install ext path =
      (Base.ensure_parent (place path);
       Base.copy_binary (OS.Path.concat(published, logical ^ ext)) (place path);
       Base.link_or_copy_file (place path) (Base.hfs_remapped_path (place path)))
    val metadata =
      TheoryCache.read_generated_load_metadata
        {parents_report = OS.Path.concat(stage, "holbuild-theory-parents.txt"),
         mldeps_report = OS.Path.concat(stage, "holbuild-theory-mldeps.txt")}
  in
    install ".dat" data_path;
    install ".sig" sig_path;
    Base.copy_rewriting_path {src = OS.Path.concat(published, logical ^ ".sml"), dst = place sml_path,
                         replacements = Checkpoints.stage_dat_replacements stage logical (place data_path)};
    Base.link_or_copy_file (place sml_path) (Base.hfs_remapped_path (place sml_path));
    Base.write_object_manifest (place theory_ui) [place sig_path];
    Base.write_object_manifest (place theory_uo)
      (map (view_stem view) (TheoryCache.generated_theory_loads (TheoryCache.plan_load_stem plan) metadata) @ [place sml_path])
  end

(* The worker can finish before the watcher observes the marker; check it again after joining. *)
fun with_outline_watch_poll {progress, report_after_failure} stage on_outline f =
  let
    val ready = OS.Path.concat(Base.stage_outline_dir stage, "ready")
    val mutex = Mutex.mutex ()
    val changed = ConditionVar.conditionVar ()
    val finished = ref false
    val seen = ref false
    val outcome = ref NONE
    fun locked g = (Mutex.lock mutex; g () before Mutex.unlock mutex)
    fun published () =
      (case progress of NONE => true | SOME progress => Progress.armed progress) andalso
      (OS.FileSys.access (ready, []) handle OS.SysErr _ => false)
    fun observe_outline () =
      if not (!seen) andalso published () then (seen := true; on_outline ()) else ()
    fun observe_phases () = case progress of SOME p => Progress.poll p | NONE => false
    fun pause () =
      locked (fn () =>
        (if !finished then () else
           ignore (ConditionVar.waitUntil (changed, mutex, Time.now () + Time.fromMilliseconds 30));
         not (!finished)))
    fun watch () =
      (observe_outline ();
       if (observe_phases () orelse not (!seen)) andalso pause () then watch () else ())
    fun worker () =
      let val result = (watch (); NONE) handle e => SOME e
      in locked (fn () => (outcome := SOME result; ConditionVar.broadcast changed)) end
    val _ = Thread.fork (worker, [])
    fun join () =
      let
        fun wait () =
          case !outcome of SOME result => result | NONE => (ConditionVar.wait (changed, mutex); wait ())
      in
        Option.app (fn e => raise e)
          (locked (fn () => (finished := true; ConditionVar.broadcast changed; wait ())))
      end
    fun finish report_outline =
      (join ();
       if report_outline then observe_outline () else ();
       ignore (observe_phases ()))
    val result = f () handle e => (finish report_after_failure; raise e)
  in
    finish true;
    result
  end

fun with_outline_watch stage on_outline f =
  with_outline_watch_poll {progress = NONE, report_after_failure = false} stage on_outline f

exception AheadAbandoned of string

end
end

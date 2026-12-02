structure HolbuildBuildExecLocalBuild =
struct
local
  open HolbuildBuildExecBase
       HolbuildBuildExecCheckpointStorage
       HolbuildBuildExecTheoryCache
       HolbuildBuildExecProofSetup
       HolbuildBuildExecTheoryActions
in
(* The saved HOL state `run --from` starts from, or why there is none.
   deps_loaded has THEORY's ancestors loaded; LOAD is THEORY's generated module
   when its built outputs are for its current source, so the session loads it
   on top. *)
datatype run_from_state =
  DepsLoadedState of {path : string, load : string option}
| NoRunFromState of string

(* Whether NODE's last build here was for INPUT_KEY. *)
fun built_here_for project node input_key =
  case current_metadata (metadata_path project node) of
      SOME text => metadata_input_key_matches input_key text
    | NONE => false

(* Whether every project dependency of NODE is built here for its current
   source, rather than older than it or not built. *)
fun deps_built_for_current_sources project plan keys node =
  List.all (fn dep => built_here_for project dep (HolbuildBuildPlan.input_key_for keys dep))
           (HolbuildBuildPlan.transitive_project_deps plan node)

(* The key of NODE's dependency context as things stand, before anything is
   built: the dependencies' outputs on disk can be older than their sources,
   so key on them only when every one is built for its current source. *)
fun current_dependency_context_key toolchain_key project plan keys node =
  if deps_built_for_current_sources project plan keys node
  then dependency_context_key toolchain_key plan keys node
  else dependency_input_context_key toolchain_key plan keys node

(* Checkpoints are current only for the keys a build of NODE would use now.
   Run holds no project lock, so this only reads checkpoint files; a build, gc
   or eviction that removes the chosen checkpoint before HOL loads it makes
   the run fail rather than start from a wrong state. *)
fun run_from_state tc project plan keys node =
  let
    val name = logical_name node
    val toolchain_key = HolbuildToolchain.toolchain_key tc
    val deps_key = current_dependency_context_key toolchain_key project plan keys node
    val base = checkpoint_base project node
    fun deps_loaded_current dir =
      HolbuildCheckpointStore.ok_current (Path.concat(dir, "deps_loaded.save"))
        [("kind", "deps_loaded"), ("deps_key", Path.file dir)]
    val deps_dir = Path.concat(deps_checkpoint_root base, deps_key)
    fun theory_built () =
      case current_metadata (metadata_path project node) of
          SOME text => metadata_input_key_matches (HolbuildBuildPlan.input_key_for keys node) text
        | NONE => false
    fun deps_changed () =
      List.exists (fn dir => dir <> deps_dir andalso deps_loaded_current dir)
        (children (deps_checkpoint_root base))
  in
    if not (root_package_node project node) then
      NoRunFromState (name ^ " is in dependency package " ^ package node ^
                      "; holbuild keeps checkpoints only for root-package theories")
    else if deps_loaded_current deps_dir then
      DepsLoadedState {path = deps_loaded_path base deps_key,
                       load = if theory_built () then SOME (load_stem node) else NONE}
    else if deps_changed () then
      NoRunFromState ("the dependencies or HOL toolchain of " ^ name ^
                      " changed since its checkpoints were saved")
    else
      NoRunFromState (name ^ " has no current checkpoint (not built yet, restored from the cache " ^
                      "without a local build, " ^
                      "built with --skip-checkpoints, or removed by gc)")
  end

type proof_ir_input = {name : string, tactic_start : int, tactic_end : int, tactic_text : string}

fun analyser_proof_ir_plan_sml (inputs : proof_ir_input list) =
  case HolbuildDependencies.current_analyser_path () of
      NONE => raise Error "internal error: HOL analyser is not configured"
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
                       | NONE => raise Error "holbuild-hol-analyser failed"
          val expected = length inputs
          val result = Array.array(expected, NONE : (string * string) option)
          fun store id expr =
            case Int.fromString id of
                SOME i => if i >= 0 andalso i < expected then Array.update(result, i, SOME expr)
                          else raise Error ("bad proof-IR response id: " ^ id)
              | NONE => raise Error ("bad proof-IR response id: " ^ id)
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
              | NONE => raise Error ("missing proof-IR plan for theorem boundary " ^ Int.toString i)
        in List.tabulate(expected, require) end

fun reject_unenforced_tactic_timeout policy (action : theory_action) detail =
  case tactic_timeout policy of
      NONE => ()
    | SOME seconds =>
        raise Error ("cannot enforce requested tactic timeout of " ^
                     timeout_text (SOME seconds) ^ "s while building " ^
                     #logical action ^ " because theorem instrumentation is unavailable\n" ^
                     detail)

fun source_boundaries_for_action policy (action : theory_action) source_text =
  SOME (detail_time_phase "build.exec.node.analyse_boundaries"
          (fn () => discover_theorem_boundaries_recovering (#source_file action) source_text))
  handle Error msg =>
    (reject_unenforced_tactic_timeout policy action msg;
     warn ("could not safely instrument theorem boundaries for " ^ #logical action ^
           "; building without proof steps/checkpoints for this theory\n" ^ msg);
     NONE)

fun fallback_theory_checkpoints (action : theory_action) msg =
  (warn ("could not safely instrument theorem boundaries for " ^ #logical action ^
         "; building without proof steps/checkpoints for this theory\n" ^ msg);
   [])

(* PLANS is the boundaries' proof-IR plans, if the analyser already gave them. *)
fun theory_checkpoints_for_action policy checkpoint_root (action : theory_action) source_text boundaries errors plans =
  if not (proof_steps_enabled policy) andalso not (checkpoint_enabled policy) then []
  else
    let
      val proof_ir_plans =
        if null boundaries then []
        else if proof_ir_enabled policy then
          case plans of
              SOME plans => plans
            | NONE =>
                detail_time_phase "build.exec.node.proof_ir_plan"
                  (fn () => analyser_proof_ir_plan_sml
                    (map (fn {name, tactic_start, tactic_end, tactic_text, ...} =>
                             {name = name, tactic_start = tactic_start,
                              tactic_end = tactic_end, tactic_text = tactic_text})
                         boundaries))
        else map (fn _ => NONE) boundaries
      val _ =
        case errors of
            [] => ()
          | _ => warn ("HOL source parser recovered while instrumenting theorem boundaries for " ^
                       #logical action ^ "; using recovered theorem boundaries\n" ^
                       String.concatWith "\n" errors)
    in
      detail_time_phase "build.exec.node.checkpoint_specs" (fn () =>
        theorem_checkpoint_specs (proof_engine policy) (tactic_timeout policy)
          (action_checkpoint_base checkpoint_root action) (#deps_key action)
          (#inputs_key action) (nondefault_source_name action) source_text proof_ir_plans boundaries)
    end
    handle Error msg =>
      (reject_unenforced_tactic_timeout policy action msg;
       if proof_ir_enabled policy then raise Error msg
       else fallback_theory_checkpoints action msg)

(* PLANS is the terminations' proof-IR plans, if the analyser already gave them. *)
fun termination_proof_plans_for_action policy (action : theory_action) plans terminations =
  if null terminations orelse not (proof_ir_enabled policy) then terminations
  else
    let
      val plans =
        case plans of
            SOME plans => plans
          | NONE =>
              detail_time_phase "build.exec.node.proof_ir_plan_terminations"
                (fn () => analyser_proof_ir_plan_sml
                  (map (fn ({name, tactic_start, tactic_end, tactic_text, ...} : HolbuildTheoryCheckpoints.termination) =>
                           {name = name, tactic_start = tactic_start,
                            tactic_end = tactic_end, tactic_text = tactic_text})
                       terminations))
      fun attach (termination, plan) =
        let
          val {name, safe_name, definition_start, definition_stop, boundary,
               quote_start, quote_end, quote_text, tactic_start, tactic_end,
               tactic_text, ...} = termination
        in
          {name = name, safe_name = safe_name,
           definition_start = definition_start, definition_stop = definition_stop,
           boundary = boundary, quote_start = quote_start, quote_end = quote_end,
           quote_text = quote_text, tactic_start = tactic_start,
           tactic_end = tactic_end, tactic_text = tactic_text,
           proof_ir_plan = Option.map #1 plan}
        end
    in
      if length plans = length terminations then ListPair.map attach (terminations, plans)
      else raise Error "internal error: proof-IR plan count does not match termination count"
    end
    handle Error msg =>
      (reject_unenforced_tactic_timeout policy action msg;
       raise Error ("could not create termination proof plans for " ^ #logical action ^ "\n" ^ msg))

(* The analyser's span request failed, or was killed: build the theory
   without proof steps rather than run the analyser over the whole source
   again, which would fail or be killed the same way. *)
fun source_spans_unavailable policy (action : theory_action) msg =
  (reject_unenforced_tactic_timeout policy action msg;
   warn ("could not safely instrument theorem boundaries for " ^ #logical action ^
         "; building without proof steps/checkpoints for this theory\n" ^ msg);
   {source_boundaries = NONE, termination_diagnostics = []})

fun without_termination_diagnostics (action : theory_action) NONE terminations = terminations
  | without_termination_diagnostics action (SOME msg) _ =
      (warn ("could not safely instrument termination diagnostics for " ^ #logical action ^
             "; building without termination goal diagnostics for this theory\n" ^ msg);
       [])

fun source_spans_for_action policy (action : theory_action) source_text =
  if proof_steps_enabled policy then
    let
      val combined =
        detail_time_phase "build.exec.node.analyse_boundaries"
          (fn () =>
              detail_time_phase "build.exec.node.analyse_terminations"
                (fn () => discover_boundaries_and_terminations (#source_file action) source_text))
    in
      {source_boundaries = SOME {boundaries = #boundaries combined, errors = #errors combined},
       termination_diagnostics =
         without_termination_diagnostics action (#termination_error combined) (#terminations combined)}
    end
    handle Error msg => source_spans_unavailable policy action msg
  else
    {source_boundaries = source_boundaries_for_action policy action source_text,
     termination_diagnostics = []}

fun declaration_checkpoints_for_action policy checkpoint_root (action : theory_action) source_text terminations =
  if not (checkpoint_enabled policy) orelse not (theorem_checkpoints_enabled policy) orelse
     not (proof_steps_enabled policy) then []
  else
    declaration_checkpoint_specs (proof_engine policy) (tactic_timeout policy)
      (action_checkpoint_base checkpoint_root action) (#deps_key action)
      (#inputs_key action) (nondefault_source_name action) source_text terminations
    handle Error msg =>
      (warn ("could not safely create termination-definition checkpoints for " ^ #logical action ^
             "; building without termination-definition checkpoints for this theory\n" ^ msg);
       [])

(* Runs F on a thread of its own.  WAIT waits for F's value and the time F
   took, raising what F raised; STOP stops the processes F runs, for a value
   nobody will wait for.  F's processes register themselves only once they
   launch, so a stop can come before them: it keeps stopping the thread's
   children until F has returned, from a thread of its own, and an F not yet
   begun doesn't run. *)
fun start_in_background f =
  let
    val mutex = Mutex.mutex ()
    val finished = ConditionVar.conditionVar ()
    val outcome = ref NONE
    val stopped = ref false
    fun locked g = (Mutex.lock mutex; g () before Mutex.unlock mutex)
    fun run () =
      let
        val t0 = Time.now ()
        val value =
          (if locked (fn () => !stopped) then raise Thread.Interrupt else HolbuildDependencies.Done (f ()))
          handle e => HolbuildDependencies.Failed e
      in
        locked (fn () => (outcome := SOME (value, Time.- (Time.now (), t0)); ConditionVar.broadcast finished))
      end
    val thread = Thread.fork (run, [])
    fun wait () =
      let
        fun loop () =
          case !outcome of
              SOME result => result
            | NONE => (ConditionVar.wait (finished, mutex); loop ())
        val _ = Mutex.lock mutex
        val (value, took) = loop ()
        val _ = Mutex.unlock mutex
      in
        (HolbuildDependencies.outcome_value value, took)
      end
    fun stop () =
      let
        fun until_returned () =
          if isSome (locked (fn () => !outcome)) then ()
          else (HolbuildProcessGroup.kill_thread_children thread;
                OS.Process.sleep (Time.fromMilliseconds 50);
                until_returned ())
      in
        locked (fn () => stopped := true);
        ignore (Thread.fork (until_returned, []))
      end
  in
    {wait = wait, stop = stop}
  end

(* Whether action_checkpoints scans the script with one analyser process
   (scan_with_proof_ir_plans), the scan that can be started early. *)
fun scans_with_proof_ir_plans policy = proof_steps_enabled policy andalso proof_ir_enabled policy

(* The theory's proof-step and checkpoint plan, from its script.  EARLY, if
   given, waits for a scan_with_proof_ir_plans of this source that was
   started before (exec-action starts it alongside its cache lookups). *)
fun action_checkpoints_with early policy checkpoint_root (action : theory_action) source_text =
  let
    (* One analyser process finds the spans and plans their proofs, rather
       than one for each.  It reads the whole source, so when it fails no
       other request over the source is made: one would most likely fail
       the same way, and the theory builds without proof steps. *)
    val (scanned, source_spans) =
      if scans_with_proof_ir_plans policy then
        let
          val scanned as {boundaries, errors, terminations, termination_error, ...} =
            detail_time_phase "build.exec.node.analyse_boundaries"
              (fn () =>
                  detail_time_phase "build.exec.node.analyse_terminations"
                    (fn () =>
                        detail_time_phase "build.exec.node.proof_ir_plan"
                          (fn () =>
                              case early of
                                  SOME wait => wait ()
                                | NONE => HolbuildTheorySpans.scan_with_proof_ir_plans (#source_file action) source_text)))
        in
          (SOME scanned,
           {source_boundaries = SOME {boundaries = boundaries, errors = errors},
            termination_diagnostics = without_termination_diagnostics action termination_error terminations})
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
  in
    {theorem_checkpoints = theorem_checkpoints,
     declaration_checkpoints = declaration_checkpoints,
     termination_diagnostics = termination_diagnostics}
  end

fun action_checkpoints policy checkpoint_root action source_text =
  action_checkpoints_with NONE policy checkpoint_root action source_text

(* Runs a theory action in action root `root` with the plan above, keeping
   its checkpoints in checkpoint root `checkpoint_root`, again after
   discarding a checkpoint HOL could not resume from (under
   --no-checkpoint-saves, which discards none, once more restoring no
   checkpoint).  Returns the generated
   theory's load metadata, and leaves the stage to the caller, as
   `run_theory_action`, and the failed-prefix checkpoints a successful run
   made obsolete too: checkpoints saved after resuming from one are its
   children. *)
fun run_theory_action_checkpoints check_cancelled speculative_log cache_allowed policy tc root checkpoint_root base_context (action : theory_action) sources
      {theorem_checkpoints, declaration_checkpoints, termination_diagnostics} =
  let
    fun run retries_left =
      run_theory_action check_cancelled speculative_log cache_allowed policy tc root checkpoint_root base_context action sources
                        theorem_checkpoints declaration_checkpoints termination_diagnostics
      handle RetryInvalidCheckpoint =>
        if not (checkpoint_saves_enabled policy) then
          run_theory_action check_cancelled speculative_log cache_allowed (without_checkpoints policy) tc root
                            checkpoint_root base_context action sources
                            theorem_checkpoints declaration_checkpoints termination_diagnostics
        else if retries_left <= 0 then raise RetryInvalidCheckpoint
        else run (retries_left - 1)
  in
    run (length theorem_checkpoints + length declaration_checkpoints + 1)
  end

fun build_theory_action cache_allowed policy tc root checkpoint_root base_context (action : theory_action) =
  let
    val source_text = read_text (#source_file action)
    val checkpoints = action_checkpoints policy checkpoint_root action source_text
    val generated_metadata =
      run_theory_action_checkpoints (fn () => ()) NONE cache_allowed policy tc root checkpoint_root base_context action
        {original_source = source_text, script_source = source_text} checkpoints
  in
    if checkpoint_saves_enabled policy then remove_failed_prefix_checkpoints (#theorem_checkpoints checkpoints) else ();
    generated_metadata
  end

(* The host's deps heaps.  A theory's deps_loaded state is a child of the
   toolchain's base state with its dependencies loaded: it depends on its
   dependencies' input keys and their theories' .dat and generated .sml
   files (a theory build need not be reproducible, and the .sml names the
   theory's ML dependencies, which the .dat doesn't), its loads (by root-relative path), the toolchain and
   the holbuild runtime, but not on the project root, so one copy in the host
   store, CACHE/checkpoint-store/<key>/deps_loaded.save, serves every
   worktree of a project, hard-linked into each.  (The deps key won't do: it
   hashes the dependencies' load manifests, which name their files by
   absolute path.)  Anything wrong with a stored heap falls back to loading
   the dependencies afresh, as without the store. *)
fun local_heap_context dat_hash_cache toolchain_key plan keys node =
  let
    fun is_theory dep = #kind (HolbuildBuildPlan.source_of dep) = HolbuildSourceIndex.TheoryScript
    fun line dep =
      let val {data_path, sml_path, ...} = theory_outputs dep
      in
        case (cached_file_hash dat_hash_cache data_path, cached_file_hash dat_hash_cache sml_path) of
            (SOME dat, SOME sml) => SOME (HolbuildBuildPlan.key dep ^ " " ^ dat ^ " " ^ sml)
          | _ => NONE
      end
    val lines = map line (List.filter is_theory (HolbuildBuildPlan.transitive_project_deps plan node))
  in
    if List.all Option.isSome lines then
      SOME (String.concatWith "\n"
              (("inputs " ^ dependency_input_context_key toolchain_key plan keys node) :: map valOf lines))
    else NONE
  end

fun local_heap_key tc heap_context (action : theory_action) =
  let
    fun load_line (LoadTheory name) = "theory " ^ name
      | load_line (LoadLibrary name) = "library " ^ name
      | load_line (LoadObject stem) = "object " ^ stem
  in
    HolbuildHash.string_sha256
      (String.concatWith "\n"
         ["holbuild-local-heap-v1",
          "deps=" ^ HolbuildHash.string_sha256 heap_context,
          "loads=" ^ HolbuildHash.string_sha256 (String.concatWith "\n" (map load_line (#loads action)) ^ "\n"),
          "toolchain-exact=" ^ HolbuildToolchain.toolchain_key tc,
          "holdir=" ^ FS.fullPath (#holdir tc),
          "runtime=" ^ heap_runtime_identity ()] ^ "\n")
  end

fun local_heap_location tc heap_context action =
  let
    val store = share_store (HolbuildCache.cache_root ())
    val heap = local_heap_key tc heap_context action
  in
    {store = store, heap = heap, stored = store_path store heap "deps_loaded.save"}
  end

(* A file's identity and modification time: a file saved where a discarded
   one was can reuse its inode number.  Not its change time, which links made
   by other trees change. *)
fun file_stamp path =
  let val st = Posix.FileSys.stat path
  in SOME (Posix.FileSys.ST.dev st, Posix.FileSys.ST.ino st, Posix.FileSys.ST.mtime st) end
  handle OS.SysErr _ => NONE

fun stamp_id stamp = Option.map (fn (dev, ino, _) => (dev, ino)) stamp

(* After a theory runs, given its deps_loaded's file prior the run and the
   store file the restore placed, if any: a heap the run saved goes into the
   store, replacing what is there; if the run discarded the heap it started
   from and saved none, the store loses that heap too.  A heap the run didn't
   touch stays as it is: it may hold an earlier runtime than the key says. *)
fun publish_local_heap tc heap_context (action : theory_action) deps_loaded prior placed =
  let
    val now = file_stamp deps_loaded
    val {store, heap, stored} = local_heap_location tc heap_context action
  in
    if now = prior orelse stamp_id now = file_id stored then ()
    else if deps_checkpoint_exists deps_loaded (#deps_key action) then
      let val tmp = store_temp stored
      in
        (* rename leaves tmp in place when both name one file. *)
        with_store_family_lease store heap (fn () =>
          (ensure_parent tmp; link_or_copy_file deps_loaded tmp; FS.rename {old = tmp, new = stored};
           remove_file tmp)
          handle e => (remove_file tmp; raise e))
      end
    else if List.exists (fn id => Option.isSome id andalso file_id stored = id) [stamp_id prior, placed] then
      remove_file stored
    else ()
  end
  handle e => warn ("could not add a deps heap to the host store: " ^ General.exnMessage e)

(* The store keeps a deps heap while a tree links it, or while unlinked heaps
   used within a day fit within default_max_checkpoints_gb.  A tree's
   checkpoint budget or clean evicts its store link immediately when no other
   tree links it; this removes any older than a day or past the budget, such
   as heaps left when a worktree was deleted directly. *)
fun sweep_local_heap_store () =
  let
    val cutoff = Time.-(Time.now (), Time.fromSeconds 86400)
    val max_bytes = gb_to_bytes default_max_checkpoints_gb
    fun step (dir, remaining) =
      if store_heap_links dir <> 1 then remaining
      else
        let val mtime = modified_time dir
        in
          if Time.<(modified_time dir, cutoff) andalso Option.isSome (try_evict_unlinked_store_family dir) then
            remaining
          else if store_heap_links dir = 1 then
            {dir = dir, mtime = mtime, bytes = tree_bytes dir} :: remaining
          else remaining
        end
    val remaining =
      List.foldl step [] (store_families (share_store (HolbuildCache.cache_root ())))
    val total =
      List.foldl (fn ({bytes, ...}, sum) => sum + bytes) (0 : Position.int) remaining
    fun evict_to_cap [] _ = ()
      | evict_to_cap ({dir, ...} :: rest) current =
          if current <= max_bytes then ()
          else
            case try_evict_unlinked_store_family dir of
                SOME freed => evict_to_cap rest (current - freed)
              | NONE => evict_to_cap rest current
  in
    if total <= max_bytes then ()
    else evict_to_cap (sort_by_mtime_ascending #mtime remaining) total
  end
  handle e => warn ("could not sweep the host deps heap store: " ^ General.exnMessage e)

(* Before a theory runs: a missing deps_loaded comes from the store, if it
   holds one whose parent is this build's base state.  The store file placed,
   identified as it was: a copy has an identity of its own. *)
fun restore_local_heap tc heap_context base_context checkpoint_root (action : theory_action) =
  let
    val base = action_checkpoint_base checkpoint_root action
    val deps_key = #deps_key action
    val deps_loaded = deps_loaded_path base deps_key
    fun parent_ok () =
      case saved_parent deps_loaded of
          SOME parent =>
            (FS.fullPath parent = FS.fullPath (hol_context_path base_context) handle OS.SysErr _ => false)
        | NONE => false
    val module_missing = ref false
    (* The store heap placed and then rejected for a missing module. *)
    val rejected = ref NONE
    fun modules_ok () =
      case missing_saved_modules deps_loaded of
          [] => true
        | module :: _ =>
            (warn ("the host store's deps heap needs a missing or changed theory module: " ^ module);
             module_missing := true;
             false)
    fun place_leased {store, heap, stored} =
      ((* Checkpoints on an earlier deps_loaded aren't children of this one. *)
       remove_deps_checkpoint_descendants base deps_key;
       with_store_family_lease store heap (fn () =>
         let val placed = file_id stored
         in
           (* A copy across file systems: a symbolic link would follow the
              store entry when another tree replaces it, under this tree's .ok. *)
           link_or_copy_file stored deps_loaded;
           if parent_ok () andalso modules_ok () then
             (write_text (checkpoint_ok_path deps_loaded) (deps_checkpoint_ok_text deps_key);
              touch_dir (Path.concat(store, heap));
              placed)
           else
             (if !module_missing then rejected := placed else ();
              remove_checkpoint deps_loaded;
              NONE)
         end))
      handle e =>
        (remove_checkpoint deps_loaded;
         warn ("could not restore a deps heap from the host store: " ^ General.exnMessage e);
         NONE)
    (* A store heap whose module is gone stays unusable until the module
       comes back: evicted, unless another tree holds it or replaced it
       since, so that later builds don't place it again. *)
    fun place location =
      let val dir = Path.concat(#store location, #heap location)
      in
        place_leased location before
        (case !rejected of
             SOME id =>
               ignore (try_evict_store_family_if
                         (fn () => store_heap_links dir = 1 andalso
                                   file_id (Path.concat(dir, "deps_loaded.save")) = SOME id)
                         dir)
           | NONE => ())
      end
  in
    (* Placing a heap removes the theorem checkpoints on this deps_key, among
       them a failed prefix the theory saved with no deps_loaded (while not
       a target), which resumes later than the heap would. *)
    if deps_checkpoint_exists deps_loaded deps_key orelse
       contains_failed_prefix_ok (theorem_checkpoints_for_deps_root base deps_key) then NONE
    else
      case (SOME (local_heap_location tc heap_context action)
            handle e => (warn ("could not find the host store's deps heap: " ^ General.exnMessage e); NONE)) of
          SOME location => if file_exists (#stored location) then place location else NONE
        | NONE => NONE
  end

(* Fills the toolchain's theory module store for the theories a child
   loads (WANTED, as an action spec gives them), before a local build's
   child that preloads them afresh (fill_module_store_before_child, set
   once fill_module_store is defined). *)
val fill_modules_before_child =
  ref (fn (_ : {root : string, tc : HolbuildToolchain.t,
                wanted : {deps : {target : string, stem : string, key : string} list,
                          loads : theory_load list}}) => ())

(* Builds a theory from its source in the project: runs its theory action with
   the project's artifact root as action root, then puts the extra outputs in
   the source tree and writes the theory's local load manifests. *)
fun build_theory dat_hash_cache cache_allowed policy tc project base_context plan keys toolchain_key node =
  let
    val root = project_artifact_root project
    val action = theory_action root plan keys toolchain_key
                   (dependency_context_key toolchain_key plan keys node) node
    val checkpoint_root = default_checkpoint_root root
    (* Placing a stored heap writes the checkpoint tree, and publishing
       one replaces the store's: neither under --no-checkpoint-saves. *)
    val heap_context =
      if cache_allowed andalso checkpoint_enabled policy andalso checkpoint_saves_enabled policy then
        local_heap_context dat_hash_cache toolchain_key plan keys node
      else NONE
    val placed =
      Option.mapPartial
        (fn heap_context => restore_local_heap tc heap_context base_context checkpoint_root action)
        heap_context
    (* A child that loads its dependencies afresh loads them from their
       theory modules, not into its own heap from their .dat files. *)
    fun fill () =
      !fill_modules_before_child
        {root = root, tc = tc,
         wanted = {deps = map (fn dep => {target = package dep ^ ":" ^ logical_name dep, stem = load_stem dep,
                                          key = HolbuildBuildPlan.input_key_for keys dep})
                              (project_theory_deps plan node),
                   loads = #loads action}}
    fun run_action () =
      (Thread.setLocal (fresh_preload_fill_tag, if cache_allowed then SOME fill else NONE);
       build_theory_action cache_allowed policy tc root checkpoint_root base_context action
       before Thread.setLocal (fresh_preload_fill_tag, NONE))
      handle e => (Thread.setLocal (fresh_preload_fill_tag, NONE); raise e)
    val deps_loaded = deps_loaded_path (action_checkpoint_base checkpoint_root action) (#deps_key action)
    val prior = file_stamp deps_loaded
    (* Also after a failure: a stored heap HOL couldn't resume from was
       replaced here by a fresh one, which the store takes in its place. *)
    fun publish_heap () =
      Option.app (fn heap_context => publish_local_heap tc heap_context action deps_loaded prior placed)
                 heap_context
    val generated_metadata = run_action () handle e => (publish_heap (); raise e)
    val _ = publish_heap ()
    val stage = action_stage root action
    val extra_output_paths = source_extra_output_paths plan node
  in
    if checks_only policy then remove_tree (stage_root_at root (#input_key action)) else
    (claim_extra_outputs project node extra_output_paths;
    List.app
      (fn declaration =>
          let val destination = HolbuildBuildPlan.extra_output_path node declaration
          in ensure_parent destination;
             copy_binary (staged_extra_output_path stage declaration) destination
          end)
      (#extra_outputs action);
    record_materialized_extra_outputs project node extra_output_paths;
    write_local_theory_manifests plan node generated_metadata;
    remove_tree (stage_root_at root (#input_key action)))
  end

(* Whether an alias goes to the remote cache at once.  Settling deferred
   theories turns it off: the next export publishes their entries, checking
   them all in parallel. *)
val publish_aliases = ref true

(* After early cutoff, the theory's cache entry under its old input key also
   describes its outputs for the new one, so the entry is copied to the new
   key, where commands that read the cache by current key (export) find it,
   and published to the remote cache as a build would (see
   publish_aliases).  Only a usable entry is copied, and only where the
   new key has none. *)
fun alias_cache_entry old_key new_key =
  let
    val root = cache_root ()
    fun alias () =
      case (HolbuildCache.get_action root new_key, HolbuildCache.get_action root old_key) of
          (NONE, SOME old_text) =>
            if cache_entry_usable root old_key old_text then
              (HolbuildCache.write_action root
                 {key = new_key,
                  text = replace_all ("\ninput_key=" ^ old_key ^ "\n") ("\ninput_key=" ^ new_key ^ "\n")
                                     old_text};
               true)
            else false
        | _ => false
  in
    if HolbuildCache.with_action_publish_lock root new_key alias (fn () => false) andalso !publish_aliases
    then publish_remote_cache_key_if_usable root new_key
    else ()
  end
  handle e => warn ("could not alias cache entry: " ^ General.exnMessage e)

type speculative_result =
  {stage_root : string, stage : string, log_dir : string,
   generated_metadata : {parents : string list, mldeps : string list}}

(* Installs a speculative proof of theory NODE (see "Pipelined builds"
   below) whose parents have all built and passed the gate, as building it
   from source would. *)
fun commit_speculative dat_hash_cache (options : build_options) project plan keys toolchain_key node
      ({stage_root, stage, log_dir, generated_metadata} : speculative_result) =
  let
    val policy = checkpoint_policy_for_node options project node
    val input_key = HolbuildBuildPlan.input_key_for keys node
    val root = project_artifact_root project
    val logical = logical_name node
    val current_log = current_log_dir root (package node) logical
    val {sig_path, sml_path, data_path, ...} = theory_outputs node
  in
    install_theory_stage (fn () => ()) (#use_cache options andalso cache_enabled node) policy
      {stage = stage, logical = logical, source_file = source_file node, input_key = input_key,
       outputs = {sig_path = sig_path, sml_path = sml_path, data_path = data_path},
       staged_extra_outputs = [], generated_metadata = generated_metadata, log_dir = current_log};
    if file_exists (current_build_log log_dir) then
      (ensure_dir current_log; copy_binary (current_build_log log_dir) (current_build_log current_log))
    else ();
    write_local_theory_manifests plan node generated_metadata;
    remove_tree stage_root;
    invalidate_cached_file_hash dat_hash_cache data_path;
    write_metadata (#emit_output_hashes options) policy (tactic_timeout policy) project plan keys
      input_key toolchain_key node;
    cache_trace ("pipeline: committed: " ^ logical)
  end

(* The metadata of NODE's last build when its outputs, its own inputs and its
   timeout still allow early cutoff: what early cutoff checks before it looks
   at what NODE's dependencies produced. *)
fun early_cutoff_own_metadata allow_timeout_discrepancy policy project plan toolchain_key node =
  if List.all (output_exists_for_node node) (output_paths policy plan node) andalso
     List.all file_exists (source_extra_output_paths plan node) then
    case current_metadata (metadata_path project node) of
        NONE => NONE
      | SOME text =>
          if metadata_serves text andalso
             metadata_value "self_input_key" (metadata_lines text) =
               SOME (node_self_input_key policy plan toolchain_key node) andalso
             metadata_timeout_satisfies allow_timeout_discrepancy policy node text
          then SOME text
          else NONE
  else NONE

(* Early cutoff: on an input-key miss, the outputs on disk are still the
   ones a build would produce when the theory's own inputs and everything
   its dependencies produced are as they were at its last build.  Returns
   that build's metadata.  DEPS_KEY is deps_output_key or a variant. *)
fun early_cutoff_metadata deps_key dat_hash_cache allow_timeout_discrepancy policy project plan toolchain_key node =
  case early_cutoff_own_metadata allow_timeout_discrepancy policy project plan toolchain_key node of
      NONE => NONE
    | SOME text =>
        if (case deps_key toolchain_key plan node of
                SOME key => metadata_value "deps_output_key" (metadata_lines text) = SOME key
              | NONE => false) andalso
           theory_parent_hashes_match dat_hash_cache plan node (SOME text)
        then SOME text
        else NONE

(* Whether a cache's entry is one this build would restore: usable, and with
   a timeout contract at least as strict as the one requested, whose blobs
   the cache still holds. *)
fun entry_satisfies (options : build_options) project plan node input_key blob_present text =
  let
    val lines = cache_manifest_lines text
    val {extra_hashes, ...} = cache_manifest_blobs_from_lines input_key lines
    val requested = tactic_timeout (checkpoint_policy_for_node options project node)
  in
    not (Option.isSome (transient_stage_mldep_in_manifest text)) andalso
    map #1 extra_hashes = source_extra_output_declarations plan node andalso
    cache_timeout_satisfies (#allow_cache_timeout_discrepancy options) requested
      (cache_manifest_proof_timeout lines) andalso
    List.all blob_present (HolbuildCacheTransfer.unique_blobs text)
  end
  handle _ => false

(* Whether the local cache holds such an entry, its blobs intact. *)
fun local_entry_satisfies options project plan node input_key =
  let val root = cache_root ()
  in
    case HolbuildCache.get_action root input_key of
        NONE => false
      | SOME text => entry_satisfies options project plan node input_key (HolbuildCache.verify_blob root) text
  end

(* The theories a build that only restores couldn't restore, since it last
   took them: each input key, and whether its entry didn't fit the parent
   outputs here rather than missing. *)
val restore_misses = ref ([] : (string * bool) list)
val restore_misses_mutex = Mutex.mutex ()

fun not_in_remote_cache name = name ^ " is not in the remote cache, and --remote-only builds nothing locally"

fun take_restore_misses () =
  (Mutex.lock restore_misses_mutex;
   (!restore_misses before (restore_misses := []; Mutex.unlock restore_misses_mutex)))

fun build_theory_node speculated dat_hash_cache (options : build_options) tc project base_context plan keys toolchain_key node input_key =
  let
    val policy = checkpoint_policy_for_node options project node
    val stage = stage_dir project input_key
    val forced = force_node options project node orelse trace_steps policy
    val cache_allowed = #use_cache options andalso cache_enabled node
    val cache_restore_allowed = cache_allowed andalso not forced
    val allow_timeout_discrepancy = #allow_cache_timeout_discrepancy options
    val _ = if checks_only policy then () else claim_extra_outputs project node (source_extra_output_paths plan node)
    fun invalidate_node_dat_hash () =
      invalidate_cached_file_hash dat_hash_cache (#data_path (theory_outputs node))
    val parents_differ = ref false
    fun materialize_valid_cache () =
      let
        val root = cache_root ()
        fun cached_parents_differ text =
          let
            val {dat_hash, ...} = cache_manifest_blobs_from_lines input_key (cache_manifest_lines text)
          in
            HolbuildCache.verify_blob root dat_hash andalso
            not (dat_parent_hashes_match dat_hash_cache plan node (HolbuildCache.blob_path root dat_hash))
          end
          handle _ => false
        (* A local entry built against other parent outputs can sit beside a
           remote entry built against these, so once the local one is dropped
           the remote one gets a try, the remote cache asked to check its copy
           with its origin first: the local one may have come from there, and
           the cache may still hold it after its origin replaced it.  An entry
           another build published meanwhile gets the try instead.  Only one
           retry either way. *)
        (* Passes over replicas whose timeout contract is too weak for this build. *)
        val usable = manifest_timeout_satisfies allow_timeout_discrepancy (tactic_timeout policy)
        fun materialize retry existing =
          let
            fun hydrate_remote () = hydrate_remote_cache_key_using usable root input_key
            fun hydrate () =
              let
                val hydrated = hydrate_remote ()
              in
                (* The manifest can stay identical while hydration repairs its blobs. *)
                case HolbuildCache.get_action root input_key of
                    SOME text => if hydrated orelse text <> existing then materialize false text else CacheMiss
                  | NONE => CacheMiss
              end
            (* A failed copy may have met an entry another build just published. *)
            fun from_remote () =
              (ignore (HolbuildRemoteCache.revalidating hydrate_remote);
               case HolbuildCache.get_action root input_key of
                   SOME text => if text <> existing then materialize false text else CacheMiss
                 | NONE => CacheMiss)
            fun reject_parents () =
              (cache_trace ("cache miss: " ^ logical_name node ^ " " ^ cache_key_role ^ "=" ^
                            input_key ^ " (parent outputs differ)");
               parents_differ := true;
               remove_failed_cache_outputs (#no_checkpoint_saves options) project node;
               ignore (drop_cache_manifest_if_unchanged root input_key existing);
               if not retry then CacheMiss
               else
                 case HolbuildCache.get_action root input_key of
                     NONE => from_remote ()
                   | SOME text => if text = existing then CacheMiss else materialize false text)
          in
            case materialize_theory_cache (#no_checkpoint_saves options) (#verify_cache options) allow_timeout_discrepancy
                   project plan input_key (tactic_timeout policy) (trknl_enabled policy) node of
                (* A worker may have strengthened the remote timeout contract,
                   or another replica may hold a stronger one, also when the
                   weaker local entry was copied from the remote cache.
                   Refresh without dropping the usable weaker local entry. *)
                CacheMiss =>
                  if cached_parents_differ existing then reject_parents ()
                  (* For an entry too weak for this build, the first lookup
                     already asked the remote for a usable one. *)
                  else if retry andalso usable existing then hydrate () else CacheMiss
              | restored as CacheRestored _ =>
                  if theory_parent_hashes_match dat_hash_cache plan node NONE then restored
                  else reject_parents ()
          end
      in
        case ensure_local_cache_entry_using usable root input_key of
            NONE => (cache_trace ("cache miss: " ^ logical_name node ^ " " ^ cache_key_role ^ "=" ^
                                  input_key ^ " (no manifest)"); CacheMiss)
          | SOME text => materialize true text
      end
    fun restore_from_cache built_timeout =
      (remove_tree stage;
       invalidate_node_dat_hash ();
       write_metadata (#emit_output_hashes options) policy
         (if allow_timeout_discrepancy then built_timeout else tactic_timeout policy)
         project plan keys input_key toolchain_key node;
       if copied_from_remote input_key then HolbuildStatus.RestoredRemote else HolbuildStatus.Restored)
    fun build_from_source () =
      if #restore_only options then
        (HolbuildHolSharedCache.local_build_needed := true;
         raise Error (not_in_remote_cache (logical_name node)))
      else
      case speculated of
          SOME result =>
            (commit_speculative dat_hash_cache options project plan keys toolchain_key node result;
             HolbuildStatus.Built)
        | NONE =>
      (build_theory dat_hash_cache cache_allowed policy tc project base_context plan keys toolchain_key node;
       invalidate_node_dat_hash ();
       write_metadata (#emit_output_hashes options) policy (tactic_timeout policy) project plan keys input_key toolchain_key node;
       HolbuildStatus.Built)
    (* The metadata goes before the outputs are replaced, so outputs of an
       interrupted restore or build are never taken for those of the last one
       (by the up-to-date check or early cutoff). *)
    fun restore_or_build () =
      with_demand_key input_key (fn () =>
      (remove_file (metadata_path project node);
       if not cache_restore_allowed then build_from_source ()
       else
         case materialize_valid_cache () of
             CacheRestored built_timeout => restore_from_cache built_timeout
           | CacheMiss =>
               (if #restore_only options then
                  (Mutex.lock restore_misses_mutex;
                   restore_misses := (input_key, !parents_differ) :: !restore_misses;
                   Mutex.unlock restore_misses_mutex)
                else ();
                build_from_source ())))
    fun reuse_outputs text =
      (remove_tree stage;
       if cache_allowed then
         case metadata_value "input_key" (metadata_lines text) of
             SOME old_key => alias_cache_entry old_key input_key
           | NONE => ()
       else ();
       write_metadata (#emit_output_hashes options) policy
         (if allow_timeout_discrepancy then metadata_proof_timeout text else tactic_timeout policy)
         project plan keys input_key toolchain_key node;
       cache_trace ("early cutoff: " ^ logical_name node ^ " (dependency outputs unchanged)");
       HolbuildStatus.UpToDate)
    (* build --check-only: the verdict alone, from a pass this build already
       has (a remote worker's, or an earlier check's), outputs that are up to
       date or would be cut off, a local cache entry that fits the parent
       outputs, or else a build that installs nothing.  The outputs and their
       metadata stay as they are.  An entry only the remote cache holds isn't
       fetched for it: with --remote-exec a worker checks that one. *)
    fun check_only_verdict () =
      let
        (* A local entry whose .dat records the parent outputs installed
           here: what a restore would check, without installing anything. *)
        fun cached_entry_fits () =
          let val root = cache_root ()
          in
            local_entry_satisfies options project plan node input_key andalso
            (case HolbuildCache.get_action root input_key of
                 SOME text =>
                   dat_parent_hashes_match dat_hash_cache plan node
                     (HolbuildCache.blob_path root
                        (#dat_hash (cache_manifest_blobs_from_lines input_key (cache_manifest_lines text))))
               | NONE => false)
          end
          handle _ => false
      in
      if checked_verdict input_key then HolbuildStatus.Built
      else if not forced andalso not (always_reexecute node) andalso
         (Option.isSome (up_to_date_metadata dat_hash_cache allow_timeout_discrepancy policy project plan
                           input_key node) orelse
          Option.isSome (early_cutoff_metadata deps_output_key dat_hash_cache allow_timeout_discrepancy policy
                           project plan toolchain_key node))
      then (note_checked_verdict input_key; HolbuildStatus.UpToDate)
      else if cache_restore_allowed andalso cached_entry_fits () then HolbuildStatus.Restored
      else if #restore_only options then
        (Mutex.lock restore_misses_mutex;
         restore_misses := (input_key, false) :: !restore_misses;
         Mutex.unlock restore_misses_mutex;
         HolbuildHolSharedCache.local_build_needed := true;
         raise Error (not_in_remote_cache (logical_name node)))
      else
        (build_theory dat_hash_cache cache_allowed policy tc project base_context plan keys toolchain_key node;
         HolbuildStatus.Built)
      end
  in
    if checks_only policy then (remove_tree stage; check_only_verdict ())
    else if forced orelse always_reexecute node then restore_or_build ()
    else if up_to_date dat_hash_cache (#emit_output_hashes options) allow_timeout_discrepancy
              policy project plan keys input_key toolchain_key node then
      (remove_tree stage;
       HolbuildStatus.UpToDate)
    else
      case early_cutoff_metadata deps_output_key dat_hash_cache allow_timeout_discrepancy policy project plan
             toolchain_key node of
          SOME text => reuse_outputs text
        | NONE => restore_or_build ()
  end

(* SPECULATED: a speculative proof of the theory NODE to install in place of
   building it from source. *)
fun build_node speculated dat_hash_cache options tc project base_context plan keys toolchain_key node =
  let val input_key = HolbuildBuildPlan.input_key_for keys node
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.TheoryScript =>
          build_theory_node speculated dat_hash_cache options tc project base_context plan keys toolchain_key node input_key
      | HolbuildSourceIndex.Sml =>
          if not (force_node options project node) andalso not (always_reexecute node) andalso
             up_to_date dat_hash_cache (#emit_output_hashes options) (#allow_cache_timeout_discrepancy options)
               no_checkpoint_policy project plan keys input_key toolchain_key node then
            HolbuildStatus.UpToDate
          else (build_sml_like plan node ".uo";
                write_metadata (#emit_output_hashes options) no_checkpoint_policy (tactic_timeout no_checkpoint_policy) project plan keys input_key toolchain_key node;
                HolbuildStatus.Built)
      | HolbuildSourceIndex.Sig =>
          if not (force_node options project node) andalso not (always_reexecute node) andalso
             up_to_date dat_hash_cache (#emit_output_hashes options) (#allow_cache_timeout_discrepancy options)
               no_checkpoint_policy project plan keys input_key toolchain_key node then
            HolbuildStatus.UpToDate
          else (build_sml_like plan node ".ui";
                write_metadata (#emit_output_hashes options) no_checkpoint_policy (tactic_timeout no_checkpoint_policy) project plan keys input_key toolchain_key node;
                HolbuildStatus.Built)
  end

fun node_policy options project node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => checkpoint_policy_for_node options project node
    | HolbuildSourceIndex.Sml => no_checkpoint_policy
    | HolbuildSourceIndex.Sig => no_checkpoint_policy

fun node_is_up_to_date options project plan keys toolchain_key node =
  not (force_node options project node) andalso not (always_reexecute node) andalso
  not (trace_steps (node_policy options project node)) andalso
  up_to_date (new_file_hash_cache ()) (#emit_output_hashes options) (#allow_cache_timeout_discrepancy options)
             (node_policy options project node) project plan keys (HolbuildBuildPlan.input_key_for keys node)
             toolchain_key node

fun report_up_to_date_node status project keys node =
  let
    val input_key = HolbuildBuildPlan.input_key_for keys node
    val key = HolbuildBuildPlan.key node
    val label = HolbuildBuildPlan.logical_name node
  in
    HolbuildStatus.start_node status key label;
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.TheoryScript => remove_tree (stage_dir project input_key)
      | _ => ();
    HolbuildStatus.finish_node status key label HolbuildStatus.UpToDate
  end

(* IS_SETTLED says whether a check during the batch found NODE up to date,
   as build_node would: then it is reported so, keeping its output digest.
   IS_FAILED says whether a remote worker failed it: then it fails, without
   a lookup of an entry the remote cache can't hold, and its dependents are
   skipped; the caller reports that failure, so the build doesn't raise it. *)
fun build_one is_settled is_failed speculated dat_hash_cache status options tc project base_context plan keys toolchain_key node =
  if is_failed node then raise Error (HolbuildBuildPlan.logical_name node ^ " failed on a remote worker")
  else if is_settled node then
    ((case #kind (HolbuildBuildPlan.source_of node) of
          HolbuildSourceIndex.TheoryScript => claim_extra_outputs project node (source_extra_output_paths plan node)
        | _ => ());
     report_up_to_date_node status project keys node;
     HolbuildStatus.UpToDate)
  else
    let
      val key = HolbuildBuildPlan.key node
      val label = HolbuildBuildPlan.logical_name node
      val _ = HolbuildStatus.start_node status key label
      val outcome = build_node speculated dat_hash_cache options tc project base_context plan keys toolchain_key node
    in
      (* Its outputs are final now; a digest taken earlier may be stale. *)
      HolbuildBuildPlan.forget_output_digest plan node;
      HolbuildStatus.finish_node status key label outcome;
      outcome
    end

fun outcome_may_create_checkpoints options project node outcome =
  case outcome of
      HolbuildStatus.Built =>
        (case #kind (HolbuildBuildPlan.source_of node) of
             HolbuildSourceIndex.TheoryScript =>
               let val policy = checkpoint_policy_for_node options project node
               in checkpoint_enabled policy andalso checkpoint_saves_enabled policy end
           | _ => false)
    | _ => false

fun project_checkpoint_limit_gb project =
  Option.getOpt(HolbuildProject.checkpoint_limit_gb project, default_max_checkpoints_gb)

type checkpoint_watch = (string, Time.time option) Binarymap.dict

type checkpoint_budget_state =
  {checkpoint_dir : string,
   checkpoint_limit_gb : int,
   max_bytes : Position.int,
   index : checkpoint_index ref,
   watch : checkpoint_watch ref,
   watch_paths : string list ref,
   index_bases : (string, unit) Binarymap.dict ref,
   index_finalized : bool ref,
   refreshed : bool ref,
   mutex : Mutex.mutex}

fun checkpoint_dir_mtime path = SOME (FS.modTime path) handle OS.SysErr _ => NONE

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
    val start = Path.dir base
    fun loop current acc =
      if current = dir then current :: acc
      else if path_under_dir current dir then
        let val parent = Path.dir current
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

(* Watch the checkpoint root and the ancestor closure of indexed family bases.
   Creating a new family normally bumps one of these directories.  A family
   planted under a pre-existing family-less deep directory can be missed until
   the end-of-build full rebuild; real theory layouts create families at member
   granularity, and generated top-level/member dirs still bump a watched
   ancestor. *)
fun watch_from_families dir families =
  let
    val empty = Binarymap.mkDict String.compare
    val with_root = watch_insert_dir dir empty
    fun add_family ({base, ...} : checkpoint_family, watch) =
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
    (fn ({base, ...} : checkpoint_family, acc) => Binarymap.insert (acc, base, ()))
    (Binarymap.mkDict String.compare)
    families

fun changed_watch_dirs (watch : checkpoint_watch) =
  Binarymap.foldl
    (fn (path, previous, changed) =>
        if same_mtime (previous, checkpoint_dir_mtime path) then changed else path :: changed)
    []
    watch

(* Mid-build discovery and startup index validation use the same artifact-aware,
   size-free topology walk. *)
fun shallow_family_bases root = checkpoint_family_bases_on_disk root

fun checkpoint_budget_warnings checkpoint_limit_gb
      (eviction as {before_bytes, after_bytes, max_bytes, evicted} : checkpoint_eviction) =
  (if before_bytes > max_bytes orelse evicted > 0 then
     warn ("checkpoint budget: " ^ checkpoint_eviction_text eviction ^
           " checkpoint_limit_gb=" ^ Int.toString checkpoint_limit_gb)
   else ();
   if after_bytes > max_bytes then
     warn ("checkpoint budget still exceeds limit after eviction; check permissions or oversized live families")
   else ())

fun create_checkpoint_budget_state project =
  let
    val checkpoint_dir = project_state_dir project "checkpoints"
    val checkpoint_limit_gb = project_checkpoint_limit_gb project
    val dirty_path = checkpoint_index_dirty_path checkpoint_dir
    (* If the previous build was hard-killed mid-flight the marker is still
       present and the persisted index may under-count on-disk families; rebuild
       from disk in that case so the budget is enforced against ground truth. *)
    val index =
      if path_exists dirty_path then rebuild_checkpoint_index checkpoint_dir
      else load_or_rebuild_checkpoint_index checkpoint_dir
    (* If the dirty marker cannot be installed, discard the trusted index.  A
       crash during this build must make the next process rescan rather than
       accept state that this process could not mark as in-flight. *)
    val _ =
      (ensure_parent dirty_path; write_text dirty_path "building\n")
      handle e =>
        (warn ("could not mark checkpoint index dirty: " ^ General.exnMessage e);
         remove_file (checkpoint_index_path checkpoint_dir))
  in
    {checkpoint_dir = checkpoint_dir,
     checkpoint_limit_gb = checkpoint_limit_gb,
     max_bytes = gb_to_bytes checkpoint_limit_gb,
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
    remove_file (checkpoint_index_dirty_path (#checkpoint_dir state))
  else ()

fun warn_checkpoint_budget_error e =
  warn ("checkpoint budget maintenance failed: " ^ General.exnMessage e)

fun with_checkpoint_budget_lock (state : checkpoint_budget_state) f =
  (Mutex.lock (#mutex state); f () before Mutex.unlock (#mutex state))
  handle e => (Mutex.unlock (#mutex state); raise e)

(* Generated source trees commonly already exist before their checkpoint
   families are created.  Watching only ancestors of existing families then
   misses their mtime changes, postponing eviction until the final recovery
   scan.  Register every scheduled checkpoint base up front so such families
   are discovered after the node that creates them, without a byte scan. *)
fun register_checkpoint_budget_bases state bases =
  with_checkpoint_budget_lock state
    (fn () =>
        let
          val dir = #checkpoint_dir state
          val paths = unique_strings
                        (!(#watch_paths state) @
                         List.concat (map (family_base_ancestors dir) bases))
        in
          #watch_paths state := paths;
          #watch state := watch_with_paths paths dir (#families (!(#index state)))
        end)

fun enforce_checkpoint_index_locked (state : checkpoint_budget_state) index protected_bases =
  let
    val (evicted_index, eviction) =
      evict_from_index_excluding index (#max_bytes state) protected_bases
    val _ = checkpoint_budget_warnings (#checkpoint_limit_gb state) eviction
    val {after_bytes, max_bytes, evicted, ...} = eviction
    val final_index =
      if evicted > 0 andalso after_bytes > max_bytes then
        rebuild_checkpoint_index (#checkpoint_dir state)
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
  detail_time_phase "build.exec.checkpoint_budget"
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
  detail_time_phase "build.exec.checkpoint_budget"
    (fn () =>
        (with_checkpoint_budget_lock state
          (fn () =>
              let
                val _ = #index_finalized state := false
                val index' =
                  if rebuild then rebuild_checkpoint_index (#checkpoint_dir state)
                  else !(#index state)
                val final_index = enforce_checkpoint_index_locked state index' protected_bases
                val _ = install_checkpoint_index_locked state final_index
                val _ = write_checkpoint_index_atomically final_index
              in
                #index_finalized state := true
              end))
        handle e => warn ("could not finalize checkpoint index: " ^ General.exnMessage e))

fun mark_checkpoint_budget_refresh_needed state =
  with_checkpoint_budget_lock state (fn () => #refreshed state := true)

(* Tests can hold a refresh at its entry to make scheduler/maintenance ordering
   observable without relying on the speed of a filesystem scan. *)
fun checkpoint_budget_test_gate () =
  case OS.Process.getEnv "HOLBUILD_TEST_CHECKPOINT_BUDGET_GATE" of
      NONE => ()
    | SOME base =>
        let
          val active = base ^ ".active"
          val release = base ^ ".release"
          fun wait 0 = warn "checkpoint budget test gate timed out"
            | wait remaining =
                if path_exists release then ()
                else
                  (OS.Process.sleep (Time.fromReal 0.01);
                   wait (remaining - 1))
          val _ = write_text active "active\n"
          val _ = wait 3000
        in
          remove_file active
        end

fun refresh_checkpoint_budget_after_node state project node protected_bases =
  detail_time_phase "build.exec.checkpoint_budget"
    (fn () =>
        (let
           (* Mark this before any filesystem operation.  If discovery fails,
              finalization must rebuild rather than persist the old in-memory
              index and clear the dirty marker. *)
           val _ = mark_checkpoint_budget_refresh_needed state
           val _ = checkpoint_budget_test_gate ()
           val dir = #checkpoint_dir state
           val base = checkpoint_base project node
           val changed = changed_watch_dirs (!(#watch state))
           val known = !(#index_bases state)
           val discovered =
             List.filter
               (fn candidate =>
                   not (binarymap_in_domain (known, candidate)) orelse
                   string_member candidate protected_bases)
               (List.concat (map shallow_family_bases changed))
           val measure_bases = unique_strings (base :: discovered)
           val measurements = map (fn candidate => (candidate, collect_checkpoint_family candidate)) measure_bases
         in
           with_checkpoint_budget_lock state
             (fn () =>
                 let
                   val index' = merge_checkpoint_family_measurements (!(#index state)) measurements
                   val final_index = enforce_checkpoint_index_locked state index' protected_bases
                 in
                   install_checkpoint_index_locked state final_index
                 end)
         end)
        handle e => warn_checkpoint_budget_error e)

(* Pipelined builds (on unless HOLBUILD_PIPELINE=off), for cold theories
   (see speculable for which).  A theory's children need its
   declarations, not its proofs.  So a cold theory builds in one HOL
   process that defers its plain `Theorem ... Proof ... QED` proofs
   (deferred_source), exports, publishes that export as the theory's
   *outline*, and then proves the deferred goals on several threads and
   writes the theory data with their dependencies and oracles.  Its cold
   children start on the outline at once.  Such a build loads its
   dependencies' outlines where they aren't built yet, so it publishes
   nothing itself: it is a *speculative attempt*.  Once every theory whose
   outline it loaded has built for real and passed the *gate* (the outline
   and the real export have the same digest, theorem numbering and theorem
   data), its outputs are those a build on the real parents makes, and its
   *commit* installs them, and publishes them to the local and remote
   caches, as that build would.  A failed attempt or gate
   costs only time: the theory, or what loaded the outline, builds again
   without pipelining, and the theory's input key goes on a skip list.

   Pipelining costs CPU, so it goes where it shortens the build's longest
   chain.  Workers take ready nodes and queued attempts alike by rank: the
   longest chain of dependents below a node first, then its count of
   descendants.  A theory whose parents are all built is pipelined only if
   a child of it could start on its outline (one whose other parents are
   available or being built), and a worker is still left over once every
   ready node ranked as high has one; otherwise it builds plain.

   A cold theory whose parents are each available or being built, some of
   them not yet outlined, may start its attempt ahead of those late
   parents (load_ahead_locally): its child loads everything else while
   they run, and the late parents' outlines or outputs once they come.  At
   most min(6, jobs div 3) such attempts wait for parents at once, and one
   starts only while another worker is idle; none for a theory that would
   cut off on its dependencies' outputs on disk.  One whose late parent stops
   coming (its build was dropped, or will build plain again) or whose load
   differs from what the parents' manifests name is abandoned: it is
   considered again as if it had never started, and starts no further
   attempt ahead of its parents in this build. *)

fun pipeline_trace line = cache_trace ("pipeline: " ^ line)

fun pipeline_switched_on () = OS.Process.getEnv "HOLBUILD_PIPELINE" <> SOME "off"

fun pipeline_enabled (options : build_options) =
  pipeline_switched_on () andalso
  not (#restore_only options) andalso not (#trknl options) andalso not (#trace_steps options) andalso
  not (#repl_on_failure options)

(* Whether NODE's options let it build pipelined, locally or on remote
   workers: a pipelined build saves no checkpoints and writes no proof
   trace, and runs proof steps only through the proof IR, so a theory that
   needs more builds plain.  Of the theories that save checkpoints by
   default, only those the build doesn't name as targets are pipelined,
   and none with --all-checkpoints.  A check-only theory builds plain: its
   outline would be an output. *)
fun pipelinable (options : build_options) project plan node =
  let val policy = checkpoint_policy_for_node options project node
  in
    (not (theorem_checkpoints_enabled policy) orelse
     not (#all_checkpoints options orelse force_target_node (#force_targets options) node)) andalso
    (not (proof_steps_enabled policy) orelse proof_ir_enabled policy) andalso
    not (trace_steps policy) andalso
    not (repl_on_failure policy) andalso not (trknl_enabled policy) andalso not (checks_only policy) andalso
    null (source_extra_output_declarations plan node) andalso not (always_reexecute node)
  end

(* Deferred proofs run in the context their goal was stated in, which needs
   the context-taking tactics of TC's HOL. *)
fun has_context_tactics (tc : HolbuildToolchain.t) =
  String.isSubstring "val TAC_PROOF_in" (read_text (Path.concat(#holdir tc, "src/1/Tactical.sig")))
  handle IO.Io _ => false

fun outline_skip_path root = Path.concat(root, ".holbuild/plan/outline-skip")

fun read_outline_skips root =
  String.tokens Char.isSpace (read_text (outline_skip_path root))
  handle IO.Io _ => []

fun add_outline_skip root input_key =
  let
    val path = outline_skip_path root
    val _ = ensure_parent path
    val out = TextIO.openAppend path
  in
    TextIO.output (out, input_key ^ "\n") before TextIO.closeOut out
    handle e => (TextIO.closeOut out; raise e)
  end

(* An outline that builds under BASE puts each file where the build plan
   puts it under the action root ROOT. *)
fun outline_path root base path = Path.concat(base, root_relative root path)

(* The inverse of outline_path for any outline of the run in RUN_DIR. *)
fun unoutline_path root run_dir path =
  let val prefix = run_dir ^ "/"
  in
    if not (String.isPrefix prefix path) then path
    else
      case String.fields (fn c => c = #"/") (String.extract (path, size prefix, NONE)) of
          _ :: rest => Path.concat(root, String.concatWith "/" rest)
        | [] => path
  end

(* The theory script SOURCE_TEXT, with BOUNDARIES its theorem spans, for a
   pipelined build: each proof proof_deferrals defers (given GROUPS) goes
   to HolbuildDeferred (sml/deferred_proofs_runtime.sml), which accepts its
   goal at once and proves it after the theory is exported.  A proof that
   mentions `cheat` stays, so its oracle is there when the theory decides
   whether to publish its outline (HolbuildDeferred.publish_outline).  A
   theorem that suspends goals for `Resume` blocks defers with them as one
   group (HolbuildDeferred.defer_group), its outline suspending a dummy
   goal per label, so the script's `Resume` and `Finalise` still run, on
   those dummies; when it can't, it stays in place, and so does any other
   proof that names `suspend`, so the goals it suspends are there for the
   `Resume` blocks that prove them and its `Finalise` saves the theorem
   where the real build does.  HolbuildDeferred fails any other deferred
   proof that suspends.  A `Resume` block that names `smlname` stays too
   (deferrable_proof). *)
fun deferred_source groups source_text (boundaries : HolbuildTheoryCheckpoints.boundary list) =
  let
    val deferral =
      proof_deferrals groups source_text
        (map (fn {kind, name, theorem_start, tactic_start, tactic_text, ...} =>
                 {kind = kind, name = name, theorem_start = theorem_start, tactic_start = tactic_start,
                  tactic_text = tactic_text, ok = true})
             boundaries)
    fun str s = HolbuildToolchain.sml_string s
    fun splice [] _ pos acc = String.concat (rev (String.extract (source_text, pos, NONE) :: acc))
      | splice ({name, theorem_start, tactic_start, tactic_end, ...} :: rest) k pos acc =
          if tactic_start < pos orelse tactic_end < tactic_start then
            raise Error "theorem spans out of order"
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

(* Theory data as HOLsexp prints it: symbols, strings (as written, escapes
   included), integers, and lists, dotted or not, as Cons cells ending in
   the symbol nil. *)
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

(* What the gate compares beyond the digest, from theory data DATA: each
   exported theorem's name and save index, and each theorem in the loadable
   data's (theory, save index, saved name, anonymous index), in order. *)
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

fun lines_of text = String.tokens (fn c => c = #"\n") text

(* The gate's comparison of a theory's real export REAL with its outline
   OUTLINE, each its files and its .uo's lines as loaded: NONE when they
   agree, else what differs. *)
fun export_mismatch (real : {sig_path : string, sml_path : string, data_path : string, uo_lines : unit -> string list})
                    (outline : {sig_path : string, sml_path : string, data_path : string, uo_lines : unit -> string list}) =
  let val digest = theory_sml_hash_literal (read_text (#sml_path real))
  in
    if not (Option.isSome digest) orelse digest <> theory_sml_hash_literal (read_text (#sml_path outline)) then
      SOME "digest differs"
    else if read_text (#sig_path real) <> read_text (#sig_path outline) then SOME "signature differs"
    else if #uo_lines real () <> #uo_lines outline () then SOME "load manifest differs"
    else if theory_numbering (parse_sexp (read_text (#data_path real))) <>
            theory_numbering (parse_sexp (read_text (#data_path outline))) then
      SOME "theorem numbering differs"
    else NONE
  end
  handle BadTheoryData => SOME "theory data unreadable"
       | IO.Io {name, ...} => SOME ("cannot read " ^ name)

(* The gate: whether the outline of theory NODE under BASE exports what
   its real build in the action root ROOT does, as its children see it.
   NONE when it does, else what differs. *)
fun outline_mismatch root run_dir base node =
  let
    val {sig_path, sml_path, data_path, theory_uo, ...} = theory_outputs node
    fun outlined path = outline_path root base path
  in
    export_mismatch {sig_path = sig_path, sml_path = sml_path, data_path = data_path,
                     uo_lines = fn () => lines_of (read_text theory_uo)}
      {sig_path = outlined sig_path, sml_path = outlined sml_path, data_path = outlined data_path,
       uo_lines = fn () => map (unoutline_path root run_dir) (lines_of (read_text (outlined theory_uo)))}
  end

(* Whether a theory would build from source: outlining one that a cache or
   an earlier build provides wastes a run. *)
fun builds_from_source (options : build_options) project keys node =
  let val input_key = HolbuildBuildPlan.input_key_for keys node
  in
    force_node options project node orelse
    (not (built_here_for project node input_key) andalso
     not (#use_cache options andalso cache_enabled node andalso
          let val usable = node_cache_usable options project node
          in
            (* A weak local entry no replica could replace leaves the theory
               to build. *)
            case ensure_local_cache_entry_using usable (cache_root ()) input_key of
                SOME text => usable text
              | NONE => false
          end))
  end

(* VIEW maps the load stem of each project library or theory a speculative
   run loads from an outline to that outline's. *)
fun view_stem view stem = getOpt (view stem, stem)

fun outline_view root (outlined : (HolbuildBuildPlan.node * string) list) =
  let
    (* A signature shares its library's load stem, and the library's
       outline has both manifests. *)
    fun is_signature (node, _) = #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.Sig
    val (signatures, others) = List.partition is_signature outlined
    val table =
      map (fn (node, base) => (load_stem node, outline_path root base (load_stem node)))
          (others @ signatures)
  in
    fn stem => Option.map #2 (List.find (fn (s, _) => s = stem) table)
  end

fun ahead_runtime_path () = Path.concat (HolbuildRuntimePaths.runtime_root (), "sml/ahead_load_runtime.sml")

(* The ML modules a script adds by a literal add_ML_dependency call; others
   it may add are seen only once it has run. *)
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
    unique_strings (scan (Substring.full text) [])
  end

(* The parent theories a .dat records, read from its header only. *)
fun dat_parent_names path =
  map #1 (Binarymap.listItems (parse_dat_parent_hashes (read_dat_header path)))

(* The manifest lines a late parent's entry will have, predicted from its
   loads before it is built: the theories its preload loads that no other of
   them has as an ancestor, and the ML modules its script adds literally,
   ordered as restore_spec_theory orders them.  The walk follows the loader
   from BASE, the modules the child had loaded at its start, through the
   manifests on disk (the action root's, the toolchain's and the parent's
   libraries', LIB_MANIFESTS: those not on disk yet, each its path and
   lines), as the child's working directory CWD and load path find
   them.  PARENTS memoizes each theory's recorded parents across calls; it
   gets the parent's own predicted ones, for a later late parent whose walk
   finds this one's stand-in, which has no .dat. *)
fun predicted_theory_loads {root, cwd, holdir, base = {loaded, path}, resolve, parents_memo,
                            parent : {logical : string, loads : theory_load list,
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
          let val file = Path.mkAbsolute {path = module ^ ext, relativeTo = Path.mkAbsolute {path = dir, relativeTo = cwd}}
          in List.find file_exists [file, hfs_remapped_path file] end
        fun first [] = NONE
          | first (dir :: dirs) = case at dir of SOME file => SOME file | NONE => first dirs
      in
        if Path.isAbsolute module then at "." else first ("." :: path)
      end
    fun manifest module ext =
      case List.find (fn (file, _) => file = module ^ ext) lib_manifests of
          SOME (_, lines) => lines
        | NONE =>
            case find module ext of
                SOME file => String.tokens (fn c => c = #"\n") (read_text file)
              | NONE => raise Error ("no load manifest " ^ module ^ ext)
    fun is_file entry = has_suffix ".sml" entry orelse has_suffix ".sig" entry
    val base = Binaryset.addList (Binaryset.empty String.compare, loaded)
    val visited = ref (Binarymap.mkDict String.compare)
    fun visit entry =
      if is_file entry then ()
      else
        let
          val module = subst entry
          val name = Path.file module
        in
          if Binaryset.member (base, name) orelse Option.isSome (Binarymap.peek (!visited, name)) then ()
          else (visited := Binarymap.insert (!visited, name, module);
                List.app visit (manifest module ".ui" @ manifest module ".uo"))
        end
    fun load_arg (LoadTheory name) = name
      | load_arg (LoadLibrary name) = name
      | load_arg (LoadObject stem) = in_root root stem
    val _ = List.app (visit o load_arg) (#loads parent)
    fun parents name =
      case Binarymap.peek (!parents_memo, name) of
          SOME known => known
        | NONE =>
            let
              val module = Option.getOpt (Binarymap.peek (!visited, name), name)
              val found =
                if not (has_suffix "Theory" name) then []
                else
                  case find module ".uo" of
                      NONE => []
                    | SOME uo =>
                        let val dat = Path.base (FS.realPath uo) ^ ".dat"
                        in if file_exists dat then map (fn p => p ^ "Theory") (dat_parent_names dat) else [] end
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
      List.filter (fn name => has_suffix "Theory" name andalso not (null (parents name)))
                  (loaded @ map #1 (Binarymap.listItems (!visited)))
    val inherited =
      List.foldl (fn (name, set) => Binaryset.union (set, ancestors name)) (Binaryset.empty String.compare) theories
    val fringe = List.filter (fn name => not (Binaryset.member (inherited, name))) theories
    val _ = parents_memo := Binarymap.insert (!parents_memo, #logical parent, fringe)
  in
    generated_theory_loads resolve
      {parents = map (drop_suffix "Theory") fringe, mldeps = literal_ml_dependencies source_text}
  end

(* The child's report of what its base context loaded and where it looks. *)
fun read_base_report path =
  let
    val lines = String.tokens (fn c => c = #"\n") (read_text path)
    fun field prefix = List.mapPartial (fn line => if String.isPrefix prefix line then SOME (String.extract (line, size prefix, NONE)) else NONE) lines
  in
    {loaded = field "loaded ", path = field "path "}
  end

(* The file the child evaluates first: the runtime, the recording loader and
   LOAD_LINES under it, which pass through the stand-ins, and a last step
   that waits for exec-action to write the files the child evaluates next. *)
(* Writes the stand-in for late parent NAME at load stem STEM: its .uo
   loads PREDICTED, its predicted manifest, between the runtime's enter and
   wait steps, which keep their files in DIR. *)
fun write_stand_in {dir, name, stem, predicted} =
  let
    fun marker file = Path.concat (dir, file)
    val enter = marker (name ^ "-enter.sml")
    val wait = marker (name ^ "-wait.sml")
  in
    write_text enter ("val _ = HolbuildAheadLoad.enter " ^ HolbuildToolchain.sml_string name ^ ";\n");
    write_text wait
      ("val _ = HolbuildAheadLoad.wait {parent = " ^ HolbuildToolchain.sml_string name ^
       ", ui = " ^ HolbuildToolchain.sml_string (marker (name ^ ".ui")) ^
       ", uo = " ^ HolbuildToolchain.sml_string (marker (name ^ ".uo")) ^ "};\n");
    ensure_dir (Path.dir (hfs_remapped_path stem));
    write_object_manifest (stem ^ ".ui") [];
    write_object_manifest (stem ^ ".uo") (enter :: predicted @ [wait])
  end

fun write_ahead_preload {load_lines, dir, share, path} =
  let
    val no_loader = HolbuildToolchain.sml_string "this toolchain's HOL has no Meta.loadPlan"
    val lines =
      runtime_line () ::
      "val _ = if (case #lookupStruct PolyML.globalNameSpace \"Meta\" of NONE => false | SOME meta => " ^
        "Option.isSome (#lookupVal (PolyML.NameSpace.Structures.contents meta) \"loadPlan\")) then () " ^
        "else (HolbuildRuntime.write_text " ^ HolbuildToolchain.sml_string (Path.concat (dir, "abandoned")) ^
        " " ^ no_loader ^ "; OS.Process.exit OS.Process.failure);" ::
      "HolbuildRuntime.use " ^ HolbuildToolchain.sml_string (ahead_runtime_path ()) ^ ";" ::
      if_structure_has "Meta" ["moduleSourceLoader"]
        ("val _ = let val loader = !Meta.moduleSourceLoader in " ^
         "Meta.moduleSourceLoader := (fn use => fn file => (HolbuildAheadLoad.record file; loader use file)); " ^
         "HolbuildAheadLoad.loader := HolbuildRuntime.load; " ^
         "HolbuildAheadLoad.restore := (fn () => Meta.moduleSourceLoader := loader) end;") ::
      (* HOL put every directory of the project on the load path, the
         thousands under holbuild's checkpoints and logs too; none holds a
         module, and predicting a load manifest searches the path. *)
      "val _ = Meta.loadPath := List.filter (fn dir => not (String.isSubstring \"/.holbuild/checkpoints/\" (dir ^ \"/\") " ^
        "orelse String.isSubstring \"/.holbuild/logs/\" (dir ^ \"/\"))) (!Meta.loadPath);" ::
      "val _ = HolbuildAheadLoad.start " ^ HolbuildToolchain.sml_string dir ^ " " ^ Bool.toString share ^ " " ^
        Bool.toString module_heaps_read ^ ";" ::
      "structure HolbuildAheadPlainRuntime = HolbuildRuntime;" ::
      "structure HolbuildRuntime = struct open HolbuildRuntime val load = HolbuildAheadLoad.load end;" ::
      (load_lines @
       ["val _ = HolbuildAheadLoad.finish ();",
        (* The plain preload saves the heap later actions resume from. *)
        "structure HolbuildRuntime = HolbuildAheadPlainRuntime;"])
  in
    write_text path (String.concatWith "\n" lines ^ "\n")
  end

(* The theory action of a speculative run of NODE: staged under its own
   KEY, loading its dependencies through VIEW. *)
fun speculative_action root plan keys toolchain_key view key node : theory_action =
  let
    val action = theory_action root plan keys toolchain_key
                   (dependency_input_context_key toolchain_key plan keys node) node
    fun load (LoadObject stem) = LoadObject (view_stem view (in_root root stem))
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
fun speculative_policy (CheckpointPolicy {proof_steps, new_ir, tactic_timeout, heavy_tactic_timeout, promote_preload, checkpoint_saves, ...}) =
  CheckpointPolicy {checkpoint = false, theorem_checkpoints = false, checkpoint_saves = checkpoint_saves, checkpoint_target = false,
                    checkpoint_seconds = default_checkpoint_seconds, proof_steps = proof_steps,
                    new_ir = new_ir, tactic_timeout = tactic_timeout,
                    heavy_tactic_timeout = heavy_tactic_timeout,
                    trace_steps = false, repl_on_failure = false, trknl = false,
                    promote_preload = promote_preload, check_only = false}

(* An exec-action's checkpoint tree starts empty and is emptied after it,
   so a checkpoint nothing shares would only cost the child time: under
   --share-deps-heap it saves the deps heap alone (SAVE_HEAP), and without
   sharing nothing.  Proof steps and their timeouts stay as the spec says. *)
fun unshared_checkpoints_policy save_heap (CheckpointPolicy {checkpoint, checkpoint_saves, checkpoint_target, checkpoint_seconds, proof_steps, new_ir, tactic_timeout, heavy_tactic_timeout, trace_steps, repl_on_failure, trknl, promote_preload, check_only, ...}) =
  CheckpointPolicy {checkpoint = checkpoint andalso save_heap, theorem_checkpoints = false, checkpoint_saves = checkpoint_saves, checkpoint_target = checkpoint_target,
                    checkpoint_seconds = checkpoint_seconds, proof_steps = proof_steps,
                    new_ir = new_ir, tactic_timeout = tactic_timeout,
                    heavy_tactic_timeout = heavy_tactic_timeout,
                    trace_steps = trace_steps, repl_on_failure = repl_on_failure, trknl = trknl,
                    promote_preload = promote_preload, check_only = check_only}

fun signature_companion plan node =
  List.find
    (fn candidate => same_package_logical candidate node andalso
                     #kind (HolbuildBuildPlan.source_of candidate) = HolbuildSourceIndex.Sig)
    (HolbuildBuildPlan.lookup plan (HolbuildBuildPlan.logical_name node))

(* Builds the outline of library or signature NODE under BASE: its load
   manifests, its dependencies loaded through VIEW.  A theory's outline
   comes from its pipelined build (install_theory_outline). *)
fun build_outline project plan view base node =
  let
    val place = outline_path (project_artifact_root project) base
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.Sig => write_sml_like_manifest plan node ".ui" place (view_stem view)
      | HolbuildSourceIndex.Sml =>
          (write_sml_like_manifest plan node ".uo" place (view_stem view);
           case signature_companion plan node of
               NONE => write_object_manifest (place (one_with_suffix ".ui" (#objects (source_artifacts node)))) []
             | SOME companion =>
                 let val ui = one_with_suffix ".ui" (#objects (source_artifacts companion))
                     val from = view_stem view (drop_suffix ".ui" ui) ^ ".ui"
                 in write_object_manifest (place ui) (lines_of (read_text from)) end)
      | HolbuildSourceIndex.TheoryScript =>
          raise Error ("internal error: theory " ^ logical_name node ^ " outlined on its own")
  end

(* Installs the outline of theory NODE, which its pipelined build in STAGE
   published, under BASE, its dependencies loaded through VIEW. *)
fun install_theory_outline root plan view stage base node =
  let
    val place = outline_path root base
    val logical = logical_name node
    val published = stage_outline_dir stage
    val {sig_path, sml_path, data_path, theory_ui, theory_uo, ...} = theory_outputs node
    fun install ext path =
      (ensure_parent (place path);
       copy_binary (Path.concat(published, logical ^ ext)) (place path);
       link_or_copy_file (place path) (hfs_remapped_path (place path)))
    val metadata =
      read_generated_load_metadata
        {parents_report = Path.concat(stage, "holbuild-theory-parents.txt"),
         mldeps_report = Path.concat(stage, "holbuild-theory-mldeps.txt")}
  in
    install ".dat" data_path;
    install ".sig" sig_path;
    copy_rewriting_path {src = Path.concat(published, logical ^ ".sml"), dst = place sml_path,
                         replacements = stage_dat_replacements stage logical (place data_path)};
    link_or_copy_file (place sml_path) (hfs_remapped_path (place sml_path));
    write_object_manifest (place theory_ui) [place sig_path];
    write_object_manifest (place theory_uo)
      (map (view_stem view) (generated_theory_loads (plan_load_stem plan) metadata) @ [place sml_path])
  end

(* Runs F, calling ON_OUTLINE once the pipelined theory child in STAGE
   has published its outline, if it does: from a thread that watches for
   it while F runs, or after F if that thread didn't see it. *)
fun with_outline_watch stage on_outline f =
  let
    val ready = Path.concat(stage_outline_dir stage, "ready")
    val mutex = Mutex.mutex ()
    val finished = ref false
    val seen = ref false
    fun locked g = (Mutex.lock mutex; g () before Mutex.unlock mutex)
    fun published () = FS.access (ready, []) handle OS.SysErr _ => false
    fun claim () = locked (fn () => if !seen then false else (seen := true; true))
    fun watch () =
      if locked (fn () => !finished) then ()
      else if published () then (if claim () then on_outline () else ())
      else (OS.Process.sleep (Time.fromMilliseconds 30); watch ())
    val watcher = Thread.fork (watch, [])
    fun stop () =
      (locked (fn () => finished := true);
       while Thread.isActive watcher do OS.Process.sleep (Time.fromMilliseconds 10))
    val result = f () handle e => (stop (); raise e)
  in
    stop ();
    if published () andalso claim () then on_outline () else ();
    result
  end

exception AheadAbandoned of string

end
end

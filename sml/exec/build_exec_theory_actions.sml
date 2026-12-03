structure HolbuildBuildExecTheoryActions =
struct
local
  open HolbuildBuildExecBase
       HolbuildBuildExecCheckpointStorage
       HolbuildBuildExecTheoryCache
       HolbuildBuildExecProofSetup
in
(* The directory `node`'s script runs from in its action's stage, and the
   extra inputs the action stages, each with its stage path and its file. *)
fun theory_inputs plan node =
  let
    val package_root = #package_root (HolbuildBuildPlan.source_of node)
    (* Where the script is in its package: a script a dependency generates is
       read from the extra-output root, but runs where the package has it. *)
    val relative = HolbuildBuildPlan.relative_path node
    val script_dir =
      if String.isPrefix (normalize_path package_root ^ "/") (normalize_path (source_file node)) orelse
         Path.isAbsolute relative orelse String.isPrefix ".." relative
      then Path.dir (source_file node)
      else Path.dir (Path.concat(package_root, relative))
    val script_rel_dir =
      Path.mkRelative {path = normalize_path script_dir, relativeTo = normalize_path package_root}
    (* The stage mirrors the package layout, and the script runs from its own
       directory in it, so inputs it reaches through ../ stay in the stage. *)
    val stage_script_dir = if String.isPrefix ".." script_rel_dir then "" else script_rel_dir
    fun staged base (rel, abs) =
      {path = if Path.isAbsolute rel then rel
              else normalize_path (if base = "" then rel else Path.concat(base, rel)),
       from = abs}
    (* Manifest inputs are relative to the package root, source ones to the
       script's directory. *)
    fun stage_inputs (decl as (label, _, _)) =
      map (staged (if label = "extra_dep" then "" else stage_script_dir)) (expand_input plan node decl)
    val decls = HolbuildBuildPlan.extra_input_decls plan node
    val manifest_inputs = List.concat (map stage_inputs (List.filter (fn (label, _, _) => label = "extra_dep") decls))
    val source_inputs = List.concat (map stage_inputs (List.filter (fn (label, _, _) => label <> "extra_dep") decls))
  in
    {script_dir = stage_script_dir, inputs = source_inputs @ manifest_inputs}
  end

(* The theory action that builds `node` in action root `root`. *)
fun theory_action root plan keys toolchain_key deps_key node : theory_action =
  let
    val {script_dir = stage_script_dir, inputs} = theory_inputs plan node
    val {sig_path, sml_path, data_path, ...} = theory_outputs node
  in
    {input_key = HolbuildBuildPlan.input_key_for keys node,
     deps_key = deps_key,
     inputs_key = HolbuildBuildPlan.extra_inputs_key plan node,
     package = package node,
     logical = logical_name node,
     relative_path = HolbuildBuildPlan.relative_path node,
     source_file = source_file node,
     source_name = HolbuildBuildPlan.source_name plan node,
     script_dir = stage_script_dir,
     inputs = inputs,
     loads = preload_loads root plan node,
     outputs = {sig_path = root_relative root sig_path,
                sml_path = root_relative root sml_path,
                data_path = root_relative root data_path},
     extra_outputs = source_extra_output_declarations plan node}
  end

fun action_stage root (action : theory_action) =
  let val stage_root = stage_root_at root (#input_key action)
  in
    if #script_dir action = "" then stage_root
    else normalize_path (Path.concat(stage_root, #script_dir action))
  end

fun action_checkpoint_base checkpoint_root (action : theory_action) =
  checkpoint_base_in checkpoint_root (#package action) (#relative_path action)

fun action_outputs root ({outputs = {sig_path, sml_path, data_path}, ...} : theory_action) =
  {sig_path = in_root root sig_path, sml_path = in_root root sml_path,
   data_path = in_root root data_path}

fun store_path store heap sha = Path.concat(Path.concat(store, heap), sha)

(* A name no process, in this container or another, also picks. *)
fun store_temp path =
  HolbuildTempPath.near path ("." ^ LargeInt.toString (Time.toNanoseconds (Time.now ())) ^ ".tmp")

fun touch_dir dir = Posix.FileSys.utime (dir, NONE) handle OS.SysErr _ => ()

(* Only Poly/ML states are linked: the run writes a failed prefix's .meta and
   .prefix in place. *)
fun share_file save src dst = if save then link_or_copy_file src dst else copy_binary src dst

fun store_add store heap {sha, src, save} =
  let
    val _ = lease_store_family store heap
    val dst = store_path store heap sha
  in
    if file_exists dst then ()
    else
      let val tmp = store_temp dst
      in
        (ensure_parent tmp; share_file save src tmp; FS.rename {old = tmp, new = dst})
        handle e => (remove_file tmp; raise e)
      end
  end

val noted_store_mount = ref false

(* A Poly/ML state from the store, hard-linked; across file systems, where a
   store on its own mount puts it, symbolically linked, which is safe while
   this process leases the state's family. *)
fun place_state stored dst =
  (remove_file dst;
   Posix.FileSys.link {old = stored, new = dst}
   handle OS.SysErr (_, err) =>
     if err <> SOME Posix.Error.xdev then copy_binary stored dst
     else
       (if !noted_store_mount then ()
        else (noted_store_mount := true;
              HolbuildStatus.message_stderr
                "holbuild: the checkpoint store is on another file system; linking its states symbolically\n");
        Posix.FileSys.symlink {old = Path.mkAbsolute {path = stored, relativeTo = FS.getDir ()}, new = dst}))

fun saved_parent path = PolyML.SaveState.showParent path handle _ => NONE

(* The theory modules a deps heap saved with saveChildWithModules loads
   (save_deps_checkpoint), by path; none where holbuild can't read them. *)
(* A module file a shared heap may list: not one of a store's control
   files (module_store_unsupported, module_store_base_theories). *)
fun heap_module_name file = plain_file_name file andalso String.isSuffix ".pmo" file

(* Whether PATH is a regular module file directly in STORE. *)
fun store_module_file store path =
  Path.dir path = store andalso heap_module_name (Path.file path) andalso
  (Posix.FileSys.ST.isReg (Posix.FileSys.lstat path) handle OS.SysErr _ => false)

(* Each module with the id the heap requires of it. *)
fun saved_module_ids path =
  case show_module_dependencies of
      NONE => []
    | SOME show => show path

fun saved_modules path = map #2 (saved_module_ids path)

fun module_file_id path =
  HolbuildModuleVerification.read_id path handle IO.Io _ => NONE

fun module_file_has_id (id, path) =
  case module_file_id path of
      SOME found => found = id
    | NONE => file_exists path

(* The local heap store checks for missing modules and module ids. The
   shared store also has a digest for each module in its heap manifest. *)
fun missing_saved_modules path =
  map #2 (List.filter (not o module_file_has_id) (saved_module_ids path))
  handle e => (warn ("could not list the theory modules of " ^ path ^ ": " ^ General.exnMessage e); [])

(* Whether a run may start from a context or failed-prefix checkpoint.  Saved
   ML state does not include files written by the script, so a theory with
   declared outputs replays the whole script to recreate them in the fresh
   stage; a traced run replays it too. *)
fun resumes_from_checkpoints policy (action : theory_action) =
  null (#extra_outputs action) andalso not (trace_steps policy)

(* What the last theory script written resumes from, as result phases: a
   count of 1 for its kind (failed prefix, theorem or definition context,
   deps heap; none for a fresh preload), the failed prefix's step count,
   the resume point's source offset and, for a failed prefix, a bound on
   the first source byte the edit changed. *)
val resume_steps = ref ([] : (string * LargeInt.int) list)

(* resbyten: the source offset of the first byte where the theorem's tactic
   differs from the prefix the failed-prefix checkpoint at PATH ran (its
   .prefix), or of the prefix's end when the tactic still starts with it,
   so no byte before it changed.  Nothing without a readable .prefix. *)
fun first_changed_byte path (checkpoint : HolbuildTheoryCheckpoints.checkpoint) =
  let
    val ran = read_text (path ^ ".prefix")
    val now = #tactic_text checkpoint
    fun same i = i < size ran andalso i < size now andalso String.sub (ran, i) = String.sub (now, i)
    fun differ i = if same i then differ (i + 1) else i
  in
    [("resbyten", LargeInt.fromInt (#tactic_start checkpoint + differ 0))]
  end
  handle IO.Io _ => []

(* Checkpoints dropped because loading or resuming them failed in the
   child, since the build started: exec-action's rstdropn. *)
val dropped_checkpoints = ref 0

(* Shared checkpoint entries this exec-action published, since the build
   started: a failed action's pubckptn, as it publishes before its result. *)
val published_checkpoints = ref 0

(* What this exec-action's publish did with the host's failed-prefix record
   (record_prefix), reported for a failed action as pubrecwhy: 1 recorded
   the prefix the cache took, 2 recorded the prefix restored unchanged, 3
   removed it as the run passed, 4 removed it as the newest checkpoint is
   no failed prefix, 5 removed it as the cache took no prefix and none was
   restored unchanged, 6 could not write it, 7 recorded the prefix staged
   for an upload after the result, 8 left the record of a run that started
   after this one.  0: no record was considered. *)
val published_record = ref 0

(* When this exec-action started, which every host record it writes says
   (run=): a record written by a run that started later stays. *)
val run_started = ref Time.zeroTime
fun run_stamp t = StringCvt.padLeft #"0" 24 (LargeInt.toString (Time.toNanoseconds t))
fun later_run text =
  List.exists
    (fn line => case KV.value "run" line of
         SOME run => run > run_stamp (!run_started)
       | NONE => false)
    (KV.lines text)

(* The blobs a restore took from this host's record (try_record): another
   action's upload of them may have failed, so they count as in the remote
   cache only once a read or a put there says so. *)
val record_blobs = ref ([] : string list)

(* The attempt that record named, if any (a check that answered before its
   upload), whose upload may have been skipped or cut short: the files it
   restored are then published again unless the cache's entry holds them,
   and a record rewritten for them without an upload still names it. *)
val record_attempt = ref (NONE : string option)

val pending_checkpoint_published = ref false

(* Entries this exec-action's publish of shared checkpoints read from the
   remote cache, since the build started: a failed action's pubgetn, as it
   publishes before its result.  A passing action publishes after it, off
   the client's path, so its record has none. *)
val publish_remote_reads = ref 0
val publish_remote_reads_mutex = Mutex.mutex ()

(* How often the child, since the build started, failed to load the deps
   heap for a theory module it loads that is missing or has another id:
   exec-action's rstmodrejn. *)
val rejected_heap_modules = ref 0

(* Whether the child, since the action started, gave up the deps heap
   after failing to load it or a module it loads: the retry doesn't run
   on it. *)
val discarded_deps_heap = ref false

fun ensure_theorem_checkpoint_parents (checkpoints : HolbuildTheoryCheckpoints.checkpoint list) =
  List.app (fn {in_local, context_path, failed_prefix_path, ...} =>
    if in_local then () else (ensure_parent context_path; ensure_parent failed_prefix_path))
    checkpoints

fun write_theory_script capture defer_proofs policy root checkpoint_root base_context (action : theory_action) source_text checkpoints declaration_checkpoints terminations script_start preload timeout_marker =
  let
    val _ = resume_steps := []
    val source_name = #source_name action
    val logical = #logical action
    val generated_script = Path.concat (Path.dir script_start, generated_script_file)
    val load_lines = map (theory_load_line root) (#loads action)
  in
  if not (checkpoint_enabled policy) then
    ((if promotes_preload policy then write_promoting_preload else write_plain_preload) load_lines preload;
     write_text generated_script (instrumented_source defer_proofs policy false (SOME timeout_marker) source_name source_text 0 checkpoints [] terminations);
     {context = base_context, files = [preload, script_start], failure_checkpoints = [], failed_prefix_context = NONE})
  else
    let
      val base = action_checkpoint_base checkpoint_root action
      val deps_key = #deps_key action
      val deps_loaded = deps_loaded_path base deps_key
      val deps_ok = deps_checkpoint_ok_text deps_key
      fun ensure_source_checkpoint_parents () =
        if not (theorem_saves_enabled policy) then ()
        else
          (ensure_theorem_checkpoint_parents checkpoints;
           List.app (fn {context_path, ...} => ensure_parent context_path) declaration_checkpoints)
      fun run_from_deps_checkpoint () =
        (ensure_source_checkpoint_parents ();
         write_text generated_script (instrumented_source NONE policy false (SOME timeout_marker) source_name source_text 0 checkpoints declaration_checkpoints terminations);
         deps_loaded_resume_message logical;
         resume_steps := [("resdepsn", 1)];
         {context = HolState deps_loaded, files = [script_start], failure_checkpoints = [deps_loaded], failed_prefix_context = NONE})
      (* A theory that isn't a target saves no deps heap: its failed
         prefix, if any, is then a child of the base state. *)
      fun run_from_fresh_preload () =
        ((if checkpoint_saves_enabled policy then remove_deps_checkpoint_descendants base deps_key else ());
         ensure_source_checkpoint_parents ();
         if saves_progress policy then write_preload capture load_lines deps_loaded deps_ok preload
         else write_plain_preload load_lines preload;
         write_text generated_script (instrumented_source NONE policy (not (saves_progress policy)) (SOME timeout_marker) source_name source_text 0 checkpoints declaration_checkpoints terminations);
         {context = base_context, files = [preload, script_start], failure_checkpoints = [], failed_prefix_context = NONE})
      fun run_from_failed_prefix {checkpoint, step_count} =
        let
          val path = #failed_prefix_path checkpoint
          val _ = ensure_source_checkpoint_parents ()
          val contexts = deps_checkpoint_exists deps_loaded deps_key
          val _ = write_text generated_script (failed_prefix_resume_source policy contexts timeout_marker source_name source_text checkpoints declaration_checkpoints terminations checkpoint)
          val _ = failed_prefix_resume_message logical checkpoint step_count
          val _ = resume_steps := [("resfpn", 1), ("resstepn", LargeInt.fromInt step_count),
                                   ("resboundary", LargeInt.fromInt (#boundary checkpoint))] @
                                  first_changed_byte path checkpoint
        in
          {context = HolState path, files = [script_start], failure_checkpoints = [path, deps_loaded], failed_prefix_context = SOME (path, step_count)}
        end
      fun run_from_replay {boundary, path, safe_name, kind, failure_checkpoints} =
        let
          val _ = ensure_source_checkpoint_parents ()
          val _ = write_text generated_script (instrumented_source NONE policy false (SOME timeout_marker) source_name source_text boundary checkpoints declaration_checkpoints terminations)
          val _ = source_context_resume_message logical (#source_file action) source_text kind safe_name boundary
          val _ = resume_steps := [("resctxn", 1), ("resboundary", LargeInt.fromInt boundary)]
        in
          {context = HolState path, files = [script_start], failure_checkpoints = failure_checkpoints @ [deps_loaded], failed_prefix_context = NONE}
        end
      fun failed_prefix_at_least_as_late failed NONE = true
        | failed_prefix_at_least_as_late failed (SOME replay) =
            #boundary (#checkpoint failed) >= #boundary replay
      val resumes = resumes_from_checkpoints policy action
      val failed_prefix =
        if resumes andalso proof_steps_enabled policy then
          best_failed_prefix_checkpoint (tactic_timeout policy) checkpoints
        else NONE
      val replay = if resumes then replay_candidate policy base checkpoints declaration_checkpoints else NONE
    in
      case failed_prefix of
          SOME failed =>
            if failed_prefix_at_least_as_late failed replay then run_from_failed_prefix failed
            else (case replay of SOME replay' => run_from_replay replay' | NONE => run_from_failed_prefix failed)
        | NONE =>
            case replay of
                SOME replay' => run_from_replay replay'
              | NONE =>
                  if deps_checkpoint_exists deps_loaded deps_key then run_from_deps_checkpoint ()
                  else run_from_fresh_preload ()
    end
  end

(* The diagnostic of a theory script that failed, from its build's output:
   where in the script it failed, the goal state, and what HOL said.
   BOUNDARIES are where the script's theorems are. *)
fun failure_detail policy source_file source_text boundaries termination_diagnostics failure_output msg =
  let
    val failure_output_path = captured_output_path_option failure_output
    val goal_state =
      Option.mapPartial
        (HolbuildTheoryDiagnostics.summarize_goal_state_with_log_reference
           (captured_output_has_retained_log failure_output))
        failure_output_path
    val plan_position = Option.mapPartial HolbuildTheoryDiagnostics.plan_position_summary failure_output_path
    val trace_context = if trace_steps policy then Option.mapPartial HolbuildTheoryDiagnostics.summarize_trace_steps failure_output_path else NONE
    val static_error = Option.mapPartial (fn path => HolbuildTheoryDiagnostics.static_error_summary source_file source_text (String.fields (fn c => c = #"\n") (read_text path))) failure_output_path
    val source_context = Option.mapPartial
      (HolbuildTheoryDiagnostics.summarize_failed_fragment_source
         source_file source_text boundaries termination_diagnostics)
      failure_output_path
    val termination_context =
      Option.mapPartial
        (HolbuildTheoryDiagnostics.summarize_termination_goal_source
           source_file source_text termination_diagnostics)
        failure_output_path
    val child_failure =
      if Option.isSome static_error then NONE
      else Option.mapPartial HolbuildTheoryDiagnostics.child_failure_summary failure_output_path
    val fallback =
      if Option.isSome child_failure then ""
      else
        case String.fields (fn c => c = #"\n") msg of
            [] => "hol run failed while building theory script\n"
          | first :: _ =>
              first ^ "\n" ^
              (case hol_silent_exit_line msg of SOME line => line ^ "\n" | NONE => "")
  in
    String.concat
      [case trace_context of NONE => "" | SOME text => text,
       case static_error of NONE => "" | SOME text => text,
       case source_context of NONE => "" | SOME text => text,
       case termination_context of NONE => "" | SOME text => text,
       case plan_position of NONE => "" | SOME text => text,
       case goal_state of NONE => "" | SOME text => text,
       case child_failure of NONE => fallback | SOME text => text,
       case hol_exit_line hol_signal_marker msg of NONE => "" | SOME line => line ^ "\n",
       retained_log_reference failure_output]
  end

(* Runs a theory action in action root `root`: stages its inputs, runs HOL,
   installs the theory's outputs under `root` and, when `cache_allowed`,
   publishes them to the cache.  Returns the generated theory's load metadata,
   and leaves the stage, which holds the declared extra outputs, to the
   caller. *)
(* Puts a theory build's outputs, staged in STAGE, where the build plan
   wants them, and publishes them to the cache when CACHE_ALLOWED. *)
fun install_theory_stage check_cancelled cache_allowed policy {stage, logical, source_file, input_key, outputs,
                                                              staged_extra_outputs, generated_metadata, log_dir} =
  let
    val {sig_path, sml_path, data_path} = outputs
    val staged_sig = staged_theory_file stage logical ".sig"
    val staged_sml = staged_theory_file stage logical ".sml"
    val staged_dat = staged_theory_file stage logical ".dat"
    val staged_trace = staged_theory_file stage logical ".tr.gz"
    val trace_path = drop_suffix ".dat" data_path ^ ".tr.gz"
    val _ =
      if trknl_enabled policy then
        if file_exists staged_trace then
          (copy_binary staged_trace trace_path;
           link_or_copy_file trace_path (hfs_remapped_path trace_path))
        else raise Error ("tracing kernel did not produce expected proof trace: " ^ staged_trace)
      else ()
    val _ = copy_binary staged_dat data_path
    val _ = link_or_copy_file data_path (hfs_remapped_path data_path)
    val _ = copy_binary staged_sig sig_path
    val _ = link_or_copy_file sig_path (hfs_remapped_path sig_path)
    val dat_replacements = stage_dat_replacements stage logical data_path
    val _ = copy_rewriting_path {src = staged_sml, dst = sml_path,
                                 replacements = dat_replacements}
    val _ = link_or_copy_file sml_path (hfs_remapped_path sml_path)
    val _ = check_cancelled ()
    val _ =
      if cache_allowed then
        detail_time_phase "build.exec.publish_cache"
          (fn () => publish_theory_cache (cache_warning_subject logical source_file)
                                      input_key
                                      (tactic_timeout policy)
                                      staged_sig sml_path staged_dat
                                      (if trknl_enabled policy then SOME staged_trace else NONE)
                                      staged_extra_outputs generated_metadata)
      else ()
  in
    remove_file (current_checkpoint_failure_log log_dir)
  end

(* The files of a theory child's stage that don't depend on its parents'
   outputs: the extra inputs, the child policy, the script's start mark and
   the theory exporter. *)
fun prepare_theory_stage speculative check_only tc root (action : theory_action) =
  let
    val stage_root = stage_root_at root (#input_key action)
    val stage = action_stage root action
    fun stage_input {path, from} =
      let val dst = normalize_path (in_root stage_root path)
      in ensure_parent dst; copy_binary from dst end
  in
    remove_tree stage_root;
    ensure_dir stage;
    (* HOL exports the theory into .hol/objs and reports any failure to
       create that directory, a full disk included, as a path that "already
       exists but is not a directory"; created here, a full disk fails the
       export's own writes, which name it.  Unlike ensure_dir, mkDir raises
       what stops it, and the stage was just emptied. *)
    FS.mkDir (Path.concat(stage, ".hol"));
    FS.mkDir (Path.concat(stage, ".hol/objs"));
    (* Extra inputs go in first, so holbuild's own files overwrite any
       input staged at the same path. *)
    List.app stage_input (#inputs action);
    write_child_policy_with {module_cache = not speculative orelse HolbuildActionSandbox.active ()} tc
      (Path.concat(stage, "holbuild-child-policy.sml"));
    write_theory_script_start (Path.concat(stage, script_start_file)) (#source_file action);
    write_theory_exporter
      {sig_path = staged_theory_file stage (#logical action) ".sig",
       path = Path.concat(stage, "holbuild-export-theory.sml"),
       parents_report = SOME (Path.concat(stage, "holbuild-theory-parents.txt")),
       mldeps_report = SOME (Path.concat(stage, "holbuild-theory-mldeps.txt")),
       pipelined = speculative, check_only = check_only}
  end

(* Set for the next run_theory_action on the same thread: the theory child
   exec-action or a local pipelined build started ahead of the action's
   parents, which the run joins instead of starting one, once it has written
   the preload and the script the child evaluates next.  Per thread, as a
   local build runs several. *)
val attached_child_tag : (unit -> unit) option Universal.tag = Universal.tag ()

fun set_attached_child join = Thread.setLocal (attached_child_tag, join)

fun take_attached_child () =
  Option.join (Thread.getLocal attached_child_tag) before set_attached_child NONE

type preloaded_child =
  {context : unit -> string option, ready : string option, release : unit -> unit,
   active : unit -> bool, stop : unit -> unit,
   child : {wait : unit -> unit * Time.time, done : unit -> bool, stop : unit -> unit},
   admission : (int * LargeInt.int) * (int * LargeInt.int)}

val preloaded_child_tag : preloaded_child option Universal.tag = Universal.tag ()
fun set_preloaded_child child = Thread.setLocal (preloaded_child_tag, child)
fun take_preloaded_child () =
  Option.join (Thread.getLocal preloaded_child_tag) before set_preloaded_child NONE

(* Set by a local build (build_theory) for its theory's runs on the same
   thread: what to do before a child that preloads the theory's
   dependencies afresh, its first run's or a retry's. *)
val fresh_preload_fill_tag : (unit -> unit) option Universal.tag = Universal.tag ()

fun fill_before_fresh_preload () =
  Option.app (fn fill => fill ()) (Option.join (Thread.getLocal fresh_preload_fill_tag))

(* exec-action --share-heaps: whether a theory run's preload hands the deps
   heap it saves to the parent before the script runs, and the SHA-256 the
   parent took, the only deps heap of the action's own it publishes. *)
val capture_deps_heap = ref false
val captured_deps_heap = ref (NONE : string option)

(* Whether a preload of the action saved a deps heap and asked for its
   capture, whether or not the capture then succeeded. *)
val preloaded_deps_heap = ref false

(* The theory modules the captured heap loads, linked from the host's store
   into a private directory when the preload saved it, with the ids it
   requires: the publication uploads these, as a restore may later replace
   a module in the store (fetch_heap_modules). *)
val captured_heap_modules = ref (NONE : {dir : string, modules : (string * string) list} option)

fun drop_heap_snapshot () =
  case !captured_heap_modules of
      SOME {dir, ...} => (captured_heap_modules := NONE; HolbuildRemoveTree.remove_untrusted dir)
    | NONE => ()

(* Links the modules of HEAP, all in STORE, into a new directory there; NONE
   if the heap names a file outside the store, which isn't published, or
   one the store no longer has with the id the heap requires. *)
fun snapshot_heap_modules store heap =
  let val modules = saved_module_ids heap
  in
    case List.find (fn (_, path) => not (store_module_file store path)) modules of
        SOME (_, path) =>
          (warn ("not sharing the deps-loaded heap: " ^
                 (if Path.dir path = store andalso heap_module_name (Path.file path)
                  then "its theory module " ^ Path.file path ^ " is gone"
                  else "it loads " ^ path ^ ", outside the theory module store"));
           NONE)
      | NONE =>
      let
        val dir = store_temp (Path.concat (store, ".heap-snapshot"))
        val linked =
          (ensure_dir dir;
           map (fn (id, path) =>
                  let val copy = Path.concat (dir, Path.file path)
                  in Posix.FileSys.link {old = path, new = copy}; (id, copy) end)
               modules)
          handle e => (HolbuildRemoveTree.remove_untrusted dir; raise e)
      in
        case List.find (not o module_file_has_id) linked of
            NONE => SOME {dir = dir, modules = linked}
          | SOME (_, copy) =>
              (warn ("not sharing the deps-loaded heap: its theory module " ^ Path.file copy ^
                     " was replaced by one of another id");
               HolbuildRemoveTree.remove_untrusted dir;
               NONE)
      end
  end

(* Tests hold a step at a point while the environment variable VAR names
   a directory: its "reached" is written, then its "release" awaited. *)
fun test_pause var =
  case OS.Process.getEnv var of
      NONE => ()
    | SOME dir =>
        let
          val release = Path.concat (dir, "release")
          fun wait () =
            if file_exists release then () else (OS.Process.sleep (Time.fromMilliseconds 10); wait ())
        in
          write_text (Path.concat (dir, "reached")) ""; wait ()
        end

(* A module id as the preload lists it (write_preload). *)
fun module_id_hex id =
  String.concat (map (fn c => StringCvt.padLeft #"0" 2 (Int.fmt StringCvt.HEX (ord c))) (explode id))

(* Runs F, the theory child's run, taking the deps heap when the preload
   asks (write_preload): its SHA-256, if it is a plain file, goes in
   captured_deps_heap, its modules in STORE in captured_heap_modules, and
   removing the request lets the child go on.  Only the first request
   counts: script code could write the next. *)
fun with_deps_heap_capture store deps_loaded f =
  let
    val request = deps_heap_capture_request deps_loaded
    val mutex = Mutex.mutex ()
    val finished = ref false
    fun locked g = (Mutex.lock mutex; g () before Mutex.unlock mutex)
    fun requested () = FS.access (request, []) handle OS.SysErr _ => false
    fun plain_file path = Posix.FileSys.ST.isReg (Posix.FileSys.lstat path) handle OS.SysErr _ => false
    fun heap_sha () =
      if plain_file deps_loaded then SOME (HolbuildHash.file_sha256 deps_loaded) else NONE
      handle e => (warn ("could not hash the deps-loaded heap: " ^ General.exnMessage e); NONE)
    fun snapshot () =
      snapshot_heap_modules store deps_loaded
      handle e => (warn ("could not link the deps-loaded heap's theory modules: " ^ General.exnMessage e); NONE)
    val refused = deps_heap_refused_modules deps_loaded
    (* A heap that requires a module HOL refused isn't shared: its
       theory's module in the store is another, or will be. *)
    fun requires_refused () =
      file_exists refused andalso
      let val ids = String.tokens Char.isSpace (read_text refused)
      in List.exists (fn (id, _) => List.exists (fn r => r = module_id_hex id) ids) (saved_module_ids deps_loaded)
      end
    (* Whatever fails, the request goes, so the child goes on.  Tests hold
       it (HOLBUILD_TEST_CAPTURE_PAUSE) to change the heap's modules after
       the preload saved it. *)
    fun take () =
      ((preloaded_deps_heap := true;
        test_pause "HOLBUILD_TEST_CAPTURE_PAUSE";
        if requires_refused () then
          warn "not sharing the deps-loaded heap: it requires a theory module HOL refused"
        else
          (captured_deps_heap := heap_sha ();
           if Option.isSome (!captured_deps_heap) then
             (captured_heap_modules := snapshot ();
              if Option.isSome (!captured_heap_modules) then ()
              else captured_deps_heap := NONE)
           else ()))
       handle e =>
         (warn ("not sharing the deps-loaded heap: " ^ General.exnMessage e);
          captured_deps_heap := NONE;
          drop_heap_snapshot () handle _ => ());
      remove_file refused handle _ => ();
      remove_file request handle _ => ())
    fun watch () =
      if locked (fn () => !finished) then ()
      else if requested () then take ()
      else (OS.Process.sleep (Time.fromMilliseconds 10); watch ())
    val _ = captured_deps_heap := NONE
    val _ = drop_heap_snapshot ()
    val watcher = Thread.fork (watch, [])
    (* A child that stops between writing its refused list and its request
       leaves them for nobody to take. *)
    fun stop () =
      (locked (fn () => finished := true);
       while Thread.isActive watcher do OS.Process.sleep (Time.fromMilliseconds 10);
       remove_file refused handle _ => ();
       remove_file request handle _ => ())
  in
    (f () handle e => (stop (); raise e)) before stop ()
  end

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
    {wait = wait, stop = stop, done = fn () => isSome (locked (fn () => !outcome))}
  end

(* SPECULATIVE_LOG: the run is a pipelined build's speculative one (an
   outline, or a proof on outlined parents), which logs there, produces no
   theory module, and leaves its outputs in the stage for the caller to
   install or drop. *)
fun run_theory_action check_cancelled early_failure speculative_log cache_allowed policy tc root checkpoint_root base_context (action : theory_action)
      {original_source, script_source = source_text} theorem_checkpoints declaration_checkpoints termination_diagnostics =
  let
    val _ = check_cancelled ()
    val speculative = Option.isSome speculative_log
    val input_key = #input_key action
    val logical = #logical action
    val source_file = #source_file action
    val stage_root = stage_root_at root input_key
    val stage = action_stage root action
    val staged_source = Path.concat(stage, Path.file source_file)
    val child_policy = Path.concat(stage, "holbuild-child-policy.sml")
    val preload = Path.concat(stage, "holbuild-preload.sml")
    val theory_exporter = Path.concat(stage, "holbuild-export-theory.sml")
    val script_start = Path.concat(stage, script_start_file)
    val parents_report = Path.concat(stage, "holbuild-theory-parents.txt")
    val mldeps_report = Path.concat(stage, "holbuild-theory-mldeps.txt")
    val timeout_marker = Path.concat(stage, "holbuild-tactic-timeout.txt")
    val log_dir = getOpt (speculative_log, current_log_dir root (#package action) logical)
    val checkpoint_base = action_checkpoint_base checkpoint_root action
    val deps_key = #deps_key action
    val deps_loaded = deps_loaded_path checkpoint_base deps_key
    val {sig_path, sml_path, data_path} = action_outputs root action
    val staged_extra_outputs =
      map (fn declaration => (declaration, staged_extra_output_path stage declaration))
          (#extra_outputs action)
    (* A child started ahead of its parents runs in the stage already. *)
    val attached = take_attached_child ()
    val preloaded = take_preloaded_child ()
    val _ = if Option.isSome attached orelse Option.isSome preloaded then ()
            else prepare_theory_stage speculative (checks_only policy) tc root action
    (* A script can read its own source even when the child runs only a suffix. *)
    val _ = write_text staged_source original_source
    val _ = if checkpoint_enabled policy andalso checkpoint_saves_enabled policy then ensure_parent deps_loaded else ()
    val _ =
      if theorem_saves_enabled policy then
        ensure_theorem_checkpoint_parents theorem_checkpoints
      else ()
    val _ = remove_file timeout_marker
    val _ = List.app (ensure_parent o #2) staged_extra_outputs
    val capture = !capture_deps_heap andalso checkpoint_enabled policy andalso saves_progress policy
    val run_spec = write_theory_script capture (if speculative andalso proof_steps_enabled policy then SOME (has_suspension_pruning tc) else NONE) policy root checkpoint_root base_context action source_text
                                    theorem_checkpoints declaration_checkpoints termination_diagnostics script_start preload timeout_marker
    val fresh_preload = #files run_spec = [preload, script_start]
    val preloaded =
      Option.mapPartial
        (fn preloaded =>
            if #active preloaded () andalso not fresh_preload andalso
               #context preloaded () = SOME (hol_context_path (#context run_spec))
            then SOME preloaded
            else (#stop preloaded (); NONE))
        preloaded
    val _ =
      if not (Option.isSome attached) andalso fresh_preload then
        (!before_fresh_preload (); fill_before_fresh_preload ())
      else ()
    (* A speculative child runs no checkpoints, so it starts from the
       preload, which then also loads the runtime its deferred proofs use. *)
    val _ =
      if speculative then
        write_text preload
          (read_text preload ^ "val _ = HolbuildRuntime.use " ^
           HolbuildToolchain.sml_string
             (Path.concat(HolbuildRuntimePaths.runtime_root (), "sml/deferred_proofs_runtime.sml")) ^ ";\n")
      else ()
    fun tactic_timeout_error () =
      let
        val words = String.tokens Char.isSpace (read_text timeout_marker)
        val failure_output = checkpoint_failure_output log_dir stage
        val failure_output_path = captured_output_path_option failure_output
        val source_context =
          Option.mapPartial
            (HolbuildTheoryDiagnostics.summarize_failed_fragment_source
               source_file source_text (map HolbuildTheoryCheckpoints.checkpoint_boundary theorem_checkpoints)
               termination_diagnostics)
            failure_output_path
        val goal_state =
          Option.mapPartial
            (HolbuildTheoryDiagnostics.summarize_goal_state_with_log_reference
               (captured_output_has_retained_log failure_output))
            failure_output_path
        val plan_position = Option.mapPartial HolbuildTheoryDiagnostics.plan_position_summary failure_output_path
        val child_failure = Option.mapPartial HolbuildTheoryDiagnostics.child_failure_summary failure_output_path
        val detail =
          String.concat
            [case source_context of NONE => "" | SOME text => text,
             case plan_position of NONE => "" | SOME text => text,
             case goal_state of NONE => "" | SOME text => text,
             case child_failure of NONE => "" | SOME text => text,
             retained_log_reference failure_output]
        fun with_detail heading = heading ^ (if detail = "" then "" else "\n" ^ detail)
      in
        case rev words of
            seconds :: rev_label_words =>
              error_with_captured_output
                (with_detail ("tactic timed out after " ^ seconds ^ "s while building " ^
                              logical ^ ": " ^ String.concatWith " " (rev rev_label_words)))
                failure_output
          | [] =>
              error_with_captured_output
                (with_detail ("tactic timed out while building " ^ logical))
                failure_output
      end
    (* Under --no-checkpoint-saves a checkpoint that can't be resumed stays,
       and the retry restores none (run_theory_action_checkpoints). *)
    val discards = checkpoint_saves_enabled policy
    val discarding = if discards then "discarding" else "not resuming from"
    (* A theory module that a deps heap loads is missing or has another id
       (the store was swept, or written again): that heap and every state
       saved on it are discarded, and the retry preloads afresh. *)
    fun discard_loaded_checkpoint_after_load_failure msg =
      if Option.isSome (find_substring "Required module missing or changed" msg) then
        (rejected_heap_modules := !rejected_heap_modules + 1;
         discarded_deps_heap := true;
         if discards then remove_deps_checkpoint_family checkpoint_base deps_key deps_loaded else ())
      else
        let val loaded = hol_context_path (#context run_spec)
        in
          if loaded = deps_loaded then discarded_deps_heap := true else ();
          if discards then
            remove_loaded_checkpoint_descendants checkpoint_base deps_key deps_loaded theorem_checkpoints
              declaration_checkpoints loaded
          else ()
        end
    fun failed_prefix_to_discard msg =
      case #failed_prefix_context run_spec of
          NONE => NONE
        | SOME (path, _) =>
            let
              val failure_output = checkpoint_failure_output log_dir stage
              val output_text =
                case captured_output_path_option failure_output of
                    NONE => ""
                  | SOME output_path => read_text output_path handle _ => ""
              val failure_text = msg ^ "\n" ^ output_text
            in
              (* A silent exit means a checkpoint saved after a source parse
                 error, which holbuild before 0.13.7 wrote. *)
              if hol_silent_exit_failure msg orelse
                 List.exists (fn marker => String.isSubstring marker failure_text)
                   ["failed-prefix checkpoint cannot rewind",
                    "failed-prefix checkpoint history does not match metadata",
                    "failed-prefix proof path is not present in current proof-ir plan",
                    "invalid proof-ir failed-prefix metadata",
                    "proof-ir dynamic replay mismatch"]
              then SOME path else NONE
            end
    fun discard_failed_prefix_after_resume_failure msg =
      case failed_prefix_to_discard msg of
          NONE => false
        | SOME path =>
            (if discards then remove_checkpoint path else ();
             dropped_checkpoints := !dropped_checkpoints + 1;
             warn (discarding ^ " failed-prefix checkpoint after failed resume: " ^ path);
             true)
    fun checkpoint_failure_error msg =
      let val failure_output = checkpoint_failure_output log_dir stage
      in
        error_with_captured_output
          (failure_detail policy source_file source_text
             (map HolbuildTheoryCheckpoints.checkpoint_boundary theorem_checkpoints) termination_diagnostics
             failure_output msg)
          failure_output
      end
    val build_log = Path.concat(stage, "holbuild-build.log")
    val failure_message = "hol run failed while building theory script"
    fun describe_failure msg =
      if file_exists timeout_marker then tactic_timeout_error ()
      else if null theorem_checkpoints andalso null termination_diagnostics andalso
              not (HolbuildTheoryDiagnostics.has_child_parse_error source_file msg)
      then Error msg
      else checkpoint_failure_error msg
    (* Only a normal child on a checkpoint is eligible. A cold child can
       be waiting for the deps-heap capture during the same run. *)
    val on_ready =
      if fresh_preload orelse speculative orelse repl_on_failure policy orelse not (checkpoint_saves_enabled policy)
      then NONE
      else early_failure
    fun observed_admission () = (admission_totals (), (!hol_children_admitted, !hol_children_admission_ms))
    fun observe_failure ready report (before_run, (admitted_before, admitted_ms_before))
                        (child : {wait : unit -> unit * Time.time, done : unit -> bool, stop : unit -> unit}) =
      let
        fun observe () =
          if #done child () then ()
          else if file_exists ready then
            let
              fun resume () = remove_file ready
              fun report_if_final () =
                let val msg = failure_message ^ "\n" ^ child_log_detail build_log
                in
                  if invalid_checkpoint_retryable base_context (#context run_spec) msg orelse
                     Option.isSome (failed_prefix_to_discard msg) then ()
                  else
                    case describe_failure msg of
                        Error detail =>
                          let val (count, ms) = admission_since before_run
                          in
                            valOf report {ready = ready, log = build_log, resume = resume, detail = detail,
                                    timed_out = file_exists timeout_marker, admission_ms = ms,
                                    admission = (admitted_before + count, admitted_ms_before + ms)}
                          end
                      | _ => ()
                end
              val _ = if isSome report then report_if_final () handle e =>
                        warn ("could not report the proof failure early: " ^ General.exnMessage e)
                      else ()
            in resume () end
          else (ignore (Posix.Process.sleep (Time.fromMilliseconds 1)); observe ())
      in
        observe ();
        ignore (#wait child ())
      end
    (* A promoting child removes its transient heap itself, unless it
       ended while saving it. *)
    fun remove_promote_scratch () =
      if promotes_preload policy then remove_file (promote_scratch_path preload) else ()
    fun run_child () =
      case attached of
          SOME join =>
            if fresh_preload then join ()
            else raise Error "a child loading ahead needs a fresh preload"
        | NONE =>
          (case preloaded of
               SOME {ready, release, admission, child, ...} =>
                 (release ();
                  case ready of
                      SOME ready => observe_failure ready on_ready admission child
                    | NONE => ignore (#wait child ()))
             | NONE =>
          let
            fun run ready =
              run_hol_files_to_log_with_failure ready tc
              (source_load_context (checkpoint_target_enabled policy)
                 (if List.exists (fn file => file = preload) (#files run_spec) then "cold"
                  else if hol_context_path (#context run_spec) = deps_loaded then "deps"
                  else "prefix"))
              theory_child_oom_score stage stage
              (#context run_spec)
              (child_policy :: (#files run_spec @ [theory_exporter]))
              "holbuild-build.log"
              (SOME (current_build_log log_dir))
              failure_message
          in
            case on_ready of
                SOME report =>
                  let
                    val ready = temp_near (Path.concat (stage, "holbuild-failure-ready"))
                    val admission = observed_admission ()
                    val child = start_in_background (fn () => run (SOME ready))
                  in observe_failure ready (SOME report) admission child end
              | NONE => run NONE
          end)
    (* Only a fresh preload saves the deps heap, and waits to hand it over. *)
    val captures = capture andalso fresh_preload
    val _ =
      (check_cancelled ();
       validate_hol_context (#context run_spec);
       detail_time_phase "build.exec.node.child_run"
         (fn () =>
             ((if captures then with_deps_heap_capture (module_store tc) deps_loaded run_child else run_child ())
              before remove_promote_scratch ())
             handle e => (remove_promote_scratch (); raise e)))
      handle Error msg =>
        (check_cancelled ();
        if invalid_checkpoint_retryable base_context (#context run_spec) msg then
          let
            val invalid = hol_context_path (#context run_spec)
            val _ = discard_loaded_checkpoint_after_load_failure msg
            val _ = dropped_checkpoints := !dropped_checkpoints + 1
            val module_error =
              List.find (String.isSubstring "Required module missing or changed") (String.tokens (fn c => c = #"\n") msg)
            val _ = warn (discarding ^ " invalid checkpoint after HOL state load failure: " ^ invalid ^
                          (case module_error of SOME line => " (" ^ line ^ ")" | NONE => ""))
          in
            raise RetryInvalidCheckpoint
          end
        else if discard_failed_prefix_after_resume_failure msg then
          raise RetryInvalidCheckpoint
        else
          let
            val failure_error = describe_failure msg
            val _ = run_failure_repl tc policy theorem_checkpoints (#failure_checkpoints run_spec) deps_loaded stage
            val _ = cleanup_json_stage stage_root
          in
            raise failure_error
          end)
    val _ = check_cancelled ()
    val _ = !after_child_passed build_log
    val _ =
      if trace_steps policy then
        if HolbuildStatus.json_mode () then
          HolbuildStatus.message_stdout (read_text build_log handle _ => "")
        else
          (case proof_trace_output log_dir stage of
               NONE => ()
             | SOME output => HolbuildStatus.message_stdout ("proof step trace log: " ^ captured_output_path output ^ "\n"))
      else ()
  in
    (* A check-only child exported nothing to check or install. *)
    if checks_only policy then
      (remove_file (current_checkpoint_failure_log log_dir); {parents = [], mldeps = []})
    else
      let
        val _ =
          List.app
            (fn (declaration, staged) =>
                if not (file_exists staged) then
                  raise Error ("theory " ^ logical ^
                               " did not produce declared extra output: " ^ declaration)
                else if OS.FileSys.isDir staged then
                  raise Error ("declared extra output is not a file: " ^ declaration)
                else ())
            staged_extra_outputs
        val generated_metadata =
          read_generated_load_metadata {parents_report = parents_report,
                                        mldeps_report = mldeps_report}
        val _ =
          if speculative then ()
          else
            install_theory_stage check_cancelled cache_allowed policy
              {stage = stage, logical = logical, source_file = source_file, input_key = input_key,
               outputs = {sig_path = sig_path, sml_path = sml_path, data_path = data_path},
               staged_extra_outputs = staged_extra_outputs,
               generated_metadata = generated_metadata, log_dir = log_dir}
      in
        generated_metadata
      end
  end

fun same_package_logical a b =
  HolbuildBuildPlan.package a = HolbuildBuildPlan.package b andalso
  HolbuildBuildPlan.logical_name a = HolbuildBuildPlan.logical_name b

fun has_signature_companion plan node =
  List.exists
    (fn candidate => same_package_logical candidate node andalso
                     #kind (HolbuildBuildPlan.source_of candidate) = HolbuildSourceIndex.Sig)
    (HolbuildBuildPlan.lookup plan (HolbuildBuildPlan.logical_name node))

fun write_empty_ui_if_needed plan node =
  if has_signature_companion plan node then ()
  else write_object_manifest (one_with_suffix ".ui" (#objects (source_artifacts node))) []

(* The lines of the load manifest of an ML library or signature, naming each
   project dependency by STEM of its load stem. *)
fun sml_like_manifest_lines plan node stem =
  map load_name (ordered_loads plan node (stem o load_stem) (HolbuildBuildPlan.direct_project_deps plan node)) @
  [source_file node]

(* The load manifest of an ML library or signature, at PLACE of its path,
   naming each project dependency by STEM of its load stem. *)
fun write_sml_like_manifest plan node output_suffix place stem =
  write_object_manifest (place (one_with_suffix output_suffix (#objects (source_artifacts node))))
    (sml_like_manifest_lines plan node stem)

(* Whether ML node NODE's installed load manifests are what build_sml_like
   would write now.  They name absolute paths (the source, which for HOL's own
   libraries lies in the toolchain's directory, and project objects) that the
   input key doesn't cover, so a toolchain or project that moved leaves them
   naming the old paths under a matching key. *)
fun sml_like_manifests_current plan node =
  let
    fun current output_suffix =
      let
        val path = one_with_suffix output_suffix (#objects (source_artifacts node))
        val text = manifest_text (sml_like_manifest_lines plan node (fn stem => stem))
      in
        List.all (fn path => read_text path = text handle IO.Io _ => false)
                 [path, hfs_remapped_path path]
      end
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.Sml => current ".uo"
      | HolbuildSourceIndex.Sig => current ".ui"
      | HolbuildSourceIndex.TheoryScript => true
  end

fun build_sml_like plan node output_suffix =
  (write_sml_like_manifest plan node output_suffix (fn path => path) (fn stem => stem);
   if output_suffix = ".uo" then write_empty_ui_if_needed plan node else ())

fun trace_paths checkpoint_policy data_paths =
  if trknl_enabled checkpoint_policy then
    map (fn path => drop_suffix ".dat" path ^ ".tr.gz") data_paths
  else []

fun output_paths checkpoint_policy _ node =
  let
    val artifacts = source_artifacts node
    val generated_paths = #generated artifacts
    val object_paths = #objects artifacts
    val data_paths = #theory_data artifacts
    val trace_paths = trace_paths checkpoint_policy data_paths
  in
    generated_paths @ map hfs_remapped_path generated_paths @
    object_paths @ map hfs_remapped_path object_paths @
    data_paths @ map hfs_remapped_path data_paths @
    trace_paths @ map hfs_remapped_path trace_paths
  end

fun output_hash_line path hash = "output-sha256=" ^ path ^ " " ^ hash

fun output_hash_lines_for_paths paths =
  (* Remapped artifacts can be replaced independently of their canonical
     counterparts. Hash each emitted path rather than trusting their link. *)
  map (fn path => output_hash_line path (file_hash path))
      (paths @ map hfs_remapped_path paths)

fun output_hash_lines checkpoint_policy plan node =
  let
    val artifacts = source_artifacts node
    val data_paths = #theory_data artifacts
  in
    output_hash_lines_for_paths (#generated artifacts) @
    output_hash_lines_for_paths (#objects artifacts) @
    output_hash_lines_for_paths data_paths @
    output_hash_lines_for_paths (trace_paths checkpoint_policy data_paths) @
    map (fn path => output_hash_line path (file_hash path))
        (source_extra_output_paths plan node)
  end

fun theory_name_from_logical logical =
  if has_suffix "Theory" logical then drop_suffix "Theory" logical else logical

(* The whole closure, since a theory parent can be reached through an ML
   library.  Callers keep only the deps the child's .dat records as parents,
   which drops ordering-only deps. *)
fun project_theory_deps plan node =
  List.filter
    (fn dep => #kind (HolbuildBuildPlan.source_of dep) = HolbuildSourceIndex.TheoryScript)
    (HolbuildBuildPlan.transitive_project_deps plan node)

fun insert_first_string_dict (dict, key, value) =
  case Binarymap.peek (dict, key) of
      SOME _ => dict
    | NONE => Binarymap.insert (dict, key, value)

fun parse_dat_parent_hashes dat_text =
  let
    val n = size dat_text
    val empty = Binarymap.mkDict String.compare
    fun whitespace c = c = #" " orelse c = #"\n" orelse c = #"\t" orelse c = #"\r"
    fun skip_ws i = if i < n andalso whitespace (String.sub(dat_text, i)) then skip_ws (i + 1) else i
    fun scan_quote i =
      if i >= n then NONE
      else if String.sub(dat_text, i) = #"\"" then SOME i
      else scan_quote (i + 1)
    fun parse_pair start dict =
      let
        val key_start = start + 2
      in
        case scan_quote key_start of
            NONE => (dict, n)
          | SOME key_end =>
              let
                val dot = skip_ws (key_end + 1)
                val quote = skip_ws (dot + 1)
                val next = key_end + 1
              in
                if dot < n andalso String.sub(dat_text, dot) = #"." andalso
                   quote < n andalso String.sub(dat_text, quote) = #"\"" andalso
                   quote + 41 <= n then
                  let
                    val hash = String.substring(dat_text, quote + 1, 40)
                    val valid_hash = valid_sha1_text hash
                    val dict' =
                      if valid_hash then
                        insert_first_string_dict
                          (dict,
                           String.substring(dat_text, key_start, key_end - key_start),
                           hash)
                      else dict
                  in
                    (dict', if valid_hash then quote + 41 else quote + 1)
                  end
                else
                  (dict, next)
              end
      end
    fun loop i dict =
      if i + 1 >= n then dict
      else if String.sub(dat_text, i) = #"(" andalso String.sub(dat_text, i + 1) = #"\"" then
        let val (dict', next) = parse_pair i dict
        in loop next dict' end
      else
        loop (i + 1) dict
  in
    loop 0 empty
  end

(* The header of the .dat at PATH, which records its parents' hashes: the
   text before its core data, without reading the rest. *)
fun read_dat_header path =
  let val text = read_prefix (String.isSubstring "(core-data") path
  in Substring.string (#1 (Substring.position "(core-data" (Substring.full text))) end

fun parent_hash_metadata_lines plan node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        let
          val parent_hashes = parse_dat_parent_hashes (read_dat_header (#data_path (theory_outputs node)))
          fun parent_line dep =
            let val parent_name = theory_name_from_logical (logical_name dep)
            in
              case Binarymap.peek (parent_hashes, parent_name) of
                  NONE => NONE
                | SOME hash => SOME ("parent_dat=" ^ parent_name ^ " " ^ hash)
            end
        in
          "parent_hashes=v1" :: List.mapPartial parent_line (project_theory_deps plan node)
        end
    | _ => []

fun checkpoint_lines _ _ _ = []

fun dependency_context_lines plan keys toolchain_key node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        ["dependency_context_key=" ^ dependency_context_key toolchain_key plan keys node]
    | _ => []

fun node_self_input_key checkpoint_policy plan toolchain_key node =
  HolbuildBuildPlan.self_input_key plan (fn _ => policy_config_lines checkpoint_policy)
    toolchain_key node

(* What early cutoff compares on a later key miss: the theory's own inputs and
   what its dependencies produced when it was built. *)
fun early_cutoff_lines checkpoint_policy plan toolchain_key node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        ("self_input_key=" ^ node_self_input_key checkpoint_policy plan toolchain_key node) ::
        (case deps_output_key toolchain_key plan node of
             SOME key => ["deps_output_key=" ^ key]
           | NONE => [])
    | _ => []

fun action_policy_lines plan node =
  let
    val policy = source_policy node
    val declared_dep_lines =
      map (fn dep => "declared_dep=" ^ dep) (HolbuildProject.action_deps policy)
    val declared_load_lines =
      map (fn dep => "declared_load=" ^ dep) (HolbuildProject.action_loads policy)
    val extra_input_lines =
      List.concat (map (extra_dep_lines plan node) (HolbuildBuildPlan.extra_input_decls plan node))
    val source_extra_output_lines =
      map (fn output => "source_extra_output=" ^ output)
          (source_extra_output_declarations plan node)
  in
    ["cache=" ^ bool_text (HolbuildProject.action_cache_enabled policy),
     "always_reexecute=" ^ bool_text (HolbuildProject.action_always_reexecute policy)] @
    declared_dep_lines @
    declared_load_lines @
    extra_input_lines @
    source_extra_output_lines
  end

fun proof_timeout_lines proof_timeout node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => ["proof_timeout=" ^ timeout_text proof_timeout]
    | _ => []

fun metadata_core_lines checkpoint_policy proof_timeout project plan keys input_key toolchain_key node =
  let
    val source = HolbuildBuildPlan.source_of node
  in
    ["holbuild-action-metadata-v1",
     "input_key=" ^ input_key,
     "toolchain_key=" ^ toolchain_key,
     "kind=" ^ HolbuildSourceIndex.kind_string (#kind source),
     "package=" ^ #package source,
     "logical=" ^ #logical_name source,
     "source=" ^ #relative_path source] @
    dependency_context_lines plan keys toolchain_key node @
    early_cutoff_lines checkpoint_policy plan toolchain_key node @
    parent_hash_metadata_lines plan node @
    proof_timeout_lines proof_timeout node @
    action_policy_lines plan node @
    checkpoint_lines checkpoint_policy project node
  end

fun metadata_text emit_output_hashes checkpoint_policy proof_timeout project plan keys input_key toolchain_key node =
  KV.render
    (metadata_core_lines checkpoint_policy proof_timeout project plan keys input_key toolchain_key node @
     (if emit_output_hashes then output_hash_lines checkpoint_policy plan node else []))

fun metadata_serves text = KV.find "proofs" (KV.lines text) <> SOME "cached"

fun metadata_input_key_matches input_key text =
  case KV.find "input_key" (KV.lines text) of
      SOME old_key => old_key = input_key andalso metadata_serves text
    | NONE => false

fun metadata_proof_timeout text =
  case parse_proof_timeout_field (KV.lines text) "proof_timeout" of
      ProofTimeoutAbsent => legacy_default_proof_timeout
    | ProofTimeoutPresent timeout => timeout
    | ProofTimeoutInvalid => raise Error "metadata invalid proof_timeout"

fun metadata_timeout_satisfies allow_discrepancy policy node text =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        proof_timeout_field_satisfies allow_discrepancy (tactic_timeout policy)
          (parse_proof_timeout_field (KV.lines text) "proof_timeout")
    | _ => true

(* Up-to-date is intentionally a cheap semantic check. The input_key already
   commits to source hash, dependency keys, toolchain key, and declared action
   policy, so do not rebuild full diagnostic metadata here; doing so recomputes
   dependency-context closures for every unchanged node. *)
fun file_nonempty path = file_exists path andalso OS.FileSys.fileSize path > 0

fun output_exists_for_node node path =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => file_nonempty path
    | _ => file_exists path

fun write_metadata emit_output_hashes checkpoint_policy proof_timeout project plan keys input_key toolchain_key node =
  write_text (metadata_path project node)
             (metadata_text emit_output_hashes checkpoint_policy proof_timeout project plan keys input_key toolchain_key node)

fun metadata_has_parent_hashes lines =
  KV.find "parent_hashes" lines = SOME "v1"

fun theory_parent_metadata_needs_refresh node text =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => not (metadata_has_parent_hashes (KV.lines text))
    | _ => false

fun parse_parent_dat_metadata_line line =
  let val prefix = "parent_dat="
  in
    if String.isPrefix prefix line then
      case String.tokens (fn c => c = #" ") (String.extract(line, size prefix, NONE)) of
          [parent_name, hash] =>
            if valid_sha1_text hash then SOME (parent_name, hash) else NONE
        | _ => NONE
    else NONE
  end

fun metadata_parent_hashes lines =
  List.foldl
    (fn (line, dict) =>
        case parse_parent_dat_metadata_line line of
            NONE => dict
          | SOME (parent_name, hash) => insert_first_string_dict (dict, parent_name, hash))
    (Binarymap.mkDict String.compare)
    lines

fun theory_parent_hash_recorded parent_hashes dep =
  Binarymap.peek (parent_hashes, theory_name_from_logical (logical_name dep)) <> NONE

(* Action dependencies also express build ordering.  A theory dependency is a
   parent only when the exported .dat records it, so do not make an ordering-only
   edge invalidate an otherwise valid artifact. *)
fun project_theory_parent_deps parent_hashes theory_deps =
  List.filter (theory_parent_hash_recorded parent_hashes) theory_deps

fun same_theory_parent_deps left right =
  let
    fun contains node nodes =
      List.exists (fn candidate => logical_name candidate = logical_name node)
                  nodes
  in
    List.all (fn node => contains node right) left andalso
    List.all (fn node => contains node left) right
  end

fun theory_parent_hash_matches dat_hash_cache parent_hashes dep =
  let
    val parent_name = theory_name_from_logical (logical_name dep)
  in
    (* Every selected exported theory parent must be represented by a valid hash.
       Treating a missing entry as a match lets truncated metadata or a
       malformed child .dat suppress a necessary rebuild. *)
    case cached_file_hash dat_hash_cache (#data_path (theory_outputs dep)) of
        NONE => false
      | SOME parent_hash =>
          (case Binarymap.peek (parent_hashes, parent_name) of
               NONE => false
             | SOME recorded_hash => recorded_hash = parent_hash)
  end

fun dat_parent_hashes_match dat_hash_cache plan node dat_path =
  let
    val parent_hashes = parse_dat_parent_hashes (read_dat_header dat_path)
  in List.all (theory_parent_hash_matches dat_hash_cache parent_hashes)
              (project_theory_parent_deps parent_hashes (project_theory_deps plan node))
  end

fun child_dat_parent_hashes_match dat_hash_cache plan node =
  dat_parent_hashes_match dat_hash_cache plan node (#data_path (theory_outputs node))

fun metadata_parent_hashes_match dat_hash_cache plan node text =
  let
    val lines = KV.lines text
    val child_parent_hashes = parse_dat_parent_hashes (read_dat_header (#data_path (theory_outputs node)))
    val theory_deps = project_theory_deps plan node
    val child_parent_deps = project_theory_parent_deps child_parent_hashes theory_deps
  in
    if metadata_has_parent_hashes lines then
      let
        val recorded_parent_hashes = metadata_parent_hashes lines
        val recorded_parent_deps = project_theory_parent_deps recorded_parent_hashes theory_deps
      in
        (* Metadata is a cache for this check, not an authority on the current
           child artifact.  The two parent tables must name the same project
           theories: otherwise either metadata or the child .dat was truncated.
           Filtering through each table still admits ordering-only action deps,
           which appear in neither table. *)
        same_theory_parent_deps child_parent_deps recorded_parent_deps andalso
        List.all (theory_parent_hash_matches dat_hash_cache recorded_parent_hashes)
                 child_parent_deps andalso
        List.all (theory_parent_hash_matches dat_hash_cache child_parent_hashes)
                 child_parent_deps
      end
    else
      List.all (theory_parent_hash_matches dat_hash_cache child_parent_hashes)
               child_parent_deps
  end

fun theory_parent_hashes_match dat_hash_cache plan node metadata_text =
  detail_time_phase "build.exec.node.parent_hash_check"
    (fn () =>
        (case #kind (HolbuildBuildPlan.source_of node) of
             HolbuildSourceIndex.TheoryScript =>
               (case metadata_text of
                    SOME text => metadata_parent_hashes_match dat_hash_cache plan node text
                  | NONE => child_dat_parent_hashes_match dat_hash_cache plan node)
           | _ => true)
        handle _ => false)

(* The checks of up_to_date, which writes nothing: NODE's current metadata
   when its outputs are up to date. *)
fun up_to_date_metadata dat_hash_cache allow_timeout_discrepancy checkpoint_policy project plan input_key node =
  if List.all (output_exists_for_node node) (output_paths checkpoint_policy plan node) andalso
     List.all file_exists (source_extra_output_paths plan node) andalso
     sml_like_manifests_current plan node then
    case current_metadata (metadata_path project node) of
        SOME text =>
          if metadata_input_key_matches input_key text andalso
             metadata_timeout_satisfies allow_timeout_discrepancy checkpoint_policy node text andalso
             theory_parent_hashes_match dat_hash_cache plan node (SOME text)
          then SOME text
          else NONE
      | NONE => NONE
  else NONE

(* Whether up_to_date rewrites up-to-date metadata TEXT. *)
fun metadata_needs_rewrite emit_output_hashes node text =
  theory_parent_metadata_needs_refresh node text orelse
  emit_output_hashes orelse
  List.exists (String.isPrefix "output-sha256=") (KV.lines text)

fun up_to_date dat_hash_cache emit_output_hashes allow_timeout_discrepancy checkpoint_policy project plan keys input_key toolchain_key node =
  detail_time_phase "build.exec.node.up_to_date"
    (fn () =>
        case up_to_date_metadata dat_hash_cache allow_timeout_discrepancy checkpoint_policy project plan input_key node of
            SOME text =>
              (if metadata_needs_rewrite emit_output_hashes node text then
                 write_metadata emit_output_hashes checkpoint_policy
                   (if allow_timeout_discrepancy then metadata_proof_timeout text
                    else tactic_timeout checkpoint_policy)
                   project plan keys input_key toolchain_key node
               else ();
               true)
          | NONE => false)

fun root_package_name project =
  HolbuildProject.package_name (HolbuildProject.project_package project)

fun root_package_node project node =
  HolbuildBuildPlan.package node = root_package_name project

fun force_target_node targets node =
  List.exists (fn target => target = HolbuildBuildPlan.logical_name node) targets

fun force_node ({force, force_targets, ...} : build_options) project node =
  case force of
      ForceNone => false
    | ForceTargets => force_target_node force_targets node
    | ForceProject => root_package_node project node
    | ForceAll => true

fun effective_tactic_timeout proof_steps node_timeout =
  if proof_steps then node_timeout else NONE

(* The budget of heavy steps (heavy_tactic_timeout) given the effective tactic
   timeout and --heavy-tactic-timeout (NONE when not given): twice the tactic
   timeout by default (untimed if that overflows), the option's value when
   given, and untimed wherever steps are untimed. *)
fun heavy_budget explicit tactic_timeout =
  case (tactic_timeout, explicit) of
      (NONE, _) => NONE
    | (SOME seconds, NONE) =>
        let val doubled = 2.0 * seconds
        in if Real.isFinite doubled then SOME doubled else NONE end
    | (SOME _, SOME heavy) => heavy

(* Whether build --check-only runs NODE for its verdict alone: a theory
   among the targets no other target depends on. *)
fun check_only_node ({check_only_targets, ...} : build_options) node =
  #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript andalso
  force_target_node check_only_targets node

(* Whether NODE saves checkpoints as it runs (checkpoint_policy): it is one
   of the build's checkpoint targets (its targets, or every root-package
   theory when it has none), or every theory is under --all-checkpoints, or
   under --repl-on-failure, whose REPL starts from wherever a build fails.
   A check-only theory saves only a failed proof's prefix, as a passing
   dependency does: nothing builds on it. *)
fun checkpoint_target_node (options as {all_checkpoints, repl_on_failure, checkpoint_targets, ...} : build_options) node =
  (all_checkpoints orelse repl_on_failure orelse force_target_node checkpoint_targets node) andalso
  not (check_only_node options node)

(* An impure action never replays checkpoints: its script may compute
   different values on each run (a timestamp, a version string), and
   resuming past that code would restore the values of an earlier run. *)
fun checkpoint_policy_for_node (options as {skip_checkpoints, no_checkpoint_saves, checkpoint_seconds, proof_steps, new_ir, proof_scope, node_tactic_timeouts, heavy_tactic_timeout, trace_steps, repl_on_failure, trknl, promote_preload, ...} : build_options) project node =
  if HolbuildTacticTimeoutPolicy.includes_node proof_scope project node then
    let val timeout = effective_tactic_timeout proof_steps
                        (HolbuildTacticTimeoutPolicy.timeout_of node_tactic_timeouts (HolbuildBuildPlan.key node))
    in
    CheckpointPolicy {checkpoint = not skip_checkpoints andalso not (impure node),
                      theorem_checkpoints = not skip_checkpoints andalso not (impure node),
                      checkpoint_saves = not no_checkpoint_saves,
                      checkpoint_target = checkpoint_target_node options node,
                      checkpoint_seconds = checkpoint_seconds,
                      proof_steps = proof_steps,
                      new_ir = new_ir,
                      tactic_timeout = timeout,
                      heavy_tactic_timeout = heavy_budget heavy_tactic_timeout timeout,
                      trace_steps = proof_steps andalso trace_steps,
                      repl_on_failure = repl_on_failure,
                      trknl = trknl,
                      promote_preload = promote_preload,
                      check_only = check_only_node options node}
    end
  else
    CheckpointPolicy {checkpoint = false,
                      theorem_checkpoints = false,
                      checkpoint_saves = not no_checkpoint_saves,
                      checkpoint_target = checkpoint_target_node options node,
                      checkpoint_seconds = default_checkpoint_seconds,
                      proof_steps = false,
                      new_ir = false,
                      tactic_timeout = NONE,
                      heavy_tactic_timeout = NONE,
                      trace_steps = false,
                      repl_on_failure = false,
                      trknl = trknl,
                      promote_preload = promote_preload,
                      check_only = check_only_node options node}

(* Whether a cache entry's timeout contract serves NODE in this build. *)
fun node_cache_usable (options : build_options) project node =
  manifest_timeout_satisfies (#allow_cache_timeout_discrepancy options)
    (tactic_timeout (checkpoint_policy_for_node options project node))

fun proof_engine (CheckpointPolicy {proof_steps = false, ...}) = "plain_v1"
  | proof_engine (CheckpointPolicy {new_ir = true, ...}) = "proof_ir_v3"
  | proof_engine _ = "proof_steps_failed_fragment_span_v6"

(* The same for every node: action keys carry no proof policy. *)
fun build_config_lines_for_node _ _ _ = policy_config_lines no_checkpoint_policy

end
end

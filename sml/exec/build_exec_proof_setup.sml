structure HolbuildBuildExecProofSetup =
struct

local
  structure KV = HolbuildKVCodec
  structure Path = OS.Path
  structure Base = HolbuildBuildExecBase
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure TheoryCache = HolbuildBuildExecTheoryCache
in

fun clean_theory_node project plan node =
  (Base.clean_registered_extra_outputs project plan node;
   TheoryCache.remove_failed_cache_outputs false project node;
   List.app Storage.remove_checkpoint_family
     (Storage.tool_cache_checkpoint_families (Storage.checkpoint_base project node));
   Base.remove_file (TheoryCache.metadata_path project node);
   Base.remove_file (HolbuildBuildPlan.dependency_cache_path (HolbuildBuildPlan.source_of node)))

fun checkpoint_context_path dir proof_engine prefix_hash safe_name =
  Path.concat(Path.concat(Path.concat(dir, proof_engine), prefix_hash),
              safe_name ^ "_context.save")

fun theorem_failed_prefix_path base deps_key proof_engine safe_name =
  let val dir = Path.concat(Storage.theorem_checkpoint_root base,
                            Path.concat(Path.concat(deps_key, proof_engine), ".failed"))
  in Path.concat(dir, safe_name ^ "_failed_prefix.save") end

fun has_staged_termination (tc : HolbuildToolchain.t) =
  String.isSubstring "val complete_definition"
    (Base.read_text (Path.concat(#holdir tc, "src/num/termination/TotalDefn.sig")))
  handle Base.Error _ => false | IO.Io _ => false

fun discover_theorem_boundaries source_path source_text =
  HolbuildTheorySpans.scan source_path source_text

fun discover_theorem_boundaries_recovering source_path source_text =
  HolbuildTheorySpans.scan_with_recovery source_path source_text
  handle HolbuildTheoryCheckpoints.Error msg => raise Base.Error msg

fun discover_theorem_boundaries_strict source_path source_text =
  HolbuildTheorySpans.scan_strict source_path source_text
  handle HolbuildTheoryCheckpoints.Error msg => raise Base.Error msg

fun discover_termination_diagnostics_strict source_path source_text =
  HolbuildTheorySpans.scan_terminations_strict source_path source_text
  handle HolbuildTheoryCheckpoints.Error msg => raise Base.Error msg

fun discover_boundaries_and_terminations source_path source_text =
  HolbuildTheorySpans.scan_boundaries_and_terminations_recovering_strict source_path source_text
  handle HolbuildTheoryCheckpoints.Error msg => raise Base.Error msg

(* Context checkpoints hold the theorems saved so far, with their recorded
   locations; this names how those were recorded, so that states saved before
   staged scripts carried location pragmas are not resumed. *)
val theorem_location_schema = "source_pragmas_v1"

(* The holbuild sources compiled into a deps_loaded heap: those its preload
   uses before the save (write_preload), with ahead_load_runtime.sml for a
   child that loads ahead (write_ahead_preload).  A resume from the heap
   doesn't compile them again, so its key covers them and only them, and a
   release that changes only other runtime sources keeps every deps heap.
   The preload's and child policy's generated text isn't in a hashed file:
   changing what it leaves in the heap needs a version bump of the
   dependency context keys and of shared_heap_key, whose deps-key a worker
   with early cutoff takes from the remote dependency context. *)
val heap_runtime_source_files =
  HolbuildToolchain.runtime_files @ ["sml/checkpoint_save_runtime.sml", "sml/ahead_load_runtime.sml"]

(* The holbuild sources a theory child loads, directly or through the HOL
   analyser that instruments its script.  Checkpoints above the deps heap
   hold them, so their keys include them, and a worker runs only specs
   exported by holbuild with the same sources. *)
val runtime_source_files =
  heap_runtime_source_files @
  HolbuildProofRuntimeModule.sources @ ["sml/termination_checkpoint_runtime.sml"] @
  map (fn file => Base.normalize_path (Path.concat("sml/analyser", file)))
      HolbuildHolSharedCache.analyser_source_files

fun runtime_files_identity hash_file header files =
  let
    fun line rel =
      rel ^ " " ^ hash_file (Path.concat(HolbuildRuntimePaths.runtime_root (), rel))
  in
    HolbuildToolchain.hash_text (KV.render (header :: map line (Storage.sort_strings (Base.unique_strings files))))
  end

fun runtime_identity_with hash_file = runtime_files_identity hash_file "holbuild-runtime-v1" runtime_source_files

fun heap_runtime_identity_with hash_file = runtime_files_identity hash_file "holbuild-heap-runtime-v5" heap_runtime_source_files

val runtime_identity_memo : string option ref = ref NONE

fun runtime_identity () =
  case !runtime_identity_memo of
      SOME identity => identity
    | NONE =>
        let val identity = runtime_identity_with HolbuildHash.file_sha256
        in runtime_identity_memo := SOME identity; identity end

val heap_runtime_identity_memo : string option ref = ref NONE

fun heap_runtime_identity () =
  case !heap_runtime_identity_memo of
      SOME identity => identity
    | NONE =>
        let val identity = heap_runtime_identity_with HolbuildHash.file_sha256
        in heap_runtime_identity_memo := SOME identity; identity end

fun runtime_files_match hash_file =
  runtime_identity () = runtime_identity_with hash_file andalso
  heap_runtime_identity () = heap_runtime_identity_with hash_file

(* Context checkpoints also hold the theorem numbering HOL assigned so far.
   States saved while termination goals were derived by a second Hol_defn
   carry advanced numbering, so they are not resumed. *)
val termination_goal_schema = "in_tactic_v1"

fun theorem_checkpoint_key {kind, name, safe_name, boundary, deps_key, proof_engine, prefix_hash} =
  HolbuildToolchain.hash_text
    (KV.render
       ["holbuild-theorem-checkpoint-key-v2",
        "kind=" ^ kind,
        "name=" ^ name,
        "safe_name=" ^ safe_name,
        "boundary=" ^ Int.toString boundary,
        "deps_key=" ^ deps_key,
        "proof_engine=" ^ proof_engine,
        "prefix_key=" ^ prefix_hash,
        "theorem_locations=" ^ theorem_location_schema,
        "termination_goals=" ^ termination_goal_schema,
        "runtime=" ^ runtime_identity ()])

fun declaration_checkpoint_key {name, safe_name, boundary, deps_key, proof_engine, prefix_hash} =
  HolbuildToolchain.hash_text
    (KV.render
       ["holbuild-declaration-checkpoint-key-v1",
        "name=" ^ name,
        "safe_name=" ^ safe_name,
        "boundary=" ^ Int.toString boundary,
        "deps_key=" ^ deps_key,
        "proof_engine=" ^ proof_engine,
        "prefix_key=" ^ prefix_hash,
        "theorem_locations=" ^ theorem_location_schema,
        "termination_goals=" ^ termination_goal_schema,
        "runtime=" ^ runtime_identity ()])

fun proof_timeout_field proof_timeout = ("proof_timeout", TheoryCache.timeout_text proof_timeout)

fun checkpoint_context_ok kind deps_key proof_engine proof_timeout prefix_hash checkpoint_key =
  Base.checkpoint_ok_text kind
    [("deps_key", deps_key),
     ("proof_engine", proof_engine),
     proof_timeout_field proof_timeout,
     ("prefix_key", prefix_hash),
     ("checkpoint_key", checkpoint_key)]

(* Saved theorem locations retain a source path that differs from the package default. *)
fun script_prefix_key NONE NONE source_prefix_hash = source_prefix_hash
  | script_prefix_key inputs_key source_name source_prefix_hash =
      HolbuildToolchain.hash_text
        (KV.render
           (["holbuild-script-prefix-v1", "source_prefix=" ^ source_prefix_hash] @
            (case inputs_key of SOME key => ["extra_inputs=" ^ key] | NONE => []) @
            (case source_name of SOME name => ["source_name=" ^ name] | NONE => [])))

(* Failed-prefix heaps retain the proof runtime and its compiled tactic refs. *)
fun failed_prefix_ok kind proof_engine proof_timeout deps_key safe_name pre_hash header_hash =
  Base.checkpoint_ok_text "failed_prefix"
    ([("deps_key", deps_key),
      ("proof_engine", proof_engine),
      proof_timeout_field proof_timeout,
      ("safe_name", safe_name),
     ("pre_theorem_key", pre_hash),
     ("header_key", header_hash),
     ("failure_diagnostic_key", proof_engine ^ ":finish_goal_state_v3"),
     ("resume_schema_key", proof_engine ^ ":dependency_prefix_history_v4"),
     ("theorem_locations", theorem_location_schema),
     ("termination_goals", termination_goal_schema),
     ("runtime", runtime_identity ())] @
     (if kind = "termination" then [("proof_kind", kind), ("termination_resume", "staged_v1")] else []))

fun nondefault_source_name (action : Base.theory_action) =
  if #source_name action = HolbuildBuildPlan.default_source_name (#package action) (#relative_path action)
  then NONE
  else SOME (#source_name action)

fun proof_checkpoint_specs proof_engine proof_timeout base deps_key inputs_key source_name source
                           (proofs : (HolbuildTheoryCheckpoints.boundary * string option * (string * string) option) list) =
  let
    val hashes = HolbuildHash.prefix_sha256s source (map (fn (b, _, _) => #theorem_start b) proofs)
    fun spec ((boundary, termination_induction, proof_ir_plan), pre_theorem_hash) =
      let
        val {kind, name, safe_name, in_local, theorem_start, theorem_stop, boundary = boundary_pos,
             tactic_start, tactic_end, tactic_text, proof_attrs, proof_body, binds_smlname,
             prefix_hash = source_prefix_hash} = boundary
        val prefix_hash = script_prefix_key inputs_key source_name source_prefix_hash
        val (context_path, context_ok, checkpoint_key) =
          if kind = "termination" then ("", "", "")
          else
            let
              val key = theorem_checkpoint_key {kind = kind, name = name, safe_name = safe_name,
                                                boundary = boundary_pos, deps_key = deps_key,
                                                proof_engine = proof_engine, prefix_hash = prefix_hash}
            in
              (checkpoint_context_path (Storage.theorem_checkpoints_for_deps_root base deps_key)
                 proof_engine prefix_hash safe_name,
               checkpoint_context_ok "theorem_context" deps_key proof_engine proof_timeout prefix_hash key,
               key)
            end
        val header_hash =
          HolbuildToolchain.hash_text (String.substring(source, theorem_start, tactic_start - theorem_start))
        val pre_hash = script_prefix_key inputs_key source_name pre_theorem_hash
        val path_name = if kind = "termination" then "termination-" ^ safe_name else safe_name
      in
        {kind = kind, name = name, safe_name = safe_name, in_local = in_local,
         termination_induction = termination_induction, theorem_start = theorem_start,
         theorem_stop = theorem_stop, boundary = boundary_pos,
         tactic_start = tactic_start, tactic_end = tactic_end,
         tactic_text = tactic_text, proof_attrs = proof_attrs, proof_body = proof_body, binds_smlname = binds_smlname,
         prefix_hash = prefix_hash, context_path = context_path, context_ok = context_ok,
         failed_prefix_path = theorem_failed_prefix_path base deps_key proof_engine path_name,
         failed_prefix_ok = failed_prefix_ok kind proof_engine proof_timeout deps_key safe_name pre_hash header_hash,
         deps_key = deps_key, checkpoint_key = checkpoint_key,
         proof_ir_plan = Option.map #1 proof_ir_plan,
         proof_ir_factories = Option.map #2 proof_ir_plan}
      end
  in ListPair.map spec (proofs, hashes) end

fun theorem_checkpoint_specs proof_engine proof_timeout base deps_key inputs_key source_name source plans boundaries =
  if length plans = length boundaries then
    proof_checkpoint_specs proof_engine proof_timeout base deps_key inputs_key source_name source
      (ListPair.map (fn (boundary, plan) => (boundary, NONE, plan)) (boundaries, plans))
  else raise Base.Error "internal error: proof-IR plan count does not match theorem boundary count"

fun termination_checkpoint_specs proof_engine proof_timeout base deps_key inputs_key source_name source terminations =
  let
    fun proof ({name, safe_name, in_local, induction, definition_start, definition_stop, boundary,
                tactic_start, tactic_end, tactic_text, proof_body, proof_ir_plan, ...} : HolbuildTheoryCheckpoints.termination) =
      if in_local orelse induction = "" orelse not (Option.isSome proof_ir_plan) then NONE
      else SOME ({kind = "termination", name = name, safe_name = safe_name, in_local = in_local,
                  theorem_start = definition_start, theorem_stop = definition_stop, boundary = boundary,
                  tactic_start = tactic_start, tactic_end = tactic_end, tactic_text = tactic_text,
                  proof_attrs = [], proof_body = proof_body, binds_smlname = false, prefix_hash = ""}, SOME induction, proof_ir_plan)
  in
    proof_checkpoint_specs proof_engine proof_timeout base deps_key inputs_key source_name source
      (List.mapPartial proof terminations)
  end

fun declaration_checkpoint_specs proof_engine proof_timeout base deps_key inputs_key source_name source terminations =
  ListPair.map (fn (({name, safe_name, definition_start, boundary, ...} : HolbuildTheoryCheckpoints.termination),
                    source_prefix_hash) =>
          let
            val prefix_hash = script_prefix_key inputs_key source_name source_prefix_hash
            val checkpoint_key = declaration_checkpoint_key {name = name, safe_name = safe_name,
                                                             boundary = boundary, deps_key = deps_key,
                                                             proof_engine = proof_engine,
                                                             prefix_hash = prefix_hash}
          in
            {name = name, safe_name = safe_name,
             definition_start = definition_start, boundary = boundary,
             prefix_hash = prefix_hash,
             context_path = checkpoint_context_path (Storage.declaration_checkpoints_for_deps_root base deps_key)
                                                    proof_engine prefix_hash safe_name,
             context_ok = checkpoint_context_ok "definition_context" deps_key proof_engine proof_timeout prefix_hash checkpoint_key,
             deps_key = deps_key,
             checkpoint_key = checkpoint_key}
          end)
      (terminations,
       HolbuildHash.prefix_sha256s source
         (map (fn ({boundary, ...} : HolbuildTheoryCheckpoints.termination) => boundary) terminations))

(* Preload names must be stable across checkout paths. *)
fun preload_order_lines plan node =
  map (fn Base.LoadTheory name => "external_theory " ^ name
        | Base.LoadLibrary name => "external_lib " ^ name
        | Base.LoadObject name => "project_load " ^ name)
      (Base.preloads plan node (fn dep => Base.package dep ^ ":" ^ HolbuildBuildPlan.relative_path dep))

(* Whether preload_order_lines names a HOL module. *)
fun preloads_module lines =
  let val lines = Binaryset.addList (Binaryset.empty String.compare, lines)
  in
    fn name => Binaryset.member (lines, "external_theory " ^ name) orelse
               Binaryset.member (lines, "external_lib " ^ name)
  end

fun project_input_line key input_key = "project " ^ key ^ " " ^ input_key

fun dependency_input_line keys dep =
  project_input_line (HolbuildBuildPlan.key dep) (HolbuildBuildPlan.input_key_for keys dep)

(* Deps heaps include the heap runtime. Artifact action keys are independent of it. *)
fun dependency_input_header toolchain_key =
  ["holbuild-dependency-context-v4", "toolchain_key=" ^ toolchain_key,
   "runtime=" ^ heap_runtime_identity ()]

fun dependency_input_digest_for_order toolchain_key project_lines preload_order =
  HolbuildToolchain.hash_text
    (KV.render (dependency_input_header toolchain_key @ project_lines @ preload_order))

(* The project chunks already include their terminating newlines. *)
fun dependency_input_digest_for_chunks toolchain_key =
  let val header = KV.render (dependency_input_header toolchain_key)
  in fn project_chunks => fn preload_order =>
    HolbuildToolchain.hash_chunks
      (header :: (project_chunks @ (if null preload_order then [] else [KV.render preload_order])))
  end

fun dependency_input_digest toolchain_key plan node project_lines =
  dependency_input_digest_for_order toolchain_key project_lines (preload_order_lines plan node)

(* The dependency context keyed on the dependencies' input keys.  Remote
   action specs and key dumps use this one: it is known before anything is
   built. *)
fun dependency_input_context_key toolchain_key plan keys node =
  let
    val project_deps = HolbuildBuildPlan.transitive_project_deps plan node
    val project_lines = map (dependency_input_line keys) project_deps
    (* The plan may be reused with a different input-key map.  Include the
       relevant map entries in the memo discriminator, not just the toolchain:
       their hash, since the plan keeps the discriminator of every node and
       their text lists the node's whole closure. *)
    val context_id = HolbuildToolchain.hash_text (KV.join (toolchain_key :: project_lines))
  in
    case HolbuildBuildPlan.cached_dependency_context_key plan node context_id of
        SOME key => key
      | NONE =>
          let
            val key = dependency_input_digest toolchain_key plan node project_lines
          in
            HolbuildBuildPlan.remember_dependency_context_key plan node context_id key;
            key
          end
  end

fun deps_checkpoint_ok_text deps_key =
  Base.checkpoint_ok_text "deps_loaded" [("deps_key", deps_key)]

fun deps_checkpoint_exists path deps_key =
  HolbuildCheckpointStore.ok_matches Base.warn path [("kind", "deps_loaded"), ("deps_key", deps_key)]

fun checkpoint_timeout_satisfies requested_timeout path =
  case Storage.current_metadata (path ^ ".ok") of
      NONE => TheoryCache.timeout_satisfies requested_timeout TheoryCache.legacy_default_proof_timeout
    | SOME text =>
        TheoryCache.proof_timeout_field_satisfies false requested_timeout
          (TheoryCache.parse_proof_timeout_field (KV.lines text) "proof_timeout")

fun theorem_context_checkpoint_exists requested_timeout base (checkpoint : HolbuildTheoryCheckpoints.checkpoint) =
  let val deps_loaded = Storage.deps_loaded_path base (#deps_key checkpoint)
  in
    #context_path checkpoint <> "" andalso not (#in_local checkpoint) andalso
    deps_checkpoint_exists deps_loaded (#deps_key checkpoint) andalso
    HolbuildCheckpointStore.ok_matches Base.warn (#context_path checkpoint)
      [("kind", "theorem_context"),
       ("deps_key", #deps_key checkpoint),
       ("prefix_key", #prefix_hash checkpoint),
       ("checkpoint_key", #checkpoint_key checkpoint)] andalso
    checkpoint_timeout_satisfies requested_timeout (#context_path checkpoint)
  end

fun declaration_context_checkpoint_exists requested_timeout base (checkpoint : HolbuildTheoryCheckpoints.declaration_checkpoint) =
  let val deps_loaded = Storage.deps_loaded_path base (#deps_key checkpoint)
  in
    deps_checkpoint_exists deps_loaded (#deps_key checkpoint) andalso
    HolbuildCheckpointStore.ok_matches Base.warn (#context_path checkpoint)
      [("kind", "definition_context"),
       ("deps_key", #deps_key checkpoint),
       ("prefix_key", #prefix_hash checkpoint),
       ("checkpoint_key", #checkpoint_key checkpoint)] andalso
    checkpoint_timeout_satisfies requested_timeout (#context_path checkpoint)
  end

fun theorem_replay_candidates requested_timeout base checkpoints =
  List.mapPartial
    (fn checkpoint =>
        if theorem_context_checkpoint_exists requested_timeout base checkpoint then
          SOME {boundary = #boundary checkpoint, path = #context_path checkpoint,
                safe_name = #safe_name checkpoint, kind = "theorem-context",
                failure_checkpoints = [#context_path checkpoint]}
        else NONE)
    checkpoints

fun declaration_replay_candidates requested_timeout base checkpoints =
  List.mapPartial
    (fn checkpoint =>
        if declaration_context_checkpoint_exists requested_timeout base checkpoint then
          SOME {boundary = #boundary checkpoint, path = #context_path checkpoint,
                safe_name = #safe_name checkpoint, kind = "definition-context",
                failure_checkpoints = [#context_path checkpoint]}
        else NONE)
    checkpoints

fun best_replay_candidate requested_timeout base theorem_checkpoints declaration_checkpoints =
  case theorem_replay_candidates requested_timeout base theorem_checkpoints @
       declaration_replay_candidates requested_timeout base declaration_checkpoints of
      [] => NONE
    | first :: rest => SOME (List.foldl (fn (a, b) => if #boundary a >= #boundary b then a else b) first rest)

fun strict_nonnegative_int text =
  if text <> "" andalso CharVector.all Char.isDigit text then
    (Int.fromString text handle Overflow => NONE)
  else NONE

fun failed_prefix_metadata limit path =
  case Storage.current_metadata (path ^ ".meta") of
      NONE => NONE
    | SOME text =>
        let
          val lines = KV.lines text
          fun value key = KV.find key lines
          fun within_limit max_prefix_end =
            case limit of NONE => true | SOME max_end => max_prefix_end <= max_end
        in
          case (value "proof_ir_failed_prefix_version", value "step_count", value "prefix_end",
                value "max_prefix_end", value "path", value "focus", value "prefix_signature", value "history_count") of
              (SOME "6", SOME steps, SOME last, SOME maximum, SOME _, SOME _, prefix_signature, SOME _) =>
                (case (strict_nonnegative_int steps, strict_nonnegative_int last, strict_nonnegative_int maximum) of
                     (SOME step_count, SOME prefix_end, SOME max_prefix_end) =>
                       if (step_count = 0 orelse Option.isSome prefix_signature) andalso
                          prefix_end <= max_prefix_end andalso within_limit max_prefix_end
                       then SOME step_count else NONE
                   | _ => NONE)
            | _ => NONE
        end

fun without_proof_timeout text =
  KV.render
    (List.filter (fn line => not (String.isPrefix "proof_timeout=" line))
                 (KV.lines text))

fun checkpoint_ok_text_matches_ordered requested_timeout path expected_text =
  Storage.checkpoint_exists path andalso
  (case Storage.current_metadata (path ^ ".ok") of
       SOME text => without_proof_timeout text = without_proof_timeout expected_text andalso
                    checkpoint_timeout_satisfies requested_timeout path
     | NONE => false)

fun failed_prefix_checkpoint requested_timeout limit (checkpoint : HolbuildTheoryCheckpoints.checkpoint) =
  if #in_local checkpoint orelse not (null (#proof_attrs checkpoint)) then NONE
  else if checkpoint_ok_text_matches_ordered requested_timeout (#failed_prefix_path checkpoint) (#failed_prefix_ok checkpoint) then
    case failed_prefix_metadata (Option.map (fn offset => offset - #tactic_start checkpoint) limit)
                                (#failed_prefix_path checkpoint) of
        SOME step_count => SOME {checkpoint = checkpoint, step_count = step_count}
      | NONE => NONE
  else NONE

(* What a tactic timeout of this proof depends on.
   HolbuildProofRuntime.repeat_timeout_marker hashes the same. *)
fun timeout_inputs_hash heavy_timeout (checkpoint : HolbuildTheoryCheckpoints.checkpoint) =
  HolbuildHash.string_sha256 (String.concatWith "\n"
    [#tactic_text checkpoint, #failed_prefix_ok checkpoint, TheoryCache.timeout_text heavy_timeout])

(* A failed prefix lists, after its version line, the proof inputs that timed
   out resuming from it.  Only those header lines are read: the rest of the
   .meta can be large. *)
fun failed_prefix_repeats_timeout heavy_timeout (checkpoint : HolbuildTheoryCheckpoints.checkpoint) =
  let
    val marker = "timeout_tactic=" ^ timeout_inputs_hash heavy_timeout checkpoint ^ "\n"
    val input = TextIO.openIn (#failed_prefix_path checkpoint ^ ".meta")
    fun listed () =
      case TextIO.inputLine input of
          SOME line => line = marker orelse (String.isPrefix "timeout_tactic=" line andalso listed ())
        | NONE => false
  in
    (ignore (TextIO.inputLine input); listed ()) before TextIO.closeIn input
  end
  handle IO.Io _ => false

fun remove_failed_prefix_checkpoints (checkpoints : HolbuildTheoryCheckpoints.checkpoint list) =
  List.app (fn {in_local, failed_prefix_path, ...} =>
    if in_local then () else Base.remove_checkpoint failed_prefix_path) checkpoints

fun later_failed_prefix_candidate (a, b) =
  if #boundary (#checkpoint a) >= #boundary (#checkpoint b) then a else b

fun latest_failed_prefix [] = NONE
  | latest_failed_prefix (first :: rest) = SOME (List.foldl later_failed_prefix_candidate first rest)

fun best_failed_prefix_checkpoint requested_timeout checkpoints =
  latest_failed_prefix (List.mapPartial (failed_prefix_checkpoint requested_timeout NONE) checkpoints)

fun best_resumable_failed_prefix_checkpoint requested_timeout heavy_timeout limit checkpoints =
  let
    fun resumable {checkpoint, ...} =
      not (failed_prefix_repeats_timeout heavy_timeout checkpoint) orelse
      (HolbuildStatus.message_stdout
          ("holbuild resume: not resuming " ^ #name checkpoint ^
           " from its failed-prefix checkpoint: this proof already timed out from it\n");
       false)
  in
    latest_failed_prefix (List.filter resumable
      (List.mapPartial (failed_prefix_checkpoint requested_timeout limit) checkpoints))
  end

datatype force_level = ForceNone | ForceTargets | ForceProject | ForceAll

type build_options = {use_cache : bool, force : force_level, force_targets : string list, checkpoint_targets : string list, check_only_targets : string list, skip_checkpoints : bool, no_checkpoint_saves : bool, checkpoint_seconds : real, proof_steps : bool, proof_scope : HolbuildTacticTimeoutPolicy.proof_scope, node_tactic_timeouts : HolbuildTacticTimeoutPolicy.timeouts, heavy_tactic_timeout : real option option, scan_failures : real option, trace_steps : bool, repl_on_failure : bool, emit_output_hashes : bool, allow_cache_timeout_discrepancy : bool, strict_cache_timeout_targets : string Binaryset.set option, trknl : bool, restore_only : bool, fail_fast : bool, all_checkpoints : bool, promote_preload : bool, probes_may_follow : bool, goal_differences : bool}

(* checkpoint: the theory restores checkpoints and saves them at all.
   theorem_checkpoints: it also saves them per theorem and definition, and
   on a failed proof.  checkpoint_target: it is one of the build's targets
   (any theory under --all-checkpoints or --repl-on-failure), which saves
   its deps_loaded state and its theorem and definition contexts as it
   runs; any other theory saves only a failed proof's prefix, so a passing
   dependency pays for no checkpoint.  checkpoint_seconds: build's
   --checkpoint-seconds, the least time between two context saves.
   promote_preload: a theory without checkpoints moves a large preload out
   of the heap --max-heap limits (write_plain_preload); only check's
   prebuild asks for it.  check_only: build --check-only runs the theory
   for its verdict alone; it exports nothing, and installs, caches and
   publishes no outputs.  checkpoint_saves: false under build
   --no-checkpoint-saves, which restores checkpoints as checkpoint says but
   saves, removes and publishes none. *)
datatype checkpoint_policy =
  CheckpointPolicy of {checkpoint : bool, theorem_checkpoints : bool, checkpoint_saves : bool, checkpoint_target : bool, checkpoint_seconds : real, proof_steps : bool, tactic_timeout : real option, heavy_tactic_timeout : real option, scan_failures : real option, trace_steps : bool, repl_on_failure : bool, trknl : bool, promote_preload : bool, check_only : bool, probe_points : bool, goal_differences : bool}

val default_checkpoint_seconds = 2.0

val no_checkpoint_policy =
  CheckpointPolicy {checkpoint = false, theorem_checkpoints = false, checkpoint_saves = true, checkpoint_target = false, checkpoint_seconds = default_checkpoint_seconds, proof_steps = false, tactic_timeout = NONE, heavy_tactic_timeout = NONE, scan_failures = NONE, trace_steps = false, repl_on_failure = false, trknl = false, promote_preload = false, check_only = false, probe_points = false, goal_differences = false}

fun checkpoint_enabled (CheckpointPolicy {checkpoint, ...}) = checkpoint
fun theorem_checkpoints_enabled (CheckpointPolicy {theorem_checkpoints, ...}) = theorem_checkpoints
fun checkpoint_saves_enabled (CheckpointPolicy {checkpoint_saves, ...}) = checkpoint_saves
fun theorem_saves_enabled policy = theorem_checkpoints_enabled policy andalso checkpoint_saves_enabled policy
fun checkpoint_target_enabled (CheckpointPolicy {checkpoint_target, ...}) = checkpoint_target
fun saves_progress (policy as CheckpointPolicy {checkpoint_target, probe_points, ...}) =
  checkpoint_enabled policy andalso (checkpoint_target orelse probe_points) andalso checkpoint_saves_enabled policy
fun context_checkpoints_enabled policy = theorem_checkpoints_enabled policy andalso saves_progress policy
fun checkpoint_seconds (CheckpointPolicy {checkpoint_seconds, ...}) = checkpoint_seconds
fun proof_steps_enabled (CheckpointPolicy {proof_steps, ...}) = proof_steps
fun tactic_timeout (CheckpointPolicy {tactic_timeout, ...}) = tactic_timeout
fun heavy_tactic_timeout (CheckpointPolicy {heavy_tactic_timeout, ...}) = heavy_tactic_timeout
type proof_timeouts = {normal : real option, heavy : real option}
fun proof_timeouts policy : proof_timeouts =
  {normal = tactic_timeout policy, heavy = heavy_tactic_timeout policy}
fun proof_timeouts_satisfy (requested : proof_timeouts) (saved : proof_timeouts) =
  TheoryCache.timeout_satisfies (#normal requested) (#normal saved) andalso
  TheoryCache.timeout_satisfies (#heavy requested) (#heavy saved)
fun scan_failures (CheckpointPolicy {scan_failures, ...}) = scan_failures
fun without_probes
    (CheckpointPolicy {checkpoint, theorem_checkpoints, checkpoint_saves, checkpoint_target,
      checkpoint_seconds, proof_steps, tactic_timeout, heavy_tactic_timeout, trace_steps,
      repl_on_failure, trknl, promote_preload, check_only, scan_failures, goal_differences, ...}) =
  CheckpointPolicy {checkpoint = checkpoint, theorem_checkpoints = theorem_checkpoints,
    checkpoint_saves = checkpoint_saves, checkpoint_target = checkpoint_target,
    checkpoint_seconds = checkpoint_seconds, proof_steps = proof_steps, tactic_timeout = tactic_timeout,
    heavy_tactic_timeout = heavy_tactic_timeout, trace_steps = trace_steps,
    repl_on_failure = repl_on_failure, trknl = trknl, promote_preload = promote_preload,
    check_only = check_only, probe_points = false, scan_failures = scan_failures, goal_differences = goal_differences}

(* The same policy for a theory that isn't a target: it saves only a failed
   proof's prefix. *)
fun without_checkpoint_target
    (CheckpointPolicy {checkpoint, theorem_checkpoints, checkpoint_saves, checkpoint_seconds, proof_steps,
      tactic_timeout, heavy_tactic_timeout, trace_steps, repl_on_failure, trknl, promote_preload, check_only,
      scan_failures, probe_points, goal_differences, ...}) =
  CheckpointPolicy {checkpoint = checkpoint, theorem_checkpoints = theorem_checkpoints,
    checkpoint_saves = checkpoint_saves, checkpoint_target = false,
    checkpoint_seconds = checkpoint_seconds, proof_steps = proof_steps, tactic_timeout = tactic_timeout,
    heavy_tactic_timeout = heavy_tactic_timeout, trace_steps = trace_steps,
    repl_on_failure = repl_on_failure, trknl = trknl, promote_preload = promote_preload,
    check_only = check_only, probe_points = probe_points, scan_failures = scan_failures, goal_differences = goal_differences}

fun trace_steps (CheckpointPolicy {trace_steps, ...}) = trace_steps
fun repl_on_failure (CheckpointPolicy {repl_on_failure, ...}) = repl_on_failure
fun trknl_enabled (CheckpointPolicy {trknl, ...}) = trknl
fun promotes_preload (CheckpointPolicy {promote_preload, ...}) = promote_preload
fun checks_only (CheckpointPolicy {check_only, ...}) = check_only
fun goal_differences (CheckpointPolicy {goal_differences, ...}) = goal_differences
fun probe_points_enabled (CheckpointPolicy {probe_points, ...}) = probe_points
fun checked_evidence_enabled policy =
  probe_points_enabled policy orelse (checkpoint_enabled policy andalso isSome (Base.session_checkpoints ()))

fun session_records_nothing policy =
  isSome (Base.session_checkpoints ()) andalso not (checkpoint_saves_enabled policy) andalso
  not (probe_points_enabled policy) andalso not (isSome (scan_failures policy))

(* A state can remember the tool cache and scratch files its script was given,
   so a state made with them is only for a run that is given the same ones.
   One made without them suits any run.  A session run that records nothing
   looks for those alone: its own states never reach a later run. *)
fun resume_inputs policy =
  if session_records_nothing policy then TheoryCache.no_script_inputs else TheoryCache.script_inputs ()

fun preparation_recheck () = OS.Process.getEnv "HOLBUILD_REMOTE_PREPARATION_RECHECK" = SOME "1"
fun timed_declarations policy = checked_evidence_enabled policy orelse preparation_recheck ()

fun without_checkpoints (CheckpointPolicy {checkpoint_saves, checkpoint_target, checkpoint_seconds, proof_steps, tactic_timeout, heavy_tactic_timeout, scan_failures, trace_steps, repl_on_failure, trknl, promote_preload, check_only, probe_points, goal_differences, ...}) =
  CheckpointPolicy {checkpoint = false, theorem_checkpoints = false, checkpoint_saves = checkpoint_saves,
                    checkpoint_target = checkpoint_target, checkpoint_seconds = checkpoint_seconds,
                    proof_steps = proof_steps, tactic_timeout = tactic_timeout,
                    heavy_tactic_timeout = heavy_tactic_timeout, scan_failures = scan_failures, trace_steps = trace_steps,
                    repl_on_failure = repl_on_failure, trknl = trknl,
                    promote_preload = promote_preload, check_only = check_only, probe_points = probe_points, goal_differences = goal_differences}

fun bool_text true = "true"
  | bool_text false = "false"

(* 2: before 0.13.11 a theory's .dat listed its parents in load order, so one
   key could name several outputs, and a cached child could disagree with the
   cached parent under its parent's key.
   3: the hash literal in Theory.sml, which children record for the parent,
   is the digest of the .dat without its proof-dependent parts, not the
   file's SHA-1, so an entry from before disagrees with every child built
   after.
   4: a theory's generated .uo lists its parents and ML dependencies in
   Holmake's load order, not parents by name and then ML dependencies, so a
   dependent's entry from before was built loading them in another order.
   5: 0.14.100 merged DISK_THM into the oracles of a proved theorem that
   uses no theorem from disk, in the hash literal, so an entry from before
   carries another literal than a rebuild of its key: a child restored
   against one misfits the other, and a stronger rebuild can't publish over
   it.  tests/cases/theory-dat-reproducible pins the literal of such a
   theorem with this version, so a digest change must bump it. *)
val theory_manifest_version = "5"

(* Final theory artifacts are semantic products of source bytes, resolved deps,
   toolchain, and declared action policy. Execution strategy is deliberately not
   part of this key: proof_steps/checkpoint/tactic-timeout affect inspectability and
   replay/debug behavior, not the identity of the generated .uo/.ui/.dat bundle.
   Checkpoint files carry their own validity in the filesystem and .ok metadata. *)
fun policy_config_lines _ =
  ["theory_manifest_version=" ^ theory_manifest_version]

(* Runs `work` on each item added, on up to `limit` background threads, in
   the order added; an item added while fewer than `limit` run starts at
   once.  Returns {add, drain, stop}: drain waits for all added work; stop drops
   the items not yet started and waits for those in flight.  Failures are
   silent: for a prefetch, the demand restore of the same key retries and
   reports. *)
local
fun background_pool wrap limit work =
  let
    val front = ref [] and back = ref []
    val active = ref 0
    val stopped = ref false
    val mutex = Mutex.mutex ()
    val idle = ConditionVar.conditionVar ()
    fun with_lock f =
      (Mutex.lock mutex; f () before Mutex.unlock mutex)
      handle e => (Mutex.unlock mutex; raise e)
    fun pop () =
      case !front of
          item :: rest => (front := rest; SOME item)
        | [] =>
            case rev (!back) of
                [] => NONE
              | item :: rest => (front := rest; back := []; SOME item)
    (* A thread ends only once nothing is queued, under the lock add takes,
       so no added item is left behind. *)
    fun worker item =
      ((work item handle _ => ());
       case with_lock (fn () => case pop () of
                                    NONE => (active := !active - 1;
                                             if !active = 0 then ConditionVar.broadcast idle else ();
                                             NONE)
                                  | next => next) of
           SOME next => worker next
         | NONE => ())
    fun add item =
      if with_lock (fn () =>
           if !stopped then false
           else if !active < limit then (active := !active + 1; true)
           else (back := item :: !back; false))
      then ignore (Thread.fork (wrap (fn () => worker item), []))
           handle e => (with_lock (fn () => (active := !active - 1;
                                             if !active = 0 then ConditionVar.broadcast idle else ()));
                        raise e)
      else ()
    fun wait_locked () =
      if !active > 0 then (ConditionVar.wait (idle, mutex); wait_locked ()) else ()
    fun wait () = with_lock wait_locked
    fun stop () =
      (with_lock (fn () => (stopped := true; front := []; back := [])); wait ())
  in
    {add = add, drain = wait, stop = stop}
  end

in
fun start_background_pool limit work = background_pool (fn worker => worker) limit work

(* Raise the first failure in input order. Skip later items that have yet
   to start. *)
fun parallel_all width work items =
  case items of
      [] => ()
    | [item] => work item
    | _ =>
        let
          val failure = ref NONE
          val mutex = Mutex.mutex ()
          fun with_lock f = (Mutex.lock mutex; f () before Mutex.unlock mutex)
          fun after_failure i =
            with_lock (fn () => case !failure of SOME (j, _) => j < i | NONE => false)
          fun note i e =
            with_lock (fn () =>
              case !failure of
                  SOME (j, _) => if j < i then () else failure := SOME (i, e)
                | NONE => failure := SOME (i, e))
          fun run (i, item) = if after_failure i then () else work item handle e => note i e
          val stats = HolbuildCacheRequestStats.inherit_scope ()
          val required = HolbuildRemoteCache.reads_required ()
          val revalidating = HolbuildRemoteCache.reads_revalidate ()
          fun with_scope enabled apply f = if enabled then apply f else f ()
          fun wrap worker = stats (fn () =>
            with_scope required HolbuildRemoteCache.required (fn () =>
              with_scope revalidating HolbuildRemoteCache.revalidating worker))
          val {add, drain, stop} = background_pool wrap width run
        in
          (List.app add (ListPair.zip (List.tabulate (length items, fn i => i), items)); drain ())
          handle e => (stop (); raise e);
          case !failure of SOME (_, e) => raise e | NONE => ()
        end
end

fun batches size items =
  if length items <= size then [items]
  else List.take (items, size) :: batches size (List.drop (items, size))

fun parallel_batches width process items =
  let val work = map (fn batch => (batch, ref [])) (batches 256 items)
  in
    parallel_all width (fn (batch, results) => results := process batch) work;
    List.concat (map (op ! o #2) work)
  end

(* PREPARE () gives each batch a function of its own, with its own scratch. *)
fun parallel_map width prepare = parallel_batches width (fn batch => map (prepare ()) batch)

(* The files a node hands its dependents, by role, plus a line for what they
   don't show.  A theory hands over its generated files, its load manifests
   (which carry its ML dependencies), its kernel trace if it has one, and its
   extra outputs.  An ML library's load manifest only names its source, so a
   library's own inputs stand in for its content.  What a dependency loads in
   turn is in the dependent's closure too, with its own digest. *)
fun output_digest_parts has_trace toolchain_key plan node =
  let
    (* HOL's loader reads the remapped copies, which are separate files. *)
    fun with_remapped files =
      files @ map (fn (role, path, owner) => ("remapped " ^ role, Base.hfs_remapped_path path, owner)) files
    fun owner path package_relative loads = SOME {path = path, package_relative = package_relative, loads = loads}
    val extras =
      ListPair.map (fn (declaration, path) => ("extra " ^ declaration, path, NONE))
        (Base.source_extra_output_declarations plan node, Base.source_extra_output_paths plan node)
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.TheoryScript =>
          let
            val {sig_path, sml_path, data_path, theory_ui, theory_uo, ...} = Base.theory_outputs node
            val trace_path = Base.drop_suffix ".dat" data_path ^ ".tr.gz"
          in
            ([], with_remapped
                   ([("dat", data_path, NONE), ("sig", sig_path, NONE), ("sml", sml_path, NONE),
                     ("ui", theory_ui, owner sig_path NONE (fn () => [])),
                     ("uo", theory_uo, owner sml_path NONE (fn () => []))] @
                    (if has_trace trace_path then [("trace", trace_path, NONE)] else [])) @
                 extras)
          end
      | _ =>
          let
            val source = Base.source_file node
            val relative = HolbuildBuildPlan.relative_path node
            fun loads from () =
              map Base.load_name
                (Base.ordered_loads plan from Base.load_stem (HolbuildBuildPlan.direct_project_deps plan from))
            fun signature_path path = Path.base path ^ ".sig"
            val sig_source = signature_path source
            fun signature_loads () =
              case List.find (fn candidate => Base.source_file candidate = sig_source)
                     (HolbuildBuildPlan.lookup plan (Base.logical_name node)) of
                  SOME signature_node => loads signature_node ()
                | NONE => []
            fun object path =
              let
                val source_owner =
                  if Base.has_suffix ".ui" path then owner sig_source (SOME (signature_path relative)) signature_loads
                  else owner source (SOME relative) (loads node)
              in
                ("object", path, source_owner)
              end
          in
            (["self " ^ HolbuildBuildPlan.self_input_key plan
                          (fn _ => policy_config_lines no_checkpoint_policy) toolchain_key node],
             with_remapped (map object (#objects (Base.source_artifacts node))) @ extras)
          end
  end

fun output_digest lines =
  HolbuildToolchain.hash_text (KV.render ("holbuild-output-digest-v1" :: lines))

fun cache_output_digest project toolchain_key plan node theory =
  let
    val root = Base.project_artifact_root project
    val (trace, theory_hash, manifests) =
      case theory of
          SOME {dat, sig_hash, sml_hash, trace_hash, extra_hashes, parents, mldeps} =>
            (isSome trace_hash,
             [("dat", dat), ("sig", sig_hash), ("sml", sml_hash)] @
             (case trace_hash of NONE => [] | SOME hash => [("trace", hash)]) @
             map (fn (name, hash) => ("extra " ^ name, hash)) extra_hashes,
             TheoryCache.theory_load_manifests plan node {parents = parents, mldeps = mldeps})
        | NONE => (false, [], [])
    val (lines, files) = output_digest_parts (fn _ => trace) toolchain_key plan node
    val (_, possible_trace) = output_digest_parts (fn _ => true) toolchain_key plan node
    (* Respect installed outputs, whose contents can differ from the cache. *)
    val _ = if List.exists (fn (_, path, _) => Storage.file_exists path) possible_trace
            then raise Base.Error "dependency outputs already installed" else ()
    fun object_lines path =
        case #kind (HolbuildBuildPlan.source_of node) of
            HolbuildSourceIndex.Sml =>
              if Base.has_suffix ".ui" path then
                (case List.find (fn candidate =>
                   #kind (HolbuildBuildPlan.source_of candidate) = HolbuildSourceIndex.Sig andalso
                   Base.package candidate = Base.package node)
                   (HolbuildBuildPlan.lookup plan (Base.logical_name node)) of
                     SOME signature_node => Base.sml_like_manifest_lines plan signature_node (fn stem => stem)
                   | NONE => [])
              else Base.sml_like_manifest_lines plan node (fn stem => stem)
          | _ => Base.sml_like_manifest_lines plan node (fn stem => stem)
    fun file_line (role, path, owner) =
      let
        val remapped = String.isPrefix "remapped " role
        val original_role = if remapped then String.extract (role, size "remapped ", NONE) else role
        val hash =
          case owner of
              SOME owner =>
                let
                  val manifest =
                    if isSome theory then
                      #2 (valOf (List.find (fn (name, _) =>
                          (if remapped then Base.hfs_remapped_path name else name) = path) manifests))
                    else object_lines path
                in Base.load_manifest_hash root (SOME owner) (Base.manifest_text manifest) end
            | NONE => #2 (valOf (List.find (fn (name, _) => name = original_role) theory_hash))
      in role ^ " " ^ hash end
  in output_digest (lines @ map file_line files) end

(* Files are often out of the page cache, so parallel reads avoid waiting for each in turn. *)
fun files_sha256_in_parallel root files =
  let
    fun binary (_, _, owner) = not (Option.isSome owner)
    fun hash_chunk files =
      let
        val hashes = HolbuildHash.files_sha256 (map #2 (List.filter binary files))
        fun add ((_, path, SOME owner), (hashes, result)) =
              (hashes, Base.load_manifest_hash root (SOME owner) (Base.read_text path) :: result)
          | add (_, (hashes, result)) = (tl hashes, hd hashes :: result)
      in
        rev (#2 (List.foldl add (hashes, []) files))
      end
  in parallel_batches 8 hash_chunk files end

fun output_digests project toolchain_key plan nodes =
  let
    val parts =
      List.mapPartial
        (fn node =>
            let val (lines, files) = output_digest_parts Storage.file_exists toolchain_key plan node
            in
              if List.all (fn (_, path, _) => Storage.file_exists path) files
              then SOME (node, lines, files)
              else NONE
            end
            handle e as HolbuildGenerators.Forbidden _ => raise e | _ => NONE)
        nodes
    (* Use the .dat digest HOL records in its children. *)
    fun is_dat (role, _, _) = role = "dat" orelse role = "remapped dat"
    val hashes =
      files_sha256_in_parallel (Base.project_artifact_root project)
        (List.concat (map (fn (_, _, files) => List.filter (not o is_dat) files) parts))
    fun file_lines [] hashes = ([], hashes)
      | file_lines ((file as (role, path, _)) :: files) hashes =
          let
            val (hash, hashes) =
              if is_dat file then (Storage.hol_dat_hash path, hashes)
              else (hd hashes, tl hashes)
            val (lines, hashes) = file_lines files hashes
          in
            ((role ^ " " ^ hash) :: lines, hashes)
          end
    fun digest [] _ = []
      | digest ((node, lines, files) :: rest) hashes =
          let
            val (file_lines, hashes) = file_lines files hashes
          in
            (node, output_digest (lines @ file_lines)) ::
            digest rest hashes
          end
  in
    digest parts hashes
  end
  handle e as HolbuildGenerators.Forbidden _ => raise e | _ => []

fun remember_output_digests project toolchain_key plan nodes =
  let val digests = output_digests project toolchain_key plan nodes
  in
    List.app (fn (node, digest) => HolbuildBuildPlan.remember_output_digest plan node digest) digests;
    digests
  end

fun output_lines_key lines = HolbuildToolchain.hash_text (String.concat ("holbuild-deps-output-v1\n" :: lines))

fun deps_output_key_for key_of deps digest =
  let
    fun line dep = Option.map (fn hash => key_of dep ^ " " ^ hash ^ "\n") (digest dep)
    val lines = map line deps
  in
    if List.all Option.isSome lines then SOME (output_lines_key (map valOf lines)) else NONE
  end

fun render_deps_output_key deps digest = deps_output_key_for HolbuildBuildPlan.key deps digest

fun deps_output_key_with fresh plan node =
  let
    fun collect digest_of = HolbuildBuildPlan.dependency_output_lines plan digest_of node
    fun with_fresh missing =
      let
        val computed =
          List.foldl (fn ((dep, digest), index) => Binarymap.insert (index, HolbuildBuildPlan.key dep, digest))
            (Binarymap.mkDict String.compare) (fresh missing)
      in collect (fn dep => Binarymap.peek (computed, HolbuildBuildPlan.key dep)) end
    val remembered = collect (fn _ => NONE)
    val {lines, missing} =
      if null (#missing remembered) then remembered else with_fresh (#missing remembered)
  in
    if null missing then SOME (output_lines_key lines) else NONE
  end

(* build_one invalidates the digest after the outputs become final. *)
fun deps_output_key project toolchain_key plan node =
  deps_output_key_with (remember_output_digests project toolchain_key plan) plan node

(* deps_output_key while some dependencies may still build: their outputs can
   change under it, so it remembers nothing build_one would have to forget. *)
fun probe_deps_output_key project toolchain_key plan node =
  deps_output_key_with (output_digests project toolchain_key plan) plan node

fun dependency_output_digest toolchain_key preload_order outputs_key =
  HolbuildToolchain.hash_text (KV.render
    (["holbuild-dependency-context-v5", "toolchain_key=" ^ toolchain_key,
      "runtime=" ^ heap_runtime_identity (), "deps_output_key=" ^ outputs_key] @ preload_order))

fun dependency_context_key_for_outputs toolchain_key plan keys node outputs =
  case outputs of
      NONE => dependency_input_context_key toolchain_key plan keys node
    | SOME outputs_key =>
        let
          val context_id = "outputs " ^ toolchain_key ^ " " ^ outputs_key
        in
          case HolbuildBuildPlan.cached_dependency_context_key plan node context_id of
              SOME key => key
            | NONE =>
                let
                  val key = dependency_output_digest toolchain_key (preload_order_lines plan node) outputs_key
                in
                  HolbuildBuildPlan.remember_dependency_context_key plan node context_id key;
                  key
                end
        end

fun dependency_context_key project toolchain_key plan keys node =
  dependency_context_key_for_outputs toolchain_key plan keys node
    (deps_output_key project toolchain_key plan node)

fun plain_source_from_checkpoint source_name source_text start_offset =
  String.concat
    [if start_offset <= 0 then ""
     else HolbuildTheoryCheckpoints.generated_code_pragma source_text ^
          Base.checkpoint_save_runtime_line () ^ "\n" ^
          "val _ = HolbuildRuntime.restore_prover();\n",
     HolbuildTheoryCheckpoints.file_pragma source_name,
     HolbuildTheoryCheckpoints.source_line_pragma source_text start_offset,
     String.extract(source_text, Int.max(0, start_offset), NONE)]

fun mentions_at_identifier_start text word =
  let
    fun identifier c = Char.isAlphaNum c orelse c = #"_" orelse c = #"'"
    fun search start =
      let val (prefix, rest) = Substring.position word (Substring.extract (text, start, NONE))
      in
        if Substring.isEmpty rest then false
        else
          let val i = start + Substring.size prefix
          in (i = 0 orelse not (identifier (String.sub (text, i - 1)))) orelse search (i + 1) end
      end
  in
    search 0
  end

fun resumed_theorem name =
  Substring.string (#1 (Substring.splitl (fn c => c <> #"[") (Substring.full name)))

fun resumed_theorems kinds_names =
  List.mapPartial (fn (kind, name) => if kind = "resume" then SOME (resumed_theorem name) else NONE) kinds_names

(* Whether the header of the `Resume` block that starts at THEORY_START in
   SOURCE_TEXT, up to its tactic at TACTIC_START, names `smlname` among its
   attributes, which follow the first `[`.  (The boundary's and the
   checkpoint's name has the attributes stripped, so the header is read
   here.)  A label that merely contains the word counts too, which only
   keeps that proof in place. *)
fun resume_header_names_smlname source_text theorem_start tactic_start =
  tactic_start < theorem_start orelse tactic_start > size source_text orelse
  let
    val header = String.substring (source_text, theorem_start, tactic_start - theorem_start)
  in
    case CharVector.findi (fn (_, c) => c = #"[") header of
        NONE => false
      | SOME (i, _) => mentions_at_identifier_start (String.extract (header, i + 1, NONE)) "smlname"
  end

(* Whether a pipelined build defers the proof TACTIC of a theorem or
   `Resume` block (KIND) named NAME on its own, given the theorems RESUMED
   in the script: see deferred_source.  NAMES_SMLNAME says the block's
   header names `smlname` (resume_header_names_smlname).

   A `Resume` block whose header names `smlname` stays in place, since its
   deferred stub would give `smlname` a theorem the real proof doesn't:
   the stub is an oracle theorem of the goal, whose assumptions include
   the subgoal's, while a proof that doesn't use them has none.  That is
   the only way the stub's extra hypotheses reach the script.  The theorem
   markerLib.resume proves goes to exactly three places: the check that no
   suspendlabel hypothesis of it belongs to a still-suspended theorem
   (which looks only at those hypotheses); build_suspendlabel_thms, which
   discharges the goal's assumptions (so a stub `p |- T` and a real
   `|- T` record the same resumption); and the value of the declaration,
   which the expansion of `Resume` binds to the `smlname` name, or to `_`
   without one.  So without `smlname` the stub's extra hypotheses go no
   further, and HolbuildDeferred accepts a deferred proof whose theorem
   has fewer hypotheses than its goal's assumptions.  Only that Resume
   block stays in place; the other proofs of the theory stay deferred. *)
fun deferrable_proof resumed kind name names_smlname tactic =
  (kind = "resume" orelse (kind = "theorem" andalso not (List.exists (fn r => r = name) resumed))) andalso
  not (kind = "resume" andalso names_smlname) andalso
  not (mentions_at_identifier_start tactic "cheat") andalso
  not (mentions_at_identifier_start tactic "suspend")

fun identifier_char c = Char.isAlphaNum c orelse c = #"_" orelse c = #"'"

fun identifier_positions text word =
  let
    val n = size word
    fun search start acc =
      let val (prefix, rest) = Substring.position word (Substring.extract (text, start, NONE))
      in
        if Substring.isEmpty rest then rev acc
        else
          let
            val i = start + Substring.size prefix
            val whole =
              (i = 0 orelse not (identifier_char (String.sub (text, i - 1)))) andalso
              (i + n >= size text orelse not (identifier_char (String.sub (text, i + n))))
          in
            search (i + 1) (if whole then i :: acc else acc)
          end
      end
  in
    if n = 0 then [] else search 0 []
  end

fun mentions_identifier text word = not (null (identifier_positions text word))

(* The offset just past the first `Finalise NAME` at the start of a line
   (where HOL's lexer reads one) at or after START in BLANKED
   (HolbuildDependencies.blank_comments_and_strings), if there is one. *)
fun finalise_end blanked name start =
  let
    val word = "Finalise"
    val n = size blanked
    fun skip_space i = if i < n andalso Char.isSpace (String.sub (blanked, i)) then skip_space (i + 1) else i
    fun search start =
      let val (prefix, rest) = Substring.position word (Substring.extract (blanked, start, NONE))
      in
        if Substring.isEmpty rest then NONE
        else
          let
            val i = start + Substring.size prefix
            val j = skip_space (i + size word)
            val stop = j + size name
          in
            if (i = 0 orelse String.sub (blanked, i - 1) = #"\n") andalso
               j > i + size word andalso stop <= n andalso String.substring (blanked, j, size name) = name andalso
               (stop = n orelse not (identifier_char (String.sub (blanked, stop))))
            then SOME stop
            else search (i + 1)
          end
      end
  in
    search start
  end

(* The top-level helpers of SOURCE_TEXT that MENTIONS: each `fun`, `val` or
   `and` at the start of a line whose body, up to the next line that starts
   a declaration, MENTIONS holds of (blanked by
   HolbuildDependencies.blank_comments_and_strings) or mentions such a
   helper. *)
fun top_level_helpers mentions source_text =
  let
    val lines = String.fields (fn c => c = #"\n") (HolbuildDependencies.blank_comments_and_strings source_text)
    fun name_of tok = Substring.string (Substring.takel identifier_char (Substring.full tok))
    fun first_token line =
      if line = "" orelse Char.isSpace (String.sub (line, 0)) then "" else name_of line
    val declarations =
      ["fun", "val", "and", "local", "in", "end", "open", "structure", "signature", "functor",
       "type", "datatype", "exception", "infix", "infixl", "infixr", "nonfix",
       "Theorem", "Triviality", "Resume", "Finalise", "Definition", "Datatype", "Inductive",
       "CoInductive", "Overload", "Type", "Proof", "QED", "Termination", "End"]
    fun starts_declaration line = List.exists (fn d => d = first_token line) declarations
    fun helper_name body =
      case String.tokens Char.isSpace body of
          _ :: "rec" :: name :: _ => name_of name
        | _ :: name :: _ => name_of name
        | _ => ""
    fun defs [] acc = rev acc
      | defs (line :: rest) acc =
          if List.exists (fn k => k = first_token line) ["fun", "val", "and"] then
            let
              fun body [] lines = (rev lines, [])
                | body (l :: ls) lines = if starts_declaration l then (rev lines, l :: ls) else body ls (l :: lines)
              val (bodylines, rest') = body rest [line]
              val text = String.concatWith "\n" bodylines
              val name = helper_name text
            in
              defs rest' (if name = "" orelse name = "_" then acc else (name, text) :: acc)
            end
          else defs rest acc
    val defs = defs lines []
    fun grow found =
      let
        val more =
          List.mapPartial
            (fn (name, body) =>
                if List.exists (fn f => f = name) found then NONE
                else if mentions body orelse List.exists (mentions_identifier body) found then SOME name
                else NONE)
            defs
      in
        if null more then found else grow (more @ found)
      end
  in
    grow []
  end

val lookup_names =
  ["lookup_suspension", "lookup_resumption", "resume", "prim_resume", "set_suspended_goal",
   "prim_set_suspended_goal", "finalise_suspended_thm"]

(* Whether TC's markerLib drops, when a theory is exported, the
   suspensions the theory itself finalised, which deferring a suspend
   and `Resume` group needs (proof_deferrals). *)
fun has_suspension_pruning (tc : HolbuildToolchain.t) =
  String.isSubstring "susp_uptodate" (Base.read_text (Path.concat(#holdir tc, "src/marker/markerLib.sml")))
  handle IO.Io _ => false

(* For a pipelined build of the script SOURCE_TEXT, with BLOCKS its theorem
   and `Resume` blocks in order (OK: whether the block may be deferred at
   all), how each block's proof runs, by the block's theorem_start: see
   deferred_source.

   With GROUPS (the toolchain's markerLib drops the suspensions a theory
   finalises when it exports, so a group's dummy suspensions never reach
   its outline's export), a theorem that the script's `Resume` blocks
   resume and its `Finalise` saves defers with those blocks, as one group:
   if the theorem has one block, every one of its `Resume` blocks names a
   label and lies between the theorem and its `Finalise`, none of the
   blocks mentions `cheat` or names `smlname`, and the source from the
   theorem to its `Finalise` doesn't call markerLib to read or resume a
   suspension (lookup_names), itself or through a top-level helper
   (top_level_helpers), which would see the group's dummies, nor names the
   theorem outside its header, those blocks' headers and the `Finalise`
   (its value there is the stub, which suspends the dummies).  A group's suspended goals are only known once
   it is proved, so outside the proofs of groups that span may not mention
   `suspend` or a helper that may suspend, nor hold a theorem the script
   resumes: a goal suspended there could be one of the group's, under the
   same label, which a build in place rejects.  (HolbuildDeferred fails
   two groups that suspend the same goal.)  Otherwise the theorem stays in place, and its `Resume`
   blocks defer alone (deferrable_proof) unless they mention a helper
   that may suspend, whose suspension a deferred
   block would lose. *)
fun proof_deferrals groups source_text
      (blocks : {kind : string, name : string, theorem_start : int, tactic_start : int,
                 tactic_text : string, in_local : bool, ok : bool} list) =
  let
    val resumed = resumed_theorems (map (fn {kind, name, ...} => (kind, name)) blocks)
    fun names_smlname {kind, theorem_start, tactic_start, ...} =
      kind = "resume" andalso resume_header_names_smlname source_text theorem_start tactic_start
    fun base name = Substring.string (#1 (Substring.splitl (fn c => c <> #"[") (Substring.full name)))
    fun label name =
      let val (_, rest) = Substring.splitl (fn c => c <> #"[") (Substring.full name)
      in
        if Substring.size rest < 2 then NONE
        else SOME (Substring.string (Substring.slice (rest, 1, SOME (Substring.size rest - 2))))
      end
    val blanked = HolbuildDependencies.blank_comments_and_strings source_text
    val lookup_helpers =
      top_level_helpers (fn body => List.exists (mentions_identifier body) lookup_names) source_text
    fun group (theorem as {theorem_start, name, ...}) =
      let
        (* Whether the source from the theorem to STOP, its `Finalise`,
           names it only in its header, in its `Resume` blocks' HEADERS and
           in the `Finalise`. *)
        fun named_in_headers_only headers stop =
          case map (fn i => theorem_start + i)
                   (identifier_positions (String.substring (blanked, theorem_start, stop - theorem_start)) name) of
              [] => false
            | _ :: rest =>
                List.all (fn p => p = stop - size name orelse
                                  List.exists (fn (a, z) => a <= p andalso p < z) headers) rest
        val resumes = List.filter (fn b => #kind b = "resume" andalso base (#name b) = name) blocks
        val all = theorem :: resumes
        val labels =
          List.foldl (fn (b, acc) =>
                        case label (#name b) of
                            SOME l => if List.exists (fn x => x = l) acc then acc else acc @ [l]
                          | NONE => acc)
                     [] resumes
      in
        case finalise_end blanked name theorem_start of
            NONE => NONE
          | SOME stop =>
              let
                val blanked_span = String.substring (blanked, theorem_start, stop - theorem_start)
              in
                if length (List.filter (fn b => #kind b = "theorem" andalso #name b = name) blocks) = 1 andalso
                   List.all (fn b => #ok b andalso not (names_smlname b) andalso
                                     not (mentions_at_identifier_start (#tactic_text b) "cheat")) all andalso
                   List.all (fn b => Option.isSome (label (#name b)) andalso
                                     #theorem_start b > theorem_start andalso #theorem_start b < stop) resumes andalso
                   not (List.exists (mentions_identifier blanked_span) (lookup_names @ lookup_helpers)) andalso
                   named_in_headers_only (map (fn b => (#theorem_start b, #tactic_start b)) resumes) stop
                then SOME {name = name, labels = labels, resumes = length resumes,
                           start = theorem_start, stop = stop}
                else NONE
              end
      end
    val helpers =
      top_level_helpers
        (fn body => mentions_at_identifier_start body "suspend" orelse mentions_at_identifier_start body "cheat")
        source_text
    fun theorem_of {kind, name, ...} = if kind = "resume" then base name else name
    val local_groups =
      Binaryset.addList (Binaryset.empty String.compare,
        List.filter (fn name => List.exists (fn r => r = name) resumed)
          (map theorem_of (List.filter #in_local blocks)))
    (* Drops the groups whose span, outside the proofs of the groups kept,
       mentions `suspend` or a helper that may suspend, or holds a theorem
       the script resumes, until none does. *)
    fun separate gs =
      let
        fun grouped b = List.exists (fn g => #name g = theorem_of b) gs
        val proofs =
          List.mapPartial
            (fn b as {tactic_start, tactic_text, ...} =>
                if grouped b then SOME (tactic_start, tactic_start + size tactic_text) else NONE)
            blocks
        fun outside start stop =
          CharVector.tabulate (stop - start, fn i =>
            let val p = start + i
            in if List.exists (fn (a, z) => a <= p andalso p < z) proofs then #" " else String.sub (blanked, p) end)
        fun clear {start, stop, ...} =
          let val text = outside start stop
          in
            not (mentions_at_identifier_start text "suspend") andalso
            not (List.exists (mentions_identifier text) helpers) andalso
            not (List.exists (fn b => #kind b = "theorem" andalso #theorem_start b > start andalso
                                      #theorem_start b < stop andalso not (grouped b) andalso
                                      List.exists (fn r => r = #name b) resumed) blocks)
          end
        val kept = List.filter clear gs
      in
        if length kept = length gs then gs else separate kept
      end
    val grouped =
      if not groups then []
      else separate (List.mapPartial (fn b => if #kind b = "theorem" andalso List.exists (fn r => r = #name b) resumed then group b else NONE) blocks)
    fun deferral (b as {kind, name, tactic_text, ok, ...}) =
      if not ok orelse Binaryset.member (local_groups, theorem_of b)
      then HolbuildTheoryCheckpoints.Inline
      else case List.find (fn g => #name g = theorem_of b) grouped of
          SOME {name = g, labels, resumes, ...} =>
            if kind = "theorem" then HolbuildTheoryCheckpoints.DeferGroup {labels = labels, resumes = resumes}
            else HolbuildTheoryCheckpoints.DeferResume {theorem = g, label = valOf (label name)}
        | NONE =>
            if deferrable_proof resumed kind name (names_smlname b) tactic_text andalso
               not (kind = "resume" andalso List.exists (mentions_identifier tactic_text) helpers)
            then HolbuildTheoryCheckpoints.Defer
            else HolbuildTheoryCheckpoints.Inline
    val decided = map (fn b => (#theorem_start b, deferral b)) blocks
  in
    fn theorem_start =>
      case List.find (fn (s, _) => s = theorem_start) decided of
          SOME (_, d) => d
        | NONE => HolbuildTheoryCheckpoints.Inline
  end

(* For a pipelined build with GROUPS (proof_deferrals), how the
   instrumented script runs each of CHECKPOINTS, of the script SOURCE_TEXT
   (HolbuildTheoryCheckpoints.instrument).  Only a block with precompiled
   steps defers. *)
fun checkpoint_deferral groups source_text (checkpoints : HolbuildTheoryCheckpoints.checkpoint list) =
  let
    val deferral =
      proof_deferrals groups source_text
        (map (fn {kind, name, theorem_start, tactic_start, tactic_text, in_local, proof_ir_factories, ...} =>
                 {kind = kind, name = name, theorem_start = theorem_start, tactic_start = tactic_start,
                  tactic_text = tactic_text, in_local = in_local,
                  ok = not in_local andalso Option.isSome proof_ir_factories})
             (List.filter (fn cp => #kind cp <> "termination") checkpoints))
  in
    fn ({theorem_start, ...} : HolbuildTheoryCheckpoints.checkpoint) => deferral theorem_start
  end

fun scan_proof_entries (action : Base.theory_action) source
      (checkpoints : HolbuildTheoryCheckpoints.checkpoint list)
      (terminations : HolbuildTheoryCheckpoints.termination list) =
  let
    val proofs = List.filter (fn cp => #kind cp <> "termination") checkpoints
    val spans = HolbuildBuildPlan.sort_pairs (fn ((a, _), (b, _)) => Int.compare (a, b))
      (map (fn {theorem_start, proof_body, ...} => (theorem_start, proof_body)) proofs @
       map (fn {definition_start, proof_body, ...} => (definition_start, proof_body)) terminations)
    fun erase ((start, (body, body_end)), (last, length, pieces, positions)) =
      (body_end, length + body - last + 1,
       "\000" :: String.substring (source, last, body - last) :: pieces,
       (start, length + start - last) :: positions)
    val (_, _, pieces, positions) = List.foldl erase (0, 0, [], []) spans
    val ordered = rev positions
    val prefixes = HolbuildHash.prefix_sha256s (String.concat (rev pieces)) (map #2 ordered)
    val prefix_at = ListPair.foldlEq (fn ((start, _), prefix, table) =>
      Redblackmap.insert (table, start, prefix)) (Redblackmap.mkDict Int.compare) (ordered, prefixes)
    fun proof_key ({theorem_start, theorem_stop, ...} : HolbuildTheoryCheckpoints.checkpoint) =
      HolbuildHash.string_sha256 (KV.render
        ["holbuild-completed-proof-v3", #deps_key action, getOpt (#inputs_key action, ""),
         Redblackmap.find (prefix_at, theorem_start),
         String.substring (source, theorem_start, theorem_stop - theorem_start)])
    (* A proof can suspend through an arbitrary tactic. Collect the possible
       later resumptions here and let the HOL child identify their owner. *)
    fun assign (cp as {kind, name, theorem_start, binds_smlname, ...}, (later, entries, groups)) =
      let
        val key = proof_key cp
        val resume = kind = "resume"
        val owner = if resume then resumed_theorem name else name
        val (resumes, named_resume) = getOpt (Redblackmap.peek (later, owner), ([], false))
        val groups =
          if resume orelse null resumes orelse named_resume then groups
          else (theorem_start, {key = key, digest = HolbuildHash.string_sha256 (KV.render (key :: resumes)),
                                resumes = resumes}) :: groups
        val later =
          if resume then
            Redblackmap.insert (later, owner, (key :: resumes, named_resume orelse binds_smlname))
          else later
      in
        (later, Redblackmap.insert (entries, theorem_start, {key = key, owner = owner}), groups)
      end
    val (_, by_start, groups) = List.foldr assign
      (Redblackmap.mkDict String.compare, Redblackmap.mkDict Int.compare, []) proofs
  in
    {entry = fn (cp : HolbuildTheoryCheckpoints.checkpoint) => Redblackmap.peek (by_start, #theorem_start cp),
     groups = groups}
  end

fun termination_repl_path stage = Path.concat(stage, "holbuild-termination-repl.save")

fun termination_repl_output policy timeout_marker =
  if repl_on_failure policy then Option.map (termination_repl_path o Path.dir) timeout_marker
  else NONE

(* share_failed_prefix, restored: as in proof_runtime.sml's config. *)
fun instrumented_source tc defer_proofs policy scan {share_failed_prefix, restored} timeout_marker source_name source_text start_offset checkpoints declaration_checkpoints terminations (declarations : HolbuildTheoryCheckpoints.declaration_scan) time_declarations =
  let val steps = proof_steps_enabled policy in
  if steps orelse not (null (#spans declarations)) then
    HolbuildTheoryCheckpoints.instrument
      {source = source_text, source_name = source_name, start_offset = start_offset,
       checkpoints = if steps then checkpoints else [],
       declaration_checkpoints = if steps andalso context_checkpoints_enabled policy then declaration_checkpoints else [],
       terminations = if steps then terminations else [], declarations = declarations,
       time_declarations = time_declarations,
       probe_points = steps andalso probe_points_enabled policy,
       save_checkpoints = theorem_saves_enabled policy,
       context_checkpoints = context_checkpoints_enabled policy,
       share_failed_prefix = share_failed_prefix,
       restored = restored,
       checkpoint_seconds = checkpoint_seconds policy,
       tactic_timeout = tactic_timeout policy,
       heavy_tactic_timeout = heavy_tactic_timeout policy,
       timeout_marker = timeout_marker,
       termination_repl = termination_repl_output policy timeout_marker,
       scan_failures = scan,
       goal_differences = goal_differences policy,
       trace_all = trace_steps policy,
       runtime = SOME {proof_runtime = HolbuildProofRuntimeModule.proof_runtime_prelude tc,
                       probe_points = HolbuildProofRuntimeModule.probe_points_prelude tc},
       defer = case defer_proofs of
                   SOME groups => checkpoint_deferral groups source_text checkpoints
                 | NONE => (fn _ => HolbuildTheoryCheckpoints.Inline)}
  else plain_source_from_checkpoint source_name source_text start_offset
  end

fun source_location_text source_path source_text offset =
  let
    val bounded = Int.min(size source_text, Int.max(0, offset))
    val line = HolbuildTheoryDiagnostics.line_number_at source_text bounded
    val col = HolbuildTheoryDiagnostics.column_number_at source_text bounded
  in
    String.concat [source_path, ":", Int.toString line, ":", Int.toString col]
  end

fun checkpoint_resume_message logical lines =
  HolbuildStatus.message_stdout
    (String.concat ("resuming " ^ logical ^ "\n" :: map (fn line => "  " ^ line ^ "\n") lines))

datatype failed_prefix_source = PrefixFile | ProbePoint

(* CONTEXTS: whether the resumed run saves theorem and definition contexts:
   not on a failed prefix with no deps_loaded under it, since a context is
   reused only on a current deps_loaded. *)
fun failed_prefix_resume_source prefix_source policy scan contexts timeout_marker source_name source checkpoints declaration_checkpoints terminations declarations time_declarations (checkpoint : HolbuildTheoryCheckpoints.checkpoint) =
  let
    val runtime_config =
      {checkpoint_enabled = theorem_saves_enabled policy,
       context_checkpoints = (contexts andalso context_checkpoints_enabled policy),
       share_failed_prefix = false,
       restored = true,
       checkpoint_seconds = checkpoint_seconds policy,
       tactic_timeout = tactic_timeout policy,
       heavy_tactic_timeout = heavy_tactic_timeout policy,
       timeout_marker = SOME timeout_marker,
       termination_repl = termination_repl_output policy (SOME timeout_marker),
       scan_failures = scan,
       goal_differences = goal_differences policy,
       trace_all = trace_steps policy}
    val prelude = HolbuildTheoryCheckpoints.runtime_reinstall_prelude runtime_config
    fun source_slice start stop = String.substring(source, start, stop - start)
    val finish_failed_prefix_call =
      String.concat
        [(case prefix_source of PrefixFile => "HolbuildProofRuntime.finish_failed_prefix "
                              | ProbePoint => "HolbuildProofRuntime.finish_failed_point "),
         HolbuildToolchain.sml_string (#kind checkpoint), " ",
         HolbuildToolchain.sml_string (#name checkpoint), " ",
         Int.toString (#theorem_start checkpoint), " ",
         HolbuildToolchain.sml_string (#tactic_text checkpoint),
         " " ^ HolbuildToolchain.sml_string (#failed_prefix_path checkpoint) ^
         " " ^ HolbuildToolchain.sml_string (#failed_prefix_ok checkpoint)]
    (* "Theorem name[attrs]", "Triviality name": the source up to the colon
       that ends the theorem's header, outside comments and its attribute
       list. *)
    fun header_end i depth =
      if i >= #tactic_start checkpoint then
        raise Base.Error ("no header colon in theorem " ^ #name checkpoint)
      else if HolbuildTheoryCheckpoints.starts_with source i "(*" then
        header_end (HolbuildTheoryCheckpoints.skip_comment source i) depth
      else
        case String.sub(source, i) of
            #"[" => header_end (i + 1) (depth + 1)
          | #"]" => header_end (i + 1) (depth - 1)
          | #":" => if depth = 0 then i else header_end (i + 1) depth
          | _ => header_end (i + 1) depth
    (* A theorem binds the resumed proof through HOL's own `Theorem name[attrs]
       = thm` form, which keeps its attributes ([simp], [local], ...) without
       parsing the statement again after the proof prefix has run. *)
    fun theorem_replay () =
      String.concat
        [HolbuildTheoryCheckpoints.source_line_pragma source (#theorem_start checkpoint),
         source_slice (#theorem_start checkpoint) (header_end (#theorem_start checkpoint) 0),
         " =\n  (", finish_failed_prefix_call, ");\n"]
    fun resume_replay () =
      String.concat
        [HolbuildTheoryCheckpoints.source_line_pragma source (#theorem_start checkpoint),
         source_slice (#theorem_start checkpoint) (#tactic_start checkpoint),
         "(ACCEPT_TAC (", finish_failed_prefix_call, "))",
         source_slice (#tactic_end checkpoint) (#boundary checkpoint),
         "\n"]
    fun termination_replay induction =
      let
        val name = #name checkpoint
        val location_args = HolbuildToolchain.sml_string name ^ " " ^ Int.toString (#theorem_start checkpoint)
      in
        String.concat
          [HolbuildTheoryCheckpoints.source_line_pragma source (#theorem_start checkpoint),
           "val _ = HolbuildProofRuntime.TerminationDiagnostics.begin_definition ", location_args, ";\n",
           "val _ = HolbuildProofRuntime.TerminationDiagnostics.print_goal ", location_args,
           " (HolbuildProofRuntime.TerminationDiagnostics.goal_text (HolbuildProofRuntime.project_history goalStack.initial_goal));\n",
           "val ", name, " = ", finish_failed_prefix_call, ";\n",
           "val ", induction, " = HolbuildTerminationCheckpointRuntime.induction ",
           HolbuildToolchain.sml_string induction, ";\n",
           "\nval _ = HolbuildProofRuntime.TerminationDiagnostics.end_definition ",
           location_args, ";\n"]
      end
    val plan_line =
      case #proof_ir_plan checkpoint of
          SOME expr => "val _ = HolbuildProofRuntime.set_theorem_plan (SOME (" ^ expr ^ "));\n"
        | NONE => "val _ = HolbuildProofRuntime.set_theorem_plan NONE;\n"
    (* The holplan gap starts when the proof runtime is installed. *)
    val plan_line = plan_line ^ "val _ = HolbuildProofRuntime.end_gap \"holplan\";\n"
    val replay_block =
      plan_line ^
      (case #termination_induction checkpoint of
           SOME induction => termination_replay induction
         | NONE => if #kind checkpoint = "resume" then resume_replay () else theorem_replay ())
    val kept_context =
      if prefix_source <> ProbePoint orelse not (contexts andalso context_checkpoints_enabled policy) then ""
      else if #context_path checkpoint <> "" then
        HolbuildTheoryCheckpoints.save_context_line true
          {label = "theorem_context", context_path = #context_path checkpoint, context_ok = #context_ok checkpoint}
      else
        case List.find (fn c => #boundary c = #boundary checkpoint) declaration_checkpoints of
            SOME c => HolbuildTheoryCheckpoints.save_context_line true
              {label = "definition_context:" ^ #safe_name c, context_path = #context_path c, context_ok = #context_ok c}
          | NONE => ""
    val resumed_timing =
      if not time_declarations orelse null (#spans declarations) then ("", "")
      else ("val _ = HolbuildRuntime.set_abort_declaration HolbuildProbePoints.abort_declaration;\n" ^
            "val _ = HolbuildProbePoints.begin_declaration " ^ Int.toString (#theorem_start checkpoint) ^
            " " ^ Int.toString (#boundary checkpoint) ^ ";\n",
            "val _ = HolbuildProbePoints.end_declaration ();\n")
    val (begin_record, finish_record) = HolbuildTheoryCheckpoints.start_scan_proof scan checkpoint
    val suffix =
      HolbuildTheoryCheckpoints.instrument
        {source = source,
         source_name = source_name,
         start_offset = #boundary checkpoint,
         checkpoints = checkpoints,
         declaration_checkpoints = if (contexts andalso context_checkpoints_enabled policy) then declaration_checkpoints else [],
         terminations = terminations, declarations = declarations,
         time_declarations = time_declarations, probe_points = probe_points_enabled policy,
         save_checkpoints = theorem_saves_enabled policy,
         context_checkpoints = (contexts andalso context_checkpoints_enabled policy),
         share_failed_prefix = false,
         restored = true,
         checkpoint_seconds = checkpoint_seconds policy,
         tactic_timeout = tactic_timeout policy,
         heavy_tactic_timeout = heavy_tactic_timeout policy,
         timeout_marker = SOME timeout_marker,
         termination_repl = NONE,
         scan_failures = scan,
         goal_differences = goal_differences policy,
         trace_all = trace_steps policy,
         (* The resumed theorem and the suffix share the prelude's runtime. *)
         runtime = NONE,
         defer = fn _ => HolbuildTheoryCheckpoints.Inline}
  in
    String.concat
      [HolbuildTheoryCheckpoints.generated_code_pragma source, prelude,
       HolbuildTheoryCheckpoints.file_pragma source_name, #1 resumed_timing,
       begin_record, replay_block, finish_record, kept_context, #2 resumed_timing, suffix]
  end

datatype failure_repl_checkpoint =
  FailedPrefixRepl of HolbuildTheoryCheckpoints.checkpoint * string
| OtherReplCheckpoint of string * string

fun failure_repl_checkpoint policy checkpoints failure_checkpoints deps_loaded termination_heap failed_start =
  let
    val (terminations, proofs) = List.partition (fn cp => #kind cp = "termination") checkpoints
    fun failed cp = failed_start = SOME (#theorem_start (cp : HolbuildTheoryCheckpoints.checkpoint))
    val prefix =
      case List.find failed terminations of
          SOME cp =>
            if Storage.checkpoint_exists termination_heap andalso
               Option.mapPartial Int.fromString (Storage.current_metadata (Base.checkpoint_ok_path termination_heap)) = failed_start
            then SOME (FailedPrefixRepl (cp, termination_heap)) else NONE
        | NONE =>
            Option.map (fn {checkpoint, ...} => FailedPrefixRepl (checkpoint, #failed_prefix_path checkpoint))
              (best_failed_prefix_checkpoint (tactic_timeout policy) (List.filter failed proofs))
    fun clean path =
      Storage.checkpoint_exists path andalso
      not (List.exists (fn cp => #failed_prefix_path cp = path) checkpoints)
  in
  case prefix of
      SOME _ => prefix
    | NONE =>
        case List.find clean failure_checkpoints of
            SOME path => SOME (OtherReplCheckpoint ("checkpoint", path))
          | NONE => if Storage.checkpoint_exists deps_loaded then SOME (OtherReplCheckpoint ("deps-loaded", deps_loaded)) else NONE
  end

fun failure_repl_checkpoint_kind (FailedPrefixRepl _) = "failed-prefix"
  | failure_repl_checkpoint_kind (OtherReplCheckpoint (kind, _)) = kind

fun failure_repl_checkpoint_path (FailedPrefixRepl (_, path)) = path
  | failure_repl_checkpoint_path (OtherReplCheckpoint (_, path)) = path

fun proof_ir_failed_prefix_repl_bootstrap (checkpoint : HolbuildTheoryCheckpoints.checkpoint) =
  let
    val bind =
      case #termination_induction checkpoint of
          SOME induction =>
            "(SOME (HolbuildTerminationCheckpointRuntime.bind_repl " ^
            HolbuildToolchain.sml_string (#name checkpoint) ^ " " ^
            HolbuildToolchain.sml_string induction ^ "))"
        | NONE => "NONE"
  in String.concatWith "\n"
    ["val _ =",
     "  (HolbuildProofRuntime.install_repl_proof_state " ^ bind ^ ";",
     "   HolbuildRuntime.print \"holbuild: failed proof state loaded; run p(); or proofManagerLib.p(); to inspect it.\\n\")",
     "  handle e =>",
     "    HolbuildRuntime.print (\"holbuild: could not install failed proof state in proof manager: \" ^ General.exnMessage e ^ \"\\n\");"] ^ "\n" end

fun failure_repl_bootstrap_source policy checkpoint =
  case checkpoint of
      FailedPrefixRepl (cp, _) => proof_ir_failed_prefix_repl_bootstrap cp
    | OtherReplCheckpoint _ =>
        "val _ = HolbuildRuntime.print \"holbuild: loaded checkpoint has no active proof state.\\n\";\n"

fun write_failure_repl_bootstrap stage policy checkpoint =
  let val path = Path.concat(stage, "holbuild-failure-repl.sml")
  in
    Base.write_text path (failure_repl_bootstrap_source policy checkpoint);
    path
  end

fun run_failure_repl tc policy theorem_checkpoints failure_checkpoints deps_loaded stage failure_output =
  if not (repl_on_failure policy) then ()
  else
    let
      val termination_heap = termination_repl_path stage
      val failed_start =
        if null theorem_checkpoints then NONE
        else
          Option.mapPartial (fn path =>
            let val lines = String.tokens (fn c => c = #"\n") (Base.read_text path handle Base.Error _ => "")
            in
              case HolbuildTheoryDiagnostics.open_termination_start lines of
                  SOME start => SOME start
                | NONE => HolbuildTheoryDiagnostics.find_failed_declaration_start lines
            end)
            (TheoryCache.captured_output_path_option failure_output)
    in
    case failure_repl_checkpoint policy theorem_checkpoints failure_checkpoints deps_loaded termination_heap failed_start of
        NONE => HolbuildStatus.message_stderr "holbuild: --repl-on-failure requested, but no valid checkpoint is available\n"
      | SOME checkpoint =>
          let
            val kind = failure_repl_checkpoint_kind checkpoint
            val path = failure_repl_checkpoint_path checkpoint
            val bootstrap = write_failure_repl_bootstrap stage policy checkpoint
            val argv = HolbuildToolchain.hol_subcommand_argv tc "repl" @ ["--noconfig", "--holstate", path, bootstrap]
            val _ = HolbuildStatus.message_stderr
                      (String.concat ["holbuild: starting HOL repl from ", kind,
                                      " checkpoint\ncheckpoint: ", path, "\n"])
          in
            ignore (HolbuildToolchain.run_interactive argv)
          end
    end

end
end

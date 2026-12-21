structure HolbuildCallReplay : sig
  exception Stale
  exception RestoreFailed
  type launch = {directory : string, state : string, chain : string list,
                 environment : string list, script : string, setup : string,
                 publish : unit -> string list}
  val with_source : (unit -> unit) -> HolbuildRemoteCache.t option -> HolbuildToolchain.t ->
    {spec : string, attempt : string, checkout : string option, file : string, deps : string,
     parents : HolbuildBuildExecRemoteClient.replay_parent_file list,
     locations : HolbuildCallRequest.location list, placeholders : bool, statement : string option} ->
    string -> (launch -> 'a) -> 'a
  val prepare : HolbuildRemoteCache.t -> (unit -> HolbuildToolchain.t) ->
    {spec : string, attempt : string, checkout : string option, file : string, next_charge_mb : int} ->
    string -> (string -> unit) -> string
end =
struct

structure Base = HolbuildBuildExecBase
structure Inputs = HolbuildBuildExecWorkerInputs
structure Worker = HolbuildBuildExecWorkerRun
structure Actions = HolbuildBuildExecTheoryActions
structure Storage = HolbuildBuildExecCheckpointStorage
structure Cache = HolbuildBuildExecTheoryCache
structure Setup = HolbuildBuildExecProofSetup
structure Shared = HolbuildBuildExecSharedCheckpoints
structure Modules = HolbuildBuildExecWorkerModules
structure Checked = Shared.Checked
structure Local = HolbuildBuildExecLocalBuild
structure Request = HolbuildCallRequest
structure TC = HolbuildToolchain
structure Path = OS.Path

exception Stale
exception RestoreFailed
datatype preparation_step = End of string | Saved of LargeInt.int * LargeInt.int

type launch = {directory : string, state : string, chain : string list,
                 environment : string list, script : string, setup : string,
                 publish : unit -> string list}

fun address_code (Request.ExactPath (path, span)) =
      "HolbuildProbePoints.ExactPath (" ^ TC.sml_string path ^ ", " ^ TC.sml_string span ^ ")"
  | address_code (Request.SourceSpan (first, last)) =
      "HolbuildProbePoints.SourceSpan (" ^ Int.toString first ^ ", " ^ Int.toString last ^ ")"

fun location_code (Request.Before byte) = "HolbuildProbePoints.Before " ^ Int.toString byte
  | location_code Request.End = "HolbuildProbePoints.End"
  | location_code (Request.Visit {declaration, address, visit, kind}) =
      "HolbuildProbePoints.Visit (" ^ String.concatWith ", "
        [Int.toString declaration, address_code address, Int.toString visit,
         TC.sml_string (case kind of Request.Step => "step" | Request.Hole => "hole"
                                   | Request.FailedVisit => "failed")] ^ ")"

fun location_limit source place =
  case place of
      Request.Before byte => byte
    | Request.Visit {declaration, ...} => declaration
    | Request.End => size source

fun with_checked_anchors check store family contexts run =
  let
    fun try_context (state : Checked.state) =
      let
        val {restored, deps_heap} = Actions.checked_context_ancestry (Actions.store_path store family) (#files state)
        val launched = ref false
        fun unavailable error = if !launched then raise error else NONE
      in
        SOME (HolbuildSavedPoint.with_pinned_modules check NONE (rev restored) (Checked.state_modules state)
          (fn pinned_stores => (launched := true; run pinned_stores state restored deps_heap)))
        handle RestoreFailed => NONE
             | e as HolbuildSavedPoint.Unavailable _ => unavailable e
             | e as HolbuildFileLock.Error _ => unavailable e
      end
    fun first [] = NONE
      | first (state :: rest) =
          case try_context state of NONE => first rest | result => result
  in first contexts end

fun stage_source check remote tc {spec = text, file, deps, parents} dir root resident
      {scratch_path, scratch_ready, tool_path, load_base} =
  let
    val checkpoints = Path.concat (dir, "checkpoints")
    val spec = Inputs.parse_action_spec
      (fn sha => Inputs.fetch_spec_text_from remote {hash = sha, dst = Path.concat (dir, "deps-bundle")}) text
    val _ = Inputs.verify_action_spec_for (isSome remote) spec
    val _ = if #sha256 (#source spec) = file andalso
                   TC.action_toolchain_key tc Base.exact_toolchain_key = Inputs.action_text_value spec "toolchain"
            then () else raise Stale
    val _ = check ()
    val _ = HolbuildDependencies.configure_analyser_for_holdir (#holdir tc)
    val _ = HolbuildActionSandbox.enable (root, checkpoints)
    val cutoff =
      case remote of
          NONE => (Inputs.hydrate_local_replay root resident spec parents; NONE)
        | SOME remote =>
            let
              val _ = Inputs.hydrate_action_root NONE remote NONE root resident spec Inputs.Full
              val snapshots = [HolbuildActionResident.snapshot resident]
              val loaded = load_base {check_cancelled = check, record_phase = ignore} tc
            in
              Worker.spec_early_cutoff_with
                {dep_hashes = Worker.resident_hashes root snapshots,
                 skip_loaded = {base_loaded = loaded, follow = true,
                                known_manifest = Inputs.resident_manifests root (Inputs.theory_spec_deps spec) snapshots}}
                root spec
            end
    val action = Inputs.spec_theory_action root spec (Worker.cutoff_context spec cutoff)
    val _ = if Option.getOpt (Option.map (fn key => #deps_key action = key) deps, true) then () else raise Stale
    val policy = Setup.without_checkpoints (Inputs.spec_policy spec)
    val _ = if Setup.probe_points_enabled policy then () else raise Stale
    val source = Base.read_text (#source_file action)
    val _ = if HolbuildHash.string_sha256 source = file then () else raise Stale
    val analysis = Local.action_checkpoints tc policy checkpoints action source
    val stage = Actions.action_stage root action
    val _ = Actions.prepare_theory_stage false true true tc root action
    fun scratch_file sha =
      let val path = scratch_path sha
      in Base.ensure_parent path; Inputs.fetch_spec_blob_from remote {hash = sha, dst = path}; scratch_ready path; path end
    val scratch = map scratch_file (#scratch_inputs spec)
    val tools = Option.map (fn name =>
      let
        val (deps_key, _) = Modules.tool_cache_deps_keys (#deps_key spec) cutoff
        val key = HolbuildActionAuxKeys.tool_cache_key (Inputs.action_text_value spec "toolchain") deps_key name
        val tools = tool_path name
        val _ = Base.ensure_dir tools
        fun copy_local () =
          let val local_dir = Path.concat (HolbuildCache.cache_root (), "tool-cache/" ^ name)
              fun copy file =
                let val source = Path.concat (local_dir, file)
                in
                  if Posix.FileSys.ST.isReg (Posix.FileSys.lstat source) then
                    Base.copy_binary source (Path.concat (tools, file))
                  else ()
                end handle OS.SysErr _ => ()
          in
            if (OS.FileSys.isDir local_dir handle OS.SysErr _ => false) then
              List.app copy (Modules.tool_cache_listing local_dir)
            else ()
          end
        val _ = case remote of
                    NONE => copy_local ()
                  | SOME cache => ignore (Modules.restore_tool_cache cache
                      (Storage.share_store (HolbuildCache.cache_root ())) key tools)
      in tools end) (#tool_cache spec)
    val environment = Cache.theory_input_env {tools = tools, scratch = scratch}
  in {checkpoints = checkpoints, spec = spec, cutoff = cutoff, action = action, policy = policy,
      source = source, analysis = analysis, stage = stage, environment = environment} end

fun with_source check remote tc {spec = text, attempt, checkout, file, deps, parents, locations, placeholders, statement} dir launch =
  let
    val root = Path.concat (dir, "action")
    val {checkpoints, cutoff, action, policy, source, analysis, stage, environment, ...} =
      stage_source check remote tc {spec = text, file = file, deps = SOME deps, parents = parents}
        dir root (HolbuildActionResident.empty ())
        {scratch_path = fn sha => Path.concat (dir, "scratch/" ^ sha), scratch_ready = ignore,
         tool_path = fn _ => Path.concat (dir, "tools"),
         load_base = Worker.base_loaded_modules}
    val {boundaries, theorem_checkpoints, declaration_checkpoints, termination_diagnostics, declarations, ...} = analysis
    val _ = List.app (fn place =>
      case place of Request.End => ()
      | _ => if List.exists (fn (start, _) => start = location_limit source place) (#spans declarations)
             then () else raise Stale) locations
    val points = Path.concat (dir, "points")
    val _ = Base.ensure_dir points
    val family = Actions.probe_family deps file
    val cache = HolbuildCache.cache_root ()
    val store = Storage.share_store cache
    val generation = Base.probe_attempt_id ()
    val _ = Actions.write_probe_config policy false action
      {probe_config = Path.concat (stage, Base.probe_config_file), probe_store = store,
       probe_points_dir = points, family = family, scan_family = "", scan_started = "", source_hash = file,
       probe_inputs = generation, plumbing = [], depth = "", replay_until = NONE, boundaries = boundaries,
       termination_diagnostics = termination_diagnostics,
       probe_attempt = if isSome remote then generation else attempt,
       lease = if isSome remote then attempt else ""}
    val statement_path = Path.concat (dir, "statement")
    val _ = Option.app (fn sha => Inputs.fetch_spec_blob_from remote {hash = sha, dst = statement_path}) statement
    val (statement_code, goals_code, focus) =
      case statement of
          NONE => ("boolSyntax.T", "[]", 0)
        | SOME _ =>
            ("let val input = TextIO.openIn " ^ TC.sml_string statement_path ^
             " val text = TextIO.inputAll input before TextIO.closeIn input in Parse.Term [QUOTE text] end",
             "[statement]", 1)
    val setup = Path.concat (dir, "location.sml")
    val _ = Base.write_text setup
      ("val _ = HolbuildProbePoints.install_replay [" ^ String.concatWith ", " (map location_code locations) ^ "] " ^
       Bool.toString placeholders ^
       " (fn saved => (HolbuildCallEntry.replay_ready (); HolbuildCallEntry.solve (fn () => " ^
       "(HolbuildProbePoints.replay := NONE; HolbuildProbePoints.saved_ref := " ^
       "(case saved of SOME point => SOME point | NONE => " ^
       "let val statement = ([], " ^ statement_code ^ ") in " ^
       "SOME {statement = statement, path = \"\", goals = " ^ goals_code ^
       ", focus = " ^ Int.toString focus ^ ", application = \"\"} end))))) " ^
       "HolbuildCallEntry.finish_replay HolbuildCallEntry.unavailable_replay HolbuildCallEntry.refuse_replay;\n")
    val child_policy = Path.concat (stage, "holbuild-child-policy.sml")
    val preload = Path.concat (stage, "holbuild-preload.sml")
    val start = Path.concat (stage, Base.script_start_file)
    val timeout = Path.concat (stage, "holbuild-tactic-timeout.txt")
    val generated = Path.concat (stage, Base.generated_script_file)
    fun run pinned_stores boundary chain deps_heap =
      let
        val _ = check ()
        val _ = Base.write_plain_preload (map (Base.theory_load_line root) (#loads action)) preload
        val _ = Base.write_text generated
          (Setup.instrumented_source NONE policy NONE true (SOME timeout) (#source_name action)
             source boundary theorem_checkpoints declaration_checkpoints termination_diagnostics declarations)
        val restore =
          if null chain then "val _ = use " ^ TC.sml_string preload ^ ";\n"
          else ""
        val script = Path.concat (dir, "replay.sml")
        val _ = Base.write_text script
          ("val _ = use " ^ TC.sml_string child_policy ^ ";\n" ^ restore ^
           "val _ = HolbuildRuntime.use " ^ TC.sml_string start ^ ";\n" ^
           "val _ = HolbuildProbePoints.replay_ended ();\n")
        fun publish () =
          if placeholders then []
          else
            let
              val handles = Path.concat (points, Base.probe_handles_file)
              fun saved line = List.exists (fn field => field = "state=saved")
                (String.fields (fn c => c = #"\t") line)
              val lines = if Storage.file_exists handles then List.filter saved (Base.probe_handles
                (Base.read_probe_sidecar handles Base.proof_log_footer_limit Base.proof_log_footer_overflow)) else []
              val publish_chain = Actions.checkpoint_publisher store family (TC.base_state tc)
              val ancestry = {restored = rev chain, deps_heap = deps_heap}
              val lines = List.filter (Actions.publish_probe_handle store family publish_chain ancestry points (fn _ => true)) lines
              val _ = Option.app (fn cache => HolbuildRemoteCallState.publish_for_attempt cache tc pinned_stores
                {store = store, family = family, handles = lines, stop = check} attempt) remote
            in lines end
      in launch {directory = stage, state = TC.base_state tc, chain = chain,
                 environment = environment, script = script, setup = setup, publish = publish} end
    fun from_context () =
      let
        val resident_root = Path.concat (cache, "action")
        val present = OS.FileSys.isDir resident_root handle OS.SysErr _ => false
      in
        case if present then cutoff else NONE of
            NONE => run [] 0 [] NONE
          | SOME cone =>
              let
                val heap_key = Shared.shared_heap_key tc resident_root action
                val identity = {action = action, source = source, first_changed = location_limit source (hd locations),
                  deps_output_key = #deps_output_key cone, heap_key = heap_key,
                  declaration_ends = map #2 (#spans declarations), requested_timeouts = Setup.proof_timeouts policy}
                fun retained slot (record : Checked.record) =
                  if #source_hash record <> file then NONE
                  else with_checked_anchors check store (#family record) (Checked.replay_contexts slot record identity)
                    (fn pinned_stores => fn state => fn restored => fn deps_heap =>
                      TC.time_phase "call-replay-context" (fn () => run pinned_stores (#boundary state) (rev restored) deps_heap))
                fun from_deps () =
                  let
                    val base = Cache.toolchain_base_context tc
                    val path = Storage.deps_loaded_path (Actions.action_checkpoint_base checkpoints action) deps
                    val location = Local.host_heap_location store (Shared.checked_preload_family heap_key)
                    val module_store = Base.module_store tc
                    val run_from_deps = run [module_store] 0
                  in
                    HolbuildCache.with_module_store_pin module_store check (fn () =>
                      case Local.restore_local_heap ignore location base checkpoints action of
                          SOME _ => (TC.time_phase "call-replay-deps" (fn () => run_from_deps (rev (Actions.saved_chain [] path)) (SOME path))
                                     handle RestoreFailed => run_from_deps [] NONE)
                        | NONE => run_from_deps [] NONE)
                  end
              in
                if placeholders then from_deps ()
                else Checked.with_slot cache checkout {package = #package action, relative_path = #relative_path action}
                  (fn slot =>
                    case Option.join (Checked.with_record slot (retained slot)) of
                        SOME result => result
                      | NONE => from_deps ())
              end
      end
  in Storage.with_store_family_lease store family from_context end

(* A completed save is private until the driver verifies it and appends it
   to the same accepted revision's index. The worker may kill the group at
   any point, including while Poly/ML is writing the next save. *)
fun prepare remote toolchain {spec = text, attempt, checkout, file, next_charge_mb} dir report =
  let
    val cache = HolbuildCache.cache_root ()
    val root = Path.concat (cache, "action")
    fun replay lease = HolbuildProcessGroup.with_parent_group lease (fn () =>
      let val tc = toolchain ()
      in HolbuildCacheMaintenance.with_action_root_lock cache (fn () =>
      let
        (* The saved HOL state keeps absolute load paths. Hydrate the
           foreground root under its lock, and leave resident records only
           once the new tree is ready. *)
        val resident = HolbuildActionResident.fresh (Path.concat (cache, "action-resident"))
        fun read_only path = Posix.FileSys.chmod (path,
          Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.irgrp, Posix.FileSys.S.iroth])
        val _ = HolbuildActionResident.discard resident
        val _ = HolbuildRemoveTree.remove_untrusted_strict root
        val _ = Base.ensure_dir root
        val {checkpoints, spec, cutoff, action, policy, source, analysis, stage, environment, ...} =
          stage_source (fn () => ()) (SOME remote) tc {spec = text, file = file, deps = NONE, parents = []} dir root resident
            {scratch_path = Cache.action_scratch_path root, scratch_ready = read_only, tool_path = Cache.action_tool_path root,
             load_base = Worker.base_loaded_modules_reserved (fn run => run lease)}
        val _ = Base.write_text (Path.concat (stage, Path.file (#source_file action))) source
        val _ = Base.write_text (Path.concat (root, ".holbuild/resident")) ""
        val {boundaries, theorem_checkpoints, termination_diagnostics, declarations, ...} = analysis
        val store = Storage.share_store cache
        val deps_key = #deps_key action
        val heap_key = Shared.shared_heap_key tc root action
        val base = TC.base_state tc
        val timeouts = Setup.proof_timeouts policy
        val ends = map #2 (#spans declarations)
        val points = Path.concat (stage, "preparation-evidence")
        val evidence = Path.concat (points, "declarations")
        val timing = Path.concat (stage, "preparation-save-us")
        val timeout = Path.concat (stage, "holbuild-tactic-timeout.txt")
        val generated = Path.concat (stage, Base.generated_script_file)
        val start_script = Path.concat (stage, Base.script_start_file)
        val preload = Path.concat (stage, "holbuild-preload.sml")
        val _ = Base.write_plain_preload (map (Base.theory_load_line root) (#loads action)) preload
        val config = Path.concat (stage, Base.probe_config_file)
        val _ = Base.ensure_dir points
        val _ = Base.ensure_dir checkpoints
        val _ = Actions.write_probe_config (Setup.without_probes policy) false action
          {probe_config = config, probe_store = store, probe_points_dir = points,
           family = Actions.probe_family deps_key file, scan_family = "", scan_started = "",
           source_hash = file, probe_inputs = attempt, plumbing = [],
           depth = "", replay_until = NONE, boundaries = boundaries, termination_diagnostics = termination_diagnostics,
           probe_attempt = attempt, lease = ""}
        fun next_target contexts (rows : Checked.declaration list) =
          let
            val kept = foldl (fn (state : Checked.state, index) => Binarymap.insert (index, #boundary state, state))
                             (Binarymap.mkDict Int.compare) contexts
            fun choose _ [] = NONE
              | choose elapsed ((declaration : Checked.declaration) :: rest) =
                  if not (#finished declaration) then NONE
                  else
                    case Binarymap.peek (kept, #boundary declaration) of
                        SOME _ => choose 0 rest
                      | NONE =>
                          (* A resumed proof reports only its suffix time. Count
                             enough fully timed work to justify a save even
                             if some of the preceding replay is untimed. *)
                          let val spent = elapsed + (if #timing_complete declaration then #elapsed_us declaration else 0)
                          in
                            if spent > 100000 then SOME declaration
                            else choose spent rest
                          end
          in choose 0 rows end
        fun run_one slot (d : Checked.declaration) restored deps_heap before_byte =
          let
            val {start, boundary, ...} = d
            val save = Path.concat (checkpoints, "prepared-" ^ Int.toString boundary ^ ".save")
            val log = Path.concat (stage, "preparation-hol.log")
            val restored_ok = Path.concat (points, "restored")
            val _ = Base.remove_file evidence
            val _ = Base.remove_file timing
            val _ = Base.remove_file restored_ok
            val _ = Base.write_text generated
                  (Setup.instrumented_source NONE policy NONE false (SOME timeout) (#source_name action)
                (String.substring (source, 0, boundary)) before_byte
                (List.filter (fn cp => #boundary cp <= boundary) theorem_checkpoints) []
                (List.filter (fn t => #boundary t <= boundary) termination_diagnostics)
                {spans = List.filter (fn (_, stop) => stop <= boundary) (#spans declarations),
                 line_pragmas = List.filter (fn {offset, ...} => offset <= boundary) (#line_pragmas declarations)} ^
               "\nval _ = HolbuildProbePoints.finish_declarations ();\n" ^
               "val _ = let val began = Time.now () in\n" ^
               "HolbuildCheckpointSaveRuntime.save_checkpoint {label = \"prepared_context\", default_share = false, " ^
               "path = " ^ TC.sml_string save ^ ", ok_text = \"holbuild-prepared-context-v1\\n\", " ^
               "depth = HolbuildRuntime.save_hierarchy_depth ()};\n" ^
               "HolbuildRuntime.write_lines " ^ TC.sml_string timing ^
               " [LargeInt.toString (Time.toMicroseconds (Time.- (Time.now (), began)))] end;\n")
            val load_failure = "could not load checked state"
            fun run direct =
              let
                val restore_files =
                  if null restored orelse isSome direct then []
                  else
                    let val restore = Path.concat (stage, "holbuild-resume-point.sml")
                    in
                      Base.write_text restore (Actions.load_hierarchy_code load_failure restored ^
                        "val _ = TextIO.closeOut (TextIO.openOut " ^ TC.sml_string restored_ok ^ ");\n");
                      [restore]
                    end
                val argv = ["env"] @ environment @ [Base.statement_error_env ^ "=1"] @
                  TC.theory_run_argv tc @ ["--noconfig", "--holstate", Option.getOpt (direct, base)] @
                  restore_files @ [Path.concat (stage, "holbuild-child-policy.sml")] @
                  (if null restored then [preload] else []) @ [start_script]
                fun launch run = HolbuildProcessGroup.run_shell
                  (TC.child_script [] (SOME Cache.theory_child_oom_score) stage argv run log NONE)
                val _ = HolbuildHolSharedCache.note_hol_start ()
                val status = HolbuildActionSandbox.launch argv launch (fn status => status)
              in
                if OS.Process.isSuccess status then true
                else
                  let val message = Cache.child_log_detail log
                  in
                    case direct of
                        SOME leaf => if Actions.native_checkpoint_load_rejected leaf message then run NONE else false
                      | NONE => if not (null restored) andalso not (Storage.file_exists restored_ok) andalso
                                   String.isSubstring load_failure message
                                then raise RestoreFailed else false
                  end
              end
          in
            if not (run (Storage.direct_checkpoint_leaf base restored) andalso Storage.checkpoint_exists save) then
              (Base.warn "the preparation child did not complete a context save"; NONE)
            else
              let
                val parents = ref ([] : (string * string) list)
                fun remember (SOME at) fields =
                      if start = at then parents := map (fn text =>
                        case String.fields (fn c => c = #" ") text of
                            [name, hash] => (name, hash)
                          | _ => raise Stale) fields else ()
                  | remember NONE _ = ()
                val rows = valOf (Base.read_declaration_timings evidence remember)
                val elapsed = foldl (fn (d : HolbuildStatus.declaration_timing, acc) => #elapsed_us d + acc) 0 rows
                val cost = valOf (LargeInt.fromString (Base.read_text timing))
                val valid = Inputs.remote_parent_hashes_match remote (Inputs.theory_spec_deps spec) (!parents)
                val state =
                  if not valid then NONE
                  else Checked.retain_prepared slot
                    {attempt = attempt, action = action, source = source, base = base, restored = restored,
                     deps_heap = deps_heap, declaration = d, path = save, parents = !parents, timeouts = timeouts,
                     staging = dir, report = report}
              in Option.map (fn _ => (elapsed, cost)) state end
          end
        fun step slot replayed saved completed =
          if completed andalso saved >= 3 * replayed then "finished"
          else
            case Checked.with_record slot (fn record =>
              if #attempt record <> attempt orelse #source_hash record <> file orelse
                 #heap_key record <> SOME heap_key orelse #deps_key record <> deps_key orelse
                 Option.map #deps_output_key cutoff <> SOME (#deps_output_key record) then End "stale"
              else
                let
                  val contexts = List.filter (Checked.context_modules_available store (#family record))
                    (Checked.replay_contexts slot record
                    {action = action, source = source, first_changed = size source, deps_output_key = #deps_output_key record,
                     heap_key = heap_key, declaration_ends = ends, requested_timeouts = timeouts})
                  fun run (declaration : Checked.declaration) =
                    let
                      fun from_base () = run_one slot declaration [] NONE 0
                      fun from_deps () =
                        let
                          val context = Cache.toolchain_base_context tc
                          val path = Storage.deps_loaded_path (Actions.action_checkpoint_base checkpoints action) deps_key
                          val location = Local.host_heap_location store (Shared.checked_preload_family heap_key)
                        in
                          HolbuildCache.with_module_store_pin (Base.module_store tc) (fn () => ()) (fn () =>
                            case Local.restore_local_heap ignore location context checkpoints action of
                                SOME _ => (run_one slot declaration (Actions.saved_chain [] path) (SOME path) 0
                                           handle RestoreFailed => from_base ())
                              | NONE => from_base ())
                        end
                      val anchors = List.filter (fn state => #boundary state <= #start declaration) contexts
                    in
                      case with_checked_anchors (fn () => ()) store (#family record) anchors
                        (fn _ => fn state => fn restored => fn deps_heap =>
                          run_one slot declaration restored deps_heap (#boundary state)) of
                          SOME result => result
                        | NONE => from_deps ()
                    end
                in
                  case next_target contexts (#declarations record) of
                      NONE => End (if completed then "finished" else "unused")
                    | SOME declaration =>
                        case run declaration of
                            NONE => End "stale"
                          | SOME times => Saved times
                end) of
                SOME (Saved (elapsed, cost)) => step slot (replayed + elapsed) (saved + cost) true
              | SOME (End result) => result
              | NONE => "stale"
        val identity = {package = #package action, relative_path = #relative_path action}
      in Checked.with_slot cache checkout identity (fn slot => step slot 0 0 false) end)
      end)
  in
    Option.getOpt (HolbuildMachineMemory.reserve_preparation next_charge_mb replay, "memory")
  end

end

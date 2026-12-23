structure HolbuildCallReplay : sig
  type launch = {directory : string, state : string, chain : string list,
                 environment : string list, script : string, setup : string,
                 publish : {before_only : bool, check : unit -> unit, emit : string -> unit} -> unit}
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
structure Replay = HolbuildReplay
structure Local = HolbuildBuildExecLocalBuild
structure TC = HolbuildToolchain
structure Path = OS.Path

type launch = {directory : string, state : string, chain : string list,
                 environment : string list, script : string, setup : string,
                 publish : {before_only : bool, check : unit -> unit, emit : string -> unit} -> unit}

fun with_dependencies check tc ({checkpoints, store, action, ...} : Replay.staged) portable_inputs heap_key run =
  let
    val path = Storage.deps_loaded_path (Actions.action_checkpoint_base checkpoints action) (#deps_key action)
    val location = Local.host_heap_location store (Shared.checked_preload_family_for portable_inputs heap_key)
    val base = Cache.toolchain_base_context tc
    val module_store = Base.module_store tc
  in
    HolbuildCache.with_module_store_pin module_store check (fn () =>
      run {heap = Option.map (fn _ => path) (Local.restore_local_heap ignore location base checkpoints action),
           modules = [module_store]})
  end

fun stage_source check remote tc {spec = text, file, deps, parents} dir root resident
      {scratch_path, scratch_ready, tool_path, load_base} =
  let
    val checkpoints = Path.concat (dir, "checkpoints")
    val spec = Inputs.parse_action_spec
      (fn sha => Inputs.fetch_spec_text_from remote {hash = sha, dst = Path.concat (dir, "deps-bundle")}) text
    val _ = Inputs.verify_action_spec_for (isSome remote) spec
    val _ = if #sha256 (#source spec) = file andalso
                   TC.action_toolchain_key tc Base.exact_toolchain_key = Inputs.action_text_value spec "toolchain"
            then () else raise Replay.Stale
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
    val _ = if Option.getOpt (Option.map (fn key => #deps_key action = key) deps, true) then () else raise Replay.Stale
    val policy = Setup.without_checkpoints (Inputs.spec_policy spec)
    val _ = if Setup.probe_points_enabled policy then () else raise Replay.Stale
    val source = Base.read_text (#source_file action)
    val _ = if HolbuildHash.string_sha256 source = file then () else raise Replay.Stale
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
    val staged : Replay.staged =
      {root = root, stage = stage, checkpoints = checkpoints, store = Storage.share_store (HolbuildCache.cache_root ()),
       environment = environment, action = action, policy = policy, source = source, source_hash = file, analysis = analysis}
  in {staged = staged, spec = spec, cutoff = cutoff} end

fun with_source check remote tc {spec = text, attempt, checkout, file, deps, parents, locations, placeholders, statement} dir launch =
  let
    val root = Path.concat (dir, "action")
    val {staged as {stage, store, environment, action, ...}, spec, cutoff} =
      stage_source check remote tc {spec = text, file = file, deps = SOME deps, parents = parents}
        dir root (HolbuildActionResident.empty ())
        {scratch_path = fn sha => Path.concat (dir, "scratch/" ^ sha), scratch_ready = ignore,
         tool_path = fn _ => Path.concat (dir, "tools"),
         load_base = Worker.base_loaded_modules}
    val portable_inputs = Inputs.replay_portable_inputs spec
    val generation = Base.probe_attempt_id ()
    val identity =
      {probe_inputs = generation, plumbing = [], probe_attempt = if isSome remote then generation else attempt,
       lease = if isSome remote then attempt else ""}
    fun statement_file () =
      Option.map (fn sha =>
        let val path = Path.concat (dir, "statement")
        in Inputs.fetch_spec_blob_from remote {hash = sha, dst = path}; path end) statement
    fun handlers opened =
      let
        val fork = "(HolbuildCallEntry.replay_ready (); HolbuildCallEntry.solve (" ^ opened ^ "))"
        val solve =
          if placeholders orelse not portable_inputs then fork
          else
            let val digest = case statement of NONE => "NONE" | SOME sha => "(SOME " ^ TC.sml_string sha ^ ")"
            in "(case location of HolbuildProbePoints.Before start => " ^
               "HolbuildCallEntry.solve (fn () => ((" ^ opened ^ ") (); " ^
               "HolbuildProbePoints.save_before start " ^ digest ^ "; HolbuildCallEntry.replay_ready ()))" ^
               " | _ => " ^ fork ^ ")" end
      in
        "(fn location => fn saved => " ^ solve ^ ") " ^
        "HolbuildCallEntry.finish_replay HolbuildCallEntry.unavailable_replay HolbuildCallEntry.refuse_replay"
      end
    fun kept () =
      let
        val cache = HolbuildCache.cache_root ()
        val resident_root = Path.concat (cache, "action")
        val present = OS.FileSys.isDir resident_root handle OS.SysErr _ => false
        fun from_cone cone =
          let val heap_key = Shared.shared_heap_key tc resident_root action
          in
            {cache = cache, checkout = checkout, heap_key = heap_key,
             accepted = fn (record : Checked.record) =>
               if #source_hash record = file then SOME (#deps_output_key cone) else NONE,
             use_context = #portable,
             with_dependencies = with_dependencies check tc staged portable_inputs heap_key}
          end
      in if present andalso portable_inputs then Option.map from_cone cutoff else NONE end
    fun run {chain, script, setup, points, restored, deps_heap, modules} =
      let
        val sent = ref (Redblackset.empty String.compare)
        fun publish {before_only, check, emit} =
          if placeholders then ()
          else
            let
              val family = Actions.probe_family deps file
              val handles = Path.concat (points, Base.probe_handles_file)
              fun saved line =
                let val fields = String.fields (fn c => c = #"\t") line
                    fun has field = List.exists (fn value => value = field) fields
                in has "state=saved" andalso (not before_only orelse has "kind=before") andalso
                   not (Redblackset.member (!sent, line)) end
              val lines = if Storage.file_exists handles then List.filter saved (Base.probe_handles
                (Base.read_probe_sidecar handles Base.proof_log_footer_limit Base.proof_log_footer_overflow)) else []
              val publish_chain = Actions.checkpoint_publisher store family (TC.base_state tc)
              val ancestry = {restored = restored, deps_heap = deps_heap}
              fun publish_one line upload =
                (check ();
                 Actions.publish_probe_handle store family publish_chain ancestry points line;
                 upload ();
                 emit line;
                 sent := Redblackset.add (!sent, line))
            in
              case remote of
                  NONE => List.app (fn line => publish_one line (fn () => ())) lines
                | SOME cache => HolbuildRemoteCallState.publish_for_attempt cache tc modules
                    {store = store, family = family, handles = lines, stop = check} attempt publish_one
            end
      in launch {directory = stage, state = TC.base_state tc, chain = chain,
                 environment = environment, script = script, setup = setup, publish = publish} end
  in
    Replay.to_locations check tc staged identity
      {directory = dir, locations = locations, placeholders = placeholders, statement = statement_file,
       handlers = handlers, kept = kept} run
  end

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
        val {staged as {stage, action, policy, source, ...}, spec, cutoff} =
          stage_source (fn () => ()) (SOME remote) tc {spec = text, file = file, deps = NONE, parents = []} dir root resident
            {scratch_path = Cache.action_scratch_path root, scratch_ready = read_only, tool_path = Cache.action_tool_path root,
             load_base = Worker.base_loaded_modules_reserved (fn run => run lease)}
        val _ = Base.write_text (Path.concat (stage, Path.file (#source_file action))) source
        val _ = Base.write_text (Path.concat (root, ".holbuild/resident")) ""
        val heap_key = Shared.shared_heap_key tc root action
        val portable_inputs = Inputs.replay_portable_inputs spec
        fun accepted (record : Checked.record) =
          if #attempt record = attempt andalso #source_hash record = file andalso
             #heap_key record = SOME heap_key andalso #deps_key record = #deps_key action andalso
             Option.map #deps_output_key cutoff = SOME (#deps_output_key record)
          then SOME (#deps_output_key record) else NONE
        fun retain slot {declaration, path, restored, deps_heap, parents} _ =
          isSome (Checked.retain_prepared slot
            {attempt = attempt, portable_inputs = portable_inputs, action = action, source = source,
             base = TC.base_state tc, restored = restored,
             deps_heap = deps_heap, declaration = declaration, path = path, parents = parents,
             timeouts = Setup.proof_timeouts policy, staging = dir, report = report})
      in
        case Replay.save_contexts (fn () => ()) tc staged
               {probe_inputs = attempt, plumbing = [], probe_attempt = attempt, lease = ""}
               {cache = cache, checkout = checkout, heap_key = heap_key, accepted = accepted,
                use_context = fn context => not portable_inputs orelse #portable context,
                with_dependencies = with_dependencies (fn () => ()) tc staged portable_inputs heap_key}
               {from_start = true, oom_score = SOME Cache.theory_child_oom_score,
                parents_match = Inputs.remote_parent_hashes_match remote (Inputs.theory_spec_deps spec),
                retain = retain} of
            Replay.Finished => "finished"
          | Replay.Unused => "unused"
          | Replay.Stopped => "stale"
      end)
      end)
  in
    Option.getOpt (HolbuildMachineMemory.reserve_preparation next_charge_mb replay, "memory")
  end

end

structure HolbuildCallReplay : sig
  type launch = {directory : string, state : string, chain : string list,
                 environment : string list, script : string, setup : string,
                 publish : {before_only : bool, check : unit -> unit, emit : string -> unit} -> unit}
  val statement_file : HolbuildRemoteCache.t option -> string -> string option -> string option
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

structure Source = HolbuildCallSource

fun with_sources check remote store sources run =
  Source.with_files check store (Inputs.restore_call_source remote) sources run

fun with_dependencies check remote tc
      ({checkpoints, store, action, source_hash, source_stage, ...} : Replay.staged) portable_inputs heap_key run =
  let
    val path = Storage.deps_loaded_path (Actions.action_checkpoint_base checkpoints action) (#deps_key action)
    val scoped = Local.host_heap_location store (Shared.source_preload_family heap_key source_hash action)
    val legacy = Local.host_heap_location store (Shared.checked_preload_family_for portable_inputs heap_key)
    val base = Cache.toolchain_base_context tc
    val module_store = Base.module_store tc
    val modules = [module_store]
    fun place location = Local.restore_local_heap ignore location base checkpoints action
    fun start () = run {heap = NONE, modules = modules, sources = []}
    fun from_legacy () =
      case place legacy of
          SOME _ => run {heap = SOME path, modules = modules, sources = []}
        | NONE => start ()
    fun without_source () =
      if isSome source_stage then start () else from_legacy ()
    fun proven () =
      case Shared.with_source_preload (fn source => fn restore =>
             with_sources check remote store [source] (fn () => restore source))
             scoped (Shared.source_script source_hash action) path
             (fn () => place scoped)
             (fn source => fn _ => run {heap = SOME path, modules = modules, sources = [source]}) of
          SOME result => result
        | NONE => without_source ()

  in
    HolbuildCache.with_module_store_pin module_store check
      (if portable_inputs then proven else from_legacy)
  end

fun stage_source check remote tc {spec = text, file, deps, parents} dir root resident
      {scratch_path, scratch_ready, tool_path, load_base, stage_for_save} use =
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
    val store = Storage.share_store (HolbuildCache.cache_root ())
    fun prepare stage_root = Actions.prepare_theory_stage_at false true true tc stage_root action
    fun staged source_stage stage_root keep_source =
      let
        val stage = Actions.action_stage_at stage_root action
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
          {root = root, stage = stage, checkpoints = checkpoints, store = store, environment = environment,
           action = action, policy = policy, source = source, source_hash = file, analysis = analysis,
           source_stage = source_stage}
      in use {staged = staged, spec = spec, cutoff = cutoff, keep_source = keep_source} end
    fun transient () =
      let val stage_root = Storage.stage_root_at root (#input_key action)
      in prepare stage_root; staged NONE stage_root (fn () => ()) end
    fun stable () =
      let
        val file = Source.stage_io (fn () => Source.create store file
                     (#script_dir action) (Path.file (#source_file action)))
        val family = Source.family file
        val keep = ref false
        val _ = Source.stage_io (fn () => Storage.lease_store_family store family)
        fun release () =
          ((Source.stage_io (fn () => if !keep then Source.retain store file else Source.discard store file)
            handle Source.StageUnavailable _ => ());
           Storage.release_store_family store family)
        fun run () =
          let
            val stage_root = Source.stage_io (fn () =>
              let val stage_root = Source.stage_root store file
              in prepare stage_root; Actions.test_pause "HOLBUILD_TEST_CALL_SOURCE_STAGE_PAUSE"; stage_root end)
          in staged (SOME file) stage_root (fn () => keep := true) end
      in (Source.with_stage store root file run before release ()) handle e => (release (); raise e) end
  in
    if stage_for_save andalso Inputs.replay_portable_inputs spec andalso Actions.checkpoint_source_reusable policy action
    then (stable () handle Source.StageUnavailable _ => transient ())
    else transient ()
  end

fun statement_file remote dir =
  Option.map (fn sha =>
    let val path = Path.concat (dir, "statement")
    in Inputs.fetch_spec_blob_from remote {hash = sha, dst = path}; path end)

fun with_source check remote tc {spec = text, attempt, checkout, file, deps, parents, locations, placeholders, statement} dir launch =
  let
    val root = Path.concat (dir, "action")
    fun call {staged as {stage, store, environment, action, ...} : Replay.staged, spec, cutoff, keep_source} =
      let
        val portable_inputs = Inputs.replay_portable_inputs spec
        val generation = Base.probe_attempt_id ()
        val identity =
          {probe_inputs = generation, plumbing = [], probe_attempt = if isSome remote then generation else attempt,
           lease = if isSome remote then attempt else ""}
        fun kept () =
          let
            val cache = HolbuildCache.cache_root ()
            val resident_root = Path.concat (cache, "action")
            val present = OS.FileSys.isDir resident_root handle OS.SysErr _ => false
            fun from_cone cone =
              let val heap_key = Shared.shared_heap_key tc resident_root action
              in
                {cache = cache, checkout = checkout, heap_key = heap_key, module_store = NONE, parents_match = fn _ => true,
                 accepted = fn (record : Checked.record) =>
                   if #source_hash record = file then SOME (#deps_output_key cone) else NONE,
                 with_dependencies = with_dependencies check remote tc staged portable_inputs heap_key,
                 with_sources = with_sources check remote store}
              end
          in if present andalso portable_inputs then Option.map from_cone cutoff else NONE end
        fun run {chain, script, setup, points, restored, deps_heap, modules, sources} =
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
                    let
                      val fields = String.fields (fn c => c = #"\t") line
                      val before_state = HolbuildKVCodec.find "kind" fields = SOME "before"
                      val retained_sources = if before_state then sources else []
                      val _ = check ()
                      val stored =
                        (List.app (Source.verify check store) retained_sources;
                         Actions.publish_probe_handle_with_sources store family publish_chain ancestry points retained_sources check line;
                         upload ();
                         true)
                        handle Thread.Interrupt => raise Thread.Interrupt
                             | e =>
                                 if not before_state then raise e
                                 else (check ();
                                       Base.warn ("could not keep a before-declaration state: " ^ General.exnMessage e);
                                       false)
                    in
                      if stored then
                        (if before_state then keep_source () else ();
                         emit line; sent := Redblackset.add (!sent, line))
                      else ()
                    end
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
          {directory = dir, locations = locations, placeholders = placeholders,
           statement = fn () => statement_file remote dir statement, save_points = true,
           before = if portable_inputs andalso not placeholders then SOME {statement_hash = statement} else NONE,
           from_start = true, kept = kept} run
      end
  in
    stage_source check remote tc {spec = text, file = file, deps = SOME deps, parents = parents}
      dir root (HolbuildActionResident.empty ())
      {scratch_path = fn sha => Path.concat (dir, "scratch/" ^ sha), scratch_ready = ignore,
       tool_path = fn _ => Path.concat (dir, "tools"), load_base = Worker.base_loaded_modules,
       stage_for_save = not placeholders andalso
         List.exists (fn HolbuildCallRequest.Before _ => true | _ => false) locations} call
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
        fun prepare_staged {staged as {store, action, policy, source, source_stage, ...} : Replay.staged,
                            spec, cutoff, keep_source} =
          let
            val _ = Base.write_text (Path.concat (root, ".holbuild/resident")) ""
            val heap_key = Shared.shared_heap_key tc root action
            val portable_inputs = Inputs.replay_portable_inputs spec
            fun accepted (record : Checked.record) =
              if #attempt record = attempt andalso #source_hash record = file andalso
                 #heap_key record = SOME heap_key andalso #deps_key record = #deps_key action andalso
                 Option.map #deps_output_key cutoff = SOME (#deps_output_key record)
              then SOME (#deps_output_key record) else NONE
            fun retain slot {declaration, path, restored, deps_heap, parents, sources} _ =
              (case Checked.retain_prepared slot
                {attempt = attempt, generation = NONE, sources = sources,
                 action = action, source = source, base = TC.base_state tc, restored = restored,
                 deps_heap = deps_heap, declaration = declaration, path = path, parents = parents,
                 timeouts = Setup.proof_timeouts policy, staging = dir,
                 report = fn {state, boundary, bytes, ...} => report (String.concatWith " "
                   ["retained", state, Position.toString bytes, Int.toString boundary])} of
                  SOME _ => (if null sources then () else keep_source (); true)
                | NONE => false)
          in
            if portable_inputs andalso not (isSome source_stage) then "unused"
            else case Replay.save_contexts (fn () => ()) tc staged
                   {probe_inputs = attempt, plumbing = [], probe_attempt = attempt, lease = ""}
                   {cache = cache, checkout = checkout, heap_key = heap_key, module_store = NONE, accepted = accepted,
                    parents_match = Inputs.remote_parent_hashes_match remote (Inputs.theory_spec_deps spec),
                    with_dependencies = with_dependencies (fn () => ()) (SOME remote) tc staged portable_inputs heap_key,
                    with_sources = with_sources (fn () => ()) (SOME remote) store}
                   {from_start = true, oom_score = SOME Cache.theory_child_oom_score, lease = lease, retain = retain,
                    use_context = fn context =>
                      not portable_inputs orelse (case #context_use context of Checked.Portable _ => true | _ => false)} of
                Replay.Finished => "finished"
              | Replay.Unused => "unused"
              | Replay.Stopped => "stale"
          end
      in
        stage_source (fn () => ()) (SOME remote) tc {spec = text, file = file, deps = NONE, parents = []} dir root resident
          {scratch_path = Cache.action_scratch_path root, scratch_ready = read_only, tool_path = Cache.action_tool_path root,
           load_base = Worker.base_loaded_modules_reserved (fn run => run lease), stage_for_save = true}
          prepare_staged
      end)
      end)
  in
    Option.getOpt (HolbuildMachineMemory.reserve_preparation next_charge_mb replay, "memory")
  end

end

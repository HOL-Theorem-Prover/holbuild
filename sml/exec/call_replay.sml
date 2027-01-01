structure HolbuildCallReplay : sig
  type validation = {parents_match : (string * string) list -> bool,
                     missing_dependency : (string -> bool) option}
  datatype retry = FromStart | WithKept
  exception NeedFull of retry
  type launch = {directory : string, state : string, chain : string list,
                 environment : string list, script : string, setup : string,
                 publish : unit -> string list,
                 publish_before : (HolbuildFileLock.wait_budget -> (string -> unit) -> string list -> unit) option}
  (* The statement to save the state before a declaration with, or NONE when a
     later call at this place could need more than the source, its parents and
     the statement. [plain_inputs] says the action has no others. *)
  val saved_before : {locations : HolbuildCallRequest.location list, placeholders : bool,
                      statement : string option, plain_inputs : bool} -> {statement_hash : string option} option
  (* Moves saved states into the staged store and emits their handles. The
     function given, if any, shares them further once all are out. *)
  val publish_before : HolbuildToolchain.t -> HolbuildReplay.staged -> HolbuildReplay.launch ->
    ((unit -> unit) -> string list -> unit) option ->
    HolbuildFileLock.wait_budget -> (string -> unit) -> string list -> unit
  val statement_file : HolbuildRemoteCache.t option -> string -> string option -> string option
  val with_source : (unit -> unit) -> HolbuildRemoteCache.t option -> HolbuildToolchain.t ->
    {spec : string, attempt : string, checkout : string option, file : string, deps : string,
     parents : HolbuildBuildExecRemoteClient.replay_parent_file list,
     locations : HolbuildCallRequest.location list, placeholders : bool, statement : string option,
     save_points : bool, before_saves : bool} ->
    string -> (validation option -> launch -> 'a) -> 'a
  val prepare : HolbuildRemoteCache.t -> (unit -> HolbuildToolchain.t) ->
    {spec : string, attempt : string, checkout : string option, file : string, next_charge_mb : int} ->
    string -> (string -> unit) -> string
end =
struct

structure Base = HolbuildBuildExecBase
structure Inputs = HolbuildBuildExecWorkerInputs
structure Resident = HolbuildActionResident
structure Diagnostics = HolbuildBuildExecWorkerDiagnostics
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

type validation = {parents_match : (string * string) list -> bool,
                   missing_dependency : (string -> bool) option}
datatype retry = FromStart | WithKept
exception NeedFull of retry

type launch = {directory : string, state : string, chain : string list,
                 environment : string list, script : string, setup : string,
                 publish : unit -> string list,
                 publish_before : (HolbuildFileLock.wait_budget -> (string -> unit) -> string list -> unit) option}

fun with_dependencies check tc spec ({checkpoints, store, action, ...} : Replay.staged) heap_key run =
  let
    val path = Storage.deps_loaded_path (Actions.action_checkpoint_base checkpoints action) (#deps_key action)
    val location = Local.host_heap_location store (Shared.checked_preload_family heap_key)
    val base = Cache.toolchain_base_context tc
    val module_store = Base.module_store tc
  in
    HolbuildCache.with_module_store_pin module_store check (fn () =>
      run {heap = if Inputs.can_share_checked_preload spec
                  then Option.map (fn _ => path) (Local.restore_local_heap ignore location base checkpoints action)
                  else NONE,
           modules = [module_store]})
  end

fun stage_source check remote tc {spec = text, file, deps, parents} dir root resident
      {scratch_path, scratch_ready, tool_path, load_base, prefer_light} =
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
    fun with_remote cache =
      let
        val spec_deps = Inputs.theory_spec_deps spec
        fun hydrate mode = TC.time_phase "call-hydrate" (fn () =>
          (check (); Inputs.hydrate_action_root NONE cache NONE root resident spec mode))
        fun resolve records =
          let
            val loaded = load_base {check_cancelled = check, record_phase = ignore} tc
            val snapshots = map Resident.snapshot records
            val disk_manifest = ref false
            val manifest = Inputs.resident_manifests root spec_deps snapshots
            fun known path =
              case manifest path of NONE => (disk_manifest := true; NONE) | found => found
            val cutoff = TC.time_phase "call-cutoff" (fn () => Worker.spec_early_cutoff_with
              {dep_hashes = Worker.resident_hashes root snapshots,
               skip_loaded = {base_loaded = loaded, follow = true, known_manifest = known}} root spec)
          in (cutoff, !disk_manifest) end
        fun validated records missing : validation option =
          Option.map (fn _ =>
            let
              val by_name = Inputs.deps_by_parent_name spec_deps
              val snapshots = map Resident.snapshot records
              fun matches (parent as (name, hash)) =
                case Binarymap.peek (by_name, name) of
                    NONE => Storage.installed_parent_matches (#holdir tc) parent
                  | SOME entries =>
                      List.all (fn {stem, ...} =>
                        case List.getItem (List.mapPartial (fn find => find (Base.in_root root stem)) snapshots) of
                            SOME (entry, _) => #dat_hash entry = hash
                          | NONE => false) entries
            in {parents_match = List.all matches, missing_dependency = missing} end) deps
        fun installed () = (#1 (resolve [resident]), validated [resident] NONE)
        fun full mode = (ignore (hydrate mode); installed ())
        fun use_light result =
          case result of
              NONE => (installed (), NONE)
            | SOME {records, hints} =>
                if Inputs.drop_stale_dep_copies NONE cache spec_deps (Inputs.spec_direct_dep spec)
                then (full Inputs.Full, NONE)
                else
                  let
                    val active = [records (), resident]
                    val (cutoff, disk_manifest) = resolve active
                    fun install () = full (Inputs.Install (hints ()))
                  in
                    if disk_manifest orelse Option.map #deps_key cutoff <> deps
                    then (install (), NONE)
                    else ((cutoff, validated active (SOME (Diagnostics.dependency_file spec))), SOME install)
                  end
      in
        if prefer_light andalso not (#install_dependencies_first spec) then
          case (SOME (hydrate Inputs.Light)
                handle Inputs.ActionFailed (Inputs.InputMissing _, _) => NONE) of
              SOME result => use_light result
            | NONE => (full Inputs.Full, NONE)
        else (full Inputs.Full, NONE)
      end
    val (initial, install) =
      case remote of
          NONE => (Inputs.hydrate_local_replay root resident spec parents; ((NONE, NONE), NONE))
        | SOME cache => with_remote cache
    fun stage (cutoff, validation) =
      let
        val action = Inputs.spec_theory_action root spec (Worker.cutoff_context spec cutoff)
        val _ = if Option.getOpt (Option.map (fn key => #deps_key action = key) deps, true) then () else raise Replay.Stale
        val policy = Setup.without_checkpoints (Inputs.spec_policy spec)
        val _ = if Setup.probe_points_enabled policy then () else raise Replay.Stale
        val source = Base.read_text (#source_file action)
        val _ = if HolbuildHash.string_sha256 source = file then () else raise Replay.Stale
        val analysis = Local.action_checkpoints tc policy checkpoints action source
        val stage = Actions.action_stage root action
        val light = isSome (Option.mapPartial #missing_dependency validation)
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
        val environment = Cache.theory_input_env {tools = tools, scratch = scratch} @
          (if light then [Base.report_missing_loads_env ^ "=1"] else [])
        val staged : Replay.staged =
          {root = root, stage = stage, checkpoints = checkpoints, store = Storage.share_store (HolbuildCache.cache_root ()),
           environment = environment, action = action, policy = policy, source = source, source_hash = file, analysis = analysis}
      in {staged = staged, cutoff = cutoff, validation = validation} end
  in {ready = stage initial, spec = spec, install = Option.map (fn run => fn () => stage (run ())) install} end

fun statement_file remote dir =
  Option.map (fn sha =>
    let val path = Path.concat (dir, "statement")
    in Inputs.fetch_spec_blob_from remote {hash = sha, dst = path}; path end)

fun saved_before {locations, placeholders, statement, plain_inputs} =
  let
    fun before_location (HolbuildCallRequest.Before _) = true
      | before_location _ = false
  in
    if plain_inputs andalso not placeholders andalso List.exists before_location locations
    then SOME {statement_hash = statement} else NONE
  end

fun publish_before tc ({store, action, source_hash, ...} : Replay.staged)
      ({points, restored, deps_heap, ...} : Replay.launch) share
      (budget as {check, ...} : HolbuildFileLock.wait_budget) emit lines =
  let
    val family = Actions.probe_family (#deps_key action) source_hash
    val publish_chain = Actions.checkpoint_publisher_using (SOME budget) store family (TC.base_state tc)
    fun keep line =
      let
        val reference = Actions.probe_generation_reference (String.fields (fn c => c = #"\t") line)
        val _ = check ()
        val _ = Actions.publish_probe_reference_using (SOME budget) store family publish_chain
          {restored = restored, deps_heap = deps_heap} points reference
          {announce = fn () => (), before_install = check}
        val _ = Actions.probe_generation store family reference
      in check (); emit line end
  in
    List.app keep lines;
    Option.app (fn send => send check lines) share
  end

(* A record without its inputs can't show that it had none of the excluded ones. *)
fun plain_record source (record : Checked.record) =
  let
    fun plain inputs =
      let
        val {spec, ...} = Checked.assemble inputs
          {source_hash = #source_hash record, source_size = Position.fromInt (size source)}
        val header = #1 (Substring.position "\naction-text\n" (Substring.full spec))
        fun excluded line = List.exists (fn prefix => String.isPrefix prefix line)
          ["option scratch-input=", "option tool-cache=", "file input ", "output extra "]
      in not (List.exists excluded (HolbuildKVCodec.lines (Substring.string header))) end
  in Option.getOpt (Option.map plain (#inputs record), false) end

fun with_source check remote tc {spec = text, attempt, checkout, file, deps, parents, locations, placeholders, statement, save_points, before_saves} dir launch =
  let
    val root = Path.concat (dir, "action")
    val scratch = Path.concat (dir, "scratch")
    val tools = Path.concat (dir, "tools")
    val {ready, install, spec} =
      stage_source check remote tc {spec = text, file = file, deps = SOME deps, parents = parents}
        dir root (HolbuildActionResident.empty ())
        {scratch_path = fn sha => Path.concat (scratch, sha), scratch_ready = ignore,
         tool_path = fn _ => tools,
         load_base = Worker.base_loaded_modules, prefer_light = true}
    val save_before = saved_before
      {locations = locations, placeholders = placeholders, statement = statement,
       plain_inputs = before_saves andalso null (#scratch_inputs spec) andalso not (isSome (#tool_cache spec)) andalso
                      null (#inputs spec) andalso null (#extra_outputs spec)}
    val generation = Base.probe_attempt_id ()
    val identity =
      {probe_inputs = generation, plumbing = [], probe_attempt = if isSome remote then generation else attempt,
       lease = if isSome remote then attempt else ""}
    fun replay directory from_start allow_kept {staged as {stage, store, environment, action, source, ...}, cutoff, validation} =
      let
        fun kept () =
          let
            val cache = HolbuildCache.cache_root ()
            fun from_cone cone =
              Option.map (fn heap_key =>
                {cache = cache, checkout = checkout, heap_key = heap_key, module_store = NONE, parents_match = Option.getOpt (Option.map #parents_match validation, fn _ => true),
                 accepted = fn (record : Checked.record) =>
                   if #source_hash record = file then SOME (#deps_output_key cone) else NONE,
                 with_dependencies = with_dependencies check tc spec staged heap_key})
                (Shared.replay_heap_key tc cache action)
          in if allow_kept then Option.mapPartial from_cone cutoff else NONE end
        fun run (launched as {chain, script, setup, points, restored, deps_heap, modules} : Replay.launch) =
          let
            val family = Actions.probe_family deps file
            val ancestry = {restored = restored, deps_heap = deps_heap}
            fun handles file =
              let
                val path = Path.concat (points, file)
                fun saved line = List.exists (fn field => field = "state=saved")
                  (String.fields (fn c => c = #"\t") line)
              in
                if Storage.file_exists path then List.filter saved (Base.probe_handles
                  (Base.read_probe_sidecar path Base.proof_log_footer_limit Base.proof_log_footer_overflow))
                else []
              end
            fun publish () =
              if placeholders then []
              else
                let
                  val lines = handles Base.probe_handles_file
                  val publish_chain = Actions.checkpoint_publisher store family (TC.base_state tc)
                  val _ = List.app (Actions.publish_probe_handle store family publish_chain ancestry points) lines
                  val _ = Option.app (fn cache => HolbuildRemoteCallState.publish_for_attempt cache tc modules
                    {store = store, family = family, handles = lines, stop = check} attempt) remote
                in lines end
            val share = Option.map (fn cache => fn stop => fn lines =>
              HolbuildRemoteCallState.publish_for_attempt cache tc modules
                {store = store, family = family, handles = lines, stop = stop} attempt) remote
            (* A handle goes out before the shared upload. A caller that
               can't open its state replays to the boundary instead. *)
            fun replayable emit line = emit (line ^ "\treplay=" ^ Option.getOpt (statement, "-"))
            fun publish_replayable budget emit =
              publish_before tc staged launched share budget (replayable emit)
          in launch validation {directory = stage, state = TC.base_state tc, chain = chain,
                     environment = environment, script = script, setup = setup,
                     publish = publish,
                     publish_before = Option.map (fn _ => publish_replayable) save_before} end
      in
        Replay.to_locations check tc staged identity
          {directory = directory, locations = locations, placeholders = placeholders,
           statement = fn () => statement_file remote directory statement,
           save_points = save_points, save_before = save_before,
           may_save = fn NONE => true | SOME record => plain_record source record,
           from_start = from_start, kept = kept} run
      end
    fun remove path = TC.time_phase "call-remove" (fn () => HolbuildRemoveTree.remove_untrusted path)
    fun warm directory =
      let
        val _ = Base.ensure_dir directory
        fun cleanup () = remove directory
      in (replay directory false true ready handle e => (cleanup (); raise e)) before cleanup () end
    datatype 'a light_result = Answer of 'a | InstallFull of retry
  in
    case install of
        NONE => replay dir true true ready
      | SOME full =>
          let
            val result =
              (Answer (warm (Path.concat (dir, "light"))) handle
                 Replay.NoState _ => InstallFull FromStart | NeedFull retry => InstallFull retry)
          in
            case result of
                Answer answer => answer
              | InstallFull retry =>
                  (List.app HolbuildRemoveTree.remove_untrusted_strict
                     [HolbuildActionSandbox.child_home root, scratch, tools];
                   replay dir true (retry = WithKept) (full ()))
          end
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
        val {ready = {staged as {stage, action, policy, source, ...}, cutoff, ...}, spec, ...} =
          stage_source (fn () => ()) (SOME remote) tc {spec = text, file = file, deps = NONE, parents = []} dir root resident
            {scratch_path = Cache.action_scratch_path root, scratch_ready = read_only, tool_path = Cache.action_tool_path root,
             load_base = Worker.base_loaded_modules_reserved (fn run => run lease), prefer_light = false}
        val _ = Base.write_text (Path.concat (root, ".holbuild/resident")) ""
        val heap_key = Shared.shared_heap_key tc root action
        fun accepted (record : Checked.record) =
          if #attempt record = attempt andalso #source_hash record = file andalso
             #heap_key record = SOME heap_key andalso #deps_key record = #deps_key action andalso
             Option.map #deps_output_key cutoff = SOME (#deps_output_key record)
          then SOME (#deps_output_key record) else NONE
        fun retain slot {declaration, path, restored, deps_heap, parents} _ =
          isSome (Checked.retain_prepared slot
            {attempt = attempt, generation = NONE, action = action, source = source, base = TC.base_state tc,
             restored = restored,
             deps_heap = deps_heap, declaration = declaration, path = path, parents = parents,
             timeouts = Setup.proof_timeouts policy, staging = dir,
             report = fn {state, boundary, bytes, ...} => report (String.concatWith " "
               ["retained", state, Position.toString bytes, Int.toString boundary])})
      in
        case Replay.save_contexts (fn () => ()) tc staged
               {probe_inputs = attempt, plumbing = [], probe_attempt = attempt, lease = ""}
               {cache = cache, checkout = checkout, heap_key = heap_key, module_store = NONE, accepted = accepted,
                parents_match = Inputs.remote_parent_hashes_match remote (Inputs.theory_spec_deps spec),
                with_dependencies = with_dependencies (fn () => ()) tc spec staged heap_key}
               {from_start = true, oom_score = SOME Cache.theory_child_oom_score, lease = lease, retain = retain} of
            Replay.Finished => "finished"
          | Replay.Unused => "unused"
          | Replay.Stopped => "stale"
      end)
      end)
  in
    Option.getOpt (HolbuildMachineMemory.reserve_preparation next_charge_mb replay, "memory")
  end

end

structure HolbuildCliRunTheory : sig
  val reject : string -> 'a
  val run : bool ref -> string option -> int option -> int option -> string list -> unit
end =
struct
local
  structure Options = HolbuildCliOptions
  structure Control = HolbuildTheoryControl
  structure Wire = HolbuildMachineOutput
  structure Status = HolbuildStatus
  structure Plan = HolbuildBuildPlan
  structure Base = HolbuildBuildExecBase
  structure Deps = HolbuildRunTheoryDependencies
  structure Proof = HolbuildBuildExecProofSetup
  structure Actions = HolbuildBuildExecTheoryActions
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure Cache = HolbuildBuildExecTheoryCache
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure Schedule = HolbuildBuildExecScheduling
  structure Modules = HolbuildBuildExecWorkerModules
  structure WorkerRun = HolbuildBuildExecWorkerRun
  structure RuntimeModule = HolbuildProofRuntimeModule
  structure Failure = HolbuildBuildExecWorkerInputs
  structure Diagnostics = HolbuildBuildExecWorkerDiagnostics
  structure Keys = HolbuildActionAuxKeys
  structure Checked = HolbuildBuildExecSharedCheckpoints.Checked
  structure Shared = HolbuildBuildExecSharedCheckpoints
  structure SavedPoint = HolbuildSavedPoint
  structure Descriptor = HolbuildTheoryDescriptor
  structure Cone = HolbuildTheoryCone
  structure PlanDeps = HolbuildPlanDeps
  structure Session = HolbuildSessionCheckpoints
  structure Report = HolbuildTheoryRunReport
  structure Planned = HolbuildPlannedDependencies
  structure LateParents = HolbuildLateParents
  structure Replay = HolbuildReplay
  structure Toolchain = HolbuildToolchain
  structure Path = OS.Path

  datatype cone_source = ConePath of string
    | ConeRoot of {directory : string, deps_output_key : string, load_index : string option, plan_deps : string option}

  datatype run_source =
      Full of {key : string, plan_file : string option, write_cone : string option,
               descriptor : Descriptor.unresolved option}
    | Saved of {descriptor : Descriptor.t, cone : cone_source, confirm : string option}
    | Cold of {descriptor : Descriptor.unresolved, directory : string, plan_deps_key : string,
               plan_deps : string option, delta : string option, load_index : string option, write_cone : bool}
  type request = {target : string, source : run_source, control_fd : int option, late : string list,
                  tool_cache : string option, scratch : string list, session_checkpoints : string option,
                  checkpoint_target : bool, failed_prefix_only : bool, first_changed : int option, flags : string list,
                  edit_base : string option, prepare : bool}

  fun required name value =
    case value of SOME text => text | NONE => raise Options.Error ("run-theory requires " ^ name)

  fun parse holdir args : request =
    let
      val target = ref NONE
      val key = ref NONE
      val plan_file = ref NONE
      val write_cone = ref NONE
      val descriptor = ref NONE
      val confirm = ref NONE
      val cone_index = ref NONE
      val cone_dir = ref NONE
      val deps_output_key = ref NONE
      val load_index = ref NONE
      val plan_deps = ref NONE
      val plan_deps_key = ref NONE
      val plan_deps_delta = ref NONE
      val write_directory_cone = ref false
      val control_fd = ref NONE
      val late = ref []
      val tool_cache = ref NONE
      val scratch = ref []
      val checkpoint_target = ref false
      val failed_prefix_only = ref false
      val session_checkpoints = ref NONE
      val first_changed = ref NONE
      val edit_base = ref NONE
      val prepare = ref false
      fun path name set = Options.read_operand (name ^ " requires a value") (fn text => set text)
      val (flags, args) = HolbuildCliMachinePlan.build_flags args
      val directory_mode = List.exists (fn arg => arg = "--cone-index-dir" orelse
                               String.isPrefix "--cone-index-dir=" arg) args
      fun option flags (name, value, raw) =
        case (name, value) of
            ("--target", _) => path name (fn text => (target := SOME text; flags))
          | ("--input-key", _) => path name (fn text => (key := SOME text; flags))
          | ("--plan", _) => path name (fn text => (plan_file := SOME text; flags))
          | ("--write-cone-index", NONE) => if directory_mode then (write_directory_cone := true; Options.Consume flags)
            else path name (fn text => (write_cone := SOME text; flags))
          | ("--write-cone-index", _) => path name (fn text => (write_cone := SOME text; flags))
          | ("--descriptor", _) => path name (fn text => (descriptor := SOME text; flags))
          | ("--confirm-descriptor", _) => path name (fn text => (confirm := SOME text; flags))
          | ("--cone-index", _) => path name (fn text => (cone_index := SOME text; flags))
          | ("--cone-index-dir", _) => path name (fn text => (cone_dir := SOME text; flags))
          | ("--deps-output-key", _) => path name (fn text => (deps_output_key := SOME text; flags))
          | ("--load-index", _) => path name (fn text => (load_index := SOME text; flags))
          | ("--plan-deps-key", _) => path name (fn text => (plan_deps_key := SOME text; flags))
          | ("--plan-deps-delta", _) => path name (fn text => (plan_deps_delta := SOME text; flags))
          | ("--plan-deps", _) => path name (fn text => (plan_deps := SOME text; flags))
          | ("--control-fd", _) => path name (fn text => (control_fd := SOME (Wire.parse_fd name text); flags))
          | ("--late-parent", _) => path name (fn text => (late := text :: !late; flags))
          | ("--tool-cache-dir", _) => path name (fn text => (tool_cache := SOME text; flags))
          | ("--scratch-input", _) => path name (fn text => (scratch := text :: !scratch; flags))
          | ("--session-checkpoints", _) => path name (fn text => (session_checkpoints := SOME text; flags))
          | ("--first-changed-byte", _) => path name (fn text =>
              (first_changed := SOME (Wire.parse_fd name text); flags))
          | ("--edit-base-sha", _) => path name (fn text => (edit_base := SOME text; flags))
          | ("--prepare", NONE) => (prepare := true; Options.Consume flags)
          | ("--checkpoint-target", NONE) => (checkpoint_target := true; Options.Consume flags)
          | ("--failed-prefix-only", NONE) => (failed_prefix_only := true; Options.Consume flags)
          | ("--generated-inputs", NONE) => (HolbuildSourceIndex.take_generated_inputs (); Options.Consume flags)
          | ("--force", SOME "theory") => Options.Consume (raw :: flags)
          | ("--allow-cache-timeout-discrepancy", NONE) => Options.Consume (raw :: flags)
          | _ => raise Options.Error ("unknown run-theory option: " ^ raw)
      val (flags, _) = Options.split_options option flags args
      val _ =
        if !checkpoint_target andalso List.exists (fn flag =>
          flag = "--check-only" orelse flag = "--skip-checkpoints" orelse flag = "--no-checkpoint-saves") flags
        then raise Options.Error "--checkpoint-target requires checkpoint saves for a build"
        else ()
      val _ =
        if not (!failed_prefix_only) then ()
        else if !checkpoint_target orelse List.exists (fn flag =>
          flag = "--probes-may-follow" orelse flag = "--skip-checkpoints" orelse flag = "--no-checkpoint-saves" orelse
          flag = "--scan-failures") flags
        then raise Options.Error "--failed-prefix-only cannot be combined with --checkpoint-target, --probes-may-follow, --skip-checkpoints, --no-checkpoint-saves or --scan-failures"
        else ()
      val _ =
        if null (!late) orelse isSome (!control_fd) then ()
        else raise Options.Error "--late-parent requires --control-fd"
      val _ =
        if isSome (!confirm) andalso
           (not (isSome (!deps_output_key) andalso isSome (!control_fd)) orelse
            isSome (!tool_cache) orelse !prepare orelse !failed_prefix_only)
        then raise Options.Error "--confirm-descriptor requires a saved run with --deps-output-key and --control-fd, and cannot be combined with --tool-cache-dir, --prepare or --failed-prefix-only"
        else ()
      fun digest flag value =
        if HolbuildHash.valid_sha256 value then String.map Char.toLower value
        else raise Options.Error ("invalid " ^ flag ^ ": expected a SHA-256 digest")
      val edit_base = Option.map (digest "--edit-base-sha") (!edit_base)
      val _ =
        if !prepare andalso
           (isSome edit_base orelse isSome (!first_changed) orelse isSome (!plan_deps_key) orelse
            !failed_prefix_only orelse not (isSome (!cone_dir) andalso isSome (!session_checkpoints)))
        then raise Options.Error "--prepare requires a saved run with --cone-index-dir and --session-checkpoints, and takes no edit options or --failed-prefix-only"
        else ()
      val descriptor = Option.map Descriptor.read_unresolved (!descriptor)
      val (target, key) =
        case descriptor of
            NONE => (required "--target" (!target), digest "--input-key" (required "--input-key" (!key)))
          | SOME {logical, input_key, ...} =>
              if getOpt (!target, logical) = logical andalso getOpt (!key, input_key) = input_key
              then (logical, input_key) else raise Options.Error "theory descriptor target or input key changed"
      fun saved flag cone =
        let val descriptor = required "--descriptor" descriptor
        in
          if isSome (!plan_file) orelse isSome (!write_cone) orelse !write_directory_cone orelse
             isSome (!plan_deps_key) orelse isSome (!plan_deps_delta) orelse not (null (!late)) orelse
             List.exists (fn flag => flag <> "--allow-cache-timeout-discrepancy") flags orelse !checkpoint_target
          then raise Options.Error (flag ^ " uses the policy in --descriptor")
          else Saved {descriptor = #resolve descriptor holdir, cone = cone, confirm = !confirm}
        end
      val source =
        case (!cone_index, !cone_dir) of
            (SOME _, SOME _) => raise Options.Error "--cone-index and --cone-index-dir are mutually exclusive"
          | (NONE, SOME directory) =>
              if isSome (!plan_deps_key) then
                let
                  val descriptor = required "--descriptor" descriptor
                  val _ = if isSome (!plan_file) orelse isSome (!write_cone) orelse isSome (!deps_output_key) orelse
                             not (null (!late)) orelse !checkpoint_target orelse
                             List.exists (fn flag => flag <> "--force=theory" andalso
                               flag <> "--allow-cache-timeout-discrepancy") flags
                          then raise Options.Error "cold descriptor execution uses the policy in --descriptor"
                          else ()
                in
                  Cold {descriptor = descriptor, directory = directory,
                        plan_deps_key = digest "--plan-deps-key" (valOf (!plan_deps_key)),
                        plan_deps = !plan_deps, delta = !plan_deps_delta, load_index = !load_index,
                        write_cone = !write_directory_cone}
                end
              else saved "--cone-index-dir" (ConeRoot {directory = directory,
                deps_output_key = digest "--deps-output-key" (required "--deps-output-key" (!deps_output_key)),
                load_index = !load_index, plan_deps = !plan_deps})
          | (legacy, NONE) =>
              if isSome (!deps_output_key) orelse isSome (!load_index) orelse isSome (!plan_deps) orelse isSome (!plan_deps_key) orelse isSome (!plan_deps_delta)
              then raise Options.Error "--deps-output-key, --load-index and --plan-deps options require --cone-index-dir"
              else case legacy of
                  SOME path => saved "--cone-index" (ConePath path)
                | NONE => Full {key = key, plan_file = !plan_file, write_cone = !write_cone, descriptor = descriptor}
      fun scratch_path path =
        let val path = OS.FileSys.fullPath path
        in
          if HolbuildCache.is_regular_entry path andalso not (String.isSubstring ":" path) then path
          else raise Options.Error ("invalid --scratch-input " ^ HolbuildHash.quote path)
        end
      val scratch = map scratch_path (rev (!scratch))
      val _ =
        case descriptor of
            SOME {policy, ...} =>
              if !failed_prefix_only andalso
                 (Proof.probe_points_enabled policy orelse not (Proof.checkpoint_saves_enabled policy))
              then raise Options.Error "--failed-prefix-only cannot be used with a descriptor that marks probe points or disables checkpoint saves"
              else ()
          | NONE => ()
      val checkpoint_target =
        not (!failed_prefix_only) andalso
        case descriptor of
            SOME {policy, ...} =>
              Proof.checkpoint_target_enabled policy orelse Proof.probe_points_enabled policy
          | NONE => !checkpoint_target orelse isSome (!session_checkpoints) orelse
                    List.exists (fn flag => flag = "--probes-may-follow") flags
    in
      {target = target, source = source, control_fd = !control_fd, late = rev (!late),
       tool_cache = Option.map HolbuildProject.absolute_from_cwd (!tool_cache), scratch = scratch,
       session_checkpoints = Option.map HolbuildProject.absolute_from_cwd (!session_checkpoints),
       checkpoint_target = checkpoint_target, failed_prefix_only = !failed_prefix_only,
       first_changed = !first_changed, flags = flags, edit_base = edit_base, prepare = !prepare}
    end

  val event = Report.event
  val failed = Report.failure_event
  fun missing key detail = raise Failure.ActionFailed (Failure.InputMissing ["theory " ^ key], detail)
  fun publication detail = raise Failure.ActionFailed (Failure.PublishFailure, detail)

  fun with_marker marker notify f =
    let
      datatype marker_state = Pending | Sent | Failed of exn | Stopped
      val state = ref Pending
      val mutex = Mutex.mutex ()
      val owner = Thread.self ()
      fun synchronized f =
        (Mutex.lock mutex; (f () before Mutex.unlock mutex)
         handle e => (Mutex.unlock mutex; raise e))
      fun observe () = synchronized (fn () =>
        case !state of
            Pending =>
              if Storage.file_exists marker then
                ((notify (); state := Sent; false)
                 handle e as Wire.EventOutput _ =>
                   (state := Failed e; HolbuildProcessGroup.kill_thread_children owner; raise e))
              else true
          | Failed e => raise e
          | _ => false)
      fun loop () = if observe () then (Schedule.ahead_pause (); loop ()) else ()
      val watcher = Thread.fork (fn () => loop () handle Wire.EventOutput _ => (), [])
      fun stop () =
        (synchronized (fn () => case !state of Pending => state := Stopped | _ => ());
         while Thread.isActive watcher do Schedule.ahead_pause ())
      fun finish () = (ignore (observe ()) before stop ()) handle e => (stop (); raise e)
    in
      (f (fn () => ignore (observe ())) handle e => (finish (); raise e)) before finish ()
    end

  fun count_rejected_module () = Actions.rejected_heap_modules := !Actions.rejected_heap_modules + 1

  fun count_if_module_rejected resume =
    if SavedPoint.readable (Actions.resume_chain resume) then count_rejected_module () else ()

  fun count report name value = Report.metric report name (LargeInt.fromInt value)

  fun with_edit_state report check modules resume saved_modules run on_unavailable =
    SavedPoint.with_modules check modules (Actions.resume_chain resume) saved_modules
      (fn () =>
        (Option.app (Report.metric report "rstdepskb" o Shared.file_kb) (Actions.resume_deps_heap resume);
         run ()))
    handle SavedPoint.Unavailable detail => (count_if_module_rejected resume; on_unavailable detail)

  fun with_dependency_heap report check preload context directory action saves run =
    Session.with_restored_preload check preload context directory action
      {update_store = saves, rejected = count_rejected_module}
      (fn {heap, ...} => (Report.metric report "rstdepskb" (Shared.file_kb heap); run ()))

  fun retain_dependency_heap keep preload =
    if !Actions.capture_deps_heap = Actions.NoCapture orelse !Actions.discarded_deps_heap orelse not (keep ())
    then ()
    else Option.app Session.retain (preload ())
      handle IO.Io _ => () | OS.SysErr _ => ()
           | Base.Error detail => Base.warn detail | HolbuildFileLock.Error detail => Base.warn detail

  fun set_load_policy {mark_deps_loaded, read_only_module_store, loads} =
    (if mark_deps_loaded then Base.mark_deps_loaded := true else ();
     if read_only_module_store then Base.read_only_module_store := true else ();
     Option.app (fn (report_missing, wrappers) =>
       (Base.report_missing_loads := report_missing; Base.checked_load_wrappers := wrappers)) loads)

  fun load_wrappers require policy =
    if require then Base.RequireWrappers
    else if Proof.checkpoint_enabled policy then Base.InstallWrappers else Base.DefaultWrappers

  fun prepare_tool_cache send control key dir =
    let
      val _ = Base.ensure_dir dir
      val _ = send "tool_cache_need" [Status.json_string_field "key" key]
      fun ready (Control.ToolCacheReady {key = found_key, found}) = if found_key = key then SOME found else NONE
        | ready _ = NONE
      val _ = if Control.present control then ignore (Control.await control ready) else ()
      fun files () =
        Modules.tool_cache_listing dir
        handle Thread.Interrupt => raise Thread.Interrupt
             | e => (Base.warn ("theory modules not listed: " ^ General.exnMessage e); [])
    in
      fn () => send "tool_cache_written" [Status.json_string_field "key" key,
        Wire.field "files" (Wire.array (map Wire.string
          (List.filter (fn name => HolbuildCache.is_regular_entry (Path.concat (dir, name))) (files ()))))]
    end

  (* FIND gives the missing theory modules and lists them in the file it is
     given.  A run checks before it loads its parents and before its verdict,
     until it has sent the event.  An earlier run's caller may still have to read
     its list, so a run without missing theory modules leaves that file alone.
     Module files only speed up loads, so a failure here loses no output. *)
  fun modules_need log_dir tc =
    let
      val sent = ref false
      fun list_file name = Path.concat (log_dir, name)
      fun check send find =
        let
          val _ = Base.ensure_dir log_dir
          val filled = list_file "theory-modules.list"
          val missing = find filled
          val list = if null missing then list_file "no-theory-modules.list" else filled
          val runtime = RuntimeModule.missing tc
          fun row (name, key) =
            Wire.object [Status.json_string_field "key" key, Status.json_string_field "name" name]
        in
          if null missing andalso not runtime then false
          else
            (if null missing then Base.write_text list "" else ();
             send "modules_need"
               ([Status.json_string_field "store" (Path.file (Base.module_store tc)),
                 Status.json_string_field "holdir" (#holdir tc),
                 Status.json_string_field "list" list,
                 Wire.field "modules" (Wire.array (map row missing))]
                @ (if runtime then [Status.json_bool_field "proof_runtime" true] else []));
             true)
        end
        handle Thread.Interrupt => raise Thread.Interrupt
             | e as Wire.EventOutput _ => raise e
             | e => (Base.warn ("theory modules not checked: " ^ General.exnMessage e); false)
    in
      fn send => fn find => if !sent then () else sent := check send find
    end

  fun missing_theory_modules count root tc wanted list =
    let val missing = Modules.module_key_inventory list root tc wanted
    in count "modstoremissn" (length missing); missing end

  fun publish_outputs key policy target source_file {sig_path, sml_path, data_path} parents extras metadata =
    case Cache.publish_theory_cache (Cache.cache_warning_subject target source_file) key
           (Proof.tactic_timeout policy) sig_path {path = sml_path, text = Base.read_text sml_path}
           {path = data_path, parents = parents}
           (if Proof.trknl_enabled policy then SOME (Base.drop_suffix ".dat" data_path ^ ".tr.gz") else NONE)
           extras metadata of
        SOME manifest => manifest
      | NONE => publication "cache publication did not retain this theory's outputs"

  fun session_heap_key policy tc (action : Base.theory_action) =
    let
      val {os, arch, libc} = HolbuildHolSharedCache.platform_identity ()
      val inputs = Proof.resume_inputs policy
      val heap = LocalBuild.local_heap_key inputs tc
        (HolbuildKVCodec.render ["holbuild-session-heap-v1", #deps_key action, os, arch, libc]) action
    in HolbuildHash.string_sha256 (heap ^ "\n" ^ Actions.probe_inputs inputs tc action) end

  fun checked_checkout session marked root =
    if session then (if marked then NONE else SOME "session-edit")
    else SOME ("run-theory:" ^ root)

  fun descriptor_policy (request : request) descriptor =
    let val policy = Descriptor.policy descriptor
    in if #failed_prefix_only request then Proof.without_checkpoint_target policy else policy end

  (* A repeated timeout may save no new state, but the one it started from is kept. *)
  fun from_failed_point (SOME (Actions.CheckedFailedPoint _)) = true
    | from_failed_point _ = false

  fun record_checked send failed_prefix_only {checkpoint_cache, checkout, identity, action, start, carry_previous, source,
                      declaration_ends, theorem_checkpoints, heap_key, policy, parents_match, deps_output_key}
      {publishable, context_paths, resumed, declaration_path, handles, continuations, resume_before,
       prefix_complete, source_hash, saves_before_contexts = _, timed_out, publish_chain} =
    if not publishable orelse
       (failed_prefix_only andalso null continuations andalso not (timed_out andalso from_failed_point resumed)) then ()
    else
      let
        val store = Storage.share_store checkpoint_cache
        val family = Actions.probe_family (#deps_key action) source_hash
        val evidence = Checked.read_evidence declaration_path
        val points = Checked.read_points store family
          {action = action, deps_output_key = deps_output_key, handles = handles, continuations = continuations}
        val parents = Checked.recorded_parents evidence points
      in
        if parents_match parents andalso
          Checked.with_slot checkpoint_cache checkout identity (fn slot =>
            Checked.write slot
              {generation = Actions.run_stamp start, carry_previous = carry_previous,
               attempt = "", inputs = NONE, action = action, publish_chain = publish_chain,
               source = source, source_hash = source_hash, context_paths = context_paths,
               resumed = resumed, resume_before = resume_before, prefix_complete = prefix_complete,
               declaration_ends = declaration_ends, handles = NONE,
               theorem_checkpoints = theorem_checkpoints, evidence = evidence, points = points, timed_out = timed_out,
               deps_output_key = deps_output_key, heap_key = heap_key, timeouts = Proof.proof_timeouts policy,
               preload_family = NONE})
           andalso failed_prefix_only
        then send "failed_prefix_saved" [Status.json_string_field "source_sha256" source_hash]
        else ()
      end
      handle e as IO.Io _ => Base.warn ("could not retain checked states: " ^ General.exnMessage e)
           | e as OS.SysErr _ => Base.warn ("could not retain checked states: " ^ General.exnMessage e)
           | Base.Error msg => Base.warn ("could not retain checked states: " ^ msg)
           | HolbuildFileLock.Error msg => Base.warn ("could not retain checked states: " ^ msg)

  fun with_temporary_checkpoints root run =
    let
      val temporary = HolbuildTempPath.near (Storage.stage_root_at root "checkpoints") ""
      val _ = Base.ensure_parent temporary
      val _ = OS.FileSys.mkDir temporary
    in (run temporary before Base.remove_tree temporary) handle e => (Base.remove_tree temporary; raise e) end

  datatype incremental_reason = InvalidDescriptor | InvalidCone | ChangedDependencies | MissingState | MissingLoad
                              | UnconfirmedPlan

  exception IncrementalFallback of incremental_reason * string

  fun fallback_reason InvalidDescriptor = "invalid_descriptor"
    | fallback_reason InvalidCone = "invalid_cone"
    | fallback_reason ChangedDependencies = "dependencies_changed"
    | fallback_reason MissingState = "missing_saved_state"
    | fallback_reason MissingLoad = "missing_load"
    | fallback_reason UnconfirmedPlan = "plan_not_confirmed"

  datatype dependency_view =
      SavedCone of Cone.t
    | RestoredCone of {theories : (string * string) list, resolver : Cone.resolver, snapshot : Cone.snapshot}

  type resolved =
    {start : Time.time, tc : Toolchain.t, descriptor : Descriptor.t, view : dependency_view,
     source : string, source_hash : string, action : Base.theory_action, confirm : string option}

  fun run_action descriptor {input_key, deps_output_key} : Base.theory_action =
    let
      val {input_key = _, deps_key = _, inputs_key, package, logical, relative_path, source_file,
           source_name, script_dir, inputs, loads, outputs, extra_outputs} = Descriptor.action descriptor
    in
      {input_key = input_key, deps_key = Descriptor.heap_key descriptor deps_output_key,
       inputs_key = inputs_key, package = package, logical = logical, relative_path = relative_path,
       source_file = source_file, source_name = source_name, script_dir = script_dir, inputs = inputs,
       loads = loads, outputs = outputs, extra_outputs = extra_outputs}
    end

  (* A saved run falls back to a cold one for a parent it doesn't know. *)
  fun view_parents tc (SavedCone cone) =
        {deps_output_key = Cone.deps_output_key cone, parents_match = Cone.parents_match tc cone,
         unknown_parent = fn _ => false}
    | view_parents tc (RestoredCone {snapshot, ...}) =
        {deps_output_key = #deps_output_key snapshot, parents_match = Cone.snapshot_parents_match tc snapshot,
         unknown_parent = Cone.unknown_parent tc snapshot}

  (* An input can be replaced after its validation, while the run waits for the
     theory's lock, or be gone by the time it's staged. *)
  local
    fun refuse_invalid validate descriptor place =
      validate descriptor place
      handle Descriptor.Invalid detail => raise IncrementalFallback (InvalidDescriptor, detail)
  in
    val validate_staged = refuse_invalid Descriptor.validate_staged_inputs
    val revalidate = refuse_invalid Descriptor.validate_inputs
  end

  fun run_lock_path root ({package, relative_path, ...} : Base.theory_action) =
    Base.build_metadata_path_at root {package = package, source = relative_path} ^ ".run.lock"

  (* The new plan's input key, once its descriptor at PATH is there. *)
  fun await_confirmation control check descriptor source_hash path =
    let
      fun ready (Control.DescriptorReady key) = SOME key
        | ready _ = NONE
      fun await () =
        (check ();
         case Control.take control ready of
             SOME key => key
           | NONE => (OS.Process.sleep (Time.fromMilliseconds 1); await ()))
    in
      Descriptor.confirmed_key descriptor {path = path, sha256 = await (), source_sha256 = source_hash}
      handle Descriptor.Invalid detail => raise IncrementalFallback (UnconfirmedPlan, detail)
    end

  fun execute_descriptor_build root emit control check (request : request)
      ({start, tc, descriptor, view, source, source_hash, action, confirm} : resolved) =
    let
      val {package, logical, relative_path, source_file, outputs, ...} = action
      val edit_base = #edit_base request
      val policy = descriptor_policy request descriptor
      val offset = getOpt (#first_changed request, size source)
      val _ = if offset <= size source then () else raise Options.Error "--first-changed-byte exceeds script size"
      val warm = case view of SavedCone _ => true | RestoredCone _ => false
      val forced = List.exists (fn flag => flag = "--force=theory") (#flags request)
      val relaxed = List.exists (fn flag => flag = "--allow-cache-timeout-discrepancy") (#flags request)
      val {load_stem, owner_declares, extra_output_dir} =
        (case view of
             SavedCone cone => Cone.resolver cone (#holdir tc) (Descriptor.load_index_key descriptor)
           | RestoredCone {resolver, ...} => resolver)
        handle Cone.Invalid detail => raise IncrementalFallback (InvalidCone, detail)
      val _ = HolbuildDependencies.configure_analyser_for_holdir (#holdir tc)
      fun scan () = Base.detail_time_phase "run-theory.descriptor.analysis" (fn () =>
        HolbuildTheorySpans.scan_cached_proof_ir source_file source source_hash)
      val {deps_output_key, parents_match, unknown_parent} = view_parents tc view
      (* A run that waits for its plan has no key to answer under before that. *)
      val confirmed_key = ref (if isSome confirm then NONE else SOME (#input_key action))
      fun input_key () = valOf (!confirmed_key)
      val marked = Proof.probe_points_enabled policy
      val target = #logical action
      val stage = Actions.action_stage root action
      val stage_root = Storage.stage_root_at root (#input_key action)
      val log_dir = Storage.current_log_dir root package logical
      val log = Storage.current_build_log log_dir
      val metadata_path = Base.build_metadata_path_at root {package = package, source = relative_path}
      val owner = Base.ExtraOutputOwner {package = package, source = relative_path, logical = logical}
      val extra_paths = Descriptor.extra_output_paths descriptor
      fun extra_scope () =
        if String.isPrefix ".holbuild/obj/" (#data_path outputs) then SOME root
        else
          let
            val dir = extra_output_dir owner
            val overlay = Path.concat (root, Path.concat (".holbuild/packages", Path.concat (package, "extra-outputs")))
          in
            if dir = overlay orelse String.isPrefix (overlay ^ "/") dir then SOME dir
            else raise Cone.Invalid "dependency extra-output directory is outside its package overlay"
          end
      val need_modules = modules_need log_dir tc
      val report = Report.create {emit = emit, tc = tc, first_changed = #first_changed request, marked = marked,
                                  check_runtime_module = fn send => need_modules send (fn _ => [])}
      val validated = ref false
      val send = Report.send report
      fun loaded () = Report.loaded report (#deps_key action)
      fun confirmation path () =
        (if isSome (!confirmed_key) then ()
         else confirmed_key := SOME (await_confirmation control check descriptor source_hash path);
         loaded ();
         input_key ())
      val finish_tools = Option.map (fn dir => prepare_tool_cache send control (Descriptor.tool_key descriptor (Path.file dir)) dir)
                                    (#tool_cache request)
      val _ = Report.use_log report (Cache.stage_build_output stage)
      val _ = Report.name_source report source_hash (#deps_key action)
      fun missing_state detail = raise IncrementalFallback (MissingState, detail)
      fun validate selected {log, parents, declaration_path, passed} =
        let
          val _ = check ()
          val _ = if warm andalso Diagnostics.log_names_missing_file (fn _ => true) log then
            raise IncrementalFallback (MissingLoad, "a load needs dependency files") else ()
          fun recorded () =
            SOME (Checked.recorded_parents (Checked.read_evidence declaration_path) [])
            handle Base.Error _ => NONE | IO.Io _ => NONE | OS.SysErr _ => NONE | Option.Option => NONE
          fun require actual =
            if parents_match selected andalso parents_match actual then ()
            else raise IncrementalFallback (InvalidCone, "saved or current HOL parents changed")
          val confirmed =
            case parents of
                SOME reported =>
                  let val (unknown, known) = List.partition (unknown_parent o #1) reported
                  in
                    require known;
                    if null unknown then true
                    else if passed then
                      Failure.reject_spec ("the script adds theory parents that its plan doesn't have: " ^
                                           String.concatWith ", " (map #1 unknown))
                    else false
                  end
              | NONE =>
                  if passed then missing_state "HOL did not report its parents"
                  else case recorded () of
                      SOME actual => (require actual; true)
                    | NONE => if warm then missing_state "HOL did not report its parents" else false
        in
          validated := confirmed;
          if confirmed then () else Report.withdraw_source report;
          confirmed
        end
      fun observe_child observation = (validate_staged descriptor stage_root; Report.observe report observation)
      fun proved record_verdict (event as {log, failure, ...} : Actions.verdict_event) =
          let
            val _ = check ()
            val (failed, detail) =
              case failure of
                  NONE => (NONE, "")
                | SOME detail =>
                    let val (cause, msg) = Diagnostics.classify_run_failure_with_status (true, NONE) root log [] detail
                    in (SOME cause, msg) end
            val installs = not (isSome failed orelse Proof.checks_only policy)
            val _ = if not installs then ()
                    else (Base.claim_extra_outputs_at root owner owner_declares extra_paths
                          handle Cone.Invalid detail => raise IncrementalFallback (ChangedDependencies, detail)
                               | Base.Error detail => raise IncrementalFallback (ChangedDependencies, detail))
          in
            loaded ();
            Report.attempt_verdict report record_verdict event failed detail NONE;
            if installs then (OS.FileSys.remove metadata_path
                              handle e => if HolbuildFileUtil.missing_entry e then () else raise e) else ();
            if isSome failed then () else Report.start_export report
          end
      fun verify_dat path =
        let val parents = Actions.read_dat_parents path
        in if parents_match (map (fn {thy, hash} => (thy, hash)) parents) then parents
           else publication "exported theory parents differ from the verified cone"
        end handle Actions.DatParentHeaderError detail => publication detail
      val _ = Cache.publish_builds_remotely := false
      val _ = set_load_policy {mark_deps_loaded = true, read_only_module_store = true,
        loads = SOME (warm, load_wrappers warm policy)}
      val _ = case view of
          RestoredCone {theories, ...} =>
            Base.before_fresh_preload := (fn () =>
              need_modules send (missing_theory_modules (count report) root tc {project = theories, loads = #loads action}))
        | SavedCone _ =>
        (Base.after_child_passed := (fn log =>
          if Diagnostics.log_names_missing_file (fn _ => true) log then
            publication "a dependency file was missing during theory export"
          else ());
         Base.before_fresh_preload := (fn () => missing_state "a cold load needs dependency files"))
      val session = isSome (Base.session_checkpoints ())
      val checkout = checked_checkout session marked root
      val identity = {package = #package action, relative_path = #relative_path action}
      val checkpoint_cache = Base.checkpoint_cache_root ()
      val modules = if session then SOME (Base.module_store tc) else NONE
      val context = Cache.toolchain_base_context tc
      val saves = Proof.checkpoint_saves_enabled policy
      val cache = HolbuildCache.cache_root ()
      val session_key = session_heap_key policy tc action
      val checked_key =
        if session then session_key
        else HolbuildHash.string_sha256 (Shared.shared_heap_key tc root action ^ "\n" ^ Actions.probe_inputs (Cache.script_inputs ()) tc action)
      fun run checkpoint_root =
        let
          val checkpoints = LocalBuild.action_checkpoints_with (SOME scan)
            tc policy checkpoint_root action source
          val declaration_ends = map #2 (#spans (#declarations checkpoints))
          val theorem_checkpoints = #theorem_checkpoints checkpoints
          fun record evidence = record_checked send (#failed_prefix_only request)
            {checkpoint_cache = checkpoint_cache, checkout = checkout, identity = identity,
             action = run_action descriptor {input_key = input_key (), deps_output_key = deps_output_key},
             start = start, carry_previous = true, source = source,
             declaration_ends = declaration_ends, theorem_checkpoints = theorem_checkpoints,
             heap_key = checked_key, policy = policy, parents_match = parents_match, deps_output_key = deps_output_key}
            evidence
          val observer = if marked orelse (session andalso saves)
                         then SOME (fn evidence => if warm orelse !validated then record evidence else ())
                         else NONE
          val marker = Path.concat (stage, Base.deps_loaded_marker)
          val _ = Base.remove_file marker
          fun execute resume parents =
            let
              fun run check =
                LocalBuild.run_theory_action_checkpoints
                  {action = action, tc = tc, root = root, checkout = Descriptor.checkout descriptor,
                   checkpoint_root = checkpoint_root, base_context = context, cache_allowed = false, speculative_log = NONE,
                   sources = {original_source = source, script_source = source, completion_checkout = checkout},
                   checkpoints = checkpoints}
                  {check_cancelled = check, inputs_stand = fn () => true,
                   retrying = fn () => if warm then missing_state "saved state could not be resumed" else (),
                   observe_child = observe_child, observe_checked = observer,
                   on_verdict = SOME {confirm = Option.map confirmation confirm, edit = warm orelse session orelse marked, report_parents = true, time_steps = true,
                     report = SOME proved, scan_report = NONE, proof_failure = SOME (Report.note_proof_failure report),
                     point_ready = NONE, scan_log = NONE, replay_until = NONE, validate = SOME (validate parents)}}
                  {resume = resume, policy = policy, early_failure = NONE}
            in
              if warm then (if isSome confirm then () else loaded (); run check)
              else with_marker marker loaded (fn marker_check => run (fn () => (marker_check (); check ())))
            end
          val keeps_heap = not (Proof.checks_only policy orelse Proof.trace_steps policy orelse
                                Proof.trknl_enabled policy) andalso Proof.checkpoint_enabled policy
          val dependency_heap = Session.preload tc cache checkpoint_root action session_key
          fun from_deps resume =
            case if warm orelse (keeps_heap andalso not forced) then
                   with_dependency_heap report check dependency_heap context checkpoint_root action saves
                     (fn () => execute (SOME Actions.ReplayEdit) [])
                 else NONE of
                SOME metadata => metadata
              | NONE => if warm then missing_state "no usable saved dependency or script state" else execute resume []
          fun resume NONE = from_deps (SOME Actions.ReplayEdit)
            | resume (SOME ({resume, modules = saved_modules, parents, ...} : Checked.edit_state)) =
                with_edit_state report check modules resume saved_modules
                  (fn () => execute (SOME resume) parents)
                  (fn detail => if warm then missing_state detail else from_deps (SOME Actions.ReplayEdit))
          val base = getOpt (edit_base, source_hash)
          fun build () =
            if Proof.checkpoint_enabled policy andalso (warm orelse isSome edit_base) then
              Checked.with_slot checkpoint_cache checkout identity (fn slot =>
                Checked.with_resume slot (Checked.EditOf base)
                  {action = action, source = source, first_changed = offset,
                   deps_output_key = deps_output_key, heap_key = checked_key, declaration_ends = declaration_ends,
                   requested_timeouts = Proof.proof_timeouts policy, theorem_checkpoints = theorem_checkpoints,
                   parents_match = parents_match}
                  resume)
            else if warm then missing_state "checkpoint loading is disabled"
            else from_deps (Option.map Actions.ResumeAtOrBefore (#first_changed request))
          fun finish_capture () =
            retain_dependency_heap (fn () => !validated) (fn () => SOME dependency_heap)
          val _ = Actions.capture_deps_heap :=
            (if not warm andalso keeps_heap andalso Proof.saves_progress policy andalso
                not (forced andalso Session.is_stored dependency_heap)
             then Actions.CaptureHeap else Actions.NoCapture)
        in
          (build () handle e => (finish_capture (); raise e)) before finish_capture ()
        end
      fun valid_cached_parents path =
        parents_match (map (fn {thy, hash} => (thy, hash)) (Actions.read_dat_parents path))
      fun drop_rejected text =
        let
          val {dat_hash, ...} = Cache.cache_manifest_blobs_from_lines (input_key ()) (Cache.cache_manifest_lines text)
          val stale = HolbuildCache.verify_blob cache dat_hash andalso
            (not (valid_cached_parents (HolbuildCache.blob_path cache dat_hash))
             handle Actions.DatParentHeaderError _ => true)
        in
          if stale orelse isSome (Cache.transient_stage_mldep_in_manifest text) then
            ignore (Cache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.Rejected (input_key ()) text)
          else ()
        end handle Base.Error _ => ()
      fun build () =
        let
          val metadata = with_temporary_checkpoints root run
          val _ = check ()
          val _ = if Report.verdict report <> Report.AwaitingVerdict then () else publication "execution ended without an EOF verdict"
          val _ = Option.app (fn finish => finish ()) finish_tools
          val _ =
            if Proof.checks_only policy then ()
            else
              let
                val paths = Actions.action_outputs root action
                val parents = verify_dat (#data_path paths)
                val _ = Base.materialize_extra_outputs_at root owner extra_scope extra_paths
                  (fn () => Descriptor.install_extra_outputs descriptor {input_key = input_key (), stage = stage})
                val _ = Descriptor.install_manifests descriptor load_stem metadata
                val extras = map (fn name => (name, Base.staged_extra_output_path stage name)) (#extra_outputs action)
                val _ = if warm then () else Option.app drop_rejected (HolbuildCache.get_action cache (input_key ()))
                val manifest = publish_outputs (input_key ()) policy target source_file paths parents extras metadata
              in send "outputs" (Report.outputs start (input_key ()) paths verify_dat manifest (Report.export_ms report 0)) end
        in 0 end
      fun restore_target () =
        let
          val entry = Cache.checked_cache_entry relaxed
            {root = cache, input_key = input_key (), subject = target, expected_extra_outputs = SOME (#extra_outputs action),
             requested_timeout = Proof.tactic_timeout policy, require_trace = Proof.trknl_enabled policy}
          val paths = Actions.action_outputs root action
          val trace = Base.drop_suffix ".dat" (#data_path paths) ^ ".tr.gz"
          val _ = if isSome (#trace_hash (#blobs entry)) then () else
                    List.app Base.remove_file [trace, Base.hfs_remapped_path trace]
          val _ = Base.claim_extra_outputs_at root owner owner_declares extra_paths
          val _ = Base.remove_file metadata_path
          fun extra name =
            case List.find (fn (decl, _) => decl = name) (ListPair.zip (#extra_outputs action, extra_paths)) of
                SOME (_, path) => path
              | NONE => raise Descriptor.Invalid "missing extra-output destination"
          fun verify () =
            if valid_cached_parents (#data_path paths) then ()
            else raise Base.Error "cached theory parents differ from the verified cone"
          val _ =
            (Cache.install_local_cache_entry cache (input_key ()) target entry
              {outputs = paths, extra_output_path = extra,
               materialize_extras = Base.materialize_extra_outputs_at root owner extra_scope extra_paths,
               verify = verify, write_manifests = Descriptor.install_manifests descriptor load_stem}
             handle e => (Descriptor.remove_failed_outputs descriptor; raise e))
        in SOME (paths, #manifest_text entry) end
        handle Base.Error _ => NONE | Cache.NonportableTheorySml _ => NONE | Actions.DatParentHeaderError _ => NONE
      fun record_locked_verdict locked_started () =
        Actions.record_scan_verdict
          (Actions.scan_family (Descriptor.checkout descriptor) {package = package, relative_path = relative_path}) locked_started
      fun build_or_restore locked_started =
        case if warm orelse forced orelse Proof.checks_only policy orelse isSome edit_base then NONE else restore_target () of
            NONE => build ()
          | SOME (paths, manifest) =>
              (check ();
               loaded ();
               Report.cached_verdict report (record_locked_verdict locked_started);
               Option.app (fn finish => finish ()) finish_tools;
               send "outputs" (Report.outputs start (input_key ()) paths verify_dat manifest NONE);
               0)
      fun report_failure locked_started e =
        (check ();
         case e of
             Wire.EventOutput _ => raise e
           | Control.Closed => raise e
           | IncrementalFallback _ => if Report.verdict report = Report.AwaitingVerdict then raise e
               else (Report.failure_event emit "publish" (General.exnMessage e) [] NONE; 3)
           | _ =>
               let
                 val detail =
                   case e of Actions.ScriptFailure detail => detail
                           | Failure.ActionFailed (_, detail) => detail
                           | Cone.Invalid detail => detail
                           | _ => Schedule.build_error_message e
                 val missing_output =
                   case (e, #outcome (Report.child report)) of
                       (Base.Error _, SOME {status, ...}) =>
                         OS.Process.isSuccess status andalso
                         not (List.all (Storage.file_exists o Base.staged_extra_output_path stage) (#extra_outputs action))
                     | _ => false
                 val failure =
                   case Report.verdict report of
                       Report.PassingVerdict => if missing_output then Failure.ScriptFailure else Failure.PublishFailure
                     | Report.FailingVerdict cause => cause
                     | Report.AwaitingVerdict =>
                         (revalidate descriptor tc;
                          if warm andalso not (!validated) then missing_state detail
                          else case e of
                              Actions.ScriptFailure _ => Failure.ScriptFailure
                            | Failure.ActionFailed (Failure.SpecRejected, _) => Failure.SpecRejected
                            | _ => #1 (Diagnostics.classify_run_failure
                                (Option.map #status (#outcome (Report.child report))) root log [] detail))
               in Report.failed report (record_locked_verdict locked_started) failure detail [] NONE end)
    in
      HolbuildFileLock.with_exclusive_path_wait_checked check {path = run_lock_path root action} (fn () =>
        let val locked_started = Time.toMicroseconds (Time.now ())
        in
          ((build_or_restore locked_started handle e => report_failure locked_started e) before Base.remove_tree stage_root)
          handle e => (Base.remove_tree stage_root; raise e)
        end)
    end

  fun resolve_saved root check (request : request) holdir maxheap {descriptor, cone, confirm} : resolved =
    let
      val start = Time.now ()
      val {input_key, deps_key, source_file, ...} = Descriptor.action descriptor
      val policy = Descriptor.policy descriptor
      val holdir = case holdir of
          SOME path => (#physical (HolbuildHolSharedCache.require_ready_holdir check path)
            handle HolbuildHolSharedCache.Error detail => raise IncrementalFallback (InvalidDescriptor, detail))
        | NONE => raise Options.Error "a saved descriptor run requires --holdir"
      val tc = {holdir = holdir, maxheap = maxheap,
                kernel_variant = if Proof.trknl_enabled policy then Toolchain.TracingKernel else Toolchain.StandardKernel}
      val _ = check ()
      val _ = if Descriptor.requires_files descriptor
              then raise IncrementalFallback (ChangedDependencies, "install_dependencies_first is set") else ()
      val index_key = Descriptor.load_index_key descriptor
      val index =
        (let
           val index =
             case cone of
                 ConePath path => Cone.read path deps_key
               | ConeRoot {directory, deps_output_key, load_index, ...} =>
                   let
                     val index = Cone.read_at directory {deps_key = deps_key, deps_output_key = deps_output_key}
                     val _ = Option.app (fn seed => Cone.seed_load_index directory {key = index_key, seed = seed}) load_index
                   in index end
           val relaxed = List.exists (fn flag => flag = "--allow-cache-timeout-discrepancy") (#flags request)
           val _ = if relaxed then () else Cone.check_timeouts index (Descriptor.dependency_timeouts descriptor)
         in index end)
        handle Cone.Invalid detail => raise IncrementalFallback (InvalidCone, detail)
      val _ =
        case (cone, #plan_deps_key (Descriptor.dependency_context descriptor)) of
            (ConeRoot {directory, plan_deps, ...}, SOME key) =>
              (List.app (fn {name, git, rev} =>
                 (check (); ignore (HolbuildGitCache.materialize
                   {name = name, git = git, rev = rev, git_root = Descriptor.checkout descriptor,
                    artifact_root = root, shared = true})))
                 (PlanDeps.warm_checkouts {dir = directory, key = key, seed = plan_deps} descriptor)
               handle PlanDeps.Invalid detail => raise IncrementalFallback (InvalidCone, detail)
                    | HolbuildGitCache.Error detail => raise IncrementalFallback (InvalidCone, detail)
                    | HolbuildOffline.Error detail => raise IncrementalFallback (InvalidCone, detail))
          | _ => ()
      val source = Base.read_text source_file
        handle IO.Io _ => raise IncrementalFallback (InvalidDescriptor, "theory source is unavailable")
             | OS.SysErr _ => raise IncrementalFallback (InvalidDescriptor, "theory source is unavailable")
      val source_hash = HolbuildHash.string_sha256 source
      val _ = Base.detail_time_phase "run-theory.descriptor.validate" (fn () =>
        if isSome confirm then Descriptor.validate_inputs descriptor tc
        else Descriptor.validate descriptor tc source_hash)
        handle Descriptor.Invalid detail => raise IncrementalFallback (InvalidDescriptor, detail)
      val action = run_action descriptor {input_key = input_key, deps_output_key = Cone.deps_output_key index}
    in
      {start = start, tc = tc, descriptor = descriptor, view = SavedCone index, source = source,
       source_hash = source_hash, action = action, confirm = confirm}
    end

  fun resolve_cold root check (request : request) holdir maxheap
      {descriptor, directory, plan_deps_key, plan_deps, delta, load_index, write_cone} =
    let
      val start = Time.now ()
      val {physical = holdir, discovery = discovery_holdir} = case holdir of
          SOME path => (HolbuildHolSharedCache.require_ready_holdir check path
            handle HolbuildHolSharedCache.Error detail => raise IncrementalFallback (InvalidDescriptor, detail))
        | NONE => raise Options.Error "a cold descriptor run requires --holdir"
      val descriptor = #resolve (descriptor : Descriptor.unresolved) (SOME discovery_holdir)
        handle Descriptor.Invalid detail => raise IncrementalFallback (InvalidDescriptor, detail)
      val policy = Descriptor.policy descriptor
      val tc = {holdir = holdir, maxheap = maxheap,
                kernel_variant = if Proof.trknl_enabled policy then Toolchain.TracingKernel else Toolchain.StandardKernel}
      val _ = case #plan_deps_key (Descriptor.dependency_context descriptor) of
          SOME expected => if expected = plan_deps_key then () else
            raise IncrementalFallback (InvalidDescriptor, "plan dependency key does not match descriptor")
        | NONE => ()
      fun materialize recipes =
        List.app (fn {name, git, rev} =>
          (check (); ignore (HolbuildGitCache.materialize
            {name = name, git = git, rev = rev, git_root = Descriptor.checkout descriptor,
             artifact_root = root, shared = true}))) recipes
      val {dependencies, ...} =
        (PlanDeps.verified_closure {root = root, holdir = discovery_holdir, descriptor = descriptor, materialize = materialize}
          (PlanDeps.read {dir = directory, key = plan_deps_key, seed = plan_deps, delta = delta}))
        handle PlanDeps.Invalid detail => raise IncrementalFallback (InvalidDescriptor, detail)
             | HolbuildGitCache.Error detail => raise IncrementalFallback (InvalidDescriptor, detail)
             | HolbuildOffline.Error detail => raise IncrementalFallback (InvalidDescriptor, detail)
      val original = Descriptor.action descriptor
      val source = Base.read_text (#source_file original)
        handle IO.Io _ => raise IncrementalFallback (InvalidDescriptor, "theory source is unavailable")
             | OS.SysErr _ => raise IncrementalFallback (InvalidDescriptor, "theory source is unavailable")
      val source_hash = HolbuildHash.string_sha256 source
      val _ = Descriptor.validate descriptor tc source_hash
        handle Descriptor.Invalid detail => raise IncrementalFallback (InvalidDescriptor, detail)
      val index_key = Descriptor.load_index_key descriptor
      val resolver =
        Cone.resolver_at directory discovery_holdir {key = index_key, seed = load_index}
        handle Cone.Invalid detail => raise IncrementalFallback (InvalidCone, detail)
      val relaxed = List.exists (fn flag => flag = "--allow-cache-timeout-discrepancy") (#flags request)
      val snapshot = HolbuildDescriptorDependencies.restore
        {root = root, tc = tc, discovery_holdir = discovery_holdir, dependencies = dependencies, resolver = resolver,
         allow_timeout_discrepancy = relaxed, check = check}
      val {input_key, deps_key, ...} = original
      val action = run_action descriptor {input_key = input_key, deps_output_key = #deps_output_key snapshot}
      val _ = check ()
      val receipt =
        if write_cone then
          SOME (Cone.write_snapshot directory {deps_key = deps_key,
                  timeout_key = Descriptor.dependency_timeouts descriptor, snapshot = snapshot})
        else NONE
      fun theory_path ({stem, ...} : PlanDeps.theory) =
        let val stem = Descriptor.resolve_path {root = root, holdir = SOME discovery_holdir} stem
        in (Actions.theory_name_from_logical (Path.file stem), stem) end
      val theories = List.mapPartial (Option.map theory_path o #theory) dependencies
      val resolved : resolved =
        {start = start, tc = tc, descriptor = descriptor, view = RestoredCone {theories = theories, resolver = resolver, snapshot = snapshot},
         source = source, source_hash = source_hash, action = action, confirm = NONE}
    in (resolved, receipt) end

  fun use_inputs ({tool_cache, scratch, ...} : request) =
    (Cache.scratch_input_paths := scratch;
     Cache.tool_cache_name := Option.map Path.file tool_cache;
     Base.tool_cache_dir := tool_cache)

  fun execute_cold root emit control check request holdir maxheap cold =
    let
      val (resolved, receipt) = resolve_cold root check request holdir maxheap cold
      val _ = Option.app (fn {path, deps_output_key} =>
        event emit "cone_index" [Status.json_string_field "path" path,
                                 Status.json_string_field "deps_output_key" deps_output_key]) receipt
      val _ = use_inputs request
    in execute_descriptor_build root emit control check request resolved end
    handle Failure.ActionFailed (failure, detail) =>
      (failed emit (Report.kind failure) detail (case failure of Failure.InputMissing keys => keys | _ => []) NONE;
       Failure.failure_exit_code failure)

  fun with_descriptor_run (request : request) check run =
    let
      val root = OS.FileSys.getDir ()
      val with_lock = case #source request of
          Cold _ => HolbuildProjectLock.with_exclusive_machine_run_at
        | _ => HolbuildProjectLock.with_machine_run_at
    in
      with_lock root check (fn () =>
        case #session_checkpoints request of
            SOME path => Base.with_session_checkpoints path (fn () => run root)
          | NONE => run root)
    end

  (* Stages this theory for replays that start from its saved states. *)
  fun with_replay_stage root check (request : request)
      ({tc, descriptor, view, source, source_hash, action, ...} : resolved) {checkout, matches} replay =
    let
      val {deps_output_key, parents_match, ...} = view_parents tc view
      val warm = case view of SavedCone _ => true | RestoredCone _ => false
      val cache = Base.checkpoint_cache_root ()
      val policy = Proof.without_checkpoints (Descriptor.policy descriptor)
      val module_store = Base.module_store tc
      val stage_root = Storage.stage_root_at root (#input_key action)
      val _ = set_load_policy {mark_deps_loaded = false, read_only_module_store = true,
        loads = SOME (warm, if warm then Base.RequireWrappers else Base.DefaultWrappers)}
      val environment =
        Cache.theory_input_env {tools = #tool_cache request, scratch = #scratch request} @
        (if warm then [Base.report_missing_loads_env ^ "=1"] else [])
      fun run checkpoint_root =
        let
          val _ = HolbuildDependencies.configure_analyser_for_holdir (#holdir tc)
          (* A replay stops at declarations, which the scan leaves out when
             the policy records none. *)
          val analysis = Toolchain.time_phase "replay-analyse" (fn () =>
            let
              val {boundaries, theorem_checkpoints, declaration_checkpoints, termination_diagnostics, declarations, deps} =
                LocalBuild.action_checkpoints_with
                  (SOME (fn () => HolbuildTheorySpans.scan_cached_proof_ir (#source_file action) source source_hash))
                  tc policy checkpoint_root action source
            in
              {boundaries = boundaries, theorem_checkpoints = theorem_checkpoints,
               declaration_checkpoints = declaration_checkpoints, termination_diagnostics = termination_diagnostics,
               declarations = if Proof.proof_steps_enabled policy then declarations
                              else LocalBuild.declaration_scan action source,
               deps = deps}
            end)
          val _ = Actions.prepare_theory_stage false true true tc root action
            handle e as Base.Error _ => (revalidate descriptor tc; raise e)
          val _ = validate_staged descriptor stage_root
          val staged : Replay.staged =
            {root = root, stage = Actions.action_stage root action, checkpoints = checkpoint_root,
             store = Storage.share_store cache,
             environment = environment, action = action, policy = policy, source = source, source_hash = source_hash, analysis = analysis}
          val heap_key = session_heap_key policy tc action
          val heap = Session.preload tc (HolbuildCache.cache_root ()) checkpoint_root action heap_key
          fun with_dependencies run =
            case Session.with_restored_preload check heap (Cache.toolchain_base_context tc) checkpoint_root action
                   {update_store = false, rejected = fn () => ()}
                   (fn {heap, modules} => run {heap = SOME heap, modules = modules}) of
                SOME result => result
              | NONE => run {heap = NONE, modules = [module_store]}
          fun accepted (record : Checked.record) =
            if #source_hash record = source_hash andalso #deps_output_key record = deps_output_key andalso
               matches heap_key record
            then SOME deps_output_key else NONE
        in
          replay staged
            {cache = cache, checkout = checkout, heap_key = heap_key, module_store = SOME module_store,
             parents_match = parents_match, with_dependencies = with_dependencies, accepted = accepted}
        end
    in
      HolbuildFileLock.with_exclusive_path_wait_checked check {path = run_lock_path root action} (fn () =>
        (with_temporary_checkpoints root run handle e => (Base.remove_tree stage_root; raise e))
        before Base.remove_tree stage_root)
    end

  (* Replays this theory to the places a call names. *)
  fun replay_call root check request (resolved as {tc, view, source_hash, action, ...} : resolved)
      ({file, deps, locations, placeholders, statement, ...} : HolbuildCallRequest.replay) use =
    let
      val _ = if file = source_hash andalso deps = #deps_key action then () else raise Replay.Stale
      val {parents_match, ...} = view_parents tc view
      val warm = case view of SavedCone _ => true | RestoredCone _ => false
      fun refusal {log, parents} =
        if warm andalso Diagnostics.log_names_missing_file (fn _ => true) log then
          SOME (HolbuildCallWorker.Replay, "a load needs dependency files")
        else if parents_match parents then NONE
        else SOME (HolbuildCallWorker.Cone, "saved or current HOL parents changed")
      val plain_inputs = not (isSome (#tool_cache request)) andalso null (#scratch request) andalso
                         null (#inputs action) andalso null (#extra_outputs action)
      val save_before =
        case locations of
            [HolbuildCallRequest.Visit _] => if plain_inputs then SOME {statement_hash = NONE} else NONE
          | _ => HolbuildCallReplay.saved_before
                   {locations = locations, placeholders = placeholders, statement = statement, plain_inputs = plain_inputs}
    in
      with_replay_stage root check request resolved {checkout = NONE, matches = fn _ => fn _ => true} (fn staged => fn kept =>
        let
          (* The caller can throw away a checkpoint directory that no check of this script has used. *)
          fun may_save (SOME (record : Checked.record)) =
                #heap_key record = SOME (#heap_key kept) andalso isSome (#accepted kept record)
            | may_save NONE = false
        in
          use tc refusal (fn directory => fn launch =>
            Replay.to_locations check tc staged
              {probe_inputs = Base.probe_attempt_id (), plumbing = [], probe_attempt = "", lease = ""}
              {directory = directory, locations = locations, placeholders = placeholders,
               statement = fn () => HolbuildCallReplay.statement_file NONE directory statement,
               save_points = false, save_before = save_before, may_save = may_save,
               from_start = not warm, kept = fn () => SOME kept}
              (fn launched as {chain, script, setup, ...} =>
                launch {directory = #stage staged, state = Toolchain.base_state tc, chain = chain,
                        environment = #environment staged, script = script, setup = setup,
                        publish = fn () => [],
                        publish_before = Option.map (fn _ => HolbuildCallReplay.publish_before tc staged launched NONE)
                                           save_before}))
        end)
    end

  fun execute_preparation root emit check request (resolved as {tc, descriptor, source, action, ...} : resolved) =
    let
      val policy = Descriptor.policy descriptor
      val _ = if Proof.session_records_nothing policy
              then raise Options.Error "--prepare requires a descriptor that saves checkpoints" else ()
      val checkout = checked_checkout true (Proof.probe_points_enabled policy) root
      (* A saved context joins the record it was replayed from, so all its keys must match. *)
      fun matches heap_key (record : Checked.record) =
        #heap_key record = SOME heap_key andalso #deps_key record = #deps_key action
      fun report {replay_us, save_us} {boundary, bytes, pending, state = _} =
        event emit "prepared_state"
          [Status.json_int_field "boundary" boundary,
           Wire.field "bytes" (Position.toString bytes),
           Wire.field "replayed_us" (LargeInt.toString replay_us),
           Wire.field "save_us" (LargeInt.toString save_us),
           Status.json_string_field "pending" pending]
      fun replay (staged : Replay.staged) (kept : Replay.saved option Replay.kept) generation =
        let
          fun retain slot {declaration, path, restored, deps_heap, parents} saved =
            isSome (Checked.retain_prepared slot
              {attempt = "", generation = SOME generation, action = action, source = source,
               base = Toolchain.base_state tc, restored = restored, deps_heap = deps_heap, declaration = declaration,
               path = path, parents = parents, timeouts = Proof.proof_timeouts policy, staging = #stage staged,
               report = report saved})
        in
          HolbuildMachineMemory.with_reservation (fn lease =>
            Replay.save_contexts check tc staged
              {probe_inputs = Actions.probe_run_inputs (Cache.script_inputs ()) tc action, plumbing = Actions.probe_plumbing (),
               probe_attempt = "", lease = ""}
              kept {from_start = false, oom_score = SOME Cache.ahead_child_oom_score, lease = lease, retain = retain})
          handle Replay.Stale => Replay.Stopped
        end
      fun run staged (kept : Replay.saved option Replay.kept) =
        (* A script with extra outputs never resumes from a saved context. *)
        case if null (#extra_outputs action)
             then Checked.with_slot (#cache kept) checkout
                    {package = #package action, relative_path = #relative_path action} Checked.generation
             else NONE of
            NONE => Replay.Unused
          | SOME generation => replay staged kept generation
      val result = with_replay_stage root check request resolved {checkout = checkout, matches = matches} run
    in
      event emit "preparation"
        [Status.json_string_field "result"
           (case result of Replay.Finished => "finished" | Replay.Unused => "unused" | Replay.Stopped => "stale")];
      0
    end

  fun execute_call warm holdir maxheap (request : request) check replay use =
    let
      fun end_as ending = raise HolbuildCallWorker.Ended ending
      fun resolve root =
        case #source request of
            Saved saved => resolve_saved root check request holdir maxheap saved
          | Cold cold => #1 (resolve_cold root check request holdir maxheap cold)
          | Full _ => raise Options.Error "--call needs a descriptor run"
    in
      with_descriptor_run request check (fn root =>
        let val resolved = Toolchain.time_phase "call-resolve" (fn () => resolve root)
        in use_inputs request; replay_call root check request resolved replay use end)
      handle IncrementalFallback (_, detail) =>
               end_as (if warm then HolbuildCallWorker.Fallback (HolbuildCallWorker.Cone, detail)
                       else HolbuildCallWorker.Failed detail)
           | Replay.NoState detail => end_as (HolbuildCallWorker.Fallback (HolbuildCallWorker.State, detail))
           | Failure.ActionFailed (Failure.InputMissing _, detail) => end_as (HolbuildCallWorker.Unavailable detail)
           | Failure.ActionFailed (_, detail) => end_as (HolbuildCallWorker.Failed detail)
           | Options.Error detail => end_as (HolbuildCallWorker.Failed detail)
    end


  type planned_input =
    {key : string, write_cone : string option, descriptor : Descriptor.t option, discovery_holdir : string,
     tc : Toolchain.t, start : Time.time, context : Cache.hol_context, options : Proof.build_options,
     project : HolbuildProject.t, plan : Plan.t, toolchain_key : string, keys : (string, string) Binarymap.dict,
     control : Control.t}

  type planned_setup =
    {run : Planned.planned_run, dependencies : Planned.t, checkpoint_cache : string,
     session_modules : string option, forced : bool}

  (* The descriptor may come from a plan that knew more or less of what HOL starts with. *)
  fun follow_preloads control tc plan node descriptor =
    let
      val {preloads, ...} = Descriptor.dependency_context descriptor
      val named = Proof.preloads_module preloads
      val planned = Proof.preload_order_lines plan node
      val loaded =
        if List.all (fn line => List.exists (fn preload => preload = line) preloads) planned
        then WorkerRun.known_base_loaded_modules tc
        else WorkerRun.base_loaded_modules
               {check_cancelled = fn () => Control.check control, record_phase = ignore} tc
    in Plan.remember_base_loaded plan (List.filter (not o named) loaded) end

  fun resolve_planned (request : request)
      ({key, write_cone, descriptor, discovery_holdir, tc, start, context, options, project, plan,
        toolchain_key, keys, control} : planned_input) : planned_setup =
    let
      val {target, late, tool_cache, edit_base, ...} = request
      val root = Base.project_artifact_root project
      val cache = HolbuildCache.cache_root ()
      val checkpoint_cache = Base.checkpoint_cache_root ()
      val session = isSome (Base.session_checkpoints ())
      val session_modules = if session then SOME (Base.module_store tc) else NONE
      fun theory node = #kind (Plan.source_of node) = HolbuildSourceIndex.TheoryScript
      val node =
        case List.filter (fn n => theory n andalso Plan.logical_name n = target) (Plan.root_nodes plan) of
            [node] => node
          | _ => raise Options.Error ("--target must name one theory: " ^ target)
      val _ = Planned.require_cacheable node
      val current_key = Plan.input_key_for keys node
      val _ =
        if current_key = key then () else
          raise Options.Error ("input key mismatch for " ^ target ^ ": expected " ^ current_key ^ ", got " ^ key)
      val _ = Option.app (fn offset =>
        if Position.fromInt offset <= OS.FileSys.fileSize (Base.source_file node) then ()
        else raise Options.Error "--first-changed-byte exceeds script size") (#first_changed request)
      val policy = Actions.checkpoint_policy_for_node options project node
      val load_index =
        if isSome descriptor orelse isSome write_cone
        then SOME (Descriptor.plan_load_index 1 {root = root, holdir = discovery_holdir} plan)
        else NONE
      val _ = Option.app (follow_preloads control tc plan node) descriptor
      val _ = Option.app (fn expected =>
        if Descriptor.run_contract (descriptor_policy request expected) = Descriptor.run_contract policy andalso
           #deps_key (Descriptor.action expected) = Proof.dependency_input_context_key toolchain_key plan keys node andalso
           Option.map #key load_index = SOME (Descriptor.load_index_key expected)
        then Descriptor.validate expected tc (Plan.source_hash plan node)
        else raise Options.Error "theory descriptor does not match the full plan") descriptor
      val forced = Actions.force_node options project node

      val run : Planned.planned_run =
        {node = node, key = key, policy = policy, plan = plan, project = project, options = options, keys = keys,
         tc = tc, toolchain_key = toolchain_key, context = context, control = control, root = root, cache = cache,
         start = start, load_index = load_index, late = late, tool_cache = tool_cache, edit_base = edit_base,
         first_changed = #first_changed request, failed_prefix_only = #failed_prefix_only request, write_cone = write_cone}
      val dependencies = Planned.create run {forced = forced}
    in
      {run = run, dependencies = dependencies, checkpoint_cache = checkpoint_cache,
       session_modules = session_modules, forced = forced}
    end

  type make_action = string -> Plan.t -> (string, string) Binarymap.dict ->
    string -> string -> Plan.node -> Base.theory_action
  type tool_publication = {prepare : unit -> unit, publish : unit -> unit}
  type execution =
    {report : Report.t, tools : tool_publication, log_dir : string, dat_cache : Storage.file_hash_cache,
     make_action : make_action, record_verdict : unit -> unit}

  fun tool_publication ({tool_cache, toolchain_key, plan, keys, node, control, ...} : Planned.planned_run)
      report : tool_publication =
    let
      val finish = ref NONE
      fun prepare () =
        let
          fun cache dir =
            let val deps_key = Proof.dependency_input_context_key toolchain_key plan keys node
            in prepare_tool_cache (Report.send report) control (Keys.tool_cache_key toolchain_key deps_key (Path.file dir)) dir end
        in if isSome (!finish) then () else finish := Option.map cache tool_cache end
      fun publish () = (Control.check control; Option.app (fn publish => publish ()) (!finish))
    in {prepare = prepare, publish = publish} end

  fun index_cone ({write_cone, control, project, plan, node, tc, toolchain_key, keys,
                   load_index, options, ...} : Planned.planned_run) report : unit =
    Option.app (fn directory =>
      let
        val _ = Control.check control
        val {path, deps_output_key} = Cone.write directory
          {project = project, plan = plan, node = node, tc = tc, toolchain_key = toolchain_key, keys = keys,
           load_index = valOf load_index, policy = Actions.checkpoint_policy_for_node options project}
      in Report.send report "cone_index" [Status.json_string_field "path" path,
           Status.json_string_field "deps_output_key" deps_output_key] end) write_cone

  fun drop_cached ({cache, key, ...} : Planned.planned_run) text =
    ignore (Cache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.Rejected key text)

  fun drop_rejected (run as {node, plan, key, ...} : Planned.planned_run) dat_cache text =
    if isSome (LocalBuild.cached_parent_rejection dat_cache plan node key text) then drop_cached run text else ()

  fun restore_target
      ({run = run as {project, plan, node, policy, edit_base, late, cache, key, ...},
        dependencies, forced, ...} : planned_setup) dat_cache : Cache.theory_cache_restore =
    let
      val check_only = Proof.checks_only policy
      val _ = if check_only then ()
              else Base.claim_extra_outputs project plan node (Base.source_extra_output_paths plan node)
      val _ = if check_only then () else Base.remove_file (Cache.metadata_path project node)
      (* An entry that names a fixed .dat path or whose parents differ or cannot be
         read fails every retry; drop it and rebuild, as the local build does. *)
    in
        case if check_only orelse isSome edit_base orelse not (null late) then NONE else HolbuildCache.get_action cache key of
            NONE => Cache.CacheMiss
          | SOME existing =>
              if forced then (drop_rejected run dat_cache existing; Cache.CacheMiss)
              else
                (case Planned.materialize dependencies node policy of
                     hit as Cache.CacheRestored {manifest_text, ...} =>
                       if isSome (LocalBuild.parent_rejection dat_cache plan node (#data_path (Base.theory_outputs node)))
                       then (drop_cached run manifest_text; Cache.CacheMiss)
                       else hit
                   | Cache.CacheMiss => (drop_rejected run dat_cache existing; Cache.CacheMiss))
                handle Cache.NonportableTheorySml _ => (drop_cached run existing; Cache.CacheMiss)
    end

  fun publish_built
      ({run = run as {control, node, plan, policy, key, cache, late, ...}, dependencies, ...} : planned_setup)
      dat_cache cached extra_path generated_metadata : string =
    let
      val _ = Control.check control
      val {sig_path, sml_path, data_path, ...} = Base.theory_outputs node
      val dat_parents = Actions.read_dat_parents data_path
      val _ = Planned.verify_parents dependencies cached node data_path
      val _ = if null late then () else Option.app (drop_rejected run dat_cache) (HolbuildCache.get_action cache key)
      val extras = map (fn name => (name, extra_path name)) (Base.source_extra_output_declarations plan node)
    in
      publish_outputs key policy (Base.logical_name node) (Base.source_file node)
        {sig_path = sig_path, sml_path = sml_path, data_path = data_path} dat_parents extras generated_metadata
    end

  type published = {manifest : string, export_ms : LargeInt.int option}
  exception RestoreDependencies of bool
  datatype plain_result = Built of published option | NeedDependencies of {rejected : bool}

  fun build_plain
      (setup as {run = {root, cache, tc, key, node, policy, project, plan, keys, toolchain_key, edit_base,
                        first_changed, failed_prefix_only, control, context, start, ...},
                 dependencies, forced, checkpoint_cache, session_modules} : planned_setup)
      ({report, tools, dat_cache, make_action, ...} : execution)
      {cached : Deps.t option, replay : bool, checkpoint_root : string} : plain_result =
    let
      val target = Base.logical_name node
      val check_only = Proof.checks_only policy
      val marked = Proof.probe_points_enabled policy
      val session = isSome session_modules
      val pipelined = Planned.pipelined dependencies
      fun check () = Control.check control
      val send = Report.send report
      val parents_match = Planned.parents_match dependencies
    in
      let
        val selected_parents = ref NONE
        val verified = ref false
        fun need_dependencies () = raise RestoreDependencies (isSome (!selected_parents))
        fun require_restored () = if Planned.restored dependencies then () else need_dependencies ()
        val cached_key = Option.map Deps.output_key cached
        val heap_key =
          case cached_key of
              SOME _ => Proof.dependency_context_key_for_outputs toolchain_key plan keys node cached_key
            | NONE => Proof.dependency_context_key project toolchain_key plan keys node
        val action = make_action root plan keys toolchain_key heap_key node
        val stage = Actions.action_stage root action
        val _ = Report.use_log report (Cache.stage_build_output stage)
        val marker = Path.concat (stage, Base.deps_loaded_marker)
        val _ = Base.remove_file marker
        val source = Base.read_text (#source_file action)
        val _ = Report.name_source report (HolbuildHash.string_sha256 source) (#deps_key action)
        val _ = #prepare tools ()
        val checkpoints = LocalBuild.action_checkpoints tc policy checkpoint_root action source
        val declaration_ends = map #2 (#spans (#declarations checkpoints))
        val checked = Proof.checked_evidence_enabled policy orelse isSome edit_base
        (* A dependency heap precedes all script effects, including extra outputs. *)
        val keeps_heap =
          not (pipelined orelse check_only orelse Proof.trace_steps policy orelse
               Proof.trknl_enabled policy orelse Toolchain.kernel_variant_tracing (#kernel_variant tc) orelse
               isSome (Base.cache_only_restriction node)) andalso Proof.checkpoint_enabled policy
        val deps_output_key =
          case cached_key of
              SOME _ => cached_key
            | NONE => if checked orelse keeps_heap
                      then Proof.deps_output_key project toolchain_key plan node else NONE
        fun input_key heap = HolbuildHash.string_sha256 (heap ^ "\n" ^ Actions.probe_inputs (Cache.script_inputs ()) tc action)
        val worker_key =
          if (keeps_heap orelse (session andalso checked)) andalso isSome deps_output_key then
            SOME (session_heap_key policy tc action)
          else NONE
        val checked_key =
          if session then worker_key
          else if checked andalso isSome deps_output_key then
            SOME (input_key (Shared.shared_heap_key tc root action))
          else NONE
        val checkout = checked_checkout session marked root
        val identity = {package = #package action, relative_path = #relative_path action}
        val preload_key = if keeps_heap then worker_key else NONE
        val saves = Proof.checkpoint_saves_enabled policy
        fun preload_at directory = Session.preload tc cache directory action
        fun retain_preload () =
          retain_dependency_heap (fn () => true)
            (fn () => Option.map (preload_at checkpoint_root) preload_key)
        fun record evidence =
          Option.app (fn deps_key =>
            record_checked send failed_prefix_only
              {checkpoint_cache = checkpoint_cache, checkout = checkout, identity = identity,
               action = action, start = start, carry_previous = not replay, source = source,
               declaration_ends = declaration_ends, theorem_checkpoints = #theorem_checkpoints checkpoints,
               heap_key = valOf checked_key, policy = policy,
               parents_match = fn parents => parents_match (if Planned.restored dependencies then NONE else cached) parents,
               deps_output_key = deps_key} evidence) deps_output_key
        val observer =
          if marked orelse (session andalso Proof.checkpoint_enabled policy andalso saves) then SOME record else NONE
        fun written name = Storage.file_exists (Base.staged_extra_output_path stage name)
        (* A script that exits cleanly without a declared output fails the same way on every retry. *)
        fun script_failure (e as Base.Error msg) =
              (case #outcome (Report.child report) of
                   SOME {status, ...} =>
                     if OS.Process.isSuccess status andalso
                        not (List.all written (#extra_outputs action))
                     then Failure.ActionFailed (Failure.ScriptFailure, msg) else e
                 | NONE => e)
          | script_failure e = e
        fun prepare_export parents =
          if check_only orelse Planned.restored dependencies then ()
          else
            (Planned.restore dependencies;
             if Proof.deps_output_key project toolchain_key plan node = cached_key andalso
                parents_match NONE parents
             then () else need_dependencies ())
        fun validate view {log, declaration_path, parents = reported, passed} =
          let
            fun failed_parents () =
              if passed orelse not marked then need_dependencies ()
              else Checked.recorded_parents (Checked.read_evidence declaration_path) []
                   handle Base.Error _ => need_dependencies () | IO.Io _ => need_dependencies ()
                        | OS.SysErr _ => need_dependencies () | Option.Option => need_dependencies ()
            val parents = getOpt (!selected_parents, []) @
              (case reported of SOME parents => parents | NONE => failed_parents ())
            val _ = check ()
            val _ =
              if Deps.revalidate view andalso parents_match cached parents andalso
                 not (Diagnostics.log_names_missing_file (fn _ => true) log)
              then () else need_dependencies ()
            val _ = if passed then prepare_export parents else ()
          in Deps.refresh view; verified := true; true end
        fun proved record_verdict (event as {log, parents, failure, scan, ...} : Actions.verdict_event) =
          let
            val _ = check ()
            val _ = if !verified orelse (marked andalso not (isSome cached) andalso isSome failure) orelse
                       parents_match NONE parents then ()
                    else missing key ("parent outputs changed for " ^ target)
            val _ = Report.loaded report heap_key
            val (failed, detail) =
              case failure of
                  NONE => (NONE, "")
                | SOME detail =>
                    if isSome scan
                    then (SOME Failure.ProofFailure, detail)
                    else
                      let val (cause, msg) = Diagnostics.classify_run_failure_with_status (true, NONE) root log [] detail
                      in (SOME cause, msg) end
          in
            Report.attempt_verdict report record_verdict event failed detail scan;
            if isSome failed then () else Report.start_export report
          end
        fun execute resume =
          let
            fun run directory selected = with_marker marker (fn () => Report.loaded report heap_key) (fn marker_check =>
              LocalBuild.run_theory_action_checkpoints
                {action = action, tc = tc, root = root, checkout = #root project, checkpoint_root = directory,
                 base_context = context, cache_allowed = false, speculative_log = NONE,
                 sources = {original_source = source, script_source = source, completion_checkout = checkout},
                 checkpoints = selected}
                {check_cancelled = fn () => (marker_check (); check ()), inputs_stand = fn () => true,
                 retrying = require_restored,
                 observe_child = Report.observe report, observe_checked = observer,
                 on_verdict = SOME
                   {confirm = NONE, edit = (session andalso not marked) orelse (marked andalso not (isSome (Proof.scan_failures policy))),
                    report_parents = isSome cached orelse (session andalso not marked) orelse isSome first_changed,
                    time_steps = true, report = SOME proved, scan_report = SOME (send "proof_failure"),
                    proof_failure = SOME (Report.note_proof_failure report),
                    point_ready = SOME (send "point_ready"), scan_log = NONE, replay_until = NONE,
                    validate = Option.map validate cached}}
                {resume = resume, policy = policy, early_failure = NONE})
            fun restore key directory selected =
              with_dependency_heap report check (preload_at directory key) context directory action saves
                (fn () => run directory (selected ()))
            fun try_preload key =
              if saves orelse session then restore key checkpoint_root (fn () => checkpoints)
              else if LocalBuild.has_local_checkpoint checkpoint_root action then NONE
              else with_temporary_checkpoints root (fn temporary =>
                restore key temporary (fn () => LocalBuild.action_checkpoints tc policy temporary action source))
            fun with_preload () =
              (require_restored ();
               if replay then run checkpoint_root checkpoints
               else case if forced then NONE else Option.mapPartial try_preload preload_key of
                   SOME result => result
                 | NONE => run checkpoint_root checkpoints)
          in
            case resume of
                SOME (Actions.CheckedContext _) => run checkpoint_root checkpoints
              | SOME (Actions.CheckedFailedPoint _) => run checkpoint_root checkpoints
              | _ => with_preload ()
          end
        fun resume_edit NONE = execute (SOME Actions.ReplayEdit)
          | resume_edit (SOME ({resume, modules, parents, ...} : Checked.edit_state)) =
              let
                val _ = selected_parents := SOME parents
              in
                with_edit_state report check session_modules resume modules
                  (fn () => execute (SOME resume))
                  (fn _ => execute (SOME Actions.ReplayEdit))
              end
        val _ = Actions.capture_deps_heap :=
          (case preload_key of
               SOME key => if Proof.saves_progress policy andalso
                              not (forced andalso Session.is_stored (preload_at checkpoint_root key))
                           then Actions.CaptureHeap else Actions.NoCapture
             | NONE => Actions.NoCapture)
        fun set_loads loads = set_load_policy
          {mark_deps_loaded = false, read_only_module_store = false, loads = SOME loads}
        fun reset_load_policy () = set_loads (false, Base.DefaultWrappers)
        val metadata =
          (set_loads (isSome cached, load_wrappers (isSome cached) policy);
           (if replay then execute (SOME Actions.ReplayEdit)
            else case (edit_base, deps_output_key) of
               (SOME base, SOME deps_key) =>
                 if Proof.checkpoint_enabled policy andalso Actions.checkpoint_source_reusable policy action then
                   Checked.with_slot checkpoint_cache checkout identity (fn slot =>
                     Checked.with_resume slot (Checked.EditOf base)
                       {action = action, source = source, first_changed = getOpt (first_changed, size source),
                        deps_output_key = deps_key, heap_key = valOf checked_key,
                        declaration_ends = declaration_ends, requested_timeouts = Proof.proof_timeouts policy,
                        theorem_checkpoints = #theorem_checkpoints checkpoints,
                        parents_match = fn parents =>
                          if parents_match cached parents then true
                          else (require_restored (); false)}
                       resume_edit)
                 else execute (SOME Actions.ReplayEdit)
             | (SOME _, NONE) => execute (SOME Actions.ReplayEdit)
             | (NONE, _) => execute (Option.map Actions.ResumeAtOrBefore first_changed))
           before reset_load_policy ())
          handle e =>
            (reset_load_policy ();
             retain_preload ();
             case e of
                 RestoreDependencies _ => raise e
               | _ => (if !verified then () else require_restored ();
                       raise script_failure e))
        val _ = retain_preload ()
        val _ = if Proof.checkpoint_saves_enabled policy
                then Proof.remove_failed_prefix_checkpoints (#theorem_checkpoints checkpoints) else ()
        val _ = #publish tools ()
        val _ = LocalBuild.finish_theory project plan node action policy metadata
        fun clean_stage () = Base.remove_tree (Storage.stage_root_at root (#input_key action))
        fun publish_stage () =
          if check_only then NONE
          else SOME (publish_built setup dat_cache cached (Base.staged_extra_output_path stage) metadata)
        val published = (publish_stage () before clean_stage ()) handle e => (clean_stage (); raise e)
      in
        Built (Option.map (fn manifest => {manifest = manifest, export_ms = Report.export_ms report 0}) published)
      end
      handle RestoreDependencies rejected => NeedDependencies {rejected = rejected}
    end

  fun build_pipelined
      (setup as {run = run as {node, plan, root, options, tc, project, context, keys, toolchain_key,
                               policy, key, control, ...}, dependencies, ...} : planned_setup)
      ({report, tools, log_dir, dat_cache, make_action, record_verdict} : execution) : published option =
    let
      val target = Base.logical_name node
      val heap_key = Proof.dependency_input_context_key toolchain_key plan keys node
      val {pending, ahead} = Planned.late dependencies
      fun check () = Control.check control
      fun abandon why = raise LocalBuild.AheadAbandoned why
      fun run_attempt attempt =
        let
          val home = LateParents.home attempt
          val view = LateParents.view attempt
          fun outline stage =
            let
              val _ = check ()
              val _ = Report.loaded report heap_key
              val cached =
                Modules.cache_outline key target policy stage (Path.concat (home, "own-outline"))
                handle e => (Base.warn ("could not publish outline: " ^ General.exnMessage e); NONE)
            in
              Option.app (fn {key, manifest} =>
                Report.send report "outline_ready" [Status.json_string_field "outline_key" key,
                    Status.json_string_field "manifest_sha256" (HolbuildHash.string_sha256 manifest)]) cached
            end
            handle e as Wire.EventOutput _ => (HolbuildToolchain.cleanup_active_children (); raise e)
          fun launch action stage log_dir run =
            let
              val _ = Report.use_log report (Cache.stage_build_output stage)
              val f = if null ahead then run else fn () => (!Base.before_fresh_preload ();
                Schedule.load_ahead_locally {tc = tc, root = root, plan = plan, base_context = context,
                  view = view, dir = LateParents.ahead_dir attempt, late = ahead, stand_in = LateParents.stand_in attempt,
                  arrived = LateParents.arrive attempt, check = check, observe_child = Report.observe report} action stage log_dir run)
            in with_marker (Path.concat (stage, Base.deps_loaded_marker)) (fn () => Report.loaded report heap_key) (fn _ => f ()) end

          val _ = LateParents.build_libraries attempt
          val _ = #prepare tools ()
          val result =
            Schedule.build_speculative {check = check, observe_child = Report.observe report, current_log_dir = SOME log_dir,
                                        make_action = make_action}
              options tc project context plan keys toolchain_key home view (LateParents.name attempt) outline (SOME launch) node
            handle e as Wire.EventOutput _ => raise e
                 | e => (check ();
                         if LateParents.unconfirmed attempt
                         then abandon ("built on an unconfirmed outline: " ^ Schedule.build_error_message e)
                         else raise e)
          fun finish () =
            let
              val {stage, generated_metadata, log_dir, ...} = result
              val {load_wait_ms, final_wait_ms} = LateParents.confirm attempt stage
              val _ = if load_wait_ms > 0 then Report.metric report "loadparentwait" load_wait_ms else ()
              val _ = if final_wait_ms > 0 then Report.metric report "finalswait" final_wait_ms else ()
              val hol_export = Report.pipelined_verdict report record_verdict (Cache.stage_build_output stage)
                (fn () => if null pending then () else index_cone run report)
              val {sig_path, sml_path, data_path, ...} = Base.theory_outputs node
              val _ = Actions.install_theory_stage check false policy
                {stage = stage, logical = target, source_file = Base.source_file node, input_key = key,
                 outputs = {sig_path = sig_path, sml_path = sml_path, data_path = data_path},
                 staged_extra_outputs = [], generated_metadata = generated_metadata, log_dir = log_dir}
              val _ = #publish tools ()

              val _ = Cache.write_local_theory_manifests plan node generated_metadata
              val manifest = publish_built setup dat_cache NONE (Base.staged_extra_output_path stage) generated_metadata
            in SOME {manifest = manifest, export_ms = Report.export_ms report hol_export} end
          fun clean_stage () = Base.remove_tree (#stage_root result)
        in
          (finish () before clean_stage ()) handle e => (clean_stage (); raise e)
        end
    in LateParents.with_attempt run dependencies run_attempt end

  fun cached_dependencies
      ({run = {edit_base, late, policy, plan, node, cache, project, toolchain_key, keys, options, ...},
        forced, dependencies, ...} : planned_setup) : Deps.t option =
    let
      val deps = Planned.all dependencies
      fun requires_dependency_files () =
        let
          val packages = Plan.analysis_packages (Plan.analysis_state plan)
        in
          case List.find (fn pkg => HolbuildProject.package_name pkg = Base.package node) packages of
              SOME pkg => HolbuildProject.package_install_dependencies_first pkg
            | NONE => true
        end

    in
      if isSome edit_base andalso not (null deps) andalso null late andalso not forced andalso
         not (isSome (Proof.scan_failures policy)) andalso
         Proof.checkpoint_enabled policy andalso not (requires_dependency_files ())
      then Deps.resolve {cache = cache, project = project, plan = plan, toolchain_key = toolchain_key,
                         deps = deps, input_key = Plan.input_key_for keys,
                         policy = Actions.checkpoint_policy_for_node options project,
                         allow_timeout_discrepancy = #allow_cache_timeout_discrepancy options}
      else NONE
    end

  fun build_planned
      (setup as {run = {root, control, ...}, dependencies, session_modules, ...} : planned_setup)
      (execution as {report, ...} : execution) cached : published option =
    let
      fun check () = Control.check control
      fun plain cached replay checkpoint_root = build_plain setup execution
        {cached = cached, replay = replay, checkpoint_root = checkpoint_root}
      fun first_plain cached =
        if isSome session_modules then with_temporary_checkpoints root (plain cached false)
        else plain cached false (Storage.default_checkpoint_root root)
      fun finish_plain (Built result) = result
        | finish_plain (NeedDependencies {rejected}) = raise RestoreDependencies rejected
      fun retry rejected =
        (Report.observe report (ref Cache.unstarted_child); check (); Planned.restore dependencies;
         if rejected then with_temporary_checkpoints root (plain NONE true)
         else first_plain NONE)
      val {pending, ...} = Planned.late dependencies
    in
      if Planned.pipelined dependencies then
        let
          val started = Time.now ()
          val admission_before = !Cache.hol_children_admission_ms
          fun fallback e =
            (check ();
             if Report.verdict report <> Report.AwaitingVerdict then raise e
             else if not (null pending) then
               raise LocalBuild.AheadAbandoned ("speculative run failed: " ^ Schedule.build_error_message e)
             else
               (Report.fallback report started (!Cache.hol_children_admission_ms - admission_before)
                  (Status.failure_kind (Schedule.build_failure e));
                finish_plain (first_plain NONE)))
        in build_pipelined setup execution handle e as Base.Error _ => fallback e
                                            | e as Base.BuildFailure _ => fallback e end
      else
        case first_plain cached of
            Built result => result
          | NeedDependencies {rejected} => finish_plain (retry rejected)
    end

  fun publish
      ({run = {start, key, node, project, plan, keys, toolchain_key, policy, control, ...},
        dependencies, ...} : planned_setup)
      ({report, record_verdict, ...} : execution) built_timeout (published : published option) : int =
    let
      fun output_fields {manifest, export_ms} =
        let val {sig_path, sml_path, data_path, ...} = Base.theory_outputs node
        in
          Report.outputs start key {sig_path = sig_path, sml_path = sml_path, data_path = data_path}
            (fn path => (Planned.verify_parents dependencies NONE node path; Actions.read_dat_parents path))
            manifest export_ms
        end
      val outputs = Option.map output_fields published
      val _ = if isSome published then () else Control.check control
      val _ =
        if Proof.checks_only policy then ()
        else Base.with_owned_extra_outputs project plan node (fn () =>
          Actions.write_metadata false policy built_timeout project plan keys key toolchain_key node)
      val _ = if Report.verdict report <> Report.AwaitingVerdict then ()
              else Report.recorded_verdict report record_verdict NONE "" NONE
      val _ = Option.app (Report.send report "outputs") outputs
    in 0 end

  fun build_or_restore
      (setup as {run = run as {control, write_cone, node, project, toolchain_key, plan, keys, policy, ...},
                 dependencies, ...} : planned_setup)
      (execution as {report, dat_cache, ...} : execution) : int =
    let
      val cached = cached_dependencies setup
      val _ = if isSome cached andalso not (isSome write_cone) then Control.check control
              else Planned.restore dependencies
      val {pending, ...} = Planned.late dependencies
      val _ = if null pending then index_cone run report else ()
      val _ = Control.check control
    in
      case restore_target setup dat_cache of
          Cache.CacheMiss =>
            publish setup execution (Proof.tactic_timeout policy) (build_planned setup execution cached)
        | Cache.CacheRestored {proof_timeout, manifest_text} =>
            (Report.name_source report (Plan.source_hash plan node)
               (Proof.dependency_context_key project toolchain_key plan keys node);
             Report.loaded report (Proof.dependency_input_context_key toolchain_key plan keys node);
             publish setup execution proof_timeout (SOME {manifest = manifest_text, export_ms = NONE}))
    end

  fun report_failure ({root, control, ...} : Planned.planned_run)
      ({log_dir, report, record_verdict, ...} : execution) interrupted e : int =
    let
      fun send kind fields = Report.send report kind fields
      fun classify e =
        case e of
            Failure.ActionFailed failure => failure
          | Actions.ScriptFailure detail => (Failure.ScriptFailure, detail)
          | Options.Error msg => (Failure.SpecRejected, msg)
          | Control.Rejected msg => (Failure.SpecRejected, msg)
          | _ =>
              let
                val {started, outcome, ...} = Report.child report
                val detail = Schedule.build_error_message e
              in
                if isSome started then
                  let
                    val (failure, detail) =
                      if isSome (#scan (Schedule.build_error_debug_artifacts e))
                      then (Failure.ProofFailure, detail)
                      else Diagnostics.classify_run_failure (Option.map #status outcome) root (Storage.current_build_log log_dir) [] detail
                  in
                    if Report.verdict report = Report.PassingVerdict andalso failure = Failure.ProofFailure then (Failure.PublishFailure, detail)
                    else (failure, detail)
                  end
                else Diagnostics.classify_run_failure_with_logs (false, NONE) root [] [] detail
              end

    in
      case e of
          Wire.EventOutput _ => raise e
        | _ =>
            if !interrupted then 3
            else case (Control.check control; e) handle stopped => stopped of
                Control.Cancelled => (send "abandoned" [Status.json_string_field "why" "cancelled"]; 3)
              | Control.Closed => (send "abandoned" [Status.json_string_field "why" "control fd closed"]; 3)
              | LocalBuild.AheadAbandoned why => (send "abandoned" [Status.json_string_field "why" why]; 3)
              | e =>
                  let
                    val (classified, detail) = classify e
                    val failure = case Report.verdict report of Report.FailingVerdict cause => cause | _ => classified
                    val missing = case failure of Failure.InputMissing keys => keys | _ => []
                  in Report.failed report record_verdict failure detail missing (#scan (Schedule.build_error_debug_artifacts e))
                  end
    end

  fun execute_theory emit interrupted request (input : planned_input) : int =
    let
      val setup as {run = run as {project, node, policy, root, tc, first_changed, control, ...}, dependencies, ...} =
        resolve_planned request input
      val dat_cache = Storage.new_file_hash_cache ()
      val log_dir = Storage.current_log_dir root (Base.package node) (Base.logical_name node)
      val need_modules = modules_need log_dir tc
      val report = Report.create {emit = emit, tc = tc, first_changed = first_changed,
                                  marked = Proof.probe_points_enabled policy,
                                  check_runtime_module = fn send => need_modules send (fn _ => [])}
      val _ = Cache.publish_builds_remotely := false
      val _ = set_load_policy {mark_deps_loaded = true, read_only_module_store = true, loads = NONE}
      val _ = Base.before_fresh_preload := (fn () =>
        need_modules (Report.send report) (missing_theory_modules (count report) root tc (Planned.preload_inputs dependencies)))
      val _ = use_inputs request
      val tools = tool_publication run report
      (* Preparing the dependencies can write a file that the input key doesn't
         cover, so expanding the extra inputs again could find more of them. *)
      val make_action =
        if HolbuildSourceIndex.takes_generated_inputs () then Actions.theory_action_from_planned_inputs
        else Actions.theory_action

    in
      Planned.lock project node (fn () =>
        let
          val started = Time.toMicroseconds (Time.now ())
          val execution : execution = {report = report, tools = tools, log_dir = log_dir, dat_cache = dat_cache,
            make_action = make_action, record_verdict = fn () => Actions.record_local_scan_verdict project node started}
        in
          (Control.check control; build_or_restore setup execution)
          handle e => report_failure run execution interrupted e
        end)
    end
in

fun reject msg =
  (Status.set_json_mode false;
   Status.message_stderr ("holbuild: " ^ msg ^ "\n");
   HolbuildCommandSummary.exit_code := 4;
   OS.Process.exit (RunCall.unsafeCast (4 : int)))

fun check_call holdir (request : request) =
  let
    val policy =
      case #source request of
          Saved {descriptor, ...} => Descriptor.policy descriptor
        | Cold {descriptor, write_cone, ...} =>
            if write_cone then raise Options.Error "--write-cone-index cannot be used with --call"
            else #policy descriptor
        | Full _ => raise Options.Error "--call requires --descriptor with --cone-index-dir or --cone-index"
    fun require name true = ()
      | require name false = raise Options.Error ("--call requires " ^ name)
    fun refuse name true = raise Options.Error (name ^ " cannot be used with --call")
      | refuse name false = ()
  in
    require "--holdir" (isSome holdir);
    require "--session-checkpoints" (isSome (#session_checkpoints request));
    require "a descriptor made with --probes-may-follow" (Proof.probe_points_enabled policy);
    refuse "--control-fd" (isSome (#control_fd request));
    refuse "--first-changed-byte" (isSome (#first_changed request));
    refuse "--edit-base-sha" (isSome (#edit_base request));
    refuse "--prepare" (#prepare request);
    refuse "--force=theory" (List.exists (fn flag => flag = "--force=theory") (#flags request))
  end

fun run_call holdir maxheap file results_fd args =
  let
    val request = parse holdir args handle Descriptor.Invalid msg => raise Options.Error msg
    val _ = check_call holdir request
    val warm = case #source request of Saved _ => true | _ => false
    val ending = HolbuildCliCall.run_to_descriptor
      (fn send_phases => HolbuildCallWorker.run_replay {fallback = warm, answered = send_phases}
        (execute_call warm holdir maxheap request))
      (!HolbuildCommandSummary.destination) file results_fd
  in
    if ending = HolbuildCallWorker.Completed then ()
    else
      (Status.message_stderr ("holbuild: call " ^ HolbuildCallWorker.ending_text ending ^ "\n");
       HolbuildCommandSummary.exit_code := 1;
       OS.Process.exit OS.Process.failure)
  end

fun run_events interrupted holdir maxheap jobs args =
  let
    val (event_fd, args) =
      Options.split_value "--event-fd" "--event-fd requires N" (SOME o Wire.parse_fd "--event-fd") NONE args
    val event_fd = required "--event-fd" event_fd
    val _ = Wire.output_fd "--event-fd" event_fd
    fun report emit classification detail code =
      (failed emit classification detail [] NONE; code)
    val code = (Wire.with_events event_fd (fn emit =>
      (let
         val request = parse holdir args
         val parsed as ({scan_failures, ...}, _) =
           HolbuildCliBuildOptions.split_flags (#flags request @ [#target request])
         val _ =
           if isSome scan_failures andalso isSome (#tool_cache request) then
             raise Options.Error "--scan-failures cannot be combined with --tool-cache-dir: a scan cannot write to a persistent tool cache"
           else ()
         val control_fd = #control_fd request
         val _ =
           if control_fd = SOME event_fd orelse control_fd = SOME 1 orelse control_fd = SOME 2 then
             raise Options.Error "--control-fd must be distinct from --event-fd, stdout and stderr"
           else ()
         fun run () =
           let
             val control = Control.start control_fd
               handle OS.SysErr _ => raise Options.Error "--control-fd is not open for reading"
             fun check () = Control.check control
             fun check_running () = (check (); if !interrupted then raise Control.Cancelled else ())
             fun descriptor_run run =
               if isSome scan_failures then
                 raise IncrementalFallback (InvalidDescriptor, "a failure scan requires a full theory run")
               else with_descriptor_run request check_running run
             fun execute_full {key, plan_file, write_cone, descriptor} =
               let
                 val start = Time.now ()
                 val _ = check ()
                 val check_control = if Control.present control then SOME check else NONE
                 val tc as {holdir, maxheap, kernel_variant} =
                   HolbuildCliMachinePlan.toolchain check_control holdir maxheap (#flags request)
                 val descriptor = Option.map (fn {resolve, ...} => resolve (SOME holdir)) descriptor
                 (* Planning keeps the discovery path. Heaps and modules
                    use the physical installation across run roots. *)
                 val runtime_tc =
                   {holdir = OS.FileSys.fullPath holdir, maxheap = maxheap, kernel_variant = kernel_variant}
                 val context = Cache.toolchain_base_context runtime_tc
                 val result = ref 3
                 fun execute_plan project options plan toolchain keys =
                   let
                     val toolchain_key = HolbuildRemoteBuild.action_toolchain_key tc toolchain
                     fun run () =
                       execute_theory emit interrupted request
                         {key = key, write_cone = write_cone, descriptor = descriptor, discovery_holdir = holdir,
                          tc = runtime_tc, start = start, context = context, options = options, project = project,
                          plan = plan, toolchain_key = toolchain_key, keys = keys, control = control}
                   in
                     result := (case #session_checkpoints request of
                                    SOME path => Base.with_session_checkpoints path run
                                  | NONE => run ())
                   end
               in
                 let
                   val transfer =
                     case plan_file of
                         NONE => HolbuildCliBuild.PlanHere
                       | SOME path => HolbuildCliBuild.ReadPlan {path = path, target = #target request}
                 in
                   HolbuildCliBuild.with_theory_plan transfer execute_plan
                     {checkpoint_target = #checkpoint_target request,
                      check_only = getOpt (Option.map (Proof.checks_only o Descriptor.policy) descriptor, true)}
                     tc jobs parsed
                 end;
                 !result
               end
           in
             (case #source request of
                 Full full => execute_full full
               | Cold cold => descriptor_run (fn root =>
                   execute_cold root emit control check_running request holdir maxheap cold)
               | Saved saved => descriptor_run (fn root =>
                   let val resolved = resolve_saved root check_running request holdir maxheap saved
                   in
                     use_inputs request;
                     if #prepare request then execute_preparation root emit check_running request resolved
                     else execute_descriptor_build root emit control check_running request resolved
                   end))
             handle e => (check (); raise e)
           end
       in
         if isSome control_fd then HolbuildProcessGroup.with_cancellation_token (fn _ => run ()) else run ()
       end
       handle e as Wire.EventOutput _ => raise e
            | IncrementalFallback (reason, detail) =>
                (event emit "incremental_fallback" [Status.json_string_field "reason" (fallback_reason reason),
                                                   Status.json_string_field "detail" detail,
                                                   Report.timings_field (Report.restore_counts ())]; 3)
            | Control.Closed => (event emit "abandoned" [Status.json_string_field "why" "control fd closed"]; 3)
            | Control.Cancelled => (event emit "abandoned" [Status.json_string_field "why" "cancelled"]; 3)
            | Control.Rejected msg => report emit "rejected" msg 4
            | Options.Error msg => report emit "rejected" msg 4
            | Descriptor.Invalid msg => report emit "rejected" msg 4
            | HolbuildGenerators.Forbidden msg => report emit "rejected" msg 4
            | Cone.Invalid msg => report emit "infra" msg 3
            | Plan.UnknownTarget unknown => report emit "rejected" (Plan.unknown_target_message unknown) 4
            | HolbuildHolSharedCache.Error msg => report emit "infra" msg 3
            | e => report emit "infra" (Schedule.build_error_message e) 3))
      handle Wire.EventOutput e =>
        (Status.message_stderr ("holbuild: event stream: " ^ General.exnMessage e ^ "\n"); 3))
  in
    HolbuildCommandSummary.exit_code := code;
    OS.Process.exit (RunCall.unsafeCast code)
  end

fun run interrupted holdir maxheap jobs args =
  let
    (* Dependencies come only from the checkout and the local cache. *)
    val _ = HolbuildOffline.enable ()
    val (call, args) = Options.split_value "--call" "--call requires FILE" SOME NONE args
    val (results_fd, args) =
      Options.split_value "--results-fd" "--results-fd requires N" (SOME o Wire.parse_fd "--results-fd") NONE args
  in
    case (call, results_fd) of
        (NONE, NONE) => run_events interrupted holdir maxheap jobs args
      | (SOME file, SOME fd) => run_call holdir maxheap file fd args
      | _ => raise Options.Error "--call and --results-fd must be used together"
  end
  handle Options.Error msg => reject msg

end
end

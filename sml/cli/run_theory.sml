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
  structure Replay = HolbuildReplay
  structure Toolchain = HolbuildToolchain
  structure Path = OS.Path

  exception RestoreDependencies of bool

  datatype cone_source = ConePath of string
    | ConeRoot of {directory : string, deps_output_key : string, load_index : string option, plan_deps : string option}

  datatype run_source =
      Full of {key : string, plan_file : string option, write_cone : string option,
               descriptor : Descriptor.unresolved option}
    | Saved of {descriptor : Descriptor.t, cone : cone_source}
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
        else if not (isSome (!session_checkpoints)) then
          raise Options.Error "--failed-prefix-only requires --session-checkpoints"
        else if !checkpoint_target orelse List.exists (fn flag =>
          flag = "--probes-may-follow" orelse flag = "--skip-checkpoints" orelse flag = "--no-checkpoint-saves" orelse
          flag = "--scan-failures") flags
        then raise Options.Error "--failed-prefix-only cannot be combined with --checkpoint-target, --probes-may-follow, --skip-checkpoints, --no-checkpoint-saves or --scan-failures"
        else ()
      val _ =
        if null (!late) orelse isSome (!control_fd) then ()
        else raise Options.Error "--late-parent requires --control-fd"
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
          else Saved {descriptor = #resolve descriptor holdir, cone = cone}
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

  fun event emit kind fields = emit (Wire.object (Status.json_string_field "type" kind :: fields))
  fun failed emit classification detail missing memory_cause =
    event emit "failed"
      [Status.json_string_field "kind" classification,
       Status.json_string_field "detail" detail,
       Wire.field "missing" (Wire.array (map Wire.string missing)),
       Wire.field "memory_cause" (Wire.nullable Wire.string memory_cause)]
  fun millis start = Time.toMilliseconds (Time.- (Time.now (), start))
  fun missing key detail = raise Failure.ActionFailed (Failure.InputMissing ["theory " ^ key], detail)
  fun publication detail = raise Failure.ActionFailed (Failure.PublishFailure, detail)

  fun kind failure =
    case failure of
        Failure.ProofFailure => "proof"
      | Failure.ScriptFailure => "proof"
      | Failure.TacticTimeoutFailure => "tactic_timeout"
      | Failure.TimeoutFailure => "timeout"
      | Failure.MemoryFailure => "memory"
      | Failure.SpecRejected => "rejected"
      | Failure.DiskFailure => "disk"
      | Failure.PublishFailure => "publish"
      | _ => "infra"

  fun proof_time first_changed rows =
    let
      fun sum (line, total) =
        case String.fields (fn c => c = #"\t") line of
            ["holbuild proof-execution", _, last, start, finish, excluded, state] =>
              (case (Int.fromString last, LargeInt.fromString start, LargeInt.fromString finish, LargeInt.fromString excluded) of
                   (SOME last, SOME start, SOME finish, SOME excluded) =>
                     SOME (getOpt (total, 0) +
                       (if last > first_changed andalso (state = "finished" orelse state = "reported-failure")
                        then finish - start - excluded else 0))
                 | _ => total)
          | _ => total
    in List.foldl sum NONE rows end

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

  datatype verdict_state = AwaitingVerdict | PassingVerdict | FailingVerdict of Failure.action_failure

  fun count_rejected_module () = Actions.rejected_heap_modules := !Actions.rejected_heap_modules + 1

  fun count_if_module_rejected resume =
    if SavedPoint.readable (Actions.resume_chain resume) then count_rejected_module () else ()

  fun restore_counts () =
    List.mapPartial (fn (name, value) => if value > 0 then SOME (name, LargeInt.fromInt value) else NONE)
      [("rstdropn", !Actions.dropped_checkpoints), ("rstmodrejn", !Actions.rejected_heap_modules)]

  fun timings_field timings =
    Wire.field "timings" (Wire.object (map (fn (name, value) => Wire.field name (LargeInt.toString value)) timings))

  fun verdict_reporter tc {send, need_modules, observation, metrics, attempt_log, first_changed, verdict, proof_failure,
                           proof_source} =
    let
      fun observed_phases early path =
        let val {started, outcome, ...} = !(!observation)
        in
          if isSome started then Diagnostics.merge_phases (Diagnostics.hol_log_phases early path started (Option.map #ended outcome))
          else []
        end
      fun send_verdict run_id record_verdict phases handles rows failed detail scan =
        let
          val {started, launched_at, ...} = !(!observation)
          fun resume [] = NONE
            | resume (("resdepsn", _) :: _) = SOME "deps"
            | resume (("resfpn", _) :: _) = SOME "failed_prefix"
            | resume (("resctxn", _) :: _) = SOME "context"
            | resume (_ :: rest) = resume rest
          fun phase name = Option.map #2 (List.find (fn (n, _) => n = name) phases)
          val resumed = Option.mapPartial (fn _ => resume (!Actions.resume_steps)) started
          val proof_us = proof_time 0 rows
          val required_us = proof_time (getOpt (first_changed, 0)) rows
          val required_ms =
            if isSome started then SOME (getOpt (required_us, 0) div 1000) else NONE
          val resumes = if isSome started then !Actions.resume_steps else []
          val failure = Option.map kind failed
          val failure_kind =
            if failure <> SOME "proof" then NONE
            else if isSome scan then SOME "proof_failure"
            else SOME (Status.local_failure_kind {tactic_timed_out = false, message = detail})
          val timings = Diagnostics.merge_phases
            (phases @ resumes @ !metrics @ restore_counts ())
          val run_fields = if run_id = "" then [] else
            Status.json_string_field "run_id" run_id ::
              (if isSome (Base.session_checkpoints ()) then
                 [Status.json_string_field "execution_rows" (String.concat (map (fn row => row ^ "\n") rows)),
                  Status.json_string_field "toolchain_exact" (Base.exact_toolchain_key tc)]
               else [])
        in
          if isSome started then need_modules (fn _ => []) else ();
          record_verdict ();
          send "verdict"
            ([Status.json_bool_field "ok" (not (isSome failed)),
             Wire.field "failure" (Wire.nullable Wire.string failure),
             Status.json_string_field "detail" detail,
             Wire.field "probe_points" (Wire.array (map Wire.string handles)),
             Wire.field "proof_source" (Wire.nullable (fn {file, deps} => Wire.object
               [Status.json_string_field "file" file, Status.json_string_field "deps" deps]) (!proof_source)),
             Wire.field "proof_exec_us" (Wire.nullable LargeInt.toString proof_us),
             Wire.field "hol_start_ms" (Wire.nullable LargeInt.toString (phase "holload")),
             Wire.field "hol_started_at_ms" (Wire.nullable LargeInt.toString launched_at),
             Wire.field "replay_ms" (Wire.nullable LargeInt.toString (phase "holreplay")),
             Wire.field "required_steps_ms" (Wire.nullable LargeInt.toString required_ms),
             Wire.field "resume_kind" (Wire.nullable Wire.string resumed),
             timings_field timings]
             @ run_fields
             @ Status.json_optional_string_field "failure_kind" failure_kind
             @ (case (failed, !proof_failure) of
                    (SOME Failure.ProofFailure, SOME row) =>
                      [Wire.field "proof_failure" (Wire.object (Status.scan_failure_fields row))]
                  | _ => [])
             @ Status.scan_summary_fields
                 (Option.map (Status.limit_scan_summary (Base.fleet_scan_row_limit true 0 0)) scan));
          verdict := (case failed of NONE => PassingVerdict | SOME cause => FailingVerdict cause)
        end
      fun recorded_verdict record_verdict failure detail scan =
        let
          val log = if isSome (#started (!(!observation))) then attempt_log () else NONE
          val text = getOpt (Option.map (fn path => Base.read_text path handle IO.Io _ => "") log, "")
          val (run_id, rows) = getOpt (Base.proof_execution_run text, ("", []))
        in
          send_verdict run_id record_verdict (getOpt (Option.map (observed_phases false) log, [])) (getOpt (Base.probe_handle_block text, []))
            rows failure detail scan
        end
    in {observed_phases = observed_phases, send_verdict = send_verdict, recorded_verdict = recorded_verdict} end

  fun output_fields start key {sml_path, data_path, sig_path = _} verify manifest export_ms =
    let
      val binding = Cache.cutoff_binding manifest
      val {sig_hash, sml_hash, ...} = Cache.cache_manifest_blobs_from_lines key (Cache.cache_manifest_lines manifest)
      val parents = verify data_path
      val suffix = Cache.render_cutoff_fields
        {dat_digest = Storage.written_dat_hash data_path (Base.read_text sml_path),
         sig_sha256 = sig_hash, sml_sha256 = sml_hash, dat_parents = parents}
      val peak = getOpt (Diagnostics.children_peak_rss_mb (), 0)
    in
      [Status.json_string_field "input_key" key,
       Status.json_string_field "manifest_sha256" (HolbuildHash.string_sha256 manifest),
       Wire.field "wall_ms" (LargeInt.toString (millis start)),
       Status.json_int_field "peak_rss_mb" peak,
       Wire.field "export_ms" (Wire.nullable LargeInt.toString export_ms),
       Wire.field "cutoff" (binding ^ String.translate (fn #"\n" => "" | c => String.str c) suffix)]
    end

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
  fun modules_need send log_dir tc =
    let
      val sent = ref false
      fun list_file name = Path.concat (log_dir, name)
      fun check find =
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
      fn find => if !sent then () else sent := check find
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

  fun record_checked send (request : request) {checkpoint_cache, checkout, identity, action, tc, start, carry_previous, source,
                      declaration_ends, theorem_checkpoints, heap_key, policy, parents_match, deps_output_key}
      {publishable, context_paths, resumed, declaration_path, handles, continuations, resume_before,
       prefix_complete, source_hash, saves_before_contexts = _} =
    if not publishable orelse (#failed_prefix_only request andalso null continuations) then ()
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
               attempt = "", inputs = NONE, action = action, base_state = Toolchain.base_state tc,
               source = source, source_hash = source_hash, context_paths = context_paths,
               resumed = resumed, resume_before = resume_before, prefix_complete = prefix_complete,
               declaration_ends = declaration_ends,
               theorem_checkpoints = theorem_checkpoints, evidence = evidence, points = points,
               deps_output_key = deps_output_key, heap_key = heap_key, timeouts = Proof.proof_timeouts policy,
               preload_family = NONE})
           andalso #failed_prefix_only request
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

  exception IncrementalFallback of incremental_reason * string

  fun fallback_reason InvalidDescriptor = "invalid_descriptor"
    | fallback_reason InvalidCone = "invalid_cone"
    | fallback_reason ChangedDependencies = "dependencies_changed"
    | fallback_reason MissingState = "missing_saved_state"
    | fallback_reason MissingLoad = "missing_load"

  datatype dependency_view =
      SavedCone of Cone.t
    | RestoredCone of {theories : (string * string) list, resolver : Cone.resolver, snapshot : Cone.snapshot}

  type resolved =
    {start : Time.time, tc : Toolchain.t, descriptor : Descriptor.t, view : dependency_view,
     source : string, source_hash : string, action : Base.theory_action}

  fun view_parents tc (SavedCone cone) =
        {deps_output_key = Cone.deps_output_key cone, parents_match = Cone.parents_match tc cone}
    | view_parents tc (RestoredCone {snapshot, ...}) =
        {deps_output_key = #deps_output_key snapshot, parents_match = Cone.snapshot_parents_match tc snapshot}

  fun run_lock_path root ({package, relative_path, ...} : Base.theory_action) =
    Base.build_metadata_path_at root {package = package, source = relative_path} ^ ".run.lock"

  fun execute_descriptor_build root emit control check (request : request)
      ({start, tc, descriptor, view, source, source_hash, action} : resolved) =
    let
      val {input_key, package, logical, relative_path, source_file, outputs, ...} = action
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
      val {deps_output_key, parents_match} = view_parents tc view
      val marked = Proof.probe_points_enabled policy
      val target = #logical action
      val stage = Actions.action_stage root action
      val stage_root = Storage.stage_root_at root input_key
      val log = Storage.current_build_log (Storage.current_log_dir root (#package action) target)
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
      val observation = ref (ref Cache.unstarted_child)
      fun observe child = observation := child
      val verdict = ref AwaitingVerdict
      val proof_failure = ref NONE
      val export_start = ref NONE
      val validated = ref false
      val metrics = ref []
      fun count name value = metrics := (name, LargeInt.fromInt value) :: !metrics
      val event_lock = Mutex.mutex ()
      fun locked f =
        (Mutex.lock event_lock; (f () before Mutex.unlock event_lock)
         handle e => (Mutex.unlock event_lock; raise e))
      fun send kind fields = locked (fn () => event emit kind fields)
      val notified = ref false
      fun loaded () = locked (fn () =>
        if !notified then () else
          (event emit "deps_loaded" [Status.json_string_field "heap_key" (#deps_key action)]; notified := true))
      val finish_tools = Option.map (fn dir => prepare_tool_cache send control (Descriptor.tool_key descriptor (Path.file dir)) dir)
                                    (#tool_cache request)
      val need_modules = modules_need send (Storage.current_log_dir root package logical) tc
      val {observed_phases, send_verdict, recorded_verdict, ...} = verdict_reporter tc
        {send = send, need_modules = need_modules, observation = observation, metrics = metrics,
         attempt_log = fn () => SOME (Cache.stage_build_output stage),
         first_changed = #first_changed request, verdict = verdict, proof_failure = proof_failure,
         proof_source = ref (if marked then SOME {file = source_hash, deps = #deps_key action} else NONE)}
      fun missing_state detail = raise IncrementalFallback (MissingState, detail)
      fun validate selected {log, parents, declaration_path, passed} =
        let
          val _ = check ()
          val _ = if warm andalso Diagnostics.log_names_missing_file (fn _ => true) log then
            raise IncrementalFallback (MissingLoad, "a load needs dependency files") else ()
          val actual =
            case parents of
                SOME actual => SOME actual
              | NONE =>
                  if passed then missing_state "HOL did not report its parents"
                  else (SOME (Checked.recorded_parents (Checked.read_evidence declaration_path) [])
                       handle Base.Error _ => NONE | IO.Io _ => NONE | OS.SysErr _ => NONE | Option.Option => NONE)
        in
          case actual of
              SOME actual =>
                if parents_match selected andalso parents_match actual then validated := true
                else raise IncrementalFallback (InvalidCone, "saved or current HOL parents changed")
            | NONE => if warm then missing_state "HOL did not report its parents" else ()
        end
      fun proved record_verdict ({log, run_id, executions, handles, failure, ...} : Actions.verdict_event) =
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
            send_verdict run_id record_verdict (observed_phases true log) handles (String.tokens (fn c => c = #"\n") executions) failed detail NONE;
            if installs then (OS.FileSys.remove metadata_path
                              handle e => if HolbuildFileUtil.missing_entry e then () else raise e) else ();
            if isSome failed then () else export_start := SOME (Time.now ())
          end
      fun verify_dat path =
        let val parents = Actions.read_dat_parents path
        in if parents_match (map (fn {thy, hash} => (thy, hash)) parents) then parents
           else publication "exported theory parents differ from the verified cone"
        end handle Actions.DatParentHeaderError detail => publication detail
      val _ = Cache.publish_builds_remotely := false
      val _ = Base.mark_deps_loaded := true
      val _ = Base.report_missing_loads := warm
      val _ = Base.checked_load_wrappers := (if warm then Base.RequireWrappers else
                    if Proof.checkpoint_enabled policy then Base.InstallWrappers else Base.DefaultWrappers)
      val _ = Base.read_only_module_store := true
      val _ = case view of
          RestoredCone {theories, ...} =>
            Base.before_fresh_preload := (fn () =>
              need_modules (missing_theory_modules count root tc {project = theories, loads = #loads action}))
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
          val record = record_checked send request
            {checkpoint_cache = checkpoint_cache, checkout = checkout, identity = identity, action = action, tc = tc,
             start = start, carry_previous = true, source = source,
             declaration_ends = declaration_ends, theorem_checkpoints = theorem_checkpoints,
             heap_key = checked_key, policy = policy, parents_match = parents_match, deps_output_key = deps_output_key}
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
                   observe_child = observe, observe_checked = observer,
                   on_verdict = SOME {edit = warm orelse session orelse marked, report_parents = true, time_steps = true,
                     report = SOME proved, scan_report = NONE, proof_failure = SOME (fn row => proof_failure := row),
                     point_ready = NONE, scan_log = NONE, replay_until = NONE, validate = SOME (validate parents)}}
                  {resume = resume, policy = policy, early_failure = NONE}
            in
              if warm then (loaded (); run check)
              else with_marker marker loaded (fn marker_check => run (fn () => (marker_check (); check ())))
            end
          val preload = not (forced orelse Proof.checks_only policy orelse Proof.trace_steps policy orelse
                             Proof.trknl_enabled policy) andalso Proof.checkpoint_enabled policy
          val dependency_heap = Session.preload tc cache checkpoint_root action session_key
          fun from_deps resume =
            case if warm orelse preload then
                   Session.with_restored_preload check dependency_heap context checkpoint_root action
                     {update_store = saves, rejected = count_rejected_module}
                     (fn {heap, ...} =>
                        (metrics := ("rstdepskb", Shared.file_kb heap) :: !metrics; execute (SOME Actions.ReplayEdit) []))
                 else NONE of
                SOME metadata => metadata
              | NONE => if warm then missing_state "no usable saved dependency or script state" else execute resume []
          fun resume NONE = from_deps (SOME Actions.ReplayEdit)
            | resume (SOME ({resume, modules = saved_modules, parents, ...} : Checked.edit_state)) =
                SavedPoint.with_modules check modules (Actions.resume_chain resume) saved_modules
                  (fn () =>
                    (Option.app (fn heap => metrics := ("rstdepskb", Shared.file_kb heap) :: !metrics) (Actions.resume_deps_heap resume);
                     execute (SOME resume) parents))
                handle SavedPoint.Unavailable detail =>
                  (count_if_module_rejected resume;
                   if warm then missing_state detail else from_deps (SOME Actions.ReplayEdit))
          val base = getOpt (edit_base, source_hash)
          fun build () =
            if Proof.checkpoint_enabled policy andalso (warm orelse isSome edit_base) then
              Checked.with_slot checkpoint_cache checkout identity (fn slot =>
                Checked.with_edit_resume slot base
                  {action = action, source = source, first_changed = offset,
                   deps_output_key = deps_output_key, heap_key = checked_key, declaration_ends = declaration_ends,
                   requested_timeouts = Proof.proof_timeouts policy, theorem_checkpoints = theorem_checkpoints,
                   parents_match = parents_match}
                  resume)
            else if warm then missing_state "checkpoint loading is disabled"
            else from_deps (Option.map Actions.ResumeAtOrBefore (#first_changed request))
          fun finish_capture () =
            if !Actions.capture_deps_heap = Actions.NoCapture orelse !Actions.discarded_deps_heap orelse
               not (!validated)
            then ()
            else Session.retain dependency_heap
              handle IO.Io _ => () | OS.SysErr _ => ()
                   | Base.Error detail => Base.warn detail | HolbuildFileLock.Error detail => Base.warn detail
          val _ = Actions.capture_deps_heap :=
            (if not warm andalso preload andalso Proof.saves_progress policy
             then Actions.CaptureHeap else Actions.NoCapture)
        in
          (build () handle e => (finish_capture (); raise e)) before finish_capture ()
        end
      fun valid_cached_parents path =
        parents_match (map (fn {thy, hash} => (thy, hash)) (Actions.read_dat_parents path))
      fun drop_rejected text =
        let
          val {dat_hash, ...} = Cache.cache_manifest_blobs_from_lines input_key (Cache.cache_manifest_lines text)
          val stale = HolbuildCache.verify_blob cache dat_hash andalso
            (not (valid_cached_parents (HolbuildCache.blob_path cache dat_hash))
             handle Actions.DatParentHeaderError _ => true)
        in
          if stale orelse isSome (Cache.transient_stage_mldep_in_manifest text) then
            ignore (Cache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.Rejected input_key text)
          else ()
        end handle Base.Error _ => ()
      fun build () =
        let
          val metadata = with_temporary_checkpoints root run
          val _ = check ()
          val _ = if !verdict <> AwaitingVerdict then () else publication "execution ended without an EOF verdict"
          val _ = Option.app (fn finish => finish ()) finish_tools
          val _ =
            if Proof.checks_only policy then ()
            else
              let
                val paths = Actions.action_outputs root action
                val parents = verify_dat (#data_path paths)
                val _ = Base.materialize_extra_outputs_at root owner extra_scope extra_paths
                  (fn () => Descriptor.install_extra_outputs descriptor stage)
                val _ = Descriptor.install_manifests descriptor load_stem metadata
                val extras = map (fn name => (name, Base.staged_extra_output_path stage name)) (#extra_outputs action)
                val _ = if warm then () else Option.app drop_rejected (HolbuildCache.get_action cache input_key)
                val manifest = publish_outputs input_key policy target source_file paths parents extras metadata
              in send "outputs" (output_fields start input_key paths verify_dat manifest (Option.map millis (!export_start))) end
        in 0 end
      fun restore_target () =
        let
          val entry = Cache.checked_cache_entry relaxed
            {root = cache, input_key = input_key, subject = target, expected_extra_outputs = SOME (#extra_outputs action),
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
            (Cache.install_local_cache_entry cache input_key target entry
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
               send_verdict "" (record_locked_verdict locked_started) [] [] [] NONE "" NONE;
               Option.app (fn finish => finish ()) finish_tools;
               send "outputs" (output_fields start input_key paths verify_dat manifest NONE);
               0)
      fun report_failure locked_started e =
        (check ();
         case e of
             Wire.EventOutput _ => raise e
           | IncrementalFallback _ => if !verdict = AwaitingVerdict then raise e
               else (failed emit "publish" (General.exnMessage e) [] NONE; 3)
           | _ =>
               let
                 val detail =
                   case e of Actions.ScriptFailure detail => detail
                           | Failure.ActionFailed (_, detail) => detail
                           | _ => Schedule.build_error_message e
                 val missing_output =
                   case (e, #outcome (!(!observation))) of
                       (Base.Error _, SOME {status, ...}) =>
                         OS.Process.isSuccess status andalso
                         not (List.all (Storage.file_exists o Base.staged_extra_output_path stage) (#extra_outputs action))
                     | _ => false
                 val failure =
                   case !verdict of
                       PassingVerdict => if missing_output then Failure.ScriptFailure else Failure.PublishFailure
                     | FailingVerdict cause => cause
                     | AwaitingVerdict =>
                         if warm andalso not (!validated) then missing_state detail
                         else case e of
                             Actions.ScriptFailure _ => Failure.ScriptFailure
                           | _ => #1 (Diagnostics.classify_run_failure
                               (Option.map #status (#outcome (!(!observation)))) root log [] detail)
                 val code = Failure.failure_exit_code failure
                 val _ = if !verdict = AwaitingVerdict andalso (code = 1 orelse code = 2)
                         then recorded_verdict
                           (fn () => Actions.record_scan_verdict
                             (Actions.scan_family (Descriptor.checkout descriptor) {package = package, relative_path = relative_path}) locked_started)
                           (SOME failure) detail NONE else ()
               in failed emit (kind failure) detail [] (!Diagnostics.memory_cause); code end)
    in
      HolbuildFileLock.with_exclusive_path_wait_checked check {path = run_lock_path root action} (fn () =>
        let val locked_started = Time.toMicroseconds (Time.now ())
        in
          ((build_or_restore locked_started handle e => report_failure locked_started e) before Base.remove_tree stage_root)
          handle e => (Base.remove_tree stage_root; raise e)
        end)
    end

  fun resolve_saved root check (request : request) holdir maxheap {descriptor, cone} : resolved =
    let
      val start = Time.now ()
      val {input_key, deps_key, inputs_key, package, logical, relative_path, source_file,
           source_name, script_dir, inputs, loads, outputs, extra_outputs} = Descriptor.action descriptor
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
                     val _ = Option.app (Cone.write_load_index directory o Descriptor.read_load_index index_key) load_index
                   in index end
           val relaxed = List.exists (fn flag => flag = "--allow-cache-timeout-discrepancy") (#flags request)
           val _ = if relaxed then () else Cone.check_timeouts index (Descriptor.dependency_timeouts descriptor)
         in index end)
        handle Cone.Invalid detail => raise IncrementalFallback (InvalidCone, detail)
             | Descriptor.Invalid detail => raise IncrementalFallback (InvalidCone, detail)
      val _ =
        case (cone, #plan_deps_key (Descriptor.dependency_context descriptor)) of
            (ConeRoot {directory, plan_deps, ...}, SOME key) =>
              (List.app (fn {name, git, rev} =>
                 (check (); ignore (HolbuildGitCache.materialize
                   {name = name, git = git, rev = rev, artifact_root = root, shared = true})))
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
        Descriptor.validate descriptor tc source_hash)
        handle Descriptor.Invalid detail => raise IncrementalFallback (InvalidDescriptor, detail)
      val action : Base.theory_action =
        {input_key = input_key, deps_key = Descriptor.heap_key descriptor (Cone.deps_output_key index),
         inputs_key = inputs_key, package = package, logical = logical, relative_path = relative_path,
         source_file = source_file, source_name = source_name, script_dir = script_dir, inputs = inputs,
         loads = loads, outputs = outputs, extra_outputs = extra_outputs}
    in
      {start = start, tc = tc, descriptor = descriptor, view = SavedCone index, source = source,
       source_hash = source_hash, action = action}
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
            {name = name, git = git, rev = rev, artifact_root = root, shared = true}))) recipes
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
        (Option.app (Cone.write_load_index directory o Descriptor.read_load_index index_key) load_index;
         Cone.resolver_at directory discovery_holdir index_key)
        handle Cone.Invalid detail => raise IncrementalFallback (InvalidCone, detail)
             | Descriptor.Invalid detail => raise IncrementalFallback (InvalidCone, detail)
      val relaxed = List.exists (fn flag => flag = "--allow-cache-timeout-discrepancy") (#flags request)
      val snapshot = HolbuildDescriptorDependencies.restore
        {root = root, tc = tc, discovery_holdir = discovery_holdir, dependencies = dependencies, resolver = resolver,
         allow_timeout_discrepancy = relaxed, check = check}
      val {input_key, deps_key, inputs_key, package, logical, relative_path, source_file,
           source_name, script_dir, inputs, loads, outputs, extra_outputs} = original
      val action : Base.theory_action =
        {input_key = input_key, deps_key = Descriptor.heap_key descriptor (#deps_output_key snapshot),
         inputs_key = inputs_key, package = package, logical = logical, relative_path = relative_path,
         source_file = source_file, source_name = source_name, script_dir = script_dir, inputs = inputs,
         loads = loads, outputs = outputs, extra_outputs = extra_outputs}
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
         source = source, source_hash = source_hash, action = action}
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
      (failed emit (kind failure) detail (case failure of Failure.InputMissing keys => keys | _ => []) NONE;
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
      val {deps_output_key, parents_match} = view_parents tc view
      val warm = case view of SavedCone _ => true | RestoredCone _ => false
      val cache = Base.checkpoint_cache_root ()
      val policy = Proof.without_checkpoints (Descriptor.policy descriptor)
      val module_store = Base.module_store tc
      val _ = Base.read_only_module_store := true
      val _ = Base.report_missing_loads := warm
      val _ = Base.checked_load_wrappers := (if warm then Base.RequireWrappers else Base.DefaultWrappers)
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
      val stage_root = Storage.stage_root_at root (#input_key action)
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
    in
      with_replay_stage root check request resolved {checkout = NONE, matches = fn _ => fn _ => true} (fn staged => fn kept =>
        use tc refusal (fn directory => fn launch =>
          Replay.to_locations check tc staged
            {probe_inputs = Base.probe_attempt_id (), plumbing = [], probe_attempt = "", lease = ""}
            {directory = directory, locations = locations, placeholders = placeholders,
             statement = fn () => HolbuildCallReplay.statement_file NONE directory statement,
             save_points = false, from_start = not warm, kept = fn () => SOME kept}
            (fn {chain, script, setup, points = _, restored = _, deps_heap = _, modules = _} =>
              launch {directory = #stage staged, state = Toolchain.base_state tc, chain = chain,
                      environment = #environment staged, script = script, setup = setup, publish = fn () => []})))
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

  fun execute_theory emit interrupted control (request : request) {key, write_cone, descriptor, discovery_holdir} tc start context options project plan toolchain_key keys =
    let
      val {target, late, tool_cache, edit_base, ...} = request
      fun check () = Control.check control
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
      fun require_cacheable n =
        Option.app (fn reason => raise Options.Error (Base.logical_name n ^ " sets " ^ reason))
          (Base.cache_only_restriction n)
      val _ = require_cacheable node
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
      val _ = Option.app (fn expected =>
        if Descriptor.run_contract (descriptor_policy request expected) = Descriptor.run_contract policy andalso
           #deps_key (Descriptor.action expected) = Proof.dependency_input_context_key toolchain_key plan keys node andalso
           Option.map #key load_index = SOME (Descriptor.load_index_key expected)
        then Descriptor.validate expected tc (Plan.source_hash plan node)
        else raise Options.Error "theory descriptor does not match the full plan") descriptor
      val check_only = Proof.checks_only policy
      val marked = Proof.probe_points_enabled policy
      val forced = Actions.force_node options project node
      val deps = Plan.transitive_project_deps plan node
      val theory_deps = List.filter theory deps
      fun node_keys nodes = Binaryset.addList (Binaryset.empty String.compare, map Plan.key nodes)
      fun late_node name =
        case List.filter (fn dep => Base.logical_name dep = name) theory_deps of
            [dep] => (require_cacheable dep; dep)
          | _ => raise Options.Error ("--late-parent must name a theory dependency of " ^ target ^ ": " ^ name)
      val late_keys = node_keys (map late_node late)
      val _ = if Binaryset.numItems late_keys = length late then () else raise Options.Error "duplicate --late-parent"
      val can_speculate = not (isSome edit_base)
      val pipelined =
        can_speculate andalso Control.present control andalso not forced andalso LocalBuild.pipeline_enabled options andalso
        LocalBuild.pipelinable_machine_theory policy plan node andalso HolbuildToolchain.has_context_tactics tc andalso
        (null late orelse not (isSome (!HolbuildMachineMemory.settings)))
      fun visit (dep, seen) =
        if Binaryset.member (seen, Plan.key dep) then seen
        else List.foldl visit (Binaryset.add (seen, Plan.key dep)) (Base.project_preload_deps plan dep)
      val preloaded = if null late then Binaryset.empty String.compare
                      else List.foldl visit (Binaryset.empty String.compare) (Base.project_preload_deps plan node)
      fun named_late dep = Binaryset.member (late_keys, Plan.key dep)
      (* A finished dependency needs its own parents installed before it can be restored. *)
      val needed_by_finished =
        if null late then Binaryset.empty String.compare
        else List.foldr (fn (dep, needed) =>
                if (theory dep andalso not (named_late dep)) orelse Binaryset.member (needed, Plan.key dep)
                then List.foldl (fn (parent, set) => Binaryset.add (set, Plan.key parent))
                       needed (Base.project_preload_deps plan dep)
                else needed) (Binaryset.empty String.compare) deps
      fun is_late dep = pipelined andalso named_late dep andalso
                         not (Binaryset.member (needed_by_finished, Plan.key dep))
      val has_pending_parents = List.exists is_late theory_deps
      val late_nodes = List.filter (fn dep => is_late dep andalso Binaryset.member (preloaded, Plan.key dep)) theory_deps
      val late_loaded = node_keys late_nodes
      val dat_cache = Storage.new_file_hash_cache ()
      fun lock_theory n = HolbuildFileLock.with_exclusive_path_wait {path = Cache.metadata_path project n ^ ".run.lock"}
      val checkpoint_root = Storage.default_checkpoint_root root
      fun with_checkpoint_root run =
        if session then with_temporary_checkpoints root run else run checkpoint_root
      val restore_metrics = ref []
      fun metric name value = restore_metrics := (name, value) :: !restore_metrics
      fun count name value = metric name (LargeInt.fromInt value)
      val log_dir = Storage.current_log_dir root (Base.package node) target
      val log = Storage.current_build_log log_dir
      val attempt_log = ref NONE
      val observation = ref (ref Cache.unstarted_child)
      fun observe value = observation := value
      val notified = ref false
      val verdict = ref AwaitingVerdict
      val proof_failure = ref NONE
      val locked_started = ref (0 : LargeInt.int)
      val event_lock = Mutex.mutex ()
      fun locked f =
        (Mutex.lock event_lock;
         (f () before Mutex.unlock event_lock) handle e => (Mutex.unlock event_lock; raise e))
      fun send kind fields = locked (fn () => event emit kind fields)
      fun loaded heap_key = locked (fn () =>
        if !notified then () else
          (event emit "deps_loaded" [Status.json_string_field "heap_key" heap_key]; notified := true))
      fun input_key n = Plan.input_key_for keys n
      fun verify_parents cached n path =
        let
          fun matches view {thy, hash} = List.all (fn actual => actual = hash) (Deps.parent_hashes view thy)
          val resident = Actions.dat_parent_hashes_match (Storage.new_file_hash_cache ()) plan n path
        in
          if resident andalso
             (case cached of NONE => true | SOME view => List.all (matches view) (Actions.read_dat_parents path))
          then () else missing (input_key n) ("parent outputs changed for " ^ Base.logical_name n)
        end
      val allow_timeout_discrepancy = #allow_cache_timeout_discrepancy options
      fun materialize n policy =
        Cache.materialize_theory_cache true allow_timeout_discrepancy project plan (input_key n)
          (Proof.tactic_timeout policy) (Proof.trknl_enabled policy) n
      fun restore reuse_installed dep =
        lock_theory dep (fn () =>
          if reuse_installed andalso LocalBuild.node_is_up_to_date options project plan keys toolchain_key dep then ()
          else if isSome (Base.cache_only_restriction dep) then
            missing (input_key dep) ("dependency is not up to date and cannot be restored: " ^ Base.logical_name dep)
          else
            let val dep_policy = Actions.checkpoint_policy_for_node options project dep
            in
              (Base.remove_file (Cache.metadata_path project dep);
               case materialize dep dep_policy of
                  Cache.CacheMiss => missing (input_key dep) ("missing cached dependency " ^ Base.logical_name dep)
                | Cache.CacheRestored {proof_timeout, ...} =>
                    (verify_parents NONE dep (#data_path (Base.theory_outputs dep));
                     Base.with_owned_extra_outputs project plan dep (fn () =>
                       Actions.write_metadata false dep_policy proof_timeout
                         project plan keys (input_key dep) toolchain_key dep)))
              handle Cache.NonportableTheorySml msg => missing (input_key dep) msg
                   | Actions.DatParentHeaderError msg => missing (input_key dep) msg
            end)
      fun await_final dep =
        let
          val key = input_key dep
          fun final (Control.ParentFinal key') = if key' = key then SOME () else NONE
            | final _ = NONE
        in Control.await control final end
      val deps_restored = ref false
      fun restore_deps () =
        if !deps_restored then ()
        else (List.app (fn dep =>
          if is_late dep then ()
          else
            case #kind (Plan.source_of dep) of
                HolbuildSourceIndex.TheoryScript =>
                  if named_late dep then (await_final dep; restore false dep) else restore true dep
              | HolbuildSourceIndex.Sig => lock_theory dep (fn () => Actions.build_sml_like plan dep ".ui")
              | HolbuildSourceIndex.Sml => lock_theory dep (fn () => Actions.build_sml_like plan dep ".uo"))
          deps;
          deps_restored := true;
          check ())
      fun record_locked_verdict () = Actions.record_local_scan_verdict project node (!locked_started)
      fun index_cone () = Option.app (fn directory =>
        let
          val _ = check ()
          val {path, deps_output_key} = Cone.write directory
            {project = project, plan = plan, node = node, tc = tc, toolchain_key = toolchain_key, keys = keys,
             load_index = valOf load_index, policy = Actions.checkpoint_policy_for_node options project}
        in send "cone_index" [Status.json_string_field "path" path,
                              Status.json_string_field "deps_output_key" deps_output_key] end) write_cone
      val proof_source = ref NONE
      fun name_source file deps = if marked then proof_source := SOME {file = file, deps = deps} else ()
      val need_modules = modules_need send log_dir tc
      val {observed_phases, send_verdict, recorded_verdict} = verdict_reporter tc
        {send = send, need_modules = need_modules, observation = observation, metrics = restore_metrics,
         attempt_log = fn () => !attempt_log,
         first_changed = #first_changed request, verdict = verdict, proof_failure = proof_failure,
         proof_source = proof_source}
      fun outputs manifest export_ms =
        let val fields = Base.theory_outputs node
        in
          output_fields start key {sig_path = #sig_path fields, sml_path = #sml_path fields, data_path = #data_path fields}
            (fn path => (verify_parents NONE node path; Actions.read_dat_parents path)) manifest export_ms
        end
      val _ = Cache.publish_builds_remotely := false
      val _ = Base.mark_deps_loaded := true
      val _ = Base.read_only_module_store := true
      val _ = Base.before_fresh_preload := (fn () =>
        need_modules (missing_theory_modules count root tc
          {project = map (fn dep => (Actions.theory_name_from_logical (Base.logical_name dep), Base.load_stem dep))
                         (List.filter (not o is_late) theory_deps),
           loads = List.concat (map (Base.preload_loads root plan) (late_nodes @ [node]))}))
      val _ = use_inputs request
      fun drop_cached text =
        ignore (Cache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.Rejected key text)
      fun drop_rejected text =
        if isSome (LocalBuild.cached_parent_rejection dat_cache plan node key text) then drop_cached text
        else ()
      fun publish cached extra_path generated_metadata =
        let
          val _ = check ()
          val {sig_path, sml_path, data_path, ...} = Base.theory_outputs node
          val dat_parents = Actions.read_dat_parents data_path
          val _ = verify_parents cached node data_path
          val _ = if null late then () else Option.app drop_rejected (HolbuildCache.get_action cache key)
          val extras = map (fn name => (name, extra_path name))
                           (Base.source_extra_output_declarations plan node)
        in
          publish_outputs key policy target (Base.source_file node)
            {sig_path = sig_path, sml_path = sml_path, data_path = data_path} dat_parents extras generated_metadata
        end
      val finish_tools = ref NONE
      fun restored_heap heap = metric "rstdepskb" (Shared.file_kb heap)
      fun prepare_tools () =
        let
          fun prepare dir =
            let val deps_key = Proof.dependency_input_context_key toolchain_key plan keys node
            in prepare_tool_cache send control (Keys.tool_cache_key toolchain_key deps_key (Path.file dir)) dir end
        in if isSome (!finish_tools) then () else finish_tools := Option.map prepare tool_cache end
      fun publish_tools () = (check (); Option.app (fn publish => publish ()) (!finish_tools))
      val parent_index = ref NONE
      fun project_parents () =
        case !parent_index of
            SOME parents => parents
          | NONE =>
              let
                val parents = List.foldl (fn (dep, parents) =>
                  let val name = Actions.theory_name_from_logical (Base.logical_name dep)
                  in Binarymap.insert (parents, name, dep :: getOpt (Binarymap.peek (parents, name), [])) end)
                  (Binarymap.mkDict String.compare) theory_deps
              in parent_index := SOME parents; parents end
      fun parents_match cached recorded =
        let
          val hashes = Storage.new_file_hash_cache ()
          val project_parents = project_parents ()
          fun matches (parent, hash) =
            case Binarymap.peek (project_parents, parent) of
                NONE => Storage.installed_parent_matches (#holdir tc) (parent, hash)
              | SOME deps =>
                  case cached of
                      SOME view => (case Deps.parent_hashes view parent of
                                      [] => false
                                    | actual => List.all (fn value => value = hash) actual)
                    | NONE =>
                        List.all (fn dep => Storage.cached_file_hash hashes (#data_path (Base.theory_outputs dep))
                                             = SOME hash) deps
        in List.all matches recorded end
      (* Preparing the dependencies can write a file that the input key doesn't
         cover, so expanding the extra inputs again could find more of them. *)
      val make_action =
        if HolbuildSourceIndex.takes_generated_inputs () then Actions.theory_action_from_planned_inputs
        else Actions.theory_action
      fun plain edit_base cached replay checkpoint_root =
        let
          val selected_parents = ref NONE
          val verified = ref false
          fun need_dependencies () = raise RestoreDependencies (isSome (!selected_parents))
          fun require_restored () = if !deps_restored then () else need_dependencies ()
          val cached_key = Option.map Deps.output_key cached
          val heap_key =
            case cached_key of
                SOME _ => Proof.dependency_context_key_for_outputs toolchain_key plan keys node cached_key
              | NONE => Proof.dependency_context_key project toolchain_key plan keys node
          val action = make_action root plan keys toolchain_key heap_key node
          val stage = Actions.action_stage root action
          val _ = attempt_log := SOME (Cache.stage_build_output stage)
          val marker = Path.concat (stage, Base.deps_loaded_marker)
          val _ = Base.remove_file marker
          val source = Base.read_text (#source_file action)
          val _ = name_source (HolbuildHash.string_sha256 source) (#deps_key action)
          val _ = prepare_tools ()
          val checkpoints = LocalBuild.action_checkpoints tc policy checkpoint_root action source
          val declaration_ends = map #2 (#spans (#declarations checkpoints))
          val checked = Proof.checked_evidence_enabled policy orelse isSome edit_base
          (* A dependency heap precedes all script effects, including extra outputs. *)
          val shared_preload =
            not (pipelined orelse forced orelse check_only orelse Proof.trace_steps policy orelse
                 Proof.trknl_enabled policy orelse Toolchain.kernel_variant_tracing (#kernel_variant tc) orelse
                 isSome (Base.cache_only_restriction node)) andalso Proof.checkpoint_enabled policy
          val deps_output_key =
            case cached_key of
                SOME _ => cached_key
              | NONE => if checked orelse shared_preload
                        then Proof.deps_output_key project toolchain_key plan node else NONE
          fun input_key heap = HolbuildHash.string_sha256 (heap ^ "\n" ^ Actions.probe_inputs (Cache.script_inputs ()) tc action)
          val worker_key =
            if (shared_preload orelse (session andalso checked)) andalso isSome deps_output_key then
              SOME (session_heap_key policy tc action)
            else NONE
          val checked_key =
            if session then worker_key
            else if checked andalso isSome deps_output_key then
              SOME (input_key (Shared.shared_heap_key tc root action))
            else NONE
          val checkout = checked_checkout session marked root
          val identity = {package = #package action, relative_path = #relative_path action}
          val preload_key = if shared_preload then worker_key else NONE
          val saves = Proof.checkpoint_saves_enabled policy
          fun preload_at directory = Session.preload tc cache directory action
          fun retain_preload () =
            if !Actions.capture_deps_heap <> Actions.NoCapture andalso not (!Actions.discarded_deps_heap)
            then Option.app (Session.retain o preload_at checkpoint_root) preload_key else ()
            handle IO.Io _ => () | OS.SysErr _ => ()
                 | Base.Error msg => Base.warn msg
                 | HolbuildFileLock.Error msg => Base.warn msg
          fun record evidence =
            Option.app (fn deps_key =>
              record_checked send request
                {checkpoint_cache = checkpoint_cache, checkout = checkout, identity = identity,
                 action = action, tc = tc, start = start, carry_previous = not replay, source = source,
                 declaration_ends = declaration_ends, theorem_checkpoints = #theorem_checkpoints checkpoints,
                 heap_key = valOf checked_key, policy = policy,
                 parents_match = fn parents => parents_match (if !deps_restored then NONE else cached) parents,
                 deps_output_key = deps_key} evidence) deps_output_key
          val observer =
            if marked orelse (session andalso Proof.checkpoint_enabled policy andalso saves) then SOME record else NONE
          val export_start = ref NONE
          fun written name = Storage.file_exists (Base.staged_extra_output_path stage name)
          (* A script that exits cleanly without a declared output fails the same way on every retry. *)
          fun script_failure (e as Base.Error msg) =
                (case #outcome (!(!observation)) of
                     SOME {status, ...} =>
                       if OS.Process.isSuccess status andalso
                          not (List.all written (#extra_outputs action))
                       then Failure.ActionFailed (Failure.ScriptFailure, msg) else e
                   | NONE => e)
            | script_failure e = e
          fun prepare_export parents =
            if check_only orelse !deps_restored then ()
            else
              (restore_deps ();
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
            in Deps.refresh view; verified := true end
          fun proved record_verdict ({log, handles, run_id, executions, parents, failure, scan, ...} : Actions.verdict_event) =
            let
              val _ = check ()
              val _ = if !verified orelse (marked andalso not (isSome cached) andalso isSome failure) orelse
                         parents_match NONE parents then ()
                      else missing key ("parent outputs changed for " ^ target)
              val _ = loaded heap_key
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
              send_verdict run_id record_verdict (observed_phases true log) handles
                (String.tokens (fn c => c = #"\n") executions) failed detail scan;
              if isSome failed then () else export_start := SOME (Time.now ())
            end
          fun execute resume =
            let
              fun run directory selected = with_marker marker (fn () => loaded heap_key) (fn marker_check =>
                LocalBuild.run_theory_action_checkpoints
                  {action = action, tc = tc, root = root, checkout = #root project, checkpoint_root = directory,
                   base_context = context, cache_allowed = false, speculative_log = NONE,
                   sources = {original_source = source, script_source = source, completion_checkout = checkout},
                   checkpoints = selected}
                  {check_cancelled = fn () => (marker_check (); check ()), inputs_stand = fn () => true, retrying = require_restored,
                   observe_child = observe, observe_checked = observer,
                   on_verdict = SOME
                     {edit = (session andalso not marked) orelse (marked andalso not (isSome (Proof.scan_failures policy))),
                      report_parents = isSome cached orelse (session andalso not marked) orelse isSome (#first_changed request),
                      time_steps = true, report = SOME proved, scan_report = SOME (send "proof_failure"),
                      proof_failure = SOME (fn row => proof_failure := row),
                      point_ready = SOME (send "point_ready"), scan_log = NONE, replay_until = NONE,
                      validate = Option.map validate cached}}
                  {resume = resume, policy = policy, early_failure = NONE})
              fun restore key directory selected =
                Session.with_restored_preload check (preload_at directory key) context directory action
                  {update_store = saves, rejected = count_rejected_module}
                  (fn {heap, ...} => (restored_heap heap; run directory (selected ())))
              fun try_preload key =
                if saves orelse session then restore key checkpoint_root (fn () => checkpoints)
                else if LocalBuild.has_local_checkpoint checkpoint_root action then NONE
                else with_temporary_checkpoints root (fn temporary =>
                  restore key temporary (fn () => LocalBuild.action_checkpoints tc policy temporary action source))
              fun with_preload () =
                (require_restored ();
                 if replay then run checkpoint_root checkpoints
                 else case Option.mapPartial try_preload preload_key of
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
                  fun run () =
                    (Option.app restored_heap (Actions.resume_deps_heap resume);
                     execute (SOME resume))
                in
                  SavedPoint.with_modules check session_modules (Actions.resume_chain resume) modules run
                  handle SavedPoint.Unavailable _ =>
                    (count_if_module_rejected resume; execute (SOME Actions.ReplayEdit))
                end
          val _ = Actions.capture_deps_heap :=
            (if isSome preload_key andalso Proof.saves_progress policy then Actions.CaptureHeap else Actions.NoCapture)
          fun reset_load_policy () =
            (Base.report_missing_loads := false; Base.checked_load_wrappers := Base.DefaultWrappers)
          val metadata =
            (Base.report_missing_loads := isSome cached;
             Base.checked_load_wrappers :=
               (if isSome cached then Base.RequireWrappers
                else if Proof.checkpoint_enabled policy then Base.InstallWrappers else Base.DefaultWrappers);
             (if replay then execute (SOME Actions.ReplayEdit)
              else case (edit_base, deps_output_key) of
                 (SOME base, SOME deps_key) =>
                   if Proof.checkpoint_enabled policy andalso Actions.checkpoint_source_reusable policy action then
                     Checked.with_slot checkpoint_cache checkout identity (fn slot =>
                       Checked.with_edit_resume slot base
                         {action = action, source = source, first_changed = getOpt (#first_changed request, size source),
                          deps_output_key = deps_key, heap_key = valOf checked_key,
                          declaration_ends = declaration_ends, requested_timeouts = Proof.proof_timeouts policy,
                          theorem_checkpoints = #theorem_checkpoints checkpoints,
                          parents_match = fn parents =>
                            if parents_match cached parents then true
                            else (require_restored (); false)}
                         resume_edit)
                   else execute (SOME Actions.ReplayEdit)
               | (SOME _, NONE) => execute (SOME Actions.ReplayEdit)
               | (NONE, _) => execute (Option.map Actions.ResumeAtOrBefore (#first_changed request)))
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
          val _ = publish_tools ()
          val _ = LocalBuild.finish_theory project plan node action policy metadata
          fun clean_stage () = Base.remove_tree (Storage.stage_root_at root (#input_key action))
          fun publish_stage () =
            if check_only then NONE
            else SOME (publish cached (Base.staged_extra_output_path stage) metadata)
          val published = (publish_stage () before clean_stage ()) handle e => (clean_stage (); raise e)
        in
          Option.map (fn manifest => (manifest, Option.map millis (!export_start))) published
        end
      fun speculative () =
        let
          val heap_key = Proof.dependency_input_context_key toolchain_key plan keys node
          val attempt = HolbuildTempPath.new_token ()
          val home = Path.concat (root, ".holbuild/run-theory/" ^ attempt)
          val ahead_dir = Path.concat (home, "ahead")
          val library_dir = Path.concat (home, "libraries")
          val loaded_dir = Path.concat (home, "loaded")
          val arrivals = ref (Binarymap.mkDict String.compare)
          fun stem_at dir dep = LocalBuild.outline_path root dir (Base.load_stem dep)
          fun is_loaded dep = Binaryset.member (late_loaded, Plan.key dep)
          fun mark_library (dep, (affected, views)) =
            if not (theory dep) andalso
               List.exists (fn parent => Binaryset.member (affected, Plan.key parent))
                 (Base.project_preload_deps plan dep)
            then (Binaryset.add (affected, Plan.key dep),
                  Binarymap.insert (views, Base.load_stem dep, stem_at library_dir dep))
            else (affected, views)
          val library_views = #2 (List.foldl mark_library (late_loaded, Binarymap.mkDict String.compare) deps)
          val ahead_views = List.foldl (fn (dep, views) =>
            Binarymap.insert (views, Base.load_stem dep, stem_at ahead_dir dep)) library_views late_nodes
          fun view stem = Binarymap.peek (ahead_views, stem)
          fun resolve name =
            Option.map (fn (stem, order) => (LocalBuild.view_stem view stem, order)) (Cache.plan_load_stem plan name)
          fun restore_snapshot dep entry_key stem =
            let
              val dep_policy = Actions.checkpoint_policy_for_node options project dep
              val entry = Cache.checked_cache_entry allow_timeout_discrepancy
                {root = cache, input_key = entry_key, subject = Base.logical_name dep,
                 expected_extra_outputs = NONE, requested_timeout = Proof.tactic_timeout dep_policy,
                 require_trace = Proof.trknl_enabled dep_policy}
              val fetch = Cache.install_blob (HolbuildCache.restore_blob cache)
              fun manifests metadata =
                (Base.write_object_manifest (stem ^ ".ui") [stem ^ ".sig"];
                 Base.write_object_manifest (stem ^ ".uo")
                   (Cache.generated_theory_loads resolve metadata @ [stem ^ ".sml"]))
            in
              ignore (Cache.install_cache_entry
                {theory_blob = fetch, sml_text = fn hash => fn dst => (fetch hash dst; Base.read_text dst),
                 object = Base.place_root_object, refresh = fn () => HolbuildCache.touch_action cache entry_key}
                entry_key (Base.logical_name dep) entry
                {outputs = {sig_path = stem ^ ".sig", sml_path = stem ^ ".sml", data_path = stem ^ ".dat"},
                 install_extra = fn _ => (), write_manifests = manifests})
            end
          fun abandon why = raise LocalBuild.AheadAbandoned why
          fun arrive dep =
            let
              val dep_key = input_key dep
              fun select (Control.ParentOutline {input_key, outline_key}) =
                    if input_key = dep_key then SOME (SOME outline_key) else NONE
                | select (Control.ParentFinal key) = if key = dep_key then SOME NONE else NONE
                | select _ = NONE
              fun available parent = not (is_loaded parent) orelse
                isSome (Binarymap.peek (!arrivals, Plan.key parent))
              fun install outline =
                let
                  val _ =
                    if Option.isSome outline andalso outline <> SOME (Modules.outline_action_key dep_key)
                    then raise Options.Error "unexpected parent outline key" else ()
                  val staged = stem_at loaded_dir dep
                  val stem = stem_at ahead_dir dep
                  fun dat_path parent = LocalBuild.view_stem view (Base.load_stem parent) ^ ".dat"
                  val _ =
                    (restore_snapshot dep (getOpt (outline, dep_key)) staged;
                     if Actions.dat_parent_hashes_match_at (Storage.new_file_hash_cache ()) plan dep (staged ^ ".dat") dat_path
                     then () else abandon ("parent outputs changed for " ^ Base.logical_name dep))
                    handle e => abandon ("could not load " ^ Base.logical_name dep ^ ": " ^ Schedule.build_error_message e)
                  fun copy suffix =
                    let val path = stem ^ suffix
                    in Base.copy_binary (staged ^ suffix) path; Base.place_root_object path end
                in
                  List.app copy [".sig", ".sml", ".dat"];
                  arrivals := Binarymap.insert (!arrivals, Plan.key dep, isSome outline);
                  staged
                end
            in
              if List.all available (Actions.project_theory_deps plan dep)
              then Option.map install (Control.take control select) else NONE
            end
          fun settle dep =
            case Binarymap.peek (!arrivals, Plan.key dep) of
                NONE => (await_final dep; restore false dep)
              | SOME false => restore false dep
              | SOME true =>
                  let
                    val _ = await_final dep
                    val reason =
                      (restore false dep; LocalBuild.outline_mismatch root home ahead_dir dep)
                      handle e => (check (); SOME (Schedule.build_error_message e))
                  in
                    Option.app (fn why => abandon ("outline for " ^ Base.logical_name dep ^
                                                   " differs from its final export: " ^ why)) reason
                  end
          fun outline stage =
            let
              val _ = check ()
              val _ = loaded heap_key
              val cached =
                Modules.cache_outline key target policy stage (Path.concat (home, "own-outline"))
                handle e => (Base.warn ("could not publish outline: " ^ General.exnMessage e); NONE)
            in
              Option.app (fn {key, manifest} =>
                send "outline_ready" [Status.json_string_field "outline_key" key,
                    Status.json_string_field "manifest_sha256" (HolbuildHash.string_sha256 manifest)]) cached
            end
            handle e as Wire.EventOutput _ => (HolbuildToolchain.cleanup_active_children (); raise e)
          fun launch action stage log_dir run =
            let
              val _ = attempt_log := SOME (Cache.stage_build_output stage)
              val f = if null late_nodes then run else fn () => (!Base.before_fresh_preload ();
                Schedule.load_ahead_locally {tc = tc, root = root, plan = plan, base_context = context,
                  view = view, dir = ahead_dir, late = late_nodes, stand_in = stem_at ahead_dir,
                  arrived = arrive, check = check, observe_child = observe} action stage log_dir run)
            in with_marker (Path.concat (stage, Base.deps_loaded_marker)) (fn () => loaded heap_key) (fn _ => f ()) end
          fun run () =
            let
              val _ = List.app (fn dep =>
                if not (theory dep) andalso isSome (Binarymap.peek (library_views, Base.load_stem dep))
                then LocalBuild.build_outline project plan view library_dir dep else ()) deps
              val _ = prepare_tools ()
              val result =
                Schedule.build_speculative {check = check, observe_child = observe, current_log_dir = SOME log_dir,
                                            make_action = make_action}
                  options tc project context plan keys toolchain_key home view attempt outline (SOME launch) node
                handle e as Wire.EventOutput _ => raise e
                     | e => (check ();
                             if List.exists #2 (Binarymap.listItems (!arrivals))
                             then abandon ("built on an unconfirmed outline: " ^ Schedule.build_error_message e)
                             else raise e)
              fun finish () =
                let
                  val {stage, generated_metadata, log_dir, ...} = result
                  val _ = List.app settle (List.filter is_late theory_deps)
                  val _ = check ()
                  val dat = Storage.staged_theory_file stage target ".dat"
                  val _ = if Actions.dat_parent_hashes_match (Storage.new_file_hash_cache ()) plan node dat then ()
                          else abandon "staged theory no longer matches its final parents"
                  val attempt_log = Cache.stage_build_output stage
                  val phases = observed_phases false attempt_log
                  val hol_export = getOpt (Option.map #2 (List.find (fn (name, _) => name = "holexport") phases), 0)
                  val _ = if has_pending_parents then index_cone () else ()
                  val (run_id, rows) = getOpt (Base.proof_execution_run (Base.read_text attempt_log), ("", []))
                  val _ = send_verdict run_id record_locked_verdict phases [] rows NONE "" NONE
                  val export_started = Time.now ()
                  val {sig_path, sml_path, data_path, ...} = Base.theory_outputs node
                  val _ = Actions.install_theory_stage check false policy
                    {stage = stage, logical = target, source_file = Base.source_file node, input_key = key,
                     outputs = {sig_path = sig_path, sml_path = sml_path, data_path = data_path},
                     staged_extra_outputs = [], generated_metadata = generated_metadata, log_dir = log_dir}
                  val _ = publish_tools ()
                in
                  Cache.write_local_theory_manifests plan node generated_metadata;
                  SOME (publish NONE (Base.staged_extra_output_path stage) generated_metadata,
                        SOME (hol_export + millis export_started))
                end
              fun clean_stage () = Base.remove_tree (#stage_root result)
            in
              (finish () before clean_stage ()) handle e => (clean_stage (); raise e)
            end
        in
          (run () before Base.remove_tree home) handle e => (Base.remove_tree home; raise e)
        end
      fun build edit_base =
        let
          fun requires_dependency_files () =
            let
              val packages = Plan.analysis_packages (Plan.analysis_state plan)
            in
              case List.find (fn pkg => HolbuildProject.package_name pkg = Base.package node) packages of
                  SOME pkg => HolbuildProject.package_install_dependencies_first pkg
                | NONE => true
            end
          val cached =
            if isSome edit_base andalso not (null deps) andalso null late andalso not forced andalso
               not (isSome (Proof.scan_failures policy)) andalso
               Proof.checkpoint_enabled policy andalso not (requires_dependency_files ())
            then Deps.resolve {cache = cache, project = project, plan = plan, toolchain_key = toolchain_key,
                               deps = deps, input_key = input_key,
                               policy = Actions.checkpoint_policy_for_node options project,
                               allow_timeout_discrepancy = allow_timeout_discrepancy}
            else NONE
          val _ = if isSome cached andalso not (isSome write_cone) then check () else restore_deps ()
          val _ = if has_pending_parents then () else index_cone ()
          fun plain_build cached = with_checkpoint_root (plain edit_base cached false)
          fun retry rejected =
            (observe (ref Cache.unstarted_child); check (); restore_deps ();
             if rejected then with_temporary_checkpoints root (plain edit_base NONE true)
             else plain_build NONE)
          val _ = check ()
          val _ = if check_only then ()
                  else Base.claim_extra_outputs project plan node (Base.source_extra_output_paths plan node)
          val _ = if check_only then () else Base.remove_file (Cache.metadata_path project node)
          (* An entry that names a fixed .dat path or whose parents differ or cannot be
             read fails every retry; drop it and rebuild, as the local build does. *)
          val restored =
            case if check_only orelse isSome edit_base orelse not (null late) then NONE else HolbuildCache.get_action cache key of
                NONE => Cache.CacheMiss
              | SOME existing =>
                  if forced then (drop_rejected existing; Cache.CacheMiss)
                  else
                    (case materialize node policy of
                         hit as Cache.CacheRestored {manifest_text, ...} =>
                           if isSome (LocalBuild.parent_rejection dat_cache plan node (#data_path (Base.theory_outputs node)))
                           then (drop_cached manifest_text; Cache.CacheMiss)
                           else hit
                       | Cache.CacheMiss => (drop_rejected existing; Cache.CacheMiss))
                    handle Cache.NonportableTheorySml _ => (drop_cached existing; Cache.CacheMiss)
          fun build () =
            if pipelined then
              let
                val started = Time.now ()
                val admission_before = !Cache.hol_children_admission_ms
                fun fallback e =
                  (check ();
                   if !verdict <> AwaitingVerdict then raise e
                   else if has_pending_parents then
                     raise LocalBuild.AheadAbandoned ("speculative run failed: " ^ Schedule.build_error_message e)
                   else
                     (restore_metrics := Diagnostics.fallback_phases started
                        (!Cache.hol_children_admission_ms - admission_before)
                        (HolbuildStatus.failure_kind (Schedule.build_failure e)) @ !restore_metrics;
                      plain_build NONE))
              in speculative () handle e as Base.Error _ => fallback e
                                     | e as Base.BuildFailure _ => fallback e end
            else (plain_build cached handle RestoreDependencies rejected => retry rejected)
          val (built_timeout, published) =
            case restored of
                Cache.CacheMiss => (Proof.tactic_timeout policy, build ())
              | Cache.CacheRestored {proof_timeout, manifest_text} =>
                  (name_source (Plan.source_hash plan node)
                     (Proof.dependency_context_key project toolchain_key plan keys node);
                   loaded (Proof.dependency_input_context_key toolchain_key plan keys node);
                   (proof_timeout, SOME (manifest_text, NONE)))
          val outputs = Option.map (fn (manifest, export_ms) => outputs manifest export_ms) published
          val _ = if isSome published then () else check ()
          val _ =
            if check_only then ()
            else Base.with_owned_extra_outputs project plan node (fn () =>
              Actions.write_metadata false policy built_timeout project plan keys key toolchain_key node)
          val _ = if !verdict <> AwaitingVerdict then () else recorded_verdict record_locked_verdict NONE "" NONE
          val _ = Option.app (send "outputs") outputs
        in
          0
        end
      fun classify e =
        case e of
            Failure.ActionFailed failure => failure
          | Actions.ScriptFailure detail => (Failure.ScriptFailure, detail)
          | Options.Error msg => (Failure.SpecRejected, msg)
          | Control.Rejected msg => (Failure.SpecRejected, msg)
          | _ =>
              let
                val {started, outcome, ...} = !(!observation)
                val detail = Schedule.build_error_message e
              in
                if isSome started then
                  let
                    val (failure, detail) =
                      if isSome (#scan (Schedule.build_error_debug_artifacts e))
                      then (Failure.ProofFailure, detail)
                      else Diagnostics.classify_run_failure (Option.map #status outcome) root log [] detail
                  in
                    if !verdict = PassingVerdict andalso failure = Failure.ProofFailure then (Failure.PublishFailure, detail)
                    else (failure, detail)
                  end
                else Diagnostics.classify_run_failure_with_logs (false, NONE) root [] [] detail
              end
      fun report_failure (e as Wire.EventOutput _) = raise e
        | report_failure e =
        if !interrupted then 3
        else case (check (); e) handle stopped => stopped of
            Control.Cancelled => (send "abandoned" [Status.json_string_field "why" "cancelled"]; 3)
          | Control.Closed => (send "abandoned" [Status.json_string_field "why" "control fd closed"]; 3)
          | LocalBuild.AheadAbandoned why => (send "abandoned" [Status.json_string_field "why" why]; 3)
          | e =>
          let val (classified, detail) = classify e
              val failure = case !verdict of FailingVerdict cause => cause | _ => classified
              val code = Failure.failure_exit_code failure
              val missing = case failure of Failure.InputMissing keys => keys | _ => []
          in
            if !verdict = AwaitingVerdict andalso (code = 1 orelse code = 2) then
              recorded_verdict record_locked_verdict (SOME failure) detail (#scan (Schedule.build_error_debug_artifacts e))
            else ();
            failed emit (kind failure) detail missing (!Diagnostics.memory_cause);
            code
          end
    in
      lock_theory node (fn () =>
        (locked_started := Time.toMicroseconds (Time.now ());
         check ();
         build edit_base)
        handle e => report_failure e)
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
      (HolbuildCallWorker.run_replay {fallback = warm} (execute_call warm holdir maxheap request))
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
                       execute_theory emit interrupted control request
                         {key = key, write_cone = write_cone, descriptor = descriptor, discovery_holdir = holdir}
                         runtime_tc start context options project plan toolchain_key keys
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
                                                   timings_field (restore_counts ())]; 3)
            | Control.Closed => (event emit "abandoned" [Status.json_string_field "why" "control fd closed"]; 3)
            | Control.Cancelled => (event emit "abandoned" [Status.json_string_field "why" "cancelled"]; 3)
            | Control.Rejected msg => report emit "rejected" msg 4
            | Options.Error msg => report emit "rejected" msg 4
            | Descriptor.Invalid msg => report emit "rejected" msg 4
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

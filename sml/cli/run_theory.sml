structure HolbuildCliRunTheory : sig
  val reject : string -> 'a
  val run : string option -> int option -> int option -> string list -> unit
end =
struct
local
  structure Options = HolbuildCliOptions
  structure Wire = HolbuildMachineOutput
  structure Status = HolbuildStatus
  structure Plan = HolbuildBuildPlan
  structure Base = HolbuildBuildExecBase
  structure Proof = HolbuildBuildExecProofSetup
  structure Actions = HolbuildBuildExecTheoryActions
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure Cache = HolbuildBuildExecTheoryCache
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure Schedule = HolbuildBuildExecScheduling
  structure Modules = HolbuildBuildExecWorkerModules
  structure Failure = HolbuildBuildExecWorkerInputs
  structure Diagnostics = HolbuildBuildExecWorkerDiagnostics
  structure Keys = HolbuildActionAuxKeys
  structure Path = OS.Path

  type request = {target : string, key : string, tool_cache : string option, scratch : string list,
                  checkpoint_target : bool, flags : string list}

  exception Cancelled

  fun fd name text =
    case (Int.fromString text handle Overflow => NONE) of
        SOME n => if HolbuildVersion.all_digits text andalso n <= 2147483647 then n
                  else raise Options.Error ("invalid " ^ name)
      | NONE => raise Options.Error ("invalid " ^ name)

  fun required name value =
    case value of SOME text => text | NONE => raise Options.Error ("run-theory requires " ^ name)

  fun parse args : request =
    let
      val target = ref NONE
      val key = ref NONE
      val tool_cache = ref NONE
      val scratch = ref []
      val checkpoint_target = ref false
      fun path name set = Options.read_operand (name ^ " requires a value") (fn text => set text)
      val (flags, args) = HolbuildCliMachinePlan.build_flags args
      fun option flags (name, value, raw) =
        case (name, value) of
            ("--target", _) => path name (fn text => (target := SOME text; flags))
          | ("--input-key", _) => path name (fn text => (key := SOME text; flags))
          | ("--tool-cache-dir", _) => path name (fn text => (tool_cache := SOME text; flags))
          | ("--scratch-input", _) => path name (fn text => (scratch := text :: !scratch; flags))
          | ("--checkpoint-target", NONE) => (checkpoint_target := true; Options.Consume flags)
          | ("--force", SOME "theory") => Options.Consume (raw :: flags)
          | ("--allow-cache-timeout-discrepancy", NONE) => Options.Consume (raw :: flags)
          | _ => raise Options.Error ("unknown run-theory option: " ^ raw)
      val (flags, _) = Options.split_options option flags args
      val _ =
        if !checkpoint_target andalso List.exists (fn flag =>
          flag = "--check-only" orelse flag = "--skip-checkpoints" orelse flag = "--no-checkpoint-saves") flags
        then raise Options.Error "--checkpoint-target requires checkpoint saves for a build"
        else ()
      val key = required "--input-key" (!key)
      val _ = if HolbuildHash.valid_sha256 key then () else raise Options.Error "invalid --input-key"
      fun absolute path = Path.mkAbsolute {path = path, relativeTo = OS.FileSys.getDir ()}
      fun scratch_path path =
        let val path = OS.FileSys.fullPath path
        in
          if HolbuildCache.is_regular_entry path andalso not (String.isSubstring ":" path) then path
          else raise Options.Error ("invalid --scratch-input " ^ HolbuildHash.quote path)
        end
      val scratch = map scratch_path (rev (!scratch))
    in
      {target = required "--target" (!target), key = key, tool_cache = Option.map absolute (!tool_cache), scratch = scratch,
       checkpoint_target = !checkpoint_target orelse List.exists (fn flag => flag = "--probes-may-follow") flags,
       flags = flags}
    end

  fun event emit kind fields = emit (Wire.object (Status.json_string_field "type" kind :: fields))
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
      | _ => "infra"

  fun diagnostics policy log =
    if not (Proof.probe_points_enabled policy) then ([], NONE)
    else
      let
        val text = Base.read_text log handle IO.Io _ => ""
        fun sum (line, total) =
          case String.fields (fn c => c = #"\t") line of
              ["holbuild proof-execution", _, _, start, finish, excluded, state] =>
                if state = "finished" orelse state = "reported-failure" then
                  (case (LargeInt.fromString start, LargeInt.fromString finish, LargeInt.fromString excluded) of
                       (SOME start, SOME finish, SOME excluded) =>
                         SOME (getOpt (total, 0) + LargeInt.max (0, finish - start - excluded))
                     | _ => total)
                else total
            | _ => total
      in
        (getOpt (Base.probe_handle_block text, []),
         List.foldl sum NONE (getOpt (Base.proof_execution_rows text, [])))
      end

  fun execute emit check token (request : request) tc start context options project plan exact_key keys =
    let
      val {target, key, tool_cache, scratch, ...} = request
      val root = Base.project_artifact_root project
      val cache = HolbuildCache.cache_root ()
      val toolchain_key = HolbuildRemoteBuild.action_toolchain_key tc exact_key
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
      val policy = Actions.checkpoint_policy_for_node options project node
      val check_only = Proof.checks_only policy
      val forced = Actions.force_node options project node
      val theory_deps = List.filter theory (Plan.transitive_project_deps plan node)
      val dat_cache = Storage.new_file_hash_cache ()
      fun lock_theory n f =
        HolbuildFileLock.with_lock_wait (fn () =>
          HolbuildFileLock.try_acquire_path {path = Cache.metadata_path project n ^ ".run.lock", obsolete_kind = NONE})
          check (fn _ => f ())
      val checkpoint_root = Storage.default_checkpoint_root root
      val log_dir = Storage.current_log_dir root (Base.package node) target
      val log = Storage.current_build_log log_dir
      val observation = ref (ref Cache.unstarted_child)
      fun observe value = observation := value
      val notified = ref false
      val send = event emit
      fun loaded heap_key =
        if !notified then () else
          (notified := true; send "deps_loaded" [Status.json_string_field "heap_key" heap_key])
      fun input_key n = Plan.input_key_for keys n
      fun verify_parents n path =
        if Actions.dat_parent_hashes_match (Storage.new_file_hash_cache ()) plan n path then ()
        else missing (input_key n) ("parent outputs changed for " ^ Base.logical_name n)
      val allow_timeout_discrepancy = #allow_cache_timeout_discrepancy options
      fun materialize n policy =
        Cache.materialize_theory_cache check true allow_timeout_discrepancy project plan (input_key n)
          (Proof.tactic_timeout policy) (Proof.trknl_enabled policy) n
      fun restore dep =
        lock_theory dep (fn () =>
          if LocalBuild.node_is_up_to_date options project plan keys toolchain_key dep then ()
          else if isSome (Base.cache_only_restriction dep) then
            missing (input_key dep) ("dependency is not up to date and cannot be restored: " ^ Base.logical_name dep)
          else
            let val dep_policy = Actions.checkpoint_policy_for_node options project dep
            in
              (case materialize dep dep_policy of
                  Cache.CacheMiss => missing (input_key dep) ("missing cached dependency " ^ Base.logical_name dep)
                | Cache.CacheRestored {proof_timeout, ...} =>
                    (verify_parents dep (#data_path (Base.theory_outputs dep));
                     Actions.write_metadata false dep_policy proof_timeout
                       project plan keys (input_key dep) toolchain_key dep))
              handle Cache.NonportableTheorySml msg => missing (input_key dep) msg
                   | Actions.DatParentHeaderError msg => missing (input_key dep) msg
            end)
      fun restore_deps () =
        List.app (fn dep =>
          if Plan.key node = Plan.key dep then ()
          else
            (check ();
             case #kind (Plan.source_of dep) of
                 HolbuildSourceIndex.TheoryScript => restore dep
               | HolbuildSourceIndex.Sig => lock_theory dep (fn () => Actions.build_sml_like plan dep ".ui")
               | HolbuildSourceIndex.Sml => lock_theory dep (fn () => Actions.build_sml_like plan dep ".uo")))
          (Plan.selected_nodes plan)
      fun observed_phases () =
        let val {started, outcome} = !(!observation)
        in
          if isSome started then Diagnostics.merge_phases (Diagnostics.hol_log_phases false log started (Option.map #ended outcome))
          else []
        end
      fun send_verdict phases failed detail =
        let
          val {started, ...} = !(!observation)
          fun resume [] = NONE
            | resume (("resdepsn", _) :: _) = SOME "deps"
            | resume (("resfpn", _) :: _) = SOME "failed_prefix"
            | resume (("resctxn", _) :: _) = SOME "context"
            | resume (_ :: rest) = resume rest
          fun phase name = Option.map #2 (List.find (fn (n, _) => n = name) phases)
          val (handles, proof_us) = if isSome started then diagnostics policy log else ([], NONE)
          val resumed = Option.mapPartial (fn _ => resume (!Actions.resume_steps)) started
        in
          send "verdict"
            [Status.json_bool_field "ok" (not (isSome failed)),
             Wire.field "failure" (Wire.nullable Wire.string (Option.map kind failed)),
             Status.json_string_field "detail" detail,
             Wire.field "probe_points" (Wire.array (map Wire.string handles)),
             Wire.field "proof_exec_us" (Wire.nullable LargeInt.toString proof_us),
             Wire.field "hol_start_ms" (Wire.nullable LargeInt.toString started),
             Wire.field "replay_ms" (Wire.nullable LargeInt.toString (phase "holreplay")),
             Wire.field "required_steps_ms" (Wire.nullable LargeInt.toString (phase "holtactics")),
             Wire.field "resume_kind" (Wire.nullable Wire.string resumed)]
        end
      fun output_fields manifest export_ms =
        let
          val binding = Cache.cutoff_binding manifest
          val {sig_hash, sml_hash, ...} = Cache.cache_manifest_blobs_from_lines key (Cache.cache_manifest_lines manifest)
          val {sml_path, data_path, ...} = Base.theory_outputs node
          val _ = verify_parents node data_path
          (* The installed outputs give the fields; a missing or different sidecar is rewritten. *)
          val suffix = Cache.render_cutoff_fields
            {dat_digest = Storage.written_dat_hash data_path (Base.read_text sml_path),
             sig_sha256 = sig_hash, sml_sha256 = sml_hash, dat_parents = Actions.read_dat_parents data_path}
          val _ =
            if Cache.cutoff_fields cache key (fn () => binding) = SOME suffix then ()
            else HolbuildCache.with_action_publish_lock_wait cache key (fn () =>
              if HolbuildCache.get_action cache key = SOME manifest
              then Cache.write_cutoff_fields cache key binding suffix else ())
          val peak = Option.getOpt (Diagnostics.children_peak_rss_mb (), 0)
        in
            [Status.json_string_field "input_key" key,
             Status.json_string_field "manifest_sha256" (HolbuildHash.string_sha256 manifest),
             Wire.field "wall_ms" (LargeInt.toString (millis start)),
             Status.json_int_field "peak_rss_mb" peak,
             Wire.field "export_ms" (Wire.nullable LargeInt.toString export_ms),
             Wire.field "cutoff" (binding ^ String.translate (fn #"\n" => "" | c => String.str c) suffix)]
        end
      val _ = Cache.publish_builds_remotely := false
      val _ = Base.mark_deps_loaded := true
      val _ = Base.children_read_modules := true
      val _ = Cache.scratch_input_paths := scratch
      val _ = Cache.tool_cache_dir := tool_cache
      fun publish stage generated_metadata =
        let
          val export_started = Time.now ()
          val {sig_path, sml_path, data_path, ...} = Base.theory_outputs node
          val dat_parents = Actions.read_dat_parents data_path
          val _ = verify_parents node data_path
          val _ = check ()
          val extras = map (fn name => (name, Base.staged_extra_output_path stage name))
                           (Base.source_extra_output_declarations plan node)
          val published =
            Cache.publish_theory_cache (Cache.cache_warning_subject target (Base.source_file node)) key
              (Proof.tactic_timeout policy) sig_path {path = sml_path, text = Base.read_text sml_path}
              {path = data_path, parents = dat_parents}
              (if Proof.trknl_enabled policy then SOME (Base.drop_suffix ".dat" data_path ^ ".tr.gz") else NONE)
              extras generated_metadata
        in
          case published of
              SOME manifest => (manifest, SOME (millis export_started))
            | NONE => publication "cache publication did not retain this theory's outputs"
        end
      fun aux action_deps loads =
        let
          fun module_need (name, key) =
            send "module_need" [Status.json_string_field "key" key, Status.json_string_field "name" name]
          fun module_written (key, path) =
            send "module_written" [Status.json_string_field "key" key, Status.json_string_field "path" path]
          fun dep n = {target = Base.package n ^ ":" ^ Base.logical_name n, stem = Base.load_stem n, key = input_key n}
          val modules = if check_only then fn () => ()
                        else Modules.local_module_store token root tc {deps = map dep action_deps, loads = loads}
                               {need = module_need, written = module_written}
          fun tool_dir dir =
            let
              val deps_key = Proof.dependency_input_context_key toolchain_key plan keys node
              val tool_key = Keys.tool_cache_key toolchain_key deps_key (Path.file dir)
              val _ = Base.ensure_dir dir
              val _ = send "tool_cache_need" [Status.json_string_field "key" tool_key]
            in
              fn () => send "tool_cache_written"
                [Status.json_string_field "key" tool_key,
                 Wire.field "files" (Wire.array (map Wire.string
                   (List.filter (fn name => HolbuildCache.is_regular_entry (Path.concat (dir, name)))
                     (Modules.tool_cache_listing dir))))]
            end
          val tools = Option.map tool_dir tool_cache
        in fn () => (check (); Option.app (fn publish => publish ()) tools; check (); modules ()) end
      fun plain () =
        let
          val heap_key = Proof.dependency_context_key project toolchain_key plan keys node
          val action = Actions.theory_action root plan keys toolchain_key heap_key node
          val stage = Actions.action_stage root action
          val marker = Path.concat (stage, Base.deps_loaded_marker)
          val _ = Base.remove_file marker
          val source = Base.read_text (#source_file action)
          val finish_aux = aux theory_deps (#loads action)
          val checkpoints = LocalBuild.action_checkpoints tc policy checkpoint_root action source
          fun written name =
            Posix.FileSys.ST.isReg (Posix.FileSys.stat (Base.staged_extra_output_path stage name))
            handle OS.SysErr _ => false
          (* A script that exits cleanly without a declared output fails the same way on every retry. *)
          fun script_failure (e as Base.Error msg) =
                (case #outcome (!(!observation)) of
                     SOME {status, ...} =>
                       if OS.Process.isSuccess status andalso
                          not (List.all written (Base.source_extra_output_declarations plan node))
                       then Failure.ActionFailed (Failure.ScriptFailure, msg) else e
                   | NONE => e)
            | script_failure e = e
          (* The checks after the child exits send deps_loaded before its outputs install. *)
          fun ran () = (check (); if Storage.file_exists marker then loaded heap_key else ())
          val metadata =
            LocalBuild.run_theory_action_checkpoints ran token (fn () => ()) observe NONE NONE NONE false policy
              tc root checkpoint_root context action {original_source = source, script_source = source} checkpoints
            handle e => (ran (); raise script_failure e)
          val _ = if Proof.checkpoint_saves_enabled policy
                  then Proof.remove_failed_prefix_checkpoints (#theorem_checkpoints checkpoints) else ()
          val _ = check ()
          val published = if check_only then NONE else SOME (publish stage metadata)
          val _ = LocalBuild.finish_theory check project plan node action policy metadata
        in
          finish_aux (); published
        end
      fun success () =
        let
          val _ = restore_deps ()
          val _ = check ()
          val _ = if check_only then ()
                  else Base.claim_extra_outputs check project plan node (Base.source_extra_output_paths plan node)
          val _ = check ()
          val _ = if check_only then () else Base.remove_file (Cache.metadata_path project node)
          (* An entry that names a fixed .dat path or whose parents differ or cannot be
             read fails every retry; drop it and rebuild, as the local build does. *)
          fun drop text =
            (ignore (Cache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.Rejected key text); Cache.CacheMiss)
          val restored =
            case HolbuildCache.get_action cache key of
                NONE => Cache.CacheMiss
              | SOME existing =>
                  if forced orelse check_only then Cache.CacheMiss
                  else
                    (case materialize node policy of
                         hit as Cache.CacheRestored {manifest_text, ...} =>
                           if (Actions.dat_parent_hashes_match dat_cache plan node (#data_path (Base.theory_outputs node))
                               handle Actions.DatParentHeaderError _ => false)
                           then hit
                           else drop manifest_text
                       | Cache.CacheMiss => Cache.CacheMiss)
                    handle Cache.NonportableTheorySml _ => drop existing
          val (built_timeout, published) =
            case restored of
                Cache.CacheMiss => (Proof.tactic_timeout policy, plain ())
              | Cache.CacheRestored {proof_timeout, manifest_text} =>
                  (loaded (Proof.dependency_input_context_key toolchain_key plan keys node);
                   (proof_timeout, SOME (manifest_text, NONE)))
          val phases = observed_phases ()
          fun fields (manifest, export_ms) =
            let val hol_export = getOpt (Option.map #2 (List.find (fn (name, _) => name = "holexport") phases), 0)
            in output_fields manifest (Option.map (fn ms => LargeInt.min (4294967295, ms + hol_export)) export_ms) end
          val outputs = Option.map fields published
          val _ = check ()
          val _ =
            if check_only then ()
            else Actions.write_metadata false policy built_timeout project plan keys key toolchain_key node
          val _ = send_verdict phases NONE ""
          val _ = Option.app (send "outputs") outputs
        in
          0
        end
      fun classify e =
        case e of
            Failure.ActionFailed failure => failure
          | Options.Error msg => (Failure.SpecRejected, msg)
          | _ =>
              let
                val {started, outcome} = !(!observation)
                val detail = Schedule.build_error_message e
              in
                if isSome started then Diagnostics.classify_run_failure (Option.map #status outcome) root log [] detail
                else Diagnostics.classify_run_failure_with_logs (false, NONE) root [] [] detail
              end
      fun report_failure (e as Wire.EventOutput _) = raise e
        | report_failure e =
        case (check (); e) handle stopped => stopped of
            Cancelled => (send "abandoned" [Status.json_string_field "why" "cancelled"]; 3)
          | _ =>
              let val (failure, detail) = classify e
                  val code = Failure.failure_exit_code failure
                  val missing = case failure of Failure.InputMissing keys => keys | _ => []
              in
                if code = 1 orelse code = 2 then send_verdict (observed_phases ()) (SOME failure) detail else ();
                send "failed"
                  [Status.json_string_field "kind" (kind failure),
                   Status.json_string_field "detail" detail,
                   Wire.field "missing" (Wire.array (map Wire.string missing)),
                   Wire.field "memory_cause" (Wire.nullable Wire.string (!Diagnostics.memory_cause))];
                code
              end
    in
      lock_theory node (fn () => success () handle e => report_failure e)
    end
in

fun reject msg =
  (Status.message_stderr ("holbuild: " ^ msg ^ "\n");
   HolbuildCommandSummary.exit_code := 4;
   OS.Process.exit (RunCall.unsafeCast (4 : int)))

fun run holdir maxheap jobs args =
  let
    val (event_fd, args) =
      Options.split_value "--event-fd" "--event-fd requires N" (SOME o fd "--event-fd") NONE args
    val event_fd = case event_fd of SOME n => n | NONE => raise Options.Error "run-theory requires --event-fd"
    val _ =
      ((if event_fd = 2 orelse #2 (Posix.IO.getfl (Posix.FileSys.wordToFD (SysWord.fromInt event_fd))) = Posix.FileSys.O_RDONLY
        then raise Options.Error "--event-fd must be writable and distinct from stderr" else ())
       handle OS.SysErr _ => raise Options.Error "--event-fd is not open")
    fun report emit classification detail code =
      (event emit "failed" [Status.json_string_field "kind" classification, Status.json_string_field "detail" detail,
                            Wire.field "missing" "[]", Wire.field "memory_cause" "null"];
       code)
    val cancelled = ref false
    fun check () = if !cancelled then raise Cancelled else ()
    (* SIGTERM or SIGINT cancels the run: running children are stopped and
       no new one starts. *)
    fun cancel _ = (cancelled := true; HolbuildToolchain.cleanup_active_children ())
    val code = (Wire.with_events event_fd (fn emit =>
      HolbuildProcessGroup.with_cancellation_token (fn token =>
      (let
         val _ = Signal.signal (Posix.Signal.term, Signal.SIG_HANDLE cancel)
         val _ = Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE cancel)
         val start = Time.now ()
         val request = parse args
         val holdir = case holdir of SOME _ => holdir | NONE => raise Options.Error "run-theory requires --holdir"
         val tc = HolbuildCliMachinePlan.toolchain check holdir maxheap jobs (#flags request)
         val context = Cache.toolchain_base_context tc
         val parsed = HolbuildCliBuildOptions.split_flags (#flags request @ [#target request])
         val result = ref 3
         fun execute_plan project options plan key keys =
           result := execute emit check (SOME token) request tc start context options project plan key keys
       in
         HolbuildCliBuild.prebuild
           (HolbuildCliBuild.UsePlan {check = check, run = execute_plan,
             checkpoint_targets = fn targets => if #checkpoint_target request then targets else []}) tc jobs parsed;
         !result
       end
       handle e as Wire.EventOutput _ => raise e
            | e =>
                case (check (); e) handle stopped => stopped of
                    Cancelled => (event emit "abandoned" [Status.json_string_field "why" "cancelled"]; 3)
                  | Options.Error msg => report emit "rejected" msg 4
                  | Plan.UnknownTarget unknown => report emit "rejected" (Plan.unknown_target_message unknown) 4
                  | e => report emit "infra" (Schedule.build_error_message e) 3)))
      handle Wire.EventOutput e =>
        (Status.message_stderr ("holbuild: event stream: " ^ General.exnMessage e ^ "\n"); 3))
  in
    HolbuildCommandSummary.exit_code := code;
    OS.Process.exit (RunCall.unsafeCast code)
  end
  handle Options.Error msg => reject msg

end
end

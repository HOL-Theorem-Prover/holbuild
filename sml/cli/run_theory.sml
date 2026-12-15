structure HolbuildCliRunTheory : sig
  val reject : string -> 'a
  val run : string option -> int option -> int option -> string list -> unit
end =
struct
local
  structure Options = HolbuildCliOptions
  structure Control = HolbuildTheoryControl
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
  structure KV = HolbuildKVCodec

  type request = {target : string, key : string, control_fd : int option, late : string list,
                  tool_cache : string option, scratch : string list, checkpoint_target : bool, flags : string list}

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
      val control_fd = ref NONE
      val late = ref []
      val tool_cache = ref NONE
      val scratch = ref []
      val checkpoint_target = ref false
      fun path name set = Options.read_operand (name ^ " requires a value") (fn text => set text)
      val (flags, args) = HolbuildCliMachinePlan.build_flags args
      fun option flags (name, value, raw) =
        case (name, value) of
            ("--target", _) => path name (fn text => (target := SOME text; flags))
          | ("--input-key", _) => path name (fn text => (key := SOME text; flags))
          | ("--control-fd", _) => path name (fn text => (control_fd := SOME (fd name text); flags))
          | ("--late-parent", _) => path name (fn text => (late := text :: !late; flags))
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
      {target = required "--target" (!target), key = key, control_fd = !control_fd,
       late = rev (!late), tool_cache = Option.map absolute (!tool_cache), scratch = scratch,
       checkpoint_target = !checkpoint_target orelse List.exists (fn flag => flag = "--probes-may-follow") flags,
       flags = flags}
    end

  fun event emit kind fields = emit (Wire.object (Status.json_string_field "type" kind :: fields))
  fun millis start = Time.toMilliseconds (Time.- (Time.now (), start))
  fun missing key detail = raise Failure.ActionFailed (Failure.InputMissing ["theory " ^ key], detail)
  fun publication detail = raise Failure.ActionFailed (Failure.PublishFailure, detail)
  fun abandoned why = raise LocalBuild.AheadAbandoned why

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

  fun compare_export (old, final) =
    let
      fun files stem =
        {sig_path = stem ^ ".sig", sml_path = stem ^ ".sml", data_path = stem ^ ".dat",
         uo_lines = fn () => map (Base.replace_all stem final) (KV.lines (Base.read_text (stem ^ ".uo")))}
    in
      LocalBuild.export_mismatch (files final) (files old)
    end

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

  fun execute emit control token (request : request) tc start context options project plan exact_key keys =
    let
      val {target, key, late, tool_cache, scratch, ...} = request
      val root = Base.project_artifact_root project
      val cache = HolbuildCache.cache_root ()
      val toolchain_key = HolbuildRemoteBuild.action_toolchain_key tc exact_key
      fun check () = Control.check control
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
      val deps = Plan.transitive_project_deps plan node
      val theory_deps = List.filter theory deps
      (* HOL loads a late parent's stand-in only when the theory loads the parent,
         directly or through what it loads; an ordering dependency is never loaded. *)
      fun preloaded () =
        let
          fun visit (dep, seen) =
            if Binaryset.member (seen, Plan.key dep) then seen
            else List.foldl visit (Binaryset.add (seen, Plan.key dep)) (Base.project_preload_deps plan dep)
        in
          List.foldl visit (Binaryset.empty String.compare) (Base.project_preload_deps plan node)
        end
      fun late_node name =
        case List.filter (fn dep => Base.logical_name dep = name) theory_deps of
            [dep] =>
              if Binaryset.member (preloaded (), Plan.key dep) then (require_cacheable dep; dep)
              else raise Options.Error ("--late-parent names a dependency " ^ target ^ " does not load: " ^ name)
          | _ => raise Options.Error ("--late-parent does not name a dependency of " ^ target ^ ": " ^ name)
      val named_late = map late_node late
      fun named_late_node node = List.exists (fn dep => Plan.key dep = Plan.key node) named_late
      val late_nodes = List.filter named_late_node (Plan.selected_nodes plan)
      val _ =
        if length late = length (Plan.unique_strings late) then () else raise Options.Error "duplicate --late-parent"
      val _ =
        if null late orelse (Control.present control andalso not check_only andalso
                             LocalBuild.has_context_tactics tc andalso LocalBuild.pipeline_enabled options andalso
                             LocalBuild.pipelinable_machine_theory policy plan node)
        then () else raise Options.Error "--late-parent requires --control-fd and a theory eligible for speculative execution"
      (* An admitted child waiting for its parent would hold a lease the parent may need. *)
      val _ =
        if null late orelse not (isSome (!HolbuildMachineMemory.settings)) then ()
        else raise Options.Error "--late-parent cannot be used with --cooperate-dir machine memory admission"
      val dat_cache = Storage.new_file_hash_cache ()
      fun lock_theory n f =
        HolbuildFileLock.with_lock_wait (fn () =>
          HolbuildFileLock.try_acquire_path {path = Cache.metadata_path project n ^ ".run.lock", obsolete_kind = NONE})
          check (fn _ => f ())
      val checkpoint_root = Storage.default_checkpoint_root root
      val log_dir = Storage.current_log_dir root (Base.package node) target
      val log = ref (Storage.current_build_log log_dir)
      val observation = ref (ref Cache.unstarted_child)
      fun observe value = observation := value
      fun use_log dir =
        (observe (ref Cache.unstarted_child); log := Storage.current_build_log dir)
      val notified = ref false
      val emit_lock = Mutex.mutex ()
      fun locked f =
        (Mutex.lock emit_lock; (f () before Mutex.unlock emit_lock)
         handle e => (Mutex.unlock emit_lock; raise e))
      fun send kind fields = locked (fn () => event emit kind fields)
      fun loaded heap_key =
        locked (fn () => if !notified then () else
          (notified := true; event emit "deps_loaded" [Status.json_string_field "heap_key" heap_key]))
      fun input_key n = Plan.input_key_for keys n
      fun is_late n = List.exists (fn dep => Plan.key dep = Plan.key n) late_nodes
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
                 HolbuildSourceIndex.TheoryScript => if is_late dep then () else restore dep
               | HolbuildSourceIndex.Sig => lock_theory dep (fn () => Actions.build_sml_like plan dep ".ui")
               | HolbuildSourceIndex.Sml => lock_theory dep (fn () => Actions.build_sml_like plan dep ".uo")))
          (Plan.selected_nodes plan)
      fun observed_phases () =
        let val {started, outcome} = !(!observation)
        in
          if isSome started then Diagnostics.merge_phases (Diagnostics.hol_log_phases false (!log) started (Option.map #ended outcome))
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
          val (handles, proof_us) = if isSome started then diagnostics policy (!log) else ([], NONE)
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
      val _ = Cache.scratch_input_paths := scratch
      val _ = Cache.tool_cache_dir := tool_cache
      val _ = HolbuildFileUtil.ensure_dir (Path.concat (root, ".holbuild/run-theory"))
      val attempt = HolbuildTempPath.new_token ()
      val run_dir = Path.concat (root, ".holbuild/run-theory/" ^ attempt)
      val ahead_dir = Path.concat (run_dir, "ahead")
      val library_dir = Path.concat (run_dir, "libraries")
      val arrivals = ref []
      fun stem_at dir n = Path.concat (dir, Base.root_relative root (Base.load_stem n))
      val library_views =
        if null late_nodes then Redblackmap.mkDict String.compare
        else
          let
            val parents = Redblackset.addList (Redblackset.empty String.compare, map Plan.key late_nodes)
            fun add_library (dep, (affected, views)) =
              if not (theory dep) andalso
                 List.exists (fn parent => Redblackset.member (affected, Plan.key parent))
                   (Plan.direct_project_deps plan dep)
              then (Redblackset.add (affected, Plan.key dep),
                    Redblackmap.insert (views, Base.load_stem dep, stem_at library_dir dep))
              else (affected, views)
          in
            #2 (List.foldl add_library (parents, Redblackmap.mkDict String.compare) deps)
          end
      fun view stem =
        case List.find (fn n => Base.load_stem n = stem) late_nodes of
            SOME dep => SOME (stem_at ahead_dir dep)
          | NONE => Redblackmap.peek (library_views, stem)
      fun resolve view name =
        Option.map (fn (stem, order) => (LocalBuild.view_stem view stem, order)) (Cache.plan_load_stem plan name)
      fun restore_snapshot dep key stem =
        let
          val subject = Path.file stem
          val policy = Actions.checkpoint_policy_for_node options project dep
          val entry = Cache.checked_cache_entry allow_timeout_discrepancy
            {root = cache, input_key = key, subject = subject, expected_extra_outputs = NONE,
             requested_timeout = Proof.tactic_timeout policy, require_trace = Proof.trknl_enabled policy}
          val fetch = Cache.install_blob (HolbuildCache.fetch_blob cache)
          fun manifests metadata =
            (Base.write_object_manifest (stem ^ ".ui") [stem ^ ".sig"];
             Base.write_object_manifest (stem ^ ".uo")
               (Cache.generated_theory_loads (resolve view) metadata @ [stem ^ ".sml"]))
        in
          ignore (Cache.install_cache_entry
            {theory_blob = fetch, sml_text = fn hash => fn dst => (fetch hash dst; Base.read_text dst),
             object = fn path => Base.link_or_copy_file path (Base.hfs_remapped_path path),
             refresh = fn () => HolbuildCache.touch_action cache key}
            key subject entry
            {outputs = {sig_path = stem ^ ".sig", sml_path = stem ^ ".sml", data_path = stem ^ ".dat"},
             install_extra = fn _ => (), write_manifests = manifests})
        end
      fun arrive dep =
        let
          val dep_key = input_key dep
          fun select (Control.ParentOutline {input_key, outline_key}) =
                if input_key = dep_key then SOME (SOME outline_key) else NONE
            | select (Control.ParentFinal key) = if key = dep_key then SOME NONE else NONE
            | select _ = NONE
          fun available parent = not (is_late parent) orelse
            List.exists (fn (ready, _) => Plan.key ready = Plan.key parent) (!arrivals)
          fun install outline =
            let
              val _ =
                if isSome outline andalso outline <> SOME (Keys.outline_action_key dep_key)
                then raise Options.Error "unexpected parent outline key" else ()
              val ready = stem_at (Path.concat (run_dir, "loaded")) dep
              val stem = stem_at ahead_dir dep
              fun dat_path parent = LocalBuild.view_stem view (Base.load_stem parent) ^ ".dat"
              val _ =
                (restore_snapshot dep (getOpt (outline, dep_key)) ready;
                 if Actions.dat_parent_hashes_match_at (Storage.new_file_hash_cache ()) plan dep (ready ^ ".dat") dat_path
                 then () else abandoned ("parent outputs changed for " ^ Base.logical_name dep))
                handle e => abandoned ("could not load " ^ Base.logical_name dep ^ ": " ^ Schedule.build_error_message e)
              fun copy suffix =
                let val path = stem ^ suffix
                in Base.copy_binary (ready ^ suffix) path; Base.place_root_object path end
            in
              List.app copy [".sig", ".sml", ".dat"];
              arrivals := (dep, Option.map (fn _ => ready) outline) :: !arrivals;
              ready
            end
        in
          if List.all available (Actions.project_theory_deps plan dep)
          then Option.map install (Control.take control select) else NONE
        end
      fun settle (dep, outline) =
        let
          val dep_key = input_key dep
          fun final (Control.ParentFinal key) = if key = dep_key then SOME () else NONE
            | final _ = NONE
          fun confirm old =
            let
              val _ = Control.await control final
              val stem = stem_at (Path.concat (run_dir, "final")) dep
              val reason =
                (restore_snapshot dep dep_key stem;
                 compare_export (old, stem))
                handle e => SOME (Schedule.build_error_message e)
            in
              case reason of
                  NONE => ()
                | SOME why => abandoned ("outline for " ^ Base.logical_name dep ^ " differs from its final export: " ^ why)
            end
        in
          Option.app confirm outline;
          restore dep
          handle Control.Cancelled => raise Control.Cancelled
               | Control.Closed => raise Control.Closed
               | Control.Rejected msg => raise Control.Rejected msg
               | LocalBuild.AheadAbandoned why => abandoned why
               | e => abandoned ("could not install final " ^ Base.logical_name dep ^ ": " ^ Schedule.build_error_message e)
        end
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
      fun publish_outline stage =
        let
          val outline = Keys.outline_action_key key
          val snap = Path.concat (run_dir, "own-outline")
          val _ = Modules.snapshot_outline stage target snap
          fun file name = Path.concat (snap, name)
          val sig_path = file (target ^ ".sig")
          val sml_path = file (target ^ ".sml")
          val dat_path = file (target ^ ".dat")
          val metadata = Cache.read_generated_load_metadata
            {parents_report = file "holbuild-theory-parents.txt", mldeps_report = file "holbuild-theory-mldeps.txt"}
          val _ = HolbuildCache.remove_action cache HolbuildCacheBackend.OutlinePublish outline
          val published = Cache.publish_theory_cache target outline (Proof.tactic_timeout policy)
            sig_path {path = sml_path, text = Base.read_text sml_path}
            {path = dat_path, parents = Actions.read_dat_parents dat_path} NONE [] metadata
        in
          Option.app (fn manifest =>
            send "outline_ready"
              [Status.json_string_field "outline_key" outline,
               Status.json_string_field "manifest_sha256" (HolbuildHash.string_sha256 manifest)])
            published
        end
        handle e as Wire.EventOutput _ => raise e
             | e => Base.warn ("could not publish outline: " ^ General.exnMessage e)
      fun aux action_deps loads =
        let
          fun ready wanted (Control.ModuleReady {key, found}) = if key = wanted then SOME found else NONE
            | ready _ _ = NONE
          fun tool_ready wanted (Control.ToolCacheReady {key, found}) = if key = wanted then SOME found else NONE
            | tool_ready _ _ = NONE
          fun await response = if Control.present control then ignore (Control.await control response) else ()
          fun module_need (name, key) =
            (send "module_need" [Status.json_string_field "key" key, Status.json_string_field "name" name]; await (ready key))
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
              val _ = await (tool_ready tool_key)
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
          val _ = use_log log_dir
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
          val metadata =
            with_marker marker (fn () => loaded heap_key) (fn marker_check =>
              LocalBuild.run_theory_action_checkpoints (fn () => (marker_check (); check ()))
                token (fn () => ()) observe NONE NONE NONE false policy
                tc root checkpoint_root context action {original_source = source, script_source = source} checkpoints)
            handle e => raise script_failure e
          val _ = if Proof.checkpoint_saves_enabled policy
                  then Proof.remove_failed_prefix_checkpoints (#theorem_checkpoints checkpoints) else ()
          val _ = check ()
          val published = if check_only then NONE else SOME (publish stage metadata)
          val _ = LocalBuild.finish_theory check project plan node action policy metadata
        in
          finish_aux (); published
        end
      fun speculative () =
        let
          val heap_key = Proof.dependency_input_context_key toolchain_key plan keys node
          val _ = use_log (Path.concat (run_dir, "logs/" ^ attempt))
          val _ = List.app (fn dep =>
            if not (theory dep) andalso isSome (Redblackmap.peek (library_views, Base.load_stem dep))
            then LocalBuild.build_outline project plan view library_dir dep else ()) deps
          fun watch_marker _ stage _ run =
            let val marker = Path.concat (stage, Base.deps_loaded_marker)
            in Base.remove_file marker; with_marker marker (fn () => loaded heap_key) (fn _ => run ()) end
          val ahead = SOME (if null late then watch_marker else
            Schedule.load_ahead_locally {check = check, token = token, tc = tc, root = root, plan = plan, base_context = context,
              view = view, dir = ahead_dir, late = late_nodes, stand_in = stem_at ahead_dir, arrived = arrive,
              waiting = fn () => loaded heap_key, observe_child = observe})
          val _ = if null late then () else Base.ensure_dir ahead_dir
          val loads = Base.ordered_loads plan node (Base.root_relative root o Base.load_stem)
                        (List.filter (not o is_late) (Base.project_preload_deps plan node))
          val finish_aux = aux (List.filter (not o is_late) theory_deps) loads
          val owner = Thread.self ()
          fun outline stage =
            (check (); loaded heap_key; publish_outline stage)
            handle e as Wire.EventOutput _ => (HolbuildProcessGroup.kill_thread_children owner; raise e)
          val {stage, stage_root, generated_metadata, ...} =
            (Schedule.build_speculative {check = check, token = token} options tc project context plan keys toolchain_key
               run_dir view attempt outline observe ahead node
             handle e as Wire.EventOutput _ => raise e
                  | e =>
               (check ();
                if List.exists (isSome o #2) (!arrivals) then
                  abandoned ("built on an unconfirmed outline: " ^ Schedule.build_error_message e)
                else raise e))
          fun finish () =
            let
              val _ = List.app settle (rev (!arrivals))
              val _ = check ()
              val {sig_path, sml_path, data_path, ...} = Base.theory_outputs node
              val _ = Actions.install_theory_stage check false policy
                {stage = stage, logical = target, source_file = Base.source_file node, input_key = key,
                 outputs = {sig_path = sig_path, sml_path = sml_path, data_path = data_path},
                 staged_extra_outputs = [], generated_metadata = generated_metadata, log_dir = log_dir}
              val published = publish stage generated_metadata
            in
              Cache.write_local_theory_manifests plan node generated_metadata;
              finish_aux (); SOME published
            end
        in
          (finish () before Base.remove_tree stage_root)
          handle e => (Base.remove_tree stage_root; raise e)
        end
      fun success () =
        let
          val _ = restore_deps ()
          val _ = check ()
          val _ = if check_only then ()
                  else Base.claim_extra_outputs check project plan node (Base.source_extra_output_paths plan node)
          val _ = check ()
          val _ = if check_only then () else Base.remove_file (Cache.metadata_path project node)
          fun build () =
            if not (null late) then speculative ()
            else if not forced andalso LocalBuild.pipeline_enabled options andalso LocalBuild.has_context_tactics tc andalso
                    LocalBuild.pipelinable_machine_theory policy plan node
            then (speculative () handle Base.Error _ => (check (); plain ()) | Base.ErrorWithDebugArtifacts _ => (check (); plain ()))
            else plain ()
          (* An entry that names a fixed .dat path or whose parents differ or cannot be
             read fails every retry; drop it and rebuild, as the local build does. *)
          fun drop text =
            (ignore (Cache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.Rejected key text); Cache.CacheMiss)
          val restored =
            case HolbuildCache.get_action cache key of
                NONE => Cache.CacheMiss
              | SOME existing =>
                  if not (null late) orelse forced orelse check_only then Cache.CacheMiss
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
                Cache.CacheMiss => (Proof.tactic_timeout policy, build ())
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
          | Control.Rejected msg => (Failure.SpecRejected, msg)
          | _ =>
              let
                val {started, outcome} = !(!observation)
                val detail = Schedule.build_error_message e
              in
                if isSome started then Diagnostics.classify_run_failure (Option.map #status outcome) root (!log) [] detail
                else Diagnostics.classify_run_failure_with_logs (false, NONE) root [] [] detail
              end
      fun report_failure (e as Wire.EventOutput _) = raise e
        | report_failure e =
        case (check (); e) handle stopped => stopped of
            Control.Cancelled => (send "abandoned" [Status.json_string_field "why" "cancelled"]; 3)
          | Control.Closed => (send "abandoned" [Status.json_string_field "why" "control fd closed"]; 3)
          | LocalBuild.AheadAbandoned why => (send "abandoned" [Status.json_string_field "why" why]; 3)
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
      fun cleanup () = Base.remove_tree run_dir
    in
      (lock_theory node (fn () => success () handle e => report_failure e) before cleanup ())
      handle e => (cleanup (); raise e)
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
    val code = (Wire.with_events event_fd (fn emit =>
      HolbuildProcessGroup.with_cancellation_token (fn token =>
      (let
         val start = Time.now ()
         val request = parse args
         val _ =
           if #control_fd request = SOME event_fd orelse #control_fd request = SOME 1 then
             raise Options.Error "--control-fd must be distinct from --event-fd and stdout"
           else ()
         (* Only an explicit toolchain lease polls the control channel. *)
         val _ =
           if isSome (#control_fd request) andalso not (isSome holdir) then raise Options.Error "--control-fd requires --holdir"
           else ()
         val control = Control.start (#control_fd request)
           handle OS.SysErr _ => raise Options.Error "--control-fd is not open for reading"
         val _ = Control.check control
         val tc = HolbuildCliMachinePlan.toolchain (fn () => Control.check control) holdir maxheap jobs (#flags request)
         val context = Cache.toolchain_base_context tc
         val parsed = HolbuildCliBuildOptions.split_flags (#flags request @ [#target request])
         val result = ref 3
         fun execute_plan project options plan key keys =
           result := execute emit control (SOME token) request tc start context options project plan key keys
       in
         HolbuildCliBuild.prebuild
           (HolbuildCliBuild.UsePlan {check = fn () => Control.check control, run = execute_plan,
             checkpoint_targets = fn targets => if #checkpoint_target request then targets else []}) tc jobs parsed;
         !result
       end
       handle e as Wire.EventOutput _ => raise e
            | Options.Error msg => report emit "rejected" msg 4
            | Plan.UnknownTarget unknown => report emit "rejected" (Plan.unknown_target_message unknown) 4
            | Control.Cancelled => (event emit "abandoned" [Status.json_string_field "why" "cancelled"]; 3)
            | Control.Rejected msg => report emit "rejected" msg 4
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

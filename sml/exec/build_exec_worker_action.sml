structure HolbuildBuildExecWorkerAction =
struct
local
  structure Base = HolbuildBuildExecBase
  structure Checkpoints = HolbuildBuildExecCheckpointStorage
  structure Cache = HolbuildBuildExecTheoryCache
  structure ProofSetup = HolbuildBuildExecProofSetup
  structure Actions = HolbuildBuildExecTheoryActions
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure Scheduling = HolbuildBuildExecScheduling
  structure Remote = HolbuildBuildExecRemoteClient
  structure Inputs = HolbuildBuildExecWorkerInputs
  structure WorkerCache = HolbuildBuildExecWorkerCache
  structure Diagnostics = HolbuildBuildExecWorkerDiagnostics
  structure Shared = HolbuildBuildExecSharedCheckpoints
  structure Run = HolbuildBuildExecWorkerRun
  structure Modules = HolbuildBuildExecWorkerModules

  val checkpoint_counters =
    [("rstdropn", Actions.dropped_checkpoints), ("rstmodrejn", Actions.rejected_heap_modules),
     ("pubckptn", Actions.published_checkpoints), ("pubgetn", Actions.publish_remote_reads),
     ("pubrecwhy", Actions.published_record)]

  fun deps_heap_phases {captured, captured_missing : unit -> int option, restored_missing,
                       discarded, preloaded, deps_loaded}
                       ({heap, entry, ...} : Shared.shared_restore) =
    let
      val missing =
        if captured then captured_missing ()
        else if discarded then NONE
        else Option.mapPartial restored_missing entry
      val kb = if preloaded orelse isSome heap then SOME (Shared.file_kb deps_loaded) handle OS.SysErr _ => NONE
               else NONE
      fun count name = Option.map (fn n => (name, LargeInt.fromInt n))
    in
      List.mapPartial (fn p => p)
        [count "depsmissn" missing, Option.map (fn n => ("rstdepskb", n)) kb,
         count "modstoremissn" (!Modules.store_missing_modules)]
    end

  type module_writer_result =
    {ms : LargeInt.int, installed : int, missing : int, probed : int,
     fetched : int, published : int, trace : string}
  type module_writer = string -> Time.time -> module_writer_result
  type ahead_build = {source_text : string, outlined : bool, finals : Run.early_cutoff option -> Run.early_cutoff option,
                      join : unit -> unit}
  type scan_result =
    {boundaries : HolbuildTheoryCheckpoints.boundary list, errors : string list,
     terminations : HolbuildTheoryCheckpoints.termination list, termination_error : string option,
     boundary_plans : (string * string) option list, termination_plans : (string * string) option list}

  structure ActionRun =
  struct
    type options =
      {spec_sha256 : string, spec_file : string option, result_file : string option,
       cache_cap : {limit_bytes : Position.int, reserve_bytes : Position.int, min_free_bytes : Position.int},
       share_heaps : bool, deps_heap_only : bool, last_host : bool, checkout : string option,
       toolchain : {git : string, rev : string, kernel : string} -> HolbuildToolchain.t,
       ahead_parents : {input_key : string, spec_sha256 : string} list, pipeline : bool, answer_before_upload : bool}
    type t =
      {options : options, cache : string, remote : HolbuildRemoteCache.t, root : string, checkpoint_root : string,
       ahead_staging : string, outline_staging : string, outline_snapshot : string,
       resident_file : string, resident_marker : string, writable_dirs : string list,
       writer_root : string, writer_checkpoints : string, start : Time.time, attempt_id : string,
       cancelled : bool ref, acquire_record : string -> Position.int -> Posix.IO.lock_type -> bool -> (unit -> unit) option,
       resident : Inputs.Resident.t ref, cone_modules : Modules.module_expectations option ref, base_loaded : string list ref,
       light_records : {records : Inputs.Resident.t, hints : Inputs.manifest_hints,
                        cutoff_inputs : (string * (string -> Inputs.Resident.theory option) list) option} option ref,
       early_scan : {source_file : string, source_text : string, wait : unit -> scan_result * Time.time, stop : unit -> unit} option ref,
       saved_preload : {states : (string * string) list, deps : string, started : LargeInt.int, run : Actions.preloaded_child} option ref,
       scratch_blobs : string list ref, scratch_symlinked : (string * (Posix.FileSys.dev * Posix.FileSys.ino) option) list ref,
       timing : {phases : (string * LargeInt.int) list ref, hol_hydrate_ms : LargeInt.int ref,
                 hol_phase_start : Time.time option ref, preload_timing : (string * Time.time) option ref},
       publication : {publishing_checkpoints : bool ref, deferred : (unit -> unit) ref,
                      stage_failed : (string -> Diagnostics.pending_publication option) ref,
                      drop_staged_heap : (unit -> unit) ref, release_prefix_save : (unit -> unit) ref, tools_first : (unit -> unit) ref,
                      write_modules : (unit -> {inputs : string list option, write : module_writer}) option ref},
       result : {input_key : string ref, log_path : string ref, peak : int option ref, theory_action : bool ref,
                 early_result : (Inputs.action_failure * string) option ref, fallback : string option ref,
                 log_unavailable : bool ref, log_required : bool ref, log_error : string option ref,
                 tool_cache_restore : {key : string, context_key : string option, files : int} option ref,
                 heap_key_inputs : {deps_key : string, deps_output : string option, preload : string, skipped : int, rest : string} option ref}}

    fun start (options : options) =
      let
        val cancelled = ref false
        val publishing_checkpoints = ref false
        val attempt_id = HolbuildTempPath.new_token ()
        fun cancel _ =
          if !cancelled then () else
          (cancelled := true;
           HolbuildRemoteCache.refresh_replicas := false;
           HolbuildRemoteCache.retry_one_node := false;
           if !publishing_checkpoints then () else HolbuildToolchain.cleanup_active_children ())
        (* The driver stays alive to clean up after the child stops. *)
        val _ = Signal.signal (Posix.Signal.term, Signal.SIG_HANDLE cancel)
        val _ = Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE cancel)
        val {acquire, close} = Shared.record_locks cancelled
        val _ = HolbuildOffline.require_online "execute a remote action"
        val _ = HolbuildRemoteCache.fail_closed := true
        val start = Time.now ()
        val _ = Actions.run_started := start
        val remote =
          case HolbuildRemoteCacheConfig.url () of
              SOME url => HolbuildRemoteCache.remote url
            | NONE => raise Base.Error "exec-action needs a remote cache: pass --remote-cache URL"
        val cache = Cache.cache_root ()
        fun cache_path name = OS.Path.concat (cache, name)
        val root = cache_path "action"
        val checkpoint_root = cache_path "checkpoints"
        val _ = HolbuildActionSandbox.enable (root, checkpoint_root)
        val _ = HolbuildActionSandbox.result_file :=
          Option.map (fn file => if OS.Path.isAbsolute file then file else OS.FileSys.getDir () ^ "/" ^ file) (#result_file options)
        val writer_root = cache_path (Modules.writer_root_prefix ^ HolbuildFileLock.current_pid_text ())
        fun noop () = ()
        val run : t =
          {options = options, cache = cache, remote = remote, root = root, checkpoint_root = checkpoint_root,
           ahead_staging = cache_path "action-ahead", outline_staging = cache_path "action-ahead-outline",
           outline_snapshot = cache_path "action-outline", resident_file = cache_path "action-resident",
           resident_marker = OS.Path.concat (root, ".holbuild/resident"),
           writable_dirs = map (fn dir => OS.Path.concat (root, ".holbuild/" ^ dir)) ["stage", "logs", "tool-cache", "ahead"],
           writer_root = writer_root, writer_checkpoints = OS.Path.concat (writer_root, "checkpoints"),
           start = start, attempt_id = attempt_id, cancelled = cancelled, acquire_record = acquire,
           resident = ref (Inputs.Resident.empty ()), cone_modules = ref NONE, base_loaded = ref [],
           light_records = ref NONE, early_scan = ref NONE, saved_preload = ref NONE,
           scratch_blobs = ref [], scratch_symlinked = ref [],
           timing = {phases = ref [], hol_hydrate_ms = ref 0, hol_phase_start = ref NONE, preload_timing = ref NONE},
           publication = {publishing_checkpoints = publishing_checkpoints, deferred = ref noop, stage_failed = ref (fn _ => NONE),
                          drop_staged_heap = ref noop, release_prefix_save = ref noop, tools_first = ref noop, write_modules = ref NONE},
           result = {input_key = ref "", peak = ref NONE, theory_action = ref false,
                     early_result = ref NONE, fallback = ref NONE, log_unavailable = ref false,
                     log_path = ref (Checkpoints.current_build_log (Checkpoints.current_log_dir root "" "")),
                     log_required = ref false, log_error = ref NONE, tool_cache_restore = ref NONE, heap_key_inputs = ref NONE}}
      in (run, close) end
  end

  exception LightRerun

  fun check_cancelled ({cancelled, ...} : ActionRun.t) () =
    if !cancelled then raise Inputs.ActionFailed (Inputs.UnavailableFailure, "interrupted") else ()

  fun preload_window ({timing = {preload_timing, ...}, ...} : ActionRun.t) () =
    Option.map
      (fn (loaded, released) =>
          let
            val at = Checkpoints.modified_time loaded
            val release_ms = Time.toMilliseconds released
            val end_load = if at = Time.zeroTime then release_ms
                           else LargeInt.min (release_ms, Time.toMilliseconds at)
          in (end_load, release_ms) end)
      (!preload_timing)

  fun finally f finish =
    (f () handle e => (finish (); raise e)) before finish ()

  fun elapsed_ms start = Time.toMilliseconds (Time.- (Time.now (), start))

  fun timed record f =
    let val start = Time.now ()
    in finally f (fn () => record (elapsed_ms start)) end

  fun phase (action_run as {timing = {phases, hol_hydrate_ms, hol_phase_start, ...}, ...} : ActionRun.t) name f =
    let
      val _ = if name = "publish" orelse name = "log" then () else check_cancelled action_run ()
      val t0 = Time.now ()
      val _ = if name = "hol" then (hol_hydrate_ms := 0; hol_phase_start := SOME t0) else ()
      fun record () =
        let val ended = Time.now ()
            val ms = Time.toMilliseconds (Time.-(ended, t0))
            val _ = if name = "hydrate" then hol_hydrate_ms := !hol_hydrate_ms + ms else ()
            val excluded = if name = "hol" then !hol_hydrate_ms else 0
            val spans = if List.exists (fn n => n = name) ["hol", "publish", "log"] then
                [(name ^ "start", Time.toMilliseconds t0), (name ^ "end", Time.toMilliseconds ended)]
              else []
        in phases := (name, ms - excluded) :: spans @ !phases end
    in
      finally f record
    end

  fun stop_preloaded ({saved_preload, ...} : ActionRun.t) () =
    Option.app (fn {run, ...} => #stop run ()) (!saved_preload)

  fun discard_unselected states restored =
    List.app (fn (path, _) =>
      if List.exists (fn (kept, _) => kept = path) restored then () else Base.remove_file path) states

  fun discard_preloaded (action_run as {saved_preload, ...} : ActionRun.t) restored =
    Option.app (fn {states, ...} => (stop_preloaded action_run (); discard_unselected states restored;
                                     saved_preload := NONE)) (!saved_preload)

  fun keep_preloaded (action_run as {saved_preload, ...} : ActionRun.t) (path, sha) =
    case !saved_preload of
        NONE => false
      | SOME {states, run, ...} =>
          case List.find (fn (dst, _) => dst = path) states of
              SOME (_, expected) =>
                if #active run () andalso expected = sha andalso Checkpoints.file_exists path then true
                else (stop_preloaded action_run (); false)
            | NONE => false

  fun validate_preloaded (action_run as {saved_preload, ...} : ActionRun.t) restored =
    case !saved_preload of
        NONE => ()
      | SOME {states, deps, run, ...} =>
          let
            val required =
              case #context run () of
                  NONE => NONE
                | SOME path => SOME (if path = deps then List.take (states, 1) else states)
            val keep = #active run () andalso
                       (case required of NONE => false
                         | SOME needed => List.all (fn state => List.exists (fn got => got = state) restored) needed)
          in
            if keep then (discard_unselected states restored; Actions.set_preloaded_child (SOME run))
            else discard_preloaded action_run restored
          end

  (* Failure to stop an advisory scan cannot change the action's verdict. *)
  fun stop_early_scan ({early_scan, ...} : ActionRun.t) () =
    Option.app (fn {stop, ...} => (early_scan := NONE; stop () handle _ => ())) (!early_scan)

  fun take_early_scan (action_run as {early_scan, timing = {phases, ...}, ...} : ActionRun.t) policy source_file source_text =
    case !early_scan of
        SOME (scan as {wait, ...}) =>
          if #source_file scan = source_file andalso #source_text scan = source_text andalso
             LocalBuild.scans_with_proof_ir_plans policy then
            SOME (fn () =>
                    let val (scanned, took) = wait ()
                    in
                      early_scan := NONE;
                      phases := ("analyserun", Time.toMilliseconds took) :: !phases;
                      scanned
                    end)
          else (stop_early_scan action_run (); NONE)
      | NONE => NONE

  fun installed_parents ({resident, ...} : ActionRun.t) stem =
    Option.map (map #1 o #dat_parents) (Inputs.Resident.theory (!resident) stem)

  fun action_cone (action_run as {cone_modules, root, ...} : ActionRun.t) tc wanted =
    Modules.cached_module_cone cone_modules (installed_parents action_run) root tc wanted

  fun empty_writable ({root, checkpoint_root, ahead_staging, outline_staging, outline_snapshot, ...} : ActionRun.t) remove =
    let
      val holbuild = OS.Path.concat (root, ".holbuild")
      val kept = holbuild :: map (fn dir => OS.Path.concat (holbuild, dir))
                                 ["obj", "packages", "action-src", "action-extra", "resident"]
      fun entries dir =
        map (fn name => OS.Path.concat (dir, name))
            (HolbuildBuildPlan.list_dir dir handle HolbuildBuildPlan.Error _ => [])
    in
      List.app remove
        (checkpoint_root :: ahead_staging :: outline_staging :: outline_snapshot ::
         List.filter (fn path => not (List.exists (fn k => k = path) kept)) (entries root @ entries holbuild))
    end

  fun stage_writer ({root, cache, writer_root, ...} : ActionRun.t) prepare =
    let
      fun stale path =
        let val name = OS.Path.file path
        in
          String.isPrefix Modules.writer_root_prefix name andalso
          not (Checkpoints.path_exists ("/proc/" ^ String.extract (name, size Modules.writer_root_prefix, NONE)))
        end
      fun stage path =
        let val (src, dst) = (Base.in_root root path, Base.in_root writer_root path)
        in Base.ensure_parent dst; Posix.FileSys.link {old = src, new = dst} handle OS.SysErr _ => Base.copy_binary src dst end
      val _ = List.app HolbuildRemoveTree.remove_untrusted (List.filter stale (HolbuildCache.children cache))
      val {inputs, write} = prepare ()
    in
      Option.app (fn paths =>
        (HolbuildRemoveTree.remove_untrusted writer_root;
         Base.ensure_dir (OS.Path.concat (writer_root, ".holbuild")); List.app stage paths)) inputs;
      SOME (isSome inputs, write)
    end
    handle e =>
      (Base.warn ("theory modules not written: " ^ General.exnMessage e);
       HolbuildRemoveTree.remove_untrusted writer_root;
       NONE)

  fun phase_with_steps (action_run as {timing = {phases, ...}, ...} : ActionRun.t) name steps f =
    finally (fn () => phase action_run name f) (fn () => phases := !steps @ !phases)

  fun action_input_path dir ({root, ...} : ActionRun.t) name =
    OS.FileSys.fullPath root ^ "/.holbuild/" ^ dir ^ "/" ^ name

  val tool_path = action_input_path "tool-cache"
  val scratch_path = action_input_path "scratch"

  fun prepare_tool_cache_dir (action_run : ActionRun.t) name =
    let val dir = tool_path action_run name
    in Base.ensure_dir dir; Cache.tool_cache_dir := SOME dir; dir end

  fun note_heap_key_inputs ({root, result = {heap_key_inputs, ...}, ...} : ActionRun.t) tc (spec : Inputs.action_spec) (cutoff : Run.early_cutoff option) (action : Base.theory_action) =
    let val {preload, rest} = Shared.shared_heap_key_parts tc root action
    in
      heap_key_inputs :=
        SOME {deps_key = #deps_key action, deps_output = Option.map #deps_output_key cutoff,
              preload = preload, skipped = length (#loads spec) - length (#loads action),
              rest = HolbuildHash.string_sha256 (HolbuildKVCodec.render rest)}
    end
    handle e => (heap_key_inputs := NONE;
                 Base.warn ("could not compute the shared heap key's inputs: " ^ General.exnMessage e))

  fun setup_tool_cache (action_run as {cache, remote, result = {tool_cache_restore, ...}, ...} : ActionRun.t) (spec : Inputs.action_spec) cutoff =
    case #tool_cache spec of
        NONE => NONE
      | SOME name =>
          let
            val (deps_key, context) = Modules.tool_cache_deps_keys (#deps_key spec) cutoff
            val key = Modules.tool_cache_key spec deps_key name
            val dir = prepare_tool_cache_dir action_run name
            val restored = phase action_run "toolrestore" (fn () => Modules.restore_tool_cache remote (Checkpoints.share_store cache) key dir)
            val context_key = Option.map (fn k => Modules.tool_cache_key spec k name) context
          in
            tool_cache_restore := SOME {key = key, context_key = context_key, files = length (#files restored)};
            SOME (key, dir, restored)
          end

  fun scratch_input_lost ({scratch_symlinked, ...} : ActionRun.t) () =
    List.exists (fn (path, id) => Checkpoints.file_id path <> id) (!scratch_symlinked)

  fun touch_scratch_blobs ({scratch_blobs, ...} : ActionRun.t) () =
    List.app HolbuildCache.touch (!scratch_blobs)

  fun stage_scratch_input (action_run as {cache, remote, scratch_blobs, scratch_symlinked, timing = {phases, ...}, ...} : ActionRun.t) (spec : Inputs.action_spec) =
    let
      val read_only = Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.irgrp, Posix.FileSys.S.iroth]
      val copied = ref 0
      fun fetch_into_cache sha blob =
        let val tmp = HolbuildCacheTransfer.temp_blob_path (HolbuildCache.blobs_dir cache) sha
        in
          (Base.ensure_parent blob;
           case HolbuildRemoteCache.required (fn () =>
                  HolbuildRemoteCache.fetch_unlisted_blob remote {hash = sha, dst = tmp}) of
               HolbuildCacheBackend.Hit =>
                 (Posix.FileSys.chmod (tmp, read_only);
                  (* EEXIST: another action published it first. *)
                  Posix.FileSys.link {old = tmp, new = blob} handle OS.SysErr _ => ())
             | HolbuildCacheBackend.Miss =>
                 raise Inputs.ActionFailed (Inputs.InputMissing ["blob " ^ sha], "blob " ^ sha ^ " is not in the cache")
             (* Also a failed write into the cache, so the root is tried. *)
             | HolbuildCacheBackend.Corrupt msg => raise Base.Error ("cannot fetch blob " ^ sha ^ " into the cache: " ^ msg);
           Base.remove_file tmp)
          handle e => (Base.remove_file tmp; raise e)
        end
      fun stage sha =
        let
          val path = scratch_path action_run sha
          val blob = HolbuildCache.blob_path cache sha
          fun across_mounts () =
            let
              val target = OS.FileSys.fullPath blob
              (* Gone already: without its identity a later loss would go unseen. *)
              val id = case Checkpoints.file_id target of
                           NONE => raise Base.Error ("blob " ^ sha ^ " left the cache")
                         | id => id
            in
              Posix.FileSys.symlink {old = target, new = path};
              scratch_symlinked := (target, id) :: !scratch_symlinked
            end
          fun in_place () =
            let val fetched = not (HolbuildCache.is_regular_entry blob)
            in
              if fetched then fetch_into_cache sha blob else ();
              if HolbuildCache.is_regular_entry blob then () else raise Base.Error ("blob " ^ sha ^ " is not a file of the cache");
              Posix.FileSys.chmod (blob, read_only);
              HolbuildCache.touch blob;
              scratch_blobs := blob :: !scratch_blobs;
              Base.ensure_parent path;
              Base.remove_file path;
              (Posix.FileSys.link {old = blob, new = path}
               handle e as OS.SysErr (_, SOME err) => if err = Posix.Error.xdev then across_mounts () else raise e);
              fetched
            end
          fun in_root () =
            (Base.remove_file path; Inputs.fetch_spec_blob remote {hash = sha, dst = path};
             Posix.FileSys.chmod (path, read_only); true)
          val fetched = in_place () handle OS.SysErr _ => in_root () | IO.Io _ => in_root () | Base.Error _ => in_root ()
        in
          if fetched then copied := !copied + 1 else ();
          path
        end
    in
      scratch_blobs := [];
      scratch_symlinked := [];
      case #scratch_inputs spec of
          [] => Cache.scratch_input_paths := []
        | inputs =>
            phase action_run "scratch" (fn () =>
              (Cache.scratch_input_paths := map stage inputs;
               phases := ("scratchcopyn", LargeInt.fromInt (!copied)) :: !phases))
    end

  fun build_log ({result = {log_path, ...}, ...} : ActionRun.t) = !log_path

  fun log_failed ({result = {log_error, ...}, ...} : ActionRun.t) msg =
    let val msg = "could not upload the action log: " ^ msg
    in Base.warn msg; log_error := SOME msg; NONE end

  fun publish_log (action_run as {remote, ...} : ActionRun.t) path =
    let
      val sha = HolbuildHash.file_sha256 path
      fun published () = SOME (sha, Position.toString (OS.FileSys.fileSize path))
    in
      case HolbuildRemoteCache.publish_blob remote {hash = sha, src = path} of
          HolbuildCacheBackend.Published => published ()
        | HolbuildCacheBackend.AlreadyPresent => published ()
        | HolbuildCacheBackend.Conflict msg => log_failed action_run msg
        | HolbuildCacheBackend.Skipped => log_failed action_run "the cache skipped it"
    end

  (* Keep the temporary log outside the writable action root. *)
  fun with_log_snapshot cache f =
    let val snapshot = Base.temp_near (OS.Path.concat (cache, "action-log"))
    in finally (fn () => f snapshot) (fn () => Base.remove_file snapshot) end

  fun upload_log_from (action_run as {cache, result = {log_unavailable, ...}, ...} : ActionRun.t) capped path =
    (if not (Checkpoints.file_exists path) then NONE
     else if capped orelse OS.FileSys.fileSize path <= Position.fromInt Diagnostics.log_upload_limit then publish_log action_run path
     else
       with_log_snapshot cache (fn upload =>
         (Diagnostics.write_truncated_log path upload; publish_log action_run upload)))
    handle HolbuildRemoteCache.Unavailable msg => (log_unavailable := true; log_failed action_run msg)
         | e => log_failed action_run (General.exnMessage e)

  fun upload_log (action_run : ActionRun.t) () =
    if !HolbuildActionSandbox.child_completed then upload_log_from action_run false (build_log action_run) else NONE

  fun append_to_log path line =
    (Base.ensure_parent path;
     HolbuildFileUtil.write_text_and_close (TextIO.openAppend path, "\n" ^ line ^ "\n"))
    handle e => Base.warn ("could not write the action diagnostic: " ^ General.exnMessage e)

  fun dependency_file (spec : Inputs.action_spec) name =
    let val base = OS.Path.base (OS.Path.file name)
    in List.exists (fn {stem, ...} => OS.Path.file stem = base) (#deps spec) end

  fun needs_light_rerun ({light_records, ...} : ActionRun.t) spec msg log =
    Option.isSome (!light_records) andalso
    (Diagnostics.names_missing_file (dependency_file spec) msg orelse
     (Diagnostics.log_names_missing_file (dependency_file spec) log handle _ => false))

  fun report_result (action_run as {start, options = {spec_sha256, result_file, ...},
       timing = {hol_phase_start, hol_hydrate_ms, phases, ...}, result = {tool_cache_restore, heap_key_inputs, theory_action, input_key, peak, log_error, fallback, ...}, ...} : ActionRun.t) {status, failure, log, pending, early, log_path, child_start, elapsed,
                     admission = (admitted, admission_ms), extra_phases} =
    let
      val wall_ms = elapsed_ms start
      val hol_phases =
        if early orelse !HolbuildActionSandbox.child_completed
        then
          let
            val wait =
              case preload_window action_run () of
                  NONE => 0
                | SOME (loaded, released) => released - loaded
            val load_start = Option.map (fn t => t + wait) child_start
          in Diagnostics.hol_log_phases early log_path load_start (if early then NONE else !Cache.last_child_end) end
        else []
      val drops = List.mapPartial (fn (name, n) => if !n > 0 then SOME (name, LargeInt.fromInt (!n)) else NONE)
                                  checkpoint_counters
      val admission = if admitted = 0 then [] else [("holadmit", admission_ms)]
      val active =
        case if early then !hol_phase_start else NONE of
            SOME t0 => [("holstart", Time.toMilliseconds t0), ("holend", Time.toMilliseconds elapsed),
                        ("hol", Time.toMilliseconds (Time.- (elapsed, t0)) - !hol_hydrate_ms)]
          | NONE => []
      val overlap =
        case (preload_window action_run (), child_start, !hol_phase_start) of
            (SOME (loaded, _), SOME began, SOME hol) =>
              [("preloadoverlap", LargeInt.max (0, LargeInt.min (loaded, Time.toMilliseconds hol) - began))]
          | _ => []
      val merged =
        Diagnostics.merge_phases (rev (!phases) @ extra_phases @ active @ admission @ overlap @ hol_phases @ !Actions.resume_steps @ drops)
      (* The hol phases' time outside their HOL children: the
         driver's own, around and between the children. *)
      val driver =
        case (List.find (fn (name, _) => name = "hol") merged, !Cache.hol_children_ms) of
            (SOME (_, hol), SOME children) =>
              if not early andalso !HolbuildActionSandbox.child_completed
              then [("holdriver", LargeInt.max (0, hol - children))]
              else []
          | _ => []
      (* Report only the last restore, even when a build ran again.
         A 48-bit key prefix fits exactly in a JSON number. *)
      fun key_prefix key =
        valOf (StringCvt.scanString (LargeInt.scan StringCvt.HEX) (String.substring (key, 0, 12)))
      val tool_cache_fields =
        case !tool_cache_restore of
            NONE => []
          | SOME {key, context_key, files} =>
              [("toolcachekey", key_prefix key),
               ("toolcachefallback", if Option.isSome context_key then 0 else 1),
               ("toolcachefiles", LargeInt.fromInt files)] @
              (case context_key of SOME k => [("toolcachecontextkey", key_prefix k)] | NONE => [])
      val heap_key_fields =
        case !heap_key_inputs of
            NONE => []
          | SOME {deps_key, deps_output, preload, skipped, rest} =>
              [("heapdepskey", key_prefix deps_key)] @
              (case deps_output of SOME k => [("heapdepsout", key_prefix k)] | NONE => []) @
              [("heaploads", key_prefix preload), ("heapskipn", LargeInt.fromInt skipped),
               ("heaprest", key_prefix rest)]
      val phases = merged @ driver @ tool_cache_fields @ heap_key_fields @
        [("started", Time.toMilliseconds start),
         ("finished", Time.toMilliseconds (Time.now ()))] @
        (if !theory_action then [("rebuilt", if status = "built" then 1 else 0)] else [])
      val text =
        Diagnostics.result_text (spec_sha256, !input_key)
          {status = status, failure = failure, memory_cause = !Diagnostics.memory_cause, wall_ms = wall_ms, phases = phases,
           peak = !peak, log = log, log_error = !log_error, fallback = !fallback, pending = pending}
    in
      Option.app (fn (_, msg) => HolbuildStatus.message_stderr ("holbuild: exec-action failed: " ^ msg ^ "\n")) failure;
      HolbuildStatus.message_stderr
        ("holbuild: exec-action phases (ms): " ^ Diagnostics.phases_text " " "=" (phases @ [("wall", wall_ms)]) ^ "\n");
      (* The worker reports the result as soon as it is written, so
         what follows is off the client's path. *)
      (case result_file of
           SOME path => Base.write_text path text
         | NONE => HolbuildBoundedOutput.print text)
    end

  fun empty_all ({resident_file, resident, root, ...} : ActionRun.t) () =
    (Base.remove_file resident_file;
     resident := Inputs.Resident.fresh resident_file;
     HolbuildRemoveTree.remove_untrusted_strict root)

  fun reset_writable (action_run as {checkpoint_root, writable_dirs, ...} : ActionRun.t) roots =
    (empty_writable action_run HolbuildRemoveTree.remove_untrusted_strict;
     List.app Base.ensure_dir (roots @ (checkpoint_root :: writable_dirs)))

  fun reset_root (action_run as {root, resident_marker, resident_file, resident, ...} : ActionRun.t) () =
    (case if Checkpoints.file_exists resident_marker then Inputs.Resident.read resident_file else NONE of
         SOME records => resident := records
       | NONE => empty_all action_run ();
     reset_writable action_run [root];
     Base.write_text resident_marker "")

  fun verified_toolchain resolve expected kind =
    let
      val tc = resolve ()
        handle e as HolbuildRemoteCache.Unavailable _ => raise e
             | e as Inputs.ActionFailed _ => raise e
             (* Host trust or launch failures are retryable. *)
             | HolbuildActionSandbox.Error msg => raise Inputs.action_failed Inputs.InternalFailure msg
             | e => raise Inputs.action_failed Inputs.ToolchainFailure (General.exnMessage e)
    in
      if HolbuildToolchain.action_toolchain_key tc Base.exact_toolchain_key = expected () then tc
      else raise Inputs.ActionFailed (Inputs.ToolchainFailure, "the toolchain's identity does not match the " ^ kind ^ " text")
    end

  fun read_spec (action_run as {root, remote, options = {spec_sha256, spec_file, ...}, ...} : ActionRun.t) () =
    let
      val _ = phase action_run "reset" (reset_root action_run)
      val spec_path = OS.Path.concat(root, ".holbuild/action-spec")
      (* Only a spec the cache doesn't have is rejected; a failed fetch is
         retryable.  The worker hands over the spec it fetched already
         (--spec-file), which must have the digest it was claimed by. *)
      val _ = phase action_run "spec" (fn () =>
        case spec_file of
             SOME file =>
               let val text = Base.read_text file
               in
                 if HolbuildHash.string_sha256 text = spec_sha256 then Base.write_text spec_path text
                 else Inputs.reject_spec ("the spec file " ^ file ^ " does not have digest " ^ spec_sha256)
               end
           | NONE =>
               case HolbuildRemoteCache.required (fn () =>
                      HolbuildRemoteCache.fetch_unlisted_blob remote {hash = spec_sha256, dst = spec_path}) of
                   HolbuildCacheBackend.Hit => ()
                 | HolbuildCacheBackend.Miss => Inputs.reject_spec ("the cache has no spec " ^ spec_sha256)
                 | HolbuildCacheBackend.Corrupt msg =>
                     raise Inputs.action_failed Inputs.InternalFailure ("cannot fetch the spec: " ^ msg))
    in Base.read_text spec_path end

  fun run_script (action_run as {root, remote, options = {toolchain, ...},
                                 result = {input_key, log_path, ...}, ...} : ActionRun.t) spec_text =
    let
      (* A run's script may load any theory under the root by name, so
         it starts from an empty one, and leaves no records. *)
      val _ = (empty_all action_run (); Base.ensure_dir root; HolbuildActionSandbox.action_write_dirs := NONE;
               check_cancelled action_run ())
      val spec = Run.parse_run_spec spec_text
      val _ = input_key := #run_key spec
      val _ = Run.verify_run_spec spec
    in
      (* The coordinator may have checked the cache already; a run that
         another worker finished since needs no HOL. *)
      if Remote.run_already_done remote (#run_key spec) (#outputs spec) then "cached"
      else
        let
          val _ = check_cancelled action_run ()
          val tc = verified_toolchain
            (fn () => toolchain (#toolchain spec)) (fn () => Run.run_text_value spec "toolchain") "run"
          val log = OS.Path.concat(root, ".holbuild/run.log")
        in
          log_path := log;
          Run.exec_run (phase action_run "hol", phase action_run "publish") (check_cancelled action_run) remote root tc spec log;
          "built"
        end
    end

  fun proof_failed Inputs.ProofFailure = true
    | proof_failed Inputs.TacticTimeoutFailure = true
    | proof_failed _ = false

  fun or_plain ({timing = {phases, ...}, result = {fallback, ...}, ...} : ActionRun.t) attempt plain =
    attempt ()
    handle Inputs.ActionFailed (kind, msg) =>
      if proof_failed kind orelse kind = Inputs.ScriptFailure then
        (HolbuildStatus.message_stderr ("holbuild: pipeline: building plain: " ^ msg ^ "\n");
         phases := ("fallback", 1) :: !phases;
         fallback := SOME msg;
         plain ())
      else raise Inputs.ActionFailed (kind, msg)

  fun start_prefix_preload
      (action_run as {acquire_record, checkpoint_root, cache, root, saved_preload,
                      options = {last_host, share_heaps, deps_heap_only, checkout, answer_before_upload, ...},
                      timing = {hol_phase_start, phases, preload_timing, ...}, ...} : ActionRun.t)
      (spec : Inputs.action_spec) tc light =
    if not last_host orelse not share_heaps orelse deps_heap_only orelse not (isSome light) orelse
       #skip_checkpoints spec
    then ()
    else
      let val action = Inputs.spec_theory_action root spec (Run.cutoff_context spec NONE)
      in
        case Shared.prefix_preload acquire_record (Checkpoints.share_store cache) checkout checkpoint_root tc action of
            NONE => ()
          | SOME {states, predict} =>
              (let
                val stage = Actions.action_stage root action
                val _ = Actions.prepare_theory_stage false (#check_only spec) tc root action
                val state = Base.temp_near (OS.Path.concat (checkpoint_root, "holbuild-preload"))
                val path = state ^ ".sml"
                val gate = state ^ ".release"
                val loaded = state ^ ".loaded"
                val _ = Base.write_text path
                  ("val _ = let fun wait () = if OS.FileSys.access (" ^ HolbuildToolchain.sml_string gate ^
                   ", []) then () else (OS.Process.sleep (Time.fromMilliseconds 1); wait ()) in " ^
                   "TextIO.closeOut (TextIO.openOut " ^ HolbuildToolchain.sml_string loaded ^ "); wait () end;\n")
                val files = path :: map (fn name => OS.Path.concat (stage, name))
                                   ["holbuild-child-policy.sml", Base.script_start_file, "holbuild-export-theory.sml"]
                val choice = ref NONE
                val ready = if answer_before_upload andalso not (#no_checkpoint_saves spec) then
                              SOME (Base.temp_near (OS.Path.concat (stage, "holbuild-failure-ready"))) else NONE
                val stopped = ref false
                val released = ref false
                val mutex = Mutex.mutex ()
                val await_lease = ref (fn () => ())
                val admission = (Cache.admission_totals (), (!Cache.hol_children_admitted, !Cache.hol_children_admission_ms))
                fun prepare () =
                  let val (chosen, start) = predict (#source_file action)
                  in
                    choice := SOME chosen;
                    (Cache.source_load_context (ProofSetup.checkpoint_target_enabled (Inputs.spec_policy spec)) start, Cache.HolState chosen, files)
                  end
                fun child_time (started, ended) =
                  case preload_window action_run () of
                      NONE => 0
                    | SOME (loaded, released) =>
                        let val began = getOpt (Option.map Time.toMilliseconds (!hol_phase_start), started)
                        in LargeInt.max (0, loaded - LargeInt.max (started, began)) + ended - released end
                val started = Time.toNanoseconds (Time.now ())
                val child = Actions.start_in_background
                  (fn () => HolbuildProcessGroup.with_cancellation_token
                    (fn token => Cache.run_hol_files_to_log_prepared
                       {token = SOME token, on_lease = fn await => await_lease := await,
                        child_time = child_time, tools = Option.map (tool_path action_run) (#tool_cache spec),
                        scratch = map (scratch_path action_run) (#scratch_inputs spec), ready = ready, missing_loads = true}
                       tc Cache.theory_child_oom_score stage stage prepare "holbuild-build.log"
                       (SOME (build_log action_run))
                       "hol run failed while building theory script"))
                fun stop () =
                  (Mutex.lock mutex;
                   (if !stopped orelse !released andalso #done child () then ()
                    else
                      (stopped := true; #stop child (); ignore (#wait child ()) handle _ => ();
                       if !released then () else
                         (Cache.last_child_start := NONE; Cache.last_child_end := NONE; Cache.last_child_status := NONE;
                          HolbuildActionSandbox.child_completed := false;
                          if isSome (!choice) then phases := ("preloadmiss", 1) :: !phases else ();
                          !await_lease ())))
                   before Mutex.unlock mutex)
                  handle e => (Mutex.unlock mutex; raise e)
                fun release () =
                  (check_cancelled action_run (); preload_timing := SOME (loaded, Time.now ()); released := true;
                   (Base.write_text gate "" handle e => (released := false; preload_timing := NONE; raise e));
                   phases := ("preloaded", 1) :: !phases)
                val run = {context = fn () => !choice, ready = ready, release = release, stop = stop,
                           active = fn () => not (!stopped) andalso not (#done child ()),
                           child = child, admission = admission}
                val _ = saved_preload := SOME {states = states, deps = #1 (hd states), started = started, run = run}
              in () end
              handle _ => (discard_unselected states []; saved_preload := NONE))
      end

  fun start_early_scan ({root, early_scan, ...} : ActionRun.t) (spec : Inputs.action_spec) =
    if not (LocalBuild.scans_with_proof_ir_plans (Inputs.spec_policy spec)) then ()
    else
      let
        val source_file = Base.in_root root (Inputs.action_source_path (#package spec) (#path (#source spec)))
        val source_text = Base.read_text source_file
        val {wait, stop, ...} =
          Actions.start_in_background (fn () => HolbuildTheorySpans.scan_with_proof_ir_plans source_file source_text)
      in
        early_scan := SOME {source_file = source_file, source_text = source_text, wait = wait, stop = stop}
      end
      (* The scan is only a head start: if the source can't be read
         or no thread started, the build scans after the lookups, and
         says what is wrong. *)
      handle _ => ()

  fun known_light_hash ({light_records, ...} : ActionRun.t) path =
    Option.mapPartial (fn {records, ...} => Inputs.Resident.file_hash records path) (!light_records)

  fun resident_cutoff root spec base_loaded snapshots known_manifest =
    Run.spec_early_cutoff_with
      {dep_hashes = Run.resident_hashes snapshots,
       skip_loaded = {base_loaded = base_loaded, follow = true, known_manifest = known_manifest}}
      root spec

  fun lookup_cutoff (action_run as {root, remote, resident, base_loaded, light_records, timing = {phases, ...}, ...} : ActionRun.t)
      (spec : Inputs.action_spec) forced light =
    phase action_run "cutoff" (fn () =>
      let
        val records = (case light of SOME {records, ...} => [records] | NONE => []) @ [!resident]
        val snapshots = map Inputs.Resident.snapshot records
        val disk_manifest = ref false
        val cutoff = phase action_run "cutofflocal" (fn () =>
          let
            val manifest = Inputs.resident_manifests root (Inputs.theory_spec_deps spec) snapshots
            fun known_manifest path =
              case manifest path of
                  NONE => (disk_manifest := true; NONE)
                | lines => lines
          in
            resident_cutoff root spec (!base_loaded) snapshots known_manifest
          end)
        val cutoff_inputs =
          if !disk_manifest then NONE
          else Option.map (fn {deps_key, ...} => (deps_key, snapshots)) cutoff
        val _ = light_records := Option.map
          (fn {records, hints} => {records = records, hints = hints, cutoff_inputs = cutoff_inputs}) light
        (* Each lookup records only its own elapsed time, including on failure. *)
        val done = ref false
        val earlier = ref (fn () => NONE)
        fun look_up_earlier ({pair_key, ...} : Run.early_cutoff) =
          earlier := (let val entry = HolbuildRemoteCache.get_action remote pair_key in fn () => entry end
                      handle e => fn () => raise e)
        val done_ms = ref NONE and pair_ms = ref NONE
        fun record_lookups () =
          phases := List.mapPartial (fn (name, took) => Option.map (fn ms => (name, ms)) (!took))
                                    [("cutoffdone", done_ms), ("cutoffpair", pair_ms)] @ !phases
        val _ =
          if forced then ()
          else
            finally (fn () => phase action_run "cutoffremote" (fn () =>
                ProofSetup.parallel_all 2 (fn look_up => look_up ())
                  [fn () => timed (fn ms => done_ms := SOME ms) (fn () => done := Inputs.action_already_done (known_light_hash action_run) remote root spec),
                   fn () => Option.app (fn c => timed (fn ms => pair_ms := SOME ms) (fn () => look_up_earlier c)) cutoff])) record_lookups
        fun reuse () =
          Run.reuse_earlier_build (known_light_hash action_run) remote root spec
            {alias = not (#check_only spec) andalso not (isSome light)} (!earlier ())
      in
        (* Only observe the pair lookup's failure if the exact action missed. *)
        (!done orelse (not forced andalso phase action_run "cutoffreuse" reuse), cutoff, !earlier)
      end)

  fun install_light (action_run as {light_records, remote, root, resident, base_loaded, cone_modules, ...} : ActionRun.t) spec (cutoff : Run.early_cutoff option) =
    case !light_records of
        NONE => ()
      | SOME {hints, cutoff_inputs, ...} =>
          let
            val _ = light_records := NONE
            val _ = Inputs.hydrate_steps := []
            val deps_key = Option.map #deps_key cutoff
            fun install () =
              let
                val _ = Inputs.hydrate_action_root remote root (!resident) spec (Inputs.Install hints)
                val installed = Inputs.Resident.snapshot (!resident)
                fun recompute () =
                  Option.map #deps_key (resident_cutoff root spec (!base_loaded) [installed]
                    (Inputs.resident_manifests root (Inputs.theory_spec_deps spec) [installed]))
              in
                Inputs.hydrate_step "hydcutoff" (fn () =>
                  (* With no disk manifest reads, the context is a function
                     of the spec, base modules and these output hashes. *)
                  (case cutoff_inputs of
                       SOME (key, initial) => SOME key = deps_key andalso Run.same_resident_outputs root spec initial installed
                     | NONE => false) orelse
                  Inputs.hydrate_step "hydcutofffull" recompute = deps_key)
              end
          in
            if phase_with_steps action_run "hydrate" Inputs.hydrate_steps install then ()
            else raise Inputs.action_failed Inputs.InternalFailure "the dependencies installed differ from the records the build started from";
            cone_modules := NONE;
            Modules.store_missing_modules := NONE
          end

  fun publish_outline ({outline_snapshot, root, cache, remote, ...} : ActionRun.t) (action : Base.theory_action) policy stage =
    let
      val logical = #logical action
      val key = Modules.outline_action_key (#input_key action)
      fun file name = OS.Path.concat (outline_snapshot, name)
      val _ = Modules.snapshot_outline stage logical outline_snapshot
      val published_sml = file "published.sml"
      val _ = Base.copy_rewriting_path {src = file (logical ^ ".sml"), dst = published_sml,
                                   replacements = Checkpoints.stage_dat_replacements stage logical
                                                    (#data_path (Actions.action_outputs root action))}
      val metadata =
        Cache.read_generated_load_metadata {parents_report = file "holbuild-theory-parents.txt",
                                      mldeps_report = file "holbuild-theory-mldeps.txt"}
    in
      (* An entry left from an earlier outline would stay in its place. *)
      HolbuildCache.remove_action cache key;
      Cache.publish_theory_cache (Cache.cache_warning_subject logical (#source_file action)) key (ProofSetup.tactic_timeout policy)
        (file (logical ^ ".sig")) published_sml (file (logical ^ ".dat")) NONE [] metadata;
      let val manifest = Inputs.local_entry_manifest key
      in
        ignore (Inputs.upload_entry_blobs remote (fn _ => false) manifest);
        case HolbuildRemoteCache.replace_action_unconditionally remote {key = key, text = manifest} of
            HolbuildCacheBackend.Published => ()
          | HolbuildCacheBackend.AlreadyPresent => ()
          | _ => raise Base.Error "the remote cache refused its entry"
      end;
      HolbuildStatus.message_stderr "holbuild: pipeline: published the outline\n";
      (* The worker tells the coordinator, which then lets the theory's
         children be claimed ahead beyond the batch's cap. *)
      Option.app (fn file => Base.write_text (file ^ ".outline") "") (!HolbuildActionSandbox.result_file)
    end
    handle e => Base.warn ("not publishing the outline: " ^ General.exnMessage e)

  fun publish_tools_now ({publication = {tools_first, ...}, ...} : ActionRun.t) () =
    let val publish = !tools_first before tools_first := (fn () => ())
    in publish () handle e => Base.warn ("tool cache publishing failed: " ^ General.exnMessage e) end

  fun restore_checkpoints
      (action_run as {acquire_record, remote, saved_preload, light_records,
                      options = {last_host, ...}, ...} : ActionRun.t)
      spec tc cutoff policy action cone infer_missing (shared, ahead) =
    case (shared, ahead) of
        (SOME ctx, NONE) =>
          let
            (* The restore turns its failures into a fresh
               preload; a failed install fails the action. *)
            val install_failure = ref (NONE : exn option)
            fun install () =
              if Option.isSome (!light_records) then
                ((stop_preloaded action_run (); install_light action_run spec cutoff; true)
                 handle e => (install_failure := SOME e; raise e))
              else false
            val restored =
              (Shared.restore_steps := [];
               Modules.declining_heap := NONE;
               phase_with_steps action_run "restore" Shared.restore_steps (fn () =>
                  Shared.restore_shared_checkpoints_with_preload (keep_preloaded action_run) (stop_preloaded action_run)
                    (Option.map #started (!saved_preload))
                    acquire_record remote ctx (Actions.resumes_from_checkpoints policy action)
                    (* A throwaway run only reads the host's records. *)
                    last_host (not (ProofSetup.checkpoint_saves_enabled policy))
                    (Modules.fetch_heap_modules remote tc)
                    (fn found =>
                       not (#check_only spec) andalso ProofSetup.saves_progress policy andalso
                       Modules.declines_short_heap tc cone install (infer_missing ctx) found)))
              handle e => (Modules.release_heap_decline (); raise e)
          in
            case !install_failure of
                SOME e => raise e
              | NONE => restored
          end
      | _ => Shared.nothing_restored

  fun set_write_modules
      ({remote, publication = {write_modules, ...}, ...} : ActionRun.t) tc cone =
    if !HolbuildActionSandbox.child_completed andalso Shared.module_writer_supported tc
    then write_modules := SOME (fn () => Modules.prepare_module_writer remote tc cone) else ()

  fun clear_publications ({publication = {deferred, stage_failed, tools_first, ...}, ...} : ActionRun.t) =
    (deferred := (fn () => ()); stage_failed := (fn _ => NONE); tools_first := (fn () => ()))

  fun outline_reason (Inputs.ActionFailed (_, msg)) = "built on an outline: " ^ msg
    | outline_reason e = "built on an outline: " ^ General.exnMessage e

  fun outline_failure action_run outlined e =
    if not outlined then raise e else
      (clear_publications action_run;
       raise Inputs.ActionFailed (Inputs.AheadAbandoned, outline_reason e))

  fun run_theory_child
      (action_run as {root, checkpoint_root, resident, cache, remote, acquire_record, light_records, resident_file, cancelled,
                      options = {share_heaps, deps_heap_only, checkout, answer_before_upload, result_file, ...},
                      timing = {phases, preload_timing, ...}, result = {early_result, fallback, peak, ...},
                      publication = {publishing_checkpoints, drop_staged_heap, release_prefix_save, tools_first, deferred, stage_failed, ...}, ...} : ActionRun.t)
      (spec : Inputs.action_spec) tc cutoff (ahead : ahead_build option) pipelined
      {action : Base.theory_action, stage, policy, log_dir, oom_before, cone, outlined} =
    let
      fun module_count_inputs () =
        let
          fun source {stem, target, ...} =
            let
              val path = Base.in_root root stem
              val record = case Inputs.Resident.theory (!resident) path of
                               NONE => Option.mapPartial (fn {records, ...} => Inputs.Resident.theory records path) (!light_records)
                             | found => found
            in Option.map (fn {source, ...} => stem ^ " " ^ target ^ " " ^ source) record end
          val deps = List.mapPartial source (#deps spec)
        in
          if length deps = length (#deps spec)
          then SOME (List.mapPartial (fn Base.LoadTheory name => SOME ("load=" ^ name) | _ => NONE) (#loads spec) @ deps)
          else NONE
        end
      fun resident_cone () =
        if Option.getOpt (Option.map (null o Inputs.Resident.keys o #records) (!light_records), true)
        then Modules.cone_module_names tc cone
        else NONE
      fun infer_missing (ctx : Shared.shared_context) =
        Modules.inferred_heap_missing tc (#heap_key ctx) module_count_inputs resident_cone
      (* A child loading ahead can write the source by now. *)
      val original_source =
        case ahead of SOME {source_text, ...} => source_text | NONE => Base.read_text (#source_file action)
      val source_text =
        if not pipelined orelse ProofSetup.proof_steps_enabled policy then original_source
        else
          LocalBuild.deferred_source (ProofSetup.has_suspension_pruning tc) original_source
            (ProofSetup.discover_theorem_boundaries_strict (#source_file action) original_source)
          handle Base.Error msg => raise Inputs.ActionFailed (Inputs.ScriptFailure, "cannot defer the proofs: " ^ msg)
      val early = take_early_scan action_run policy (#source_file action) source_text
      val checkpoints =
        phase action_run "analyse" (fn () => LocalBuild.action_checkpoints_with early policy checkpoint_root action source_text)
      val _ = Actions.test_pause "HOLBUILD_TEST_BUILD_PAUSE"
      val shared =
        if not share_heaps orelse not (ProofSetup.checkpoint_enabled policy) then NONE
        else
          SOME (Shared.shared_context deps_heap_only checkout cache checkpoint_root tc root policy action checkpoints)
          handle e => (Base.warn ("not sharing heaps: " ^ General.exnMessage e); NONE)
      val _ = Actions.capture_deps_heap := Option.isSome shared
      (* Loading ahead found no heap to restore before it went on. *)
      val restored = restore_checkpoints action_run spec tc cutoff policy action cone infer_missing (shared, ahead)
      val _ = validate_preloaded action_run (#files restored)
      fun count_modules f =
        f () handle e => (Base.warn ("theory modules not counted: " ^ General.exnMessage e); NONE)
      fun captured_missing () = count_modules (fn () =>
        Option.mapPartial (fn {modules, ...} => Option.map
          (fn names => {missing = length (Modules.unstored_modules (map (OS.Path.file o #2) modules) names),
                        cone = length names, infer = SOME o Modules.heap_modules_missing names})
          (resident_cone ())) (!Actions.captured_heap_modules))
      fun restored_missing text = count_modules (fn () =>
        Shared.heap_entry_missing_with (fn text => Option.mapPartial (fn ctx => infer_missing ctx text) shared) text)
      fun heap_phases () =
        deps_heap_phases
          {captured = isSome (!Actions.captured_deps_heap), captured_missing = Option.map #missing o captured_missing,
           restored_missing = restored_missing,
           discarded = !Actions.discarded_deps_heap, preloaded = !Actions.preloaded_deps_heap,
           deps_loaded = Checkpoints.deps_loaded_path (Actions.action_checkpoint_base checkpoint_root action) (#deps_key action)}
          restored
      fun finish_deps_heap_phases () =
        (if !Actions.preloaded_deps_heap then Modules.declining_heap := NONE else Modules.release_heap_decline ();
         if isSome (!early_result) then () else phases := heap_phases () @ !phases)
      fun release_decline_on_error f = f () handle e => (Modules.release_heap_decline (); raise e)
      val _ =
        if not (Option.isSome ahead) andalso not (Option.isSome (#heap restored)) andalso
           not (#check_only spec) andalso not (Option.isSome (!light_records))
        then release_decline_on_error (fn () => Modules.prefetch_modules remote root tc cone)
        else ()
      (* Under --no-checkpoint-saves the action restores shared
         checkpoints but publishes none, nor refreshes an index. *)
      fun publish_line verdict =
        Option.app (fn ctx => Shared.shared_heap_line "publish" (#theory ctx) (#heap_key ctx)
                     (verdict ^ " checkpoints=" ^ Int.toString (!Actions.published_checkpoints))) shared
      fun publish_checkpoints ctx failed mode =
        Shared.publish_shared_checkpoints acquire_record remote ctx restored (captured_missing ()) failed mode
      fun publish_shared failed mode =
        ((if not (!HolbuildActionSandbox.child_completed) then publish_line "unvalidated"
          else if not (ProofSetup.checkpoint_saves_enabled policy) then publish_line "no-checkpoint-saves" else
          case shared of
              SOME ctx =>
                (publishing_checkpoints := true;
                 publish_line (phase action_run "publish" (fn () => publish_checkpoints ctx failed mode)
                               before publishing_checkpoints := false)
                 handle e => (publishing_checkpoints := false; publish_line "failed"; raise e))
            | NONE => ())
         before Actions.drop_heap_snapshot ())
        handle e => (Actions.drop_heap_snapshot (); raise e)
      fun stage_shared attempt =
        if not (!HolbuildActionSandbox.child_completed andalso ProofSetup.checkpoint_saves_enabled policy) then NONE
        else
          case shared of
              NONE => NONE
            | SOME ctx => phase action_run "stage" (fn () =>
                let
                  fun stage_prefix fresh =
                    publish_checkpoints ctx true (Shared.StageOnly (attempt, fresh))
                  fun publish_later mode verdict pending =
                    (deferred := (fn () => publish_shared true mode); publish_line verdict; SOME pending)
                  fun stage_heap ({file, sha}, cleanup) =
                    let val verdict = stage_prefix (SOME sha)
                    in
                      if verdict = "staged" orelse verdict = "no-prefix" then
                        (drop_staged_heap := cleanup;
                         publish_later (Shared.PublishStagedHeap {file = file, sha = sha, attempt = attempt,
                                                          prefix = verdict = "staged"}) "staged-deps" Diagnostics.PendingDeps)
                      else (cleanup (); NONE)
                    end
                in
                  if not (Option.isSome (!early_result)) andalso
                     Option.isSome (!Actions.captured_deps_heap) andalso !Actions.captured_deps_heap <> #heap restored
                  then Option.mapPartial stage_heap (Shared.stage_deps_heap ctx attempt)
                  else if stage_prefix NONE = "staged" then
                    publish_later (Shared.PublishStaged attempt) "staged" Diagnostics.PendingPrefix
                  else NONE
                end)
      (* A load-ahead child is still behind the preload barrier.
         Restore using the dependency outputs before its join lets
         it run the theory script. *)
      val tool_cache = release_decline_on_error (fn () => setup_tool_cache action_run spec cutoff)
      val _ = if isSome ahead then () else release_decline_on_error (fn () => stage_scratch_input action_run spec)
      fun publish_tools completed =
        if completed then Option.app (fn (key, dir, restored) =>
          phase action_run "toolpublish" (fn () =>
            Modules.publish_tool_cache (fn () => !cancelled) remote (Checkpoints.share_store cache) key dir restored))
          tool_cache else ()
      fun publish_failed_tools () =
        if !cancelled orelse ProofSetup.checks_only policy orelse isSome (!early_result) then ()
        else publish_tools (!HolbuildActionSandbox.child_completed)
      val _ = Actions.set_attached_child (Option.map #join ahead)
      fun early_report lock_path record_path {ready, log, resume, detail, timed_out, admission_ms, admission} =
        let
          val ready_at = Time.now ()
          val child_start = Option.map (fn began => began + admission_ms) (!Cache.last_child_start)
          val failure as (kind, msg) =
            Diagnostics.classify_run_failure_with_status (true, NONE) stage log oom_before detail
          (* Classify this as if the already failed proof had just
             exited. A missing input still takes the ordinary retry. *)
          val final = proof_failed kind andalso
            (not timed_out orelse kind = Inputs.TacticTimeoutFailure) andalso
            not (needs_light_rerun action_run spec msg log orelse Diagnostics.lost_restored_file (!resident) root msg log orelse
                 scratch_input_lost action_run ())
          fun report snapshot =
            let
              val capped = Checkpoints.file_size log > Position.fromInt Diagnostics.log_upload_limit
              val _ = if capped then Diagnostics.write_truncated_log log snapshot else Base.copy_binary log snapshot
              val _ = append_to_log snapshot ("holbuild: exec-action failed: " ^ msg)
            in
              if not (Checkpoints.file_exists ready) then () else
                let
                  (* The stable diagnostic lets HOL save the prefix while we upload the log. *)
                  val uploaded = (resume (); phase action_run "log" (fn () => upload_log_from action_run capped snapshot))
                in
                  if isSome uploaded andalso not (!cancelled) then
                    (if ProofSetup.checks_only policy orelse not (isSome tool_cache) then ()
                     else (tools_first := (fn () => publish_tools true); publish_tools_now action_run ());
                     check_cancelled action_run ();
                     report_result action_run {status = "failed", failure = SOME failure, log = uploaded,
                                    pending = SOME Diagnostics.PendingPrefix, early = true, log_path = snapshot,
                                    child_start = child_start, elapsed = ready_at, admission = admission,
                                    extra_phases = heap_phases ()};
                     early_result := SOME failure;
                     Base.write_text (ready ^ ".reported") "")
                  else ()
                end
            end
        in
          if not final orelse !cancelled then ()
          else
            case acquire_record lock_path 0 Posix.IO.F_WRLCK true of
                NONE => ()
              | SOME release =>
                  (release_prefix_save := release;
                   if Checkpoints.file_exists ready andalso not (!cancelled) andalso
                      not (Actions.later_run (Base.read_text record_path) handle _ => false)
                   then with_log_snapshot cache report
                   else ())
        end
      val early_failure =
        case (shared, #heap restored, result_file) of
            (SOME ctx, SOME heap, SOME _) =>
              if answer_before_upload andalso not pipelined andalso not outlined andalso
                 not (Option.isSome (!fallback)) andalso
                 (* The older publication tests pause before staging only. *)
                 not (Option.isSome (OS.Process.getEnv "HOLBUILD_TEST_SHARE_PAUSE")) andalso
                 not (Option.isSome ahead) andalso not (#heap_only ctx) andalso Option.isSome (#entry restored) andalso
                 (OS.FileSys.access (OS.Path.concat (#store ctx, heap), [OS.FileSys.A_WRITE]) handle OS.SysErr _ => false)
              then SOME (early_report (Shared.local_record_lock_path (#store ctx) heap (#record_key ctx))
                                      (Shared.local_record_path (#store ctx) heap (#record_key ctx)))
              else NONE
          | _ => NONE
      fun run_hol () =
        LocalBuild.run_theory_action_checkpoints (check_cancelled action_run) (fn () => preload_timing := NONE)
          early_failure (if pipelined then SOME log_dir else NONE) true policy tc
          root checkpoint_root (Cache.toolchain_base_context tc) action
          {original_source = original_source, script_source = source_text} checkpoints
      val metadata =
        phase action_run "hol" (fn () =>
          if pipelined then LocalBuild.with_outline_watch stage (fn () => publish_outline action_run action policy stage) run_hol
          else run_hol ())
        handle e =>
          (finish_deps_heap_phases ();
           Actions.set_attached_child NONE;
           tools_first := (fn () => ());
           deferred := (fn () =>
             (publish_shared true (if isSome (!early_result) then Shared.PublishEarly else Shared.PublishNow);
              publish_failed_tools ()));
           stage_failed := (fn attempt =>
             case stage_shared attempt of
                 NONE => NONE
               | pending =>
                   (publish_failed_tools (); if !cancelled then NONE else pending));
           (case e of
                Inputs.ActionFailed (Inputs.AheadAbandoned, _) => ()
              | _ => if outlined orelse ProofSetup.checks_only policy orelse isSome (!light_records) then ()
                     else set_write_modules action_run tc cone);
           raise e)
    in
      finish_deps_heap_phases ();
      tools_first := (fn () => if !cancelled orelse ProofSetup.checks_only policy then ()
                              else publish_tools (!HolbuildActionSandbox.child_completed));
      deferred :=
        (fn () =>
           (if ProofSetup.checkpoint_target_enabled policy then publish_shared false Shared.PublishNow
            else (publish_line "non-target"; Actions.drop_heap_snapshot ());
            if !cancelled orelse not (ProofSetup.checkpoint_saves_enabled policy) then () else
            (* After the publish: the checkpoints saved after
               resuming from a failed prefix are its children. *)
            ProofSetup.remove_failed_prefix_checkpoints (#theorem_checkpoints checkpoints)));
      metadata
    end
    handle Base.Error msg =>
      (* The child's exporter may have recorded its peak before
         a later step failed. *)
      (peak := Diagnostics.peak_rss_mb stage;
       if not (!HolbuildActionSandbox.child_completed) then
         raise Inputs.action_failed Inputs.InternalFailure msg
       else
       let
         val log_path = build_log action_run
         val (failure, text) = Diagnostics.classify_run_failure stage log_path oom_before msg
       in
         (* HOL found a file of the root missing, which the hydrate
            left in place: no fault of the proof.  The records can't
            be trusted, so the next action starts from an empty root. *)
         if failure = Inputs.ProofFailure andalso Diagnostics.lost_restored_file (!resident) root msg log_path then
           (Base.remove_file resident_file;
            raise Inputs.ActionFailed (Inputs.InternalFailure, "the action root lost a file the hydrate restored:\n" ^ text))
         (* The child may have failed for want of it; the retry
            fetches it again. *)
         else if proof_failed failure andalso scratch_input_lost action_run () then
           raise Inputs.ActionFailed (Inputs.InternalFailure, "a scratch input left the worker's cache while the action ran:\n" ^ text)
         else raise Inputs.ActionFailed (failure, text)
       end)

  fun check_remote_publication (action_run as {root, remote, ...} : ActionRun.t) spec =
    phase action_run "publish" (fn () => Inputs.check_remote_publication remote root spec)

  fun publish_theory (action_run as {remote, root, ...} : ActionRun.t) (spec : Inputs.action_spec) cutoff =
    phase action_run "check" (fn () =>
      let val data_path = Base.in_root root (#data_path (#outputs spec))
      in
        (* A retry fetches the remote's parents when local copies are stale. *)
        if Inputs.drop_stale_dep_copies false remote (Inputs.theory_spec_deps spec) (Inputs.dat_records_parent data_path)
        then raise Inputs.ActionFailed (Inputs.PublishFailure, "built against out-of-date local copies of its parents")
        else (check_remote_publication action_run spec;
              Option.app (fn {pair_key, ...} => Run.publish_early_cutoff remote pair_key (#input_key spec)) cutoff)
      end)

  fun build_theory
      (action_run as {cache, root, checkpoint_root, cone_modules, saved_preload,
                      options = {share_heaps, deps_heap_only, ...}, result = {peak, ...}, ...} : ActionRun.t)
      (spec : Inputs.action_spec) tc forced cutoff (ahead : ahead_build option) pipelined =
    let
      val cone = action_cone action_run tc {deps = #deps spec, loads = #loads spec}
      val action = Inputs.spec_theory_action root spec (Run.cutoff_context spec cutoff)
      val _ = note_heap_key_inputs action_run tc spec cutoff action
      val _ = (cone_modules := NONE; Modules.store_missing_modules := NONE)
      val policy = Inputs.spec_policy spec
      (* A failed restore can leave outputs and checkpoints for stale parents.
         A forced check-only action keeps the entry it deliberately skipped. *)
      val _ = Option.app (fn _ =>
        (if forced andalso #check_only spec then () else HolbuildCache.remove_action cache (#input_key spec);
         if forced orelse not (ProofSetup.checkpoint_saves_enabled policy) then ()
         else (discard_preloaded action_run []; Checkpoints.remove_checkpoint_family (Actions.action_checkpoint_base checkpoint_root action))))
        (HolbuildCache.get_action cache (#input_key spec))
      val stage = Actions.action_stage root action
      val policy =
        if pipelined then LocalBuild.speculative_policy policy
        else if not share_heaps orelse deps_heap_only then LocalBuild.unshared_checkpoints_policy share_heaps policy
        else policy
      val log_dir = Checkpoints.current_log_dir root (#package spec) (#logical spec)
      val oom_before = Diagnostics.cgroup_oom_kills ()
      val _ =
        (Cache.last_child_status := NONE;
         (* A preloading child already set its start time. *)
         if isSome ahead orelse isSome (!saved_preload) then ()
         else (Cache.last_child_start := NONE; Cache.last_child_end := NONE);
         List.app (fn (_, n) => n := 0) checkpoint_counters;
         Actions.record_blobs := []; Actions.record_attempt := NONE;
         Actions.discarded_deps_heap := false; Actions.preloaded_deps_heap := false)
      val outlined = getOpt (Option.map #outlined ahead, false)
      val generated_metadata =
        run_theory_child action_run spec tc cutoff ahead pipelined
          {action = action, stage = stage, policy = policy, log_dir = log_dir, oom_before = oom_before,
           cone = cone, outlined = outlined}
        handle e => outline_failure action_run outlined e
      val _ = peak := Diagnostics.peak_rss_mb stage
      val cutoff =
        (if not pipelined orelse Checkpoints.file_exists (Base.stage_finalized_marker stage) then ()
         else raise Inputs.ActionFailed (Inputs.ProofFailure, "the pipelined build ended before its deferred proofs were finalized");
         case ahead of SOME {finals, ...} => finals cutoff | NONE => cutoff)
        handle e => outline_failure action_run outlined e
      val _ =
        if not pipelined then ()
        else
          Actions.install_theory_stage (check_cancelled action_run) true policy
            {stage = stage, logical = #logical action, source_file = #source_file action,
             input_key = #input_key action, outputs = Actions.action_outputs root action, staged_extra_outputs = [],
             generated_metadata = generated_metadata, log_dir = log_dir}
    in
      if ProofSetup.checks_only policy then ()
      else (publish_theory action_run spec cutoff; set_write_modules action_run tc cone);
      "built"
    end

  fun build_light (action_run as {light_records, remote, root, saved_preload,
       timing = {preload_timing, phases, ...}, publication = {write_modules, ...}, ...} : ActionRun.t) (spec : Inputs.action_spec) tc forced cutoff =
    let
      (* A child on every dependency installed finds what a full install
         gives, and writes no more than one. *)
      fun before_preload () =
        (install_light action_run spec cutoff;
         Base.report_missing_loads := false;
         if #check_only spec then ()
         else Modules.prefetch_modules remote root tc (action_cone action_run tc {deps = #deps spec, loads = #loads spec}))
      (* A file a full install gives: one of a dependency's, by its
         stem's name, wherever the script looked for it.  A file no
         dependency has stays missing on a full install. *)
      fun after_pass log =
        if isSome (!light_records) andalso Diagnostics.log_names_missing_file (dependency_file spec) log then raise LightRerun
        else if #check_only spec then ()
        else install_light action_run spec cutoff
      fun set_hooks preload passed report =
        (Base.before_fresh_preload := preload; Base.after_child_passed := passed; Base.report_missing_loads := report)
      fun clear_hooks () = set_hooks (fn () => ()) (fn _ => ()) false
      fun light_build () =
        (set_hooks before_preload after_pass true;
         finally (fn () => build_theory action_run spec tc forced cutoff NONE false) clear_hooks)
      (* Nothing of the light run is kept: its failure, checkpoints and
         publications were of a script that lacked a file. *)
      fun rerun () =
        (stop_preloaded action_run (); saved_preload := NONE; Actions.set_preloaded_child NONE; preload_timing := NONE;
         clear_publications action_run;
         write_modules := NONE;
         Actions.drop_heap_snapshot ();
         reset_writable action_run [];
         install_light action_run spec cutoff;
         phases := ("lightrerun", 1) :: !phases;
         build_theory action_run spec tc forced cutoff NONE false)
    in
      light_build ()
      handle LightRerun => rerun ()
           | e as Inputs.ActionFailed (kind, msg) =>
               if proof_failed kind andalso
                  needs_light_rerun action_run spec msg (build_log action_run)
               then rerun ()
               else raise e
    end

  fun run_plain_scanning (action_run as {remote, root, resident, options = {share_heaps, ...}, ...} : ActionRun.t)
      (spec : Inputs.action_spec) tc forced pipelined =
    let
      val _ = Inputs.hydrate_steps := []
      (* A check-only action, or a target, which resumes from a checkpoint
         when it can, reads no dependency file then: they are installed
         only when it doesn't, or once it passes (build_light). *)
      val light_hydrate =
        not forced andalso not pipelined andalso not (#install_dependencies_first spec) andalso
        (#check_only spec orelse (#checkpoint_target spec andalso not (#skip_checkpoints spec) andalso share_heaps))
      val light = phase_with_steps action_run "hydrate" Inputs.hydrate_steps (fn () =>
        Inputs.hydrate_action_root remote root (!resident) spec (if light_hydrate then Inputs.Light else Inputs.Full))
      val _ = start_prefix_preload action_run spec tc light
      val _ = start_early_scan action_run spec
      val (done, cutoff, earlier) = lookup_cutoff action_run spec forced light
      fun build pipelined () = build_theory action_run spec tc forced cutoff NONE pipelined
      fun restored_again () =
        not (isSome light) orelse
        phase action_run "cutoff" (fn () =>
          Inputs.action_already_done (known_light_hash action_run) remote root spec orelse
          Run.reuse_earlier_build (known_light_hash action_run) remote root spec {alias = true} (earlier ()))
    in
      if done then
        (* A locally cached entry still needs verified parents and a remote publication. *)
        (discard_preloaded action_run [];
         install_light action_run spec cutoff;
         if #check_only spec then "cached"
         else if restored_again () then
           (phase action_run "check" (fn () => check_remote_publication action_run spec);
            "cached")
         else build false ())
      else if pipelined then or_plain action_run (build true) (build false)
      else if isSome light then build_light action_run spec tc forced cutoff
      else build false ()
    end

  fun run_plain (action_run as {saved_preload, ...} : ActionRun.t) spec tc forced pipelined =
    finally (fn () => run_plain_scanning action_run spec tc forced pipelined) (fn () =>
      (stop_early_scan action_run (); stop_preloaded action_run (); Actions.set_preloaded_child NONE; saved_preload := NONE))

  fun cached remote key = isSome (HolbuildRemoteCache.get_action remote key)

  fun load_ahead (action_run as {cache, remote, root, resident, ahead_staging, outline_staging, base_loaded,
       options = {share_heaps, deps_heap_only, ...}, timing = {phases, ...}, ...} : ActionRun.t) (spec : Inputs.action_spec) (tc : HolbuildToolchain.t) late pipelined =
    let
      val package = #package spec
      fun abandon msg = raise Inputs.ActionFailed (Inputs.AheadAbandoned, msg)
      val present = List.filter (fn {key, ...} => not (List.exists (fn (dep, _) => #key dep = key) late)) (#deps spec)
      fun file {path, sha256, ...} = {hash = sha256, dst = Base.in_root root (Inputs.action_source_path package path)}
      val _ = Inputs.hydrate_steps := []
      val _ = phase_with_steps action_run "hydrate" Inputs.hydrate_steps (fn () =>
        Inputs.hydrate_spec_deps remote root (!resident)
          (Inputs.own_scratch spec :: map (fn ({stem, key, ...}, _) => (stem, key)) late)
          (map file (#source spec :: #inputs spec))
          {libraries = #libraries spec, deps = present, libs = #libs spec, orders = #orders spec}
          (fn () => Inputs.spec_direct_dep spec) Inputs.Full)
      (* A dependency built on an earlier build of a late parent names it
         in its manifest; its parents are checked by a plain build. *)
      val _ =
        List.app
          (fn {stem, target, ...} =>
             let val uo = Base.in_root root stem ^ ".uo"
             in
               if Checkpoints.file_exists uo andalso List.exists
                    (fn line => List.exists (fn (dep, _) => line = OS.Path.file (#stem dep) orelse
                                                            line = Base.in_root root (#stem dep)) late)
                    (String.tokens (fn c => c = #"\n") (Base.read_text uo))
               then abandon ("dependency " ^ target ^ " was built on an earlier build of a late parent")
               else ()
             end)
          present
      (* What the cutoff and the parent checks read, by the paths a plain
         build has: the hydrate's records, and the late parents' files,
         hashed as they arrive. *)
      val hashes = ref (Binarymap.mkDict String.compare)
      fun record path hash = hashes := Binarymap.insert (!hashes, path, hash)
      fun known_hash path =
        case Binarymap.peek (!hashes, path) of
            SOME hash => SOME hash
          | NONE => Inputs.Resident.file_hash (!resident) path
      fun hash_of path =
        case known_hash path of
            SOME hash => hash
          | NONE => raise Base.Error ("no hash recorded for " ^ path)
      (* The late parents' manifests in the root are stand-ins until they arrive. *)
      fun ahead_cutoff () =
        Run.spec_early_cutoff_with
          {dep_hashes = Run.dep_hashes_with hash_of hash_of,
           skip_loaded = {base_loaded = !base_loaded, follow = false, known_manifest = fn _ => NONE}}
          root spec
      val source_text = Base.read_text (Base.in_root root (Inputs.action_source_path package (#path (#source spec))))
      val _ = Option.app (ignore o (prepare_tool_cache_dir action_run)) (#tool_cache spec)
      val _ = stage_scratch_input action_run spec
      (* The stage's names don't depend on the deps context. *)
      val action = Inputs.spec_theory_action root spec (Run.cutoff_context spec NONE)
      val stage = Actions.action_stage root action
      val dir = Base.in_root root ".holbuild/ahead"
      val _ = (Actions.prepare_theory_stage pipelined false tc root action; Base.remove_tree dir; Base.ensure_dir dir)
      val dir = OS.FileSys.fullPath dir
      val staging = ahead_staging
      val _ = List.app (fn dir => (HolbuildRemoveTree.remove_untrusted_strict dir; Base.ensure_dir dir))
                       [staging, outline_staging]
      fun fetch_spec (dep as {stem, ...} : {target : string, stem : string, key : string}, parent_sha) =
        let
          val name = OS.Path.file stem
          val parent_spec = OS.Path.concat (staging, name ^ ".spec")
        in
          case HolbuildRemoteCache.required (fn () =>
                 HolbuildRemoteCache.fetch_unlisted_blob remote {hash = parent_sha, dst = parent_spec}) of
              HolbuildCacheBackend.Hit => ()
            | _ => abandon ("the cache has no spec " ^ parent_sha ^ " for " ^ name);
          (dep, Inputs.parse_action_spec (Base.read_text parent_spec))
        end
      val late = map fetch_spec late
      (* The late parents each late parent depends on.  Dependencies are
         transitive, so an ancestor has fewer: ordered by their count, each
         comes after its ancestors, in the claim's order otherwise. *)
      fun late_ancestors ((_, parent) : {target : string, stem : string, key : string} * Inputs.action_spec) =
        List.filter (fn ({key, ...}, _) => List.exists (fn dep => #key dep = key) (#deps parent)) late
      val late =
        List.concat
          (List.tabulate (length late, fn n => List.filter (fn parent => length (late_ancestors parent) = n) late))
      fun marker name = OS.Path.concat (dir, name)
      val launch =
        Scheduling.prepare_ahead_child tc root (#loads spec)
          {stage = stage, dir = dir,
           share = not pipelined andalso share_heaps andalso ProofSetup.saves_progress (Inputs.spec_policy spec) andalso
                   Checkpoints.env_bool "HOLBUILD_SHARE_COMMON_DATA" true}
      val outcome : exn option option ref = ref NONE
      val started = Time.now ()
      val admission_before = !HolbuildMachineMemory.admission_ms
      val _ = Modules.prefetch_modules remote root tc
        (Modules.cached_module_cone (ref NONE) (installed_parents action_run) root tc {deps = #deps spec, loads = #loads spec})

      val _ =
        Thread.fork
          (fn () =>
              launch outcome (fn () =>
                {load_context = Cache.source_load_context (not pipelined andalso #checkpoint_target spec) "cold",
                 base_context = Cache.toolchain_base_context tc,
                 log = build_log action_run}),
           [])
      fun child_done () = Scheduling.ahead_child_done outcome
      fun stop_child () = if child_done () then () else (HolbuildToolchain.cleanup_active_children (); Scheduling.await_ahead_child outcome)
      val arrivals = ref ([] : (string * Time.time) list)
      val released = ref (NONE : Time.time option)
      val waited_ms = ref (0 : LargeInt.int)
      (* aheadwait: the time the child spent in its waits, each from its
         entry (waiting-P, finishing) to its marker (or to now, for one
         still waiting); aheadload: the rest of its preload, less its wait
         for admission, which holadmit reports. *)
      fun record_timings () =
        let
          val now = Time.now ()
          fun entered name = if Checkpoints.file_exists (marker name) then SOME (OS.FileSys.modTime (marker name)) else NONE
          fun ms (a, b) = LargeInt.max (0, Time.toMilliseconds (Time.- (a, b)))
          fun waited (name, ended) = case entered name of SOME t => ms (ended, t) | NONE => 0
          val parents =
            map (fn (dep, _) =>
                   let val name = OS.Path.file (#stem dep)
                   in waited ("waiting-" ^ name, getOpt (Option.map #2 (List.find (fn (n, _) => n = name) (!arrivals)), now)) end)
                late
          val wait = List.foldl op+ (waited ("finishing", getOpt (!released, now))) parents
          (* The child is the only one this process admits meanwhile. *)
          val admission = !HolbuildMachineMemory.admission_ms - admission_before
        in
          waited_ms := wait;
          phases := ("aheadwait", wait) ::
                    ("aheadload", LargeInt.max (0, ms (getOpt (!released, now), started) - wait - admission)) :: !phases
        end
      val deadline = Time.+ (started, !Modules.ahead_wait_limit)
      fun stopped what = (record_timings (); abandon (Scheduling.stopped_ahead_child marker outcome what))
      fun wait_until ready interval =
        Scheduling.wait_for_ahead
          {ready = ready, outcome = outcome, check = check_cancelled action_run,
           stopped = fn () => stopped "before its parents arrived",
           pause = fn () =>
             if Time.>= (Time.now (), deadline) then abandon "a late parent did not arrive in time"
             else OS.Process.sleep interval}
      val resolver = Inputs.spec_resolver (Inputs.theory_spec_deps spec)
      fun resolve name = Option.map (fn (s, order) => (Base.in_root root s, order)) (resolver name)
      fun lib_load load = if CharVector.exists (fn c => c = #"/") load then Base.in_root root load else load
      fun stand_in base parents_memo ({stem, ...} : {target : string, stem : string, key : string}, parent : Inputs.action_spec) =
        let
          val name = OS.Path.file stem
          val parent_source = OS.Path.concat (staging, name ^ ".source")
          (* Missing only for loading ahead: a plain run never fetches it. *)
          val _ =
            Inputs.fetch_spec_blob remote {hash = #sha256 (#source parent), dst = parent_source}
            handle Inputs.ActionFailed (Inputs.InputMissing _, msg) => abandon ("cannot fetch the source of " ^ name ^ ": " ^ msg)
          val predicted =
            LocalBuild.predicted_theory_loads
              {root = root, cwd = OS.FileSys.fullPath stage, holdir = OS.FileSys.fullPath (#holdir tc), base = base,
               resolve = resolve, parents_memo = parents_memo,
               parent = {logical = #logical parent, loads = #loads parent,
                         lib_manifests = map (fn {stem, suffix, loads, ...} =>
                                                (Base.in_root root stem ^ suffix, map lib_load loads))
                                             (#libs parent)},
               source_text = Base.read_text parent_source}
        in
          LocalBuild.write_stand_in {dir = dir, name = name, stem = Base.in_root root stem, predicted = predicted}
        end
        handle e as Inputs.ActionFailed _ => raise e
             | e as HolbuildRemoteCache.Unavailable _ => raise e
             | e => abandon ("cannot predict the load manifest of " ^ OS.Path.file stem ^ ": " ^ General.exnMessage e)
      val outlined = ref ([] : string list)
      val ignored = ref ([] : string list)
      fun is_outlined key = List.exists (fn k => k = key) (!outlined)
      fun replace ({stem, key, ...}, _) suffix =
        let
          val staged = Base.in_root (if is_outlined key then outline_staging else staging) stem ^ suffix
          val base = Base.in_root root stem ^ suffix
        in Base.copy_binary staged base; Base.copy_binary staged (Base.hfs_remapped_path base) end
      fun await_preload () =
        if Checkpoints.file_exists (marker "finishing") orelse child_done () then ()
        else (check_cancelled action_run (); Scheduling.ahead_pause (); await_preload ())
      val arrived = ref ([] : string list)
      (* Restores the entry KEY of a late parent, its own or its outline's,
         in DIR: true if it records the parents the root has. *)
      fun restore_late dir ({target, stem, ...} : {target : string, stem : string, key : string}) key =
        let
          val staged = Base.in_root dir stem
          val _ =
            (Base.ensure_parent staged;
             HolbuildRemoteCache.required (fn () =>
               Inputs.restore_spec_theory_in remote {files = dir, named = root} resolver
                 {key = key, subject = target, stem = stem, extra_outputs = NONE, requested_timeout = NONE}))
            handle e as HolbuildRemoteCache.Unavailable _ => raise e
                 | e as Inputs.ActionFailed (Inputs.DiskFailure, _) => raise e
                 | e as Inputs.ActionFailed (Inputs.InternalFailure, _) => raise e
                 | e => raise Inputs.action_failed (Inputs.InputMissing ["theory " ^ key])
                                ("dependency " ^ target ^ " (" ^ key ^ ") is not restorable from the cache: " ^
                                 General.exnMessage e)
          val recorded = Actions.parse_dat_parent_hashes (Actions.read_dat_header (staged ^ ".dat"))
        in
          List.all
            (fn dep =>
               case Binarymap.peek (recorded, Actions.theory_name_from_logical (#2 (Inputs.target_name (#target dep)))) of
                   NONE => true
                 | SOME hash => known_hash (Base.in_root root (#stem dep) ^ ".dat") = SOME hash)
            (#deps spec)
        end
      (* Puts the entry of STEM restored in DIR in the action root,
         recording its files' hashes. *)
      fun place dir stem =
        let
          val staged = Base.in_root dir stem
          val base = Base.in_root root stem
          fun copy suffix =
            if not (Checkpoints.file_exists (staged ^ suffix)) then () else
            (Base.copy_binary (staged ^ suffix) (base ^ suffix);
             if Checkpoints.file_exists (Base.hfs_remapped_path (staged ^ suffix)) then
               (Base.ensure_parent (Base.hfs_remapped_path (base ^ suffix));
                Base.copy_binary (Base.hfs_remapped_path (staged ^ suffix)) (Base.hfs_remapped_path (base ^ suffix)))
             else ())
        in
          record (base ^ ".dat") (Checkpoints.hol_dat_hash (staged ^ ".dat"));
          List.app (fn suffix => record (base ^ suffix) (HolbuildHash.file_sha256 (staged ^ suffix)))
            [".sig", ".sml", ".ui", ".uo"];
          List.app copy [".dat", ".sig", ".sml", ".tr.gz"]
        end
      fun arrive_from dir ({stem, key, ...} : {target : string, stem : string, key : string}) =
        let val name = OS.Path.file stem
        in
          place dir stem;
          Scheduling.deliver_ahead_parent marker (Base.in_root dir stem) name;
          arrived := key :: !arrived;
          arrivals := (name, Time.now ()) :: !arrivals;
          touch_scratch_blobs action_run ()
        end
      fun arrive (dep as {target, key, ...}, _) =
        if restore_late staging dep key then arrive_from staging dep
        else abandon ("dependency " ^ target ^ " does not match its parents")
      (* An outline that can't be restored or doesn't match the parents
         in the root is ignored: the child waits for the entry. *)
      fun arrive_outline (dep as {key, ...}, _) =
        let val outline = Modules.outline_action_key key
        in
          (* A copy the host kept may be of an earlier outline. *)
          HolbuildCache.remove_action cache outline;
          if restore_late outline_staging dep outline then (arrive_from outline_staging dep; outlined := key :: !outlined)
          else ignored := key :: !ignored
        end
        handle Inputs.ActionFailed (Inputs.InputMissing _, _) => ignored := key :: !ignored
      (* A late parent arrives after its late ancestors, whose .dat hashes
         its own .dat is checked against.  An outline arrives only while
         the entry is not in. *)
      fun poll () =
        (List.app (fn parent as (dep, _) =>
                     if List.exists (fn k => k = #key dep) (!arrived) orelse
                        not (List.all (fn ({key, ...}, _) => List.exists (fn k => k = key) (!arrived))
                                      (late_ancestors parent))
                     then ()
                     else if cached remote (#key dep) then arrive parent
                     else if pipelined andalso not (List.exists (fn k => k = #key dep) (!ignored)) andalso
                             cached remote (Modules.outline_action_key (#key dep))
                     then arrive_outline parent
                     else ())
                  late;
         length (!arrived) = length late)
      (* The late parents loaded from their outlines, now from their own
         entries, each checked against its parents and then against the
         outline the child loaded (export_mismatch); and CUTOFF, the deps
         context the outlines gave, for these.  Any of it failing
         abandons the action, which builds again plain. *)
      (* finalswait: the time the child, its run done, waited for the
         final entries of the parents it loaded from outlines, also when
         a wait gives the attempt up. *)
      val finals_waited = ref (0 : LargeInt.int)
      fun finals cutoff =
        if null (!outlined) then cutoff
        else
          (List.app
             (fn (dep as {target, stem, key}, _) =>
                let
                  fun await () =
                    (check_cancelled action_run ();
                     if cached remote key then ()
                     else if Time.>= (Time.now (), deadline) then abandon ("the entry of " ^ target ^ " did not arrive in time")
                     else (OS.Process.sleep Modules.ahead_poll_interval; await ()))
                  fun files dir =
                    let val staged = Base.in_root dir stem
                    in
                      {sig_path = staged ^ ".sig", sml_path = staged ^ ".sml", data_path = staged ^ ".dat",
                       uo_lines = fn () => LocalBuild.lines_of (Base.read_text (staged ^ ".uo"))}
                    end
                in
                  if not (is_outlined key) then ()
                  else
                    (timed (fn ms => finals_waited := !finals_waited + ms) await;
                     if restore_late staging dep key then ()
                     else abandon ("dependency " ^ target ^ " does not match its parents");
                     case LocalBuild.export_mismatch (files staging) (files outline_staging) of
                         SOME why => abandon ("the outline of " ^ target ^ " failed the gate: " ^ why)
                       | NONE => place staging stem)
                end)
             late
           handle e => (phases := ("finalswait", !finals_waited) :: !phases; raise e);
           phases := ("finalswait", !finals_waited) :: ("outlined", LargeInt.fromInt (length (!outlined))) :: !phases;
           ahead_cutoff ())
      fun continue_ahead () =
        let
          val cutoff =
            (wait_until (fn () => Checkpoints.file_exists (marker "base-loaded")) (Time.fromMilliseconds 50);
             Scheduling.publish_ahead_stand_ins marker stand_in late;
             wait_until poll Modules.ahead_poll_interval;
             ahead_cutoff ())
          val built_action =
            Inputs.spec_theory_action root spec (Run.cutoff_context spec cutoff)
          val _ = note_heap_key_inputs action_run tc spec cutoff built_action
          (* What a plain build would take instead of running the script:
             the action's own entry, an earlier build's, a shared heap
             (whose checkpoints may resume inside the script), or a failed
             prefix a theory with no heap shared.  A plain run starts over
             from an empty root. *)
          val shared_key = Shared.shared_heap_key tc root built_action
          val policy = Inputs.spec_policy spec
          val probes_shared = share_heaps andalso ProofSetup.checkpoint_enabled policy
          val built =
            Inputs.action_built remote spec orelse
            (* Only an earlier build's key: a record naming the action's
               own key is what action_built judged. *)
            (case cutoff of
                 SOME {pair_key, ...} =>
                   Option.isSome (Option.mapPartial (Run.earlier_build_key spec)
                                    (HolbuildRemoteCache.get_action remote pair_key))
               | NONE => false)
          val heap_label = #package built_action ^ ":" ^ #logical built_action
          val heap_hit =
            not built andalso probes_shared andalso
            (Option.isSome (Shared.read_heap_entry remote shared_key)
             handle e as HolbuildRemoteCache.Unavailable _ =>
               (Shared.shared_heap_line "lookup" heap_label shared_key "unavailable"; raise e))
          (* Probed only when no build was found to reuse.  The line is
             the heap's: a failed prefix published without one is a miss.
             On a hit the plain build that follows reports its own lookup. *)
          val _ =
            if probes_shared andalso not built then
              Shared.shared_heap_line "lookup" heap_label shared_key (if heap_hit then "hit" else "miss")
            else ()
          val hit =
            built orelse heap_hit orelse
            (probes_shared andalso not deps_heap_only andalso
             Actions.resumes_from_checkpoints policy built_action andalso
             (* Only a restore that checks its key= line records its blobs. *)
             Option.isSome (HolbuildRemoteCache.revalidating (fn () =>
                              HolbuildRemoteCache.fetch_action remote
                                (Shared.shared_standalone_key shared_key built_action))))
          (* The root's records still hold: the child wrote none of it,
             and the stems written here are the hydrate's scratch. *)
          fun restart () =
            (stop_child ();
             reset_writable action_run [];
             run_plain action_run spec tc false false)
          fun joined () =
            (record_timings ();
             (* holload leaves out the waits aheadwait reports. *)
             Cache.last_child_start := Option.map (fn start => start + !waited_ms) (!Cache.last_child_start);
             Cache.hol_children_ms := NONE)
          fun join () =
            (await_preload ();
             if Checkpoints.file_exists (marker "finishing") then () else stopped "before the end of its preload";
             Scheduling.finish_ahead_child marker outcome late
               {replace = replace,
                released = fn () => released := SOME (Time.now ()), joined = joined, abandon = abandon})
          fun build_ahead pipelined =
            build_theory action_run spec tc false cutoff
              (SOME {source_text = source_text, outlined = not (null (!outlined)), finals = finals, join = join})
              pipelined
        in
          (* What a hit takes may not be what the parents' outlines
             suggest: the action builds plain once they are built. *)
          if hit then
            (stop_child (); record_timings ();
             if null (!outlined) then
               (HolbuildStatus.message_stderr "holbuild: loading ahead found a build to reuse; building plain\n"; restart ())
             else abandon "loading ahead found a build to reuse on its parents' outlines")
          else if pipelined andalso null (!outlined) then or_plain action_run (fn () => build_ahead true) restart
          else build_ahead pipelined
        end
    in
      (* The child never outlives the run, whatever stops it before the
         build joins the child; after that, stopping it does nothing.  Any
         failure once an outline is loaded gives the action up. *)
      continue_ahead ()
      handle e =>
        (stop_child ();
         case e of
             Inputs.ActionFailed (Inputs.AheadAbandoned, _) => raise e
           | _ => if null (!outlined) then raise e else abandon (outline_reason e))
    end

  fun run_ahead (action_run as {remote, options = {ahead_parents, ...}, ...} : ActionRun.t) (spec : Inputs.action_spec) tc pipelined =
    let
      fun dependency key =
        case List.find (fn dep => #key dep = key) (#deps spec) of
            SOME dep => dep
          | NONE => Inputs.reject_spec ("ahead parent " ^ key ^ " is not a dependency of the action")
      val named = map (fn {input_key, spec_sha256} => (dependency input_key, spec_sha256)) ahead_parents
      val _ = if Inputs.action_built remote spec then raise Inputs.ActionFailed (Inputs.AheadAbandoned, "the action is built already")
              else ()
      val late = List.filter (fn (dep, _) => not (cached remote (#key dep))) named
    in
      if null late then run_plain action_run spec tc false pipelined
      else if #check_only spec then
        raise Inputs.ActionFailed (Inputs.AheadAbandoned, "a check-only action does not load ahead of its parents")
      else load_ahead action_run spec tc late pipelined
    end

  fun run_theory (action_run as {root, writable_dirs, base_loaded, options = {toolchain, pipeline, ahead_parents, ...},
       result = {theory_action, input_key, log_path, log_required, ...}, ...} : ActionRun.t) spec_text =
    let
      val _ = theory_action := true
      val _ = HolbuildActionSandbox.action_write_dirs := SOME writable_dirs
      val spec = Inputs.parse_action_spec spec_text
      val _ = input_key := #input_key spec
      val _ = Inputs.verify_action_spec spec
      (* Names the build log, so only once the names are known safe. *)
      val _ = log_path := Checkpoints.current_build_log (Checkpoints.current_log_dir root (#package spec) (#logical spec))
      val _ = Base.source_load_timing_option := #source_load_timing spec
      val forced = #force spec orelse #trace_steps spec
      val _ = log_required := forced
      val _ = Cache.publish_builds_remotely := false
      val tc = verified_toolchain
        (fn () => phase action_run "toolchain" (fn () => toolchain (#toolchain spec)))
        (fn () => Inputs.action_text_value spec "toolchain") "action"
      (* The client marks what only it knows (targets, --all-checkpoints);
         what the spec shows is checked here too, so an ineligible spec builds plain. *)
      val pipelined =
        pipeline andalso #pipeline spec andalso not forced andalso null (#extra_outputs spec) andalso
        not (#check_only spec) andalso
        (not (#proof_steps spec) orelse #new_ir spec) andalso LocalBuild.has_context_tactics tc
      val _ = base_loaded := Run.base_loaded_modules tc
    in
      if forced orelse null ahead_parents then run_plain action_run spec tc forced pipelined else run_ahead action_run spec tc pipelined
    end

  fun attempt (action_run as {cancelled, ...} : ActionRun.t) =
    let
      val result =
        ((let val spec_text = read_spec action_run ()
          in
            if String.isPrefix (Remote.run_spec_header ^ "\n") spec_text then run_script action_run spec_text
            else run_theory action_run spec_text
          end, NONE)
         handle Inputs.ActionFailed failure => ("failed", SOME failure)
              | HolbuildRemoteCache.Unavailable msg => ("failed", SOME (Inputs.classify_failure Inputs.UnavailableFailure msg))
              | e => ("failed", SOME (Diagnostics.exception_failure e)))
    in
      if !cancelled then ("failed", SOME (Inputs.UnavailableFailure, "interrupted")) else result
    end

  fun sweep ({cache, options = {cache_cap, ...}, ...} : ActionRun.t) checkpoint_root refresh =
    let val {limit_bytes, reserve_bytes, min_free_bytes} = cache_cap
    in
      WorkerCache.enforce_worker_cache_cap
        {cache = cache, checkpoint_root = checkpoint_root, limit_bytes = limit_bytes,
         reserve_bytes = reserve_bytes, min_free_bytes = min_free_bytes, refresh = refresh}
    end

  fun publish_deferred ({publication = {deferred, ...}, ...} : ActionRun.t) () =
    !deferred () handle e => Base.warn ("deferred publishing failed: " ^ General.exnMessage e)

  fun record_share ({timing = {phases, ...}, ...} : ActionRun.t) ms =
    phases := ("share", ms) :: !phases

  fun share_failed (action_run as {publication = {deferred, ...}, ...} : ActionRun.t) () =
    timed (record_share action_run) (fn () =>
      (Actions.test_pause "HOLBUILD_TEST_UPLOAD_PAUSE";
       publish_deferred action_run (); deferred := (fn () => ());
       publish_tools_now action_run ()))

  fun log_failure_kind ({result = {log_unavailable, ...}, ...} : ActionRun.t) () =
    if !log_unavailable then Inputs.UnavailableFailure else Inputs.PublishFailure

  fun report_outcome (action_run as {cancelled, attempt_id, options = {answer_before_upload, ...},
       publication = {stage_failed, release_prefix_save, drop_staged_heap, ...}, result = {early_result, fallback, log_required, ...}, ...} : ActionRun.t) status normal_failure =
    let
      val reported = Option.isSome (!early_result)
      val failure = if reported then !early_result else normal_failure
      (* A plain rerun overwrote the log from the pipelined attempt. *)
      val _ =
        if reported orelse not (!HolbuildActionSandbox.child_completed) then () else
        (Option.app (fn msg => append_to_log (build_log action_run) ("holbuild: pipeline: building plain: " ^ msg)) (!fallback);
         Option.app (fn (_, msg) => append_to_log (build_log action_run) ("holbuild: exec-action failed: " ^ msg)) failure)
      val log = if reported then NONE else phase action_run "log" (upload_log action_run)
      (* The share pause holds after log upload and before staging.
         Upload the log before checkpoints can trip the cache breaker.
         Interrupted actions report before sharing because the worker
         can kill them shortly after cancellation. *)
      val _ = if not reported andalso Option.isSome failure andalso not (!cancelled)
              then Actions.test_pause "HOLBUILD_TEST_SHARE_PAUSE" else ()
      val staged =
        if answer_before_upload andalso Option.isSome failure andalso not (!cancelled) then
          timed (record_share action_run) (fn () =>
            !stage_failed attempt_id
            handle e => (Base.warn ("could not stage shared checkpoints: " ^ General.exnMessage e); NONE))
        else NONE
      val _ = !release_prefix_save ()
      val pending = if reported then SOME Diagnostics.PendingPrefix else staged
      val _ =
        if Option.isSome failure andalso not (!cancelled) andalso not (Option.isSome pending)
        then share_failed action_run () else ()
      (* A final failure's log is its only diagnostic. *)
      val failure =
        if reported then failure else
        case (failure, log) of
            (SOME (kind, msg), NONE) =>
              if List.exists (fn final => kind = final)
                   [Inputs.ProofFailure, Inputs.TacticTimeoutFailure, Inputs.ScriptFailure, Inputs.TimeoutFailure] andalso
                 Checkpoints.file_exists (build_log action_run) then
                SOME (log_failure_kind action_run (), "could not upload the build log of a " ^ Inputs.failure_name kind ^ " failure: " ^ msg)
              else failure
          | (NONE, NONE) =>
              if status = "built" andalso !log_required then
                SOME (log_failure_kind action_run (), "could not upload the required build log")
              else NONE
          | _ => failure
      val status = if Option.isSome failure then "failed" else status
      val _ = if Option.isSome failure orelse !cancelled then () else publish_tools_now action_run ()
    in
      if reported then ()
      else (report_result action_run {status = status, failure = failure, log = log, pending = pending,
                            early = false, log_path = build_log action_run, child_start = !Cache.last_child_start,
                            elapsed = Time.now (), extra_phases = [],
                            admission = (!Cache.hol_children_admitted, !Cache.hol_children_admission_ms)}
            handle e => (!drop_staged_heap (); Actions.drop_heap_snapshot () handle _ => (); raise e));
      (failure, pending)
    end

  fun finish_publication
      (action_run as {cancelled, root, options = {result_file, ...}, result = {theory_action, ...},
                      publication = {drop_staged_heap, write_modules, ...}, ...} : ActionRun.t) pending =
    let
      val t0 = Time.now ()
      val _ =
        (Actions.pending_checkpoint_published := false;
         Actions.test_pause (if isSome pending then "HOLBUILD_TEST_PUBLISH_PAUSE" else "HOLBUILD_TEST_DEFERRED_PAUSE");
         publish_deferred action_run (); !drop_staged_heap ())
      val _ =
        case (pending, result_file) of
            (SOME _, SOME path) =>
              (let val tmp = path ^ ".published.tmp"
               in
                 Base.write_text tmp (if !Actions.pending_checkpoint_published then "ok\n" else "failed\n");
                 OS.FileSys.rename {old = tmp, new = path ^ ".published"}
               end
               handle e => Base.warn ("could not report the upload's end: " ^ General.exnMessage e))
          | _ => ()
      val _ = publish_tools_now action_run ()
      val _ = Actions.drop_heap_snapshot () handle _ => ()
      val writer = if !cancelled then NONE else Option.mapPartial (stage_writer action_run) (!write_modules)
    in
      if !theory_action then () else HolbuildRemoveTree.remove_untrusted root;
      empty_writable action_run HolbuildRemoveTree.remove_untrusted;
      (t0, writer)
    end

  fun run_locked (action_run as {checkpoint_root, ...} : ActionRun.t) () =
    let
      val (status, normal_failure) =
        (phase action_run "cap" (fn () => sweep action_run checkpoint_root false); attempt action_run)
      val (failure, pending) = report_outcome action_run status normal_failure
      val (t0, writer) = finish_publication action_run pending
    in
      (failure, t0, writer)
    end

  fun post_result (action_run as {cancelled, cache, writer_checkpoints, writer_root, ...} : ActionRun.t) t0 (writer : (bool * module_writer) option) =
    let
      fun none why =
        {ms = LargeInt.fromInt 0, installed = 0, missing = 0, probed = 0, fetched = 0, published = 0,
         trace = " modules_writer=none:" ^ why}
      val post_result_path = OS.Path.concat (cache, "post-result.lock")
      val deadline = Time.+ (t0, Modules.module_writer_budget)
      fun post_result_lock () =
        case HolbuildFileLock.try_acquire_path {path = post_result_path, obsolete_kind = NONE} of
            SOME lock => SOME lock
          | NONE =>
              if !cancelled then NONE
              else if Time.>= (Time.now (), deadline) then
                (Base.warn "the previous action's work after its result still runs: skipping the cache sweep and the module writer";
                 NONE)
              else (OS.Process.sleep (Time.fromMilliseconds 100); post_result_lock ())
      val post_result = if !cancelled then NONE else post_result_lock ()
      val {ms, installed, missing, probed, fetched, published, trace} =
        case post_result of
            NONE => none (if !cancelled then "cancelled" else "busy")
          | SOME _ =>
              (* The next action owns the checkpoint root. *)
              (sweep action_run writer_checkpoints true;
               if !cancelled then none "cancelled" else
               case writer of
                   SOME (staged, write) =>
                     (if staged then HolbuildActionSandbox.enable (writer_root, writer_checkpoints) else ();
                      write writer_root deadline)
                 | NONE => none "unscheduled")
      val _ = case writer of SOME (true, _) => HolbuildRemoveTree.remove_untrusted writer_root | _ => ()
      val _ = Option.app HolbuildFileLock.release post_result
    in
        HolbuildStatus.message_stderr
          ("holbuild: exec-action after the result (ms): " ^
           LargeInt.toString (elapsed_ms t0) ^
           " modules_ms=" ^ LargeInt.toString ms ^
           " modules_installed=" ^ Int.toString installed ^ "/" ^ Int.toString missing ^
           " modules_probed=" ^ Int.toString probed ^ " modules_fetched=" ^ Int.toString fetched ^
           " modules_published=" ^ Int.toString published ^ trace ^ "\n")
    end

in
fun exec_action options =
  let
    val (action_run, close_record_locks) = ActionRun.start options
    val (failure, t0, writer) = WorkerCache.with_action_root_lock (#cache action_run) (run_locked action_run)
  in
    close_record_locks ();
    post_result action_run t0 writer;
    case failure of
        NONE => 0
      | SOME (kind, _) => Inputs.failure_exit_code kind
  end

fun buildheap_arg heap_kind node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => Base.load_stem node
    | HolbuildSourceIndex.Sml => Base.load_stem node
    | HolbuildSourceIndex.Sig =>
      (case heap_kind of
           HolbuildProject.ExecutableImage _ => #source_path (HolbuildBuildPlan.source_of node)
         | HolbuildProject.HeapImage =>
           raise Base.Error ("heap objects cannot be signature targets: " ^
                        HolbuildBuildPlan.logical_name node))

fun buildheap_external_args plan =
  Base.unique_strings
    (List.concat
      (map (Base.direct_external_loads plan)
           (HolbuildBuildPlan.selected_nodes plan)))

fun buildheap_args heap_kind plan =
  buildheap_external_args plan @
  map (buildheap_arg heap_kind) (HolbuildBuildPlan.selected_nodes plan)

fun export_heap tc (project : HolbuildProject.t) plan output heap_kind =
  let
    val stage = OS.Path.concat(OS.Path.concat(Base.project_artifact_root project, ".holbuild/stage"), "heap")
    val log = OS.Path.concat(stage, "holbuild-heap.log")
    val base_args = HolbuildToolchain.hol_subcommand_argv tc "buildheap" @
                    ["--noconfig", "--holstate", HolbuildToolchain.base_state tc, "-F"]
    val exe_args =
      case heap_kind of
          HolbuildProject.HeapImage => []
        | HolbuildProject.ExecutableImage {main} => ["--exe=" ^ main]
    val argv = base_args @ exe_args @ ["-o", output] @ buildheap_args heap_kind plan
    val _ = Base.ensure_dir stage
    val _ = Base.ensure_parent output
    val status = HolbuildToolchain.run_in_dir_to_file (#root project) argv log
                 handle HolbuildToolchain.Error msg => raise Base.Error msg
  in
    if HolbuildToolchain.success status then
      (if Cache.echo_child_logs () then HolbuildStatus.message_stdout (Base.read_text log handle _ => "") else ();
       Base.remove_tree stage;
       HolbuildStatus.count_project_work ())
    else
      raise Base.Error (String.concatWith "\n"
        ["hol buildheap failed while exporting heap: " ^ output,
         Cache.child_log_detail log])
  end

end
end

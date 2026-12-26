structure HolbuildBuildExecWorkerAction =
struct
local
  structure Source = HolbuildCallSource
structure Base = HolbuildBuildExecBase
structure Stats = HolbuildCacheRequestStats
  structure Checkpoints = HolbuildBuildExecCheckpointStorage
  structure Cache = HolbuildBuildExecTheoryCache
  structure ProofSetup = HolbuildBuildExecProofSetup
  structure Actions = HolbuildBuildExecTheoryActions
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure Scheduling = HolbuildBuildExecScheduling
  structure Remote = HolbuildBuildExecRemoteClient
  structure Inputs = HolbuildBuildExecWorkerInputs
  structure CacheMaintenance = HolbuildCacheMaintenance
  structure Diagnostics = HolbuildBuildExecWorkerDiagnostics
  structure Shared = HolbuildBuildExecSharedCheckpoints
  structure Run = HolbuildBuildExecWorkerRun
  structure Modules = HolbuildBuildExecWorkerModules
  structure Edit = HolbuildEditCheckRequest
  structure KV = HolbuildKVCodec
  structure Json = HolbuildStatus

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

  (* The total first, then one per cause. *)
  fun manifest_bump_phases () =
    let val bumps = HolbuildCache.manifest_bumps ()
    in
      ("manifestbumps", LargeInt.fromInt (List.foldl (fn ((_, n), total) => n + total) 0 bumps)) ::
      map (fn (cause, n) => ("bump" ^ HolbuildCacheBackend.manifest_bump_name cause, LargeInt.fromInt n)) bumps
    end
in
(* Runs one ActionSpec, writes its result record and returns the exit code.
   `toolchain` ensures the spec's HOL toolchain and returns it; AHEAD_PARENTS are
   the late parents (--ahead-parent), each its input key and spec; PIPELINE
   lets the theory build pipelined if its spec allows it; CHECKOUT
   (--checkout) names the client checkout whose failed-prefix record the
   host keeps (local_record_key). *)
fun exec_action {spec_sha256, spec_file, blob_files, result_file, inline_log, scan_frames, cache_cap, share_heaps, deps_heap_only, toolchain, ahead_parents, pipeline,
                 last_host, checkout, answer_before_upload, cone_records, edit : Edit.observer option} =
  let
    val cancelled = ref false
    datatype cone_fill = NoFill | Hinted of Inputs.manifest_hints | Answered of Inputs.manifest_hints * Time.time
    val cone_fill = ref NoFill
    val publishing_checkpoints = ref false
    (* Publishing for later actions, which the client fetches neither. The
       tool cache of a passing action goes first, before its result, since
       the next build often starts as soon as the client has the result
       and would miss the entry (publish_tools_now).  A failed action
       publishes both before its result (share).  A passing action's
       shared checkpoints, and anything left over, run after the result:
       DEFERRED. *)
    val deferred = ref (fn () => ())
    val claim_heap = ref (fn () => ())
    val stage_failed = ref (fn (_ : string) => NONE : Diagnostics.pending_publication option)
    val drop_staged_heap = ref (fn () => ())
    val early_result = ref (NONE : (Inputs.action_failure * string) option)
    val release_prefix_save = ref (fn () => ())
    val attempt_id = HolbuildTempPath.new_token ()
    val edit_request = Option.map #request edit
    val edit_scan_failures = Option.mapPartial #scan_failures edit_request
    val scan_sequence = ref 0
    fun report_build_scan source deps kind fields =
      let
        val path = valOf result_file ^ ".scan-" ^ Int.toString (!scan_sequence)
        val text = String.concatWith "\t" [kind, source, deps, Json.json_fields fields]
      in
        HolbuildFileUtil.write_text_atomic path text;
        scan_sequence := !scan_sequence + 1
      end
    val edit_admission_before = Cache.admission_totals ()
    val tools_first = ref (fn () => ())
    fun publish_tools_now () =
      let val publish = !tools_first
      in
        tools_first := (fn () => ());
        publish () handle e => Base.warn ("tool cache publishing failed: " ^ General.exnMessage e)
      end
    (* The theory-module writer, which runs last after the result, given
       until a deadline (see fill_module_store): the files it reads from the
       action root, and the writer given the root it finds them in. *)
    val write_modules = ref NONE
    fun cancel _ =
      if !cancelled then () else
      (cancelled := true;
       HolbuildRemoteCache.refresh_replicas := false;
       HolbuildRemoteCache.retry_one_node := false;
       if !publishing_checkpoints then () else HolbuildToolchain.cleanup_active_children ())
    (* Keep the driver alive while it stops HOL and cleans up. The worker
       bounds this cleanup with a hard stop. *)
    val _ = Signal.signal (Posix.Signal.term, Signal.SIG_HANDLE cancel)
    val _ = Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE cancel)
    fun check_cancelled () =
      if !cancelled then raise Inputs.ActionFailed (Inputs.UnavailableFailure, "interrupted") else ()
    val {acquire = acquire_record, close = close_record_locks} = Shared.record_locks cancelled
    val _ = HolbuildOffline.require_online "execute a remote action"
    val _ = HolbuildRemoteCache.fail_closed := true
    val start = Time.now ()
    (* The attempt's place among this host's: when its driver started, not
       when its build began, which hydration and reruns delay. *)
    val _ = Actions.run_started := start
    (* The checked index follows edit submission order even when an older call is retried. *)
    val checked_generation =
      case if isSome edit then OS.Process.getEnv "HOLBUILD_REMOTE_EDIT_ORDER" else NONE of
          NONE => Actions.run_stamp start
        | SOME order =>
            (case map LargeInt.fromString (String.tokens Char.isSpace order) of
                 [SOME created, SOME leased] =>
                   Actions.run_stamp (Time.fromMicroseconds created) ^ "." ^
                   Actions.run_stamp (Time.fromMicroseconds leased)
               | _ => raise Base.Error "invalid remote edit order")
    val remote =
      case HolbuildRemoteCacheConfig.url () of
          SOME url => HolbuildRemoteCache.remote url
        | NONE => raise Base.Error "exec-action needs a remote cache: pass --remote-cache URL"
    val cache = Cache.cache_root ()
    val root = OS.Path.concat(cache, "action")
    val cone_modules = ref NONE
    val checkpoint_root = OS.Path.concat(cache, "checkpoints")
    val _ = HolbuildActionSandbox.enable (root, checkpoint_root)
    val _ = HolbuildActionSandbox.result_file :=
              Option.map (fn file => if OS.Path.isAbsolute file then file else OS.FileSys.getDir () ^ "/" ^ file) result_file
    fun withdraw_outline () =
      Option.app (fn file =>
        if Checkpoints.file_exists (file ^ ".outline") then Base.write_text (file ^ ".outline-withdrawn") ""
        else ()) (!HolbuildActionSandbox.result_file)
      handle Base.Error msg => Base.warn ("could not mark the outline withdrawn: " ^ msg)
    val input_key = ref ""
    val target = ref ("", "")
    val edit_answered = ref false
    val edit_verdict = ref (NONE : (Actions.verdict_event * Time.time) option)
    val edit_passed_at = ref NONE
    val edit_source_upload = ref (NONE : {await : unit -> unit, close : unit -> unit} option)
    val store_edit_spec = ref (fn () => ())
    val publish_edit_spec = ref (fn () => ())
    val outputs = ref (NONE : string option)
    val first_changed = ref 0
    val edit_scan = ref NONE
    val edit_cone = ref NONE
    fun cone_intersects (spec : Inputs.action_spec) keys =
      List.exists (fn {key, ...} => Binaryset.member (keys, key)) (#deps spec)
    fun require_edit_cone (Run.ConeRecorded hit) = hit
      | require_edit_cone (Run.ConeStale reason) =
          raise Edit.Decline (Edit.ConeChanged, "the worker's dependency cone could not be verified (" ^ reason ^ ")")
      | require_edit_cone Run.ConeUnsettled =
          raise Edit.Decline (Edit.ConeMissing, "the worker's dependency cone is unavailable while the manifest journal is busy")
      | require_edit_cone Run.ConeAbsent =
          raise Edit.Decline (Edit.ConeMissing, "the worker has no dependency cone record")
    val peak = ref NONE
    val phases = ref ([] : (string * LargeInt.int) list)
    val cache_stats = Stats.create ()
    (* The hydrate time inside the current hol phase: a light hydrate's
       install before HOL starts from a fresh preload or after it passed,
       which is not HOL's and is left out of the phase's time, not its
       span. *)
    val hol_hydrate_ms = ref (0 : LargeInt.int)
    val hol_phase_start = ref NONE
    val preload_timing = ref NONE
    val active_child = ref (NONE : Cache.child_observation ref option)
    fun observe_child observation = active_child := SOME observation
    fun observed_child () =
      case !active_child of SOME observation => !observation | NONE => Cache.unstarted_child
    fun preload_window () =
      Option.map
        (fn (loaded, released) =>
            let
              val at = Checkpoints.modified_time loaded
              val release_ms = Time.toMilliseconds released
              val end_load = if at = Time.zeroTime then release_ms
                             else LargeInt.min (release_ms, Time.toMilliseconds at)
            in (end_load, release_ms) end)
        (!preload_timing)
    fun phase name f =
      let
        val _ = if name = "publish" orelse name = "log" then () else check_cancelled ()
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
        (f () before record ()) handle e => (record (); raise e)
      end
    val log_unavailable = ref NONE
    (* The log a marked action uploaded before it published its entry. *)
    val published_log = ref NONE
    val uploaded_before_publication = ref false
    val log_required = ref false
    val marked_checkout = ref (NONE : {package : string, relative_path : string} option)
    val marked_spec = ref ""
    val marked_toolchain = ref NONE
    val fallback = ref NONE
    (* The records of the dependencies a light hydrate didn't install,
       until they are. *)
    val light_records =
      ref (NONE : {records : unit -> Inputs.Resident.t, hints : unit -> Inputs.manifest_hints,
                   cutoff_inputs : (string * (string -> Inputs.Resident.theory option) list) option,
                   cone_hit : string option} option)
    (* The analyser's scan of the action's script, started alongside the
       cache lookups (run_plain) for the build to take (take_early_scan):
       the source it scans, WAIT and STOP as start_in_background gives. *)
    val early_scan = ref NONE
    val saved_preload = ref (NONE : {states : (string * string) list, deps : string, started : LargeInt.int, run : Actions.preloaded_child} option)
    fun stop_preloaded () = Option.app (fn {run, ...} => #stop run ()) (!saved_preload)
    fun discard_unselected states restored =
      List.app (fn (path, _) =>
        if List.exists (fn (kept, _) => kept = path) restored then () else Base.remove_file path) states
    fun discard_preloaded restored =
      Option.app (fn {states, ...} => (stop_preloaded (); discard_unselected states restored;
                                       saved_preload := NONE)) (!saved_preload)
    fun keep_preloaded (path, sha) =
      case !saved_preload of
          NONE => false
        | SOME {states, run, ...} =>
            case List.find (fn (dst, _) => dst = path) states of
                SOME (_, expected) =>
                  if #active run () andalso expected = sha andalso Checkpoints.file_exists path then true
                  else (stop_preloaded (); false)
              | NONE => false
    fun validate_preloaded restored =
      case !saved_preload of
          NONE => false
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
              if keep then (discard_unselected states restored; Actions.set_preloaded_child (SOME run); true)
              else (discard_preloaded restored; false)
            end
    fun stop_early_scan () =
      case !early_scan of
          SOME {stop, ...} =>
            (* A scan that can't be stopped (no thread to stop it in) ends
               on its own; the action's verdict stands. *)
            (early_scan := NONE; stop () handle _ => ())
        | NONE => ()
    (* The early scan's wait, if it scanned SOURCE_TEXT at SOURCE_FILE and
       POLICY scans that way; the analyser's own time is phase analyserun.
       Any other is stopped.  It stays early_scan until it is waited for,
       so a build stopped before then still stops it. *)
    fun take_early_scan policy source_file source_text =
      case !early_scan of
          SOME (scan as {wait, ...}) =>
            if #source_file scan = source_file andalso #source_text scan = source_text andalso
               ProofSetup.proof_steps_enabled policy then
              SOME (fn () =>
                      let val (scanned, took) = wait ()
                      in
                        early_scan := NONE;
                        phases := ("analyserun", Time.toMilliseconds took) :: !phases;
                        scanned
                      end)
            else (stop_early_scan (); NONE)
        | NONE => NONE
    (* A late parent's entry restores here, outside what the child may write;
       its outline in the other, and this action's own outline is copied to
       the third before it is published. *)
    val ahead_staging = OS.Path.concat(cache, "action-ahead")
    val outline_staging = OS.Path.concat(cache, "action-ahead-outline")
    val outline_snapshot = OS.Path.concat(cache, "action-outline")
    (* The action root keeps its dependencies for the next action, recorded
       here, outside it; a theory child writes only these directories of it.
       Never reuse a writable directory inode across actions.  Shared heaps
       are linked from the store, where the child may only read them. *)
    val resident_file = OS.Path.concat(cache, "action-resident")
    (* Only a root holding this marker is the one the records describe: a
       release that doesn't keep them removes the root, marker included,
       around its actions. *)
    val resident_marker = OS.Path.concat(root, ".holbuild/resident")
    val resident = ref (Inputs.Resident.empty ())
    fun installed_parents stem = Option.map (map #1 o #dat_parents) (Inputs.Resident.theory (!resident) stem)
    fun action_cone tc wanted = Modules.cached_module_cone cone_modules installed_parents root tc wanted
    (* What the theory child starts with (base_loaded_modules), found
       before any child runs: a load-ahead child holds the memory
       reservation the probe would wait for. *)
    val base_loaded = ref ([] : string list)
    val source_store = Checkpoints.share_store cache
    val restored_sources = ref ([] : Source.t list)
    val source_stages = ref ([] : Source.t list)
    val committed_sources = ref ([] : Source.t list)
    fun lease_inherited_source source =
      let val family = Source.family source
      in
        if List.exists (fn held => Source.family held = family) (!restored_sources) then ()
        else
          (Checkpoints.lease_store_family source_store family;
           restored_sources := source :: !restored_sources)
      end
    fun commit_sources sources =
      committed_sources := foldl (fn (source, refs) => Source.add source refs) (!committed_sources) sources
    fun finish_stage source =
      Source.stage_io (fn () => Source.finish_stage source_store (!committed_sources) source)
      handle Source.StageUnavailable _ => ()
    fun release_source_stages () =
      let
        val kept = !source_stages
        val _ = source_stages := []
        fun release source =
          (finish_stage source;
           Checkpoints.release_store_family source_store (Source.family source))
        val _ = List.app release kept
        val _ = List.app (Checkpoints.release_store_family source_store o Source.family) (!restored_sources)
      in restored_sources := []; committed_sources := [] end

    val writable_dirs = map (fn dir => OS.Path.concat(root, ".holbuild/" ^ dir)) ["stage", "logs", "tool-cache", "ahead"]
    (* Everything in the root but the trees the hydrate keeps and its marker:
       the writable directories and the files an action writes beside them. *)
    fun empty_writable strict =
      let
        val holbuild = OS.Path.concat (root, ".holbuild")
        val kept = holbuild :: map (fn dir => OS.Path.concat (holbuild, dir))
                                   ["obj", "packages", "action-src", "action-extra", "resident"]
        fun entries dir =
          map (fn name => OS.Path.concat (dir, name))
              (HolbuildBuildPlan.list_dir dir handle HolbuildBuildPlan.Error _ => [])
      in
        release_source_stages ();
        HolbuildCheckpointStore.remove_tree {restore_access = true, strict = strict} checkpoint_root;
        List.app (if strict then HolbuildRemoveTree.remove_untrusted_strict else HolbuildRemoveTree.remove_untrusted)
          (ahead_staging :: outline_staging :: outline_snapshot ::
           List.filter (fn path => not (List.exists (fn k => k = path) kept)) (entries root @ entries holbuild))
      end
    fun reset_build_dirs () =
      (empty_writable true; List.app Base.ensure_dir (checkpoint_root :: writable_dirs))
    fun discard_build () =
      (deferred := (fn () => ());
       claim_heap := (fn () => ());
       stage_failed := (fn _ => NONE);
       tools_first := (fn () => ());
       write_modules := NONE;
       Actions.drop_heap_snapshot ();
       Diagnostics.memory_cause := NONE;
       peak := NONE;
       HolbuildActionSandbox.child_completed := false;
       active_child := NONE;
       preload_timing := NONE)
    val theory_action = ref false
    (* After the result: only a theory action's root keeps anything. *)
    fun empty_root () =
      (if !theory_action then () else HolbuildRemoveTree.remove_untrusted root;
       empty_writable false)
    (* After the result, the module writer reads its inputs from a root of
       its own, as the worker's next action takes the action root over once
       this one lets go of its lock.  Per process: the previous action's
       writer may still be running. *)
    val writer_root = OS.Path.concat (cache, Modules.writer_root_prefix ^ HolbuildFileLock.current_pid_text ())
    val writer_checkpoints = OS.Path.concat (writer_root, "checkpoints")
    (* Links the writer's INPUTS from the action root into the writer root,
       before empty_root, and removes the roots of writers killed before
       they removed their own: SOME WRITE once they are there. *)
    fun stage_writer prepare =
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
      in
        List.app HolbuildRemoveTree.remove_untrusted (List.filter stale (HolbuildCache.children cache));
        case prepare () of
            {inputs = NONE, write} => SOME (false, write)
          | {inputs = SOME inputs, write} =>
              (HolbuildRemoveTree.remove_untrusted writer_root;
               Base.ensure_dir (OS.Path.concat (writer_root, ".holbuild"));
               List.app stage inputs;
               SOME (true, write))
      end
      handle e =>
        (Base.warn ("theory modules not written: " ^ General.exnMessage e);
         HolbuildRemoveTree.remove_untrusted writer_root;
         NONE)
    fun hydrate_phase f =
      let fun add_steps () = phases := !Inputs.hydrate_steps @ !phases
      in (phase "hydrate" f before add_steps ()) handle e => (add_steps (); raise e) end
    fun trace_hydrate name f = if isSome edit then Json.edit_check_timed name f else f ()
    fun add_restore_steps () = phases := !Shared.restore_steps @ !phases
    val tool_path = Cache.action_tool_path root
    val scratch_path = Cache.action_scratch_path root
    fun prepare_tool_cache_dir name =
      let val dir = tool_path name
      in
        Base.ensure_dir dir;
        Base.tool_cache_dir := SOME dir;
        Cache.tool_cache_name := SOME name;
        dir
      end
    val tool_cache_restore = ref (NONE : {key : string, context_key : string option, files : int} option)
    (* The inputs of the shared heap key of the action built last, for the
       result's phases: the deps key it hashed, the deps' output key (with
       early cutoff), the loads' digest, how many of the spec's loads the
       cutoff skipped, and a digest of the key's other lines. Diagnostic
       only: when they can't be computed, the phases go without them. *)
    val heap_key_inputs =
      ref (NONE : {deps_key : string, deps_output : string option, preload : string, skipped : int,
                   rest : string} option)
    (* The result's heap-key=, the shared heap key of the action's
       dependency context, and its deps-heap=, decided as each HOL child
       launches: cold when it loads its dependencies itself, else where a
       restore or the host's verified preload placed its saved state. *)
    val result_heap_key = ref (NONE : string option)
    val deps_heap_start = ref (NONE : string option)
    val launched_deps_heap = ref (NONE : string option)
    val launches = ref 0
    (* The worker reports <result>.deps-heap on its heartbeat while the action runs. *)
    fun report_launch value =
      (launches := !launches + 1;
       Option.app (fn file => Base.write_text (file ^ ".deps-heap") (Int.toString (!launches) ^ " " ^ value ^ "\n"))
         (!HolbuildActionSandbox.result_file))
      handle Base.Error msg => Base.warn ("could not report the dependency heap: " ^ msg)
    val _ = Cache.on_child_launch := (fn context =>
      let val value = if Cache.loads_deps_itself context then "cold" else Option.getOpt (!deps_heap_start, "unknown")
      in launched_deps_heap := SOME value; report_launch value end)
    fun note_heap_key_inputs tc (spec : Inputs.action_spec) (cutoff : Run.early_cutoff option) (action : Base.theory_action) =
      let val {preload, rest} = Shared.shared_heap_key_parts tc root action
      in
        heap_key_inputs :=
          SOME {deps_key = #deps_key action, deps_output = Option.map #deps_output_key cutoff,
                preload = preload, skipped = length (#loads spec) - length (#loads action),
                rest = HolbuildHash.string_sha256 (HolbuildKVCodec.render rest)}
      end
      handle e => (heap_key_inputs := NONE;
                   Base.warn ("could not compute the shared heap key's inputs: " ^ General.exnMessage e))
    fun setup_tool_cache (spec : Inputs.action_spec) cutoff =
      case #tool_cache spec of
          NONE => NONE
        | SOME name =>
            let
              val (deps_key, context) = Modules.tool_cache_deps_keys (#deps_key spec) cutoff
              val toolchain = Inputs.action_text_value spec "toolchain"
              fun cache_key deps = HolbuildActionAuxKeys.tool_cache_key toolchain deps name
              val key = cache_key deps_key
              val dir = prepare_tool_cache_dir name
              val restored = phase "toolrestore" (fn () => Modules.restore_tool_cache remote (Checkpoints.share_store cache) key dir)
              val context_key = Option.map cache_key context
            in
              tool_cache_restore := SOME {key = key, context_key = context_key, files = length (#files restored)};
              SOME (key, dir, restored)
            end
    (* A theory child reads each scratch input in place, the local cache's
       blob itself, through .holbuild/scratch/<sha> in the root, which it
       may only read: a hard link, or across file systems (a worker
       container's root beside a host-mounted cache) a symbolic link.  The
       blob's hash was checked when it entered the cache, it is read-only
       and no child writes there.  A blob the cache lacks is fetched beside
       its name and linked there: a link, unlike a rename, never replaces a
       blob another action's child may already be reading.  Should that
       fail, the input is fetched into the root as any spec blob.
       scratch_blobs keeps each blob staged in place, touched again after
       each wait for a parent so cache eviction takes it last;
       scratch_symlinked keeps each one read across file systems and its
       identity, so a failure after it left the cache is retried rather
       than reported. *)
    val scratch_blobs : string list ref = ref []
    val scratch_symlinked : (string * (Posix.FileSys.dev * Posix.FileSys.ino) option) list ref = ref []
    fun scratch_input_lost () = List.exists (fn (path, id) => Checkpoints.file_id path <> id) (!scratch_symlinked)
    fun touch_scratch_blobs () = List.app HolbuildCache.touch (!scratch_blobs)
    fun stage_scratch_input (spec : Inputs.action_spec) =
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
            val path = scratch_path sha
            val blob = HolbuildCache.blob_path cache sha
            (* Set when this input is fetched, counted once. *)
            val fetched = ref false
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
              (if HolbuildCache.is_regular_entry blob then () else (fetched := true; fetch_into_cache sha blob);
               if HolbuildCache.is_regular_entry blob then () else raise Base.Error ("blob " ^ sha ^ " is not a file of the cache");
               Posix.FileSys.chmod (blob, read_only);
               HolbuildCache.touch blob;
               scratch_blobs := blob :: !scratch_blobs;
               Base.ensure_parent path;
               Base.remove_file path;
               Posix.FileSys.link {old = blob, new = path}
               handle e as OS.SysErr (_, SOME err) => if err = Posix.Error.xdev then across_mounts () else raise e)
            fun in_root () =
              (fetched := true; Base.remove_file path; Inputs.fetch_spec_blob remote {hash = sha, dst = path};
               Posix.FileSys.chmod (path, read_only))
          in
            (in_place ()
             handle OS.SysErr _ => in_root ()
                  | IO.Io _ => in_root ()
                  | Base.Error _ => in_root ());
            if !fetched then copied := !copied + 1 else ();
            path
          end
      in
        scratch_blobs := [];
        scratch_symlinked := [];
        case #scratch_inputs spec of
            [] => Cache.scratch_input_paths := []
          | inputs =>
              phase "scratch" (fn () =>
                (Cache.scratch_input_paths := map stage inputs;
                 phases := ("scratchcopyn", LargeInt.fromInt (!copied)) :: !phases))
      end
    val scan_log_bounds = ref NONE
    val uploaded_scan_log = ref NONE
    val run_log = ref NONE
    val run_stream_log = ref NONE
    datatype cone_diagnostic = ConeJournal of string | ConeHints of (int -> int * string option)
    val cone_diagnostics = ref ([] : cone_diagnostic list)
    fun build_log () =
      case !run_log of
          SOME path => path
        | NONE => Checkpoints.current_build_log (Checkpoints.current_log_dir root (#1 (!target)) (#2 (!target)))
    val log_error = ref NONE
    fun log_failed msg =
      let val msg = "could not upload the action log: " ^ msg
      in Base.warn msg; log_error := SOME msg; NONE end
    fun publish_log path =
      let
        val sha = HolbuildHash.file_sha256 path
        fun published () = SOME (sha, Position.toString (OS.FileSys.fileSize path))
      in
        case HolbuildRemoteCache.publish_blob remote {hash = sha, src = path} of
            HolbuildCacheBackend.Published => published ()
          | HolbuildCacheBackend.AlreadyPresent => published ()
          | HolbuildCacheBackend.Conflict msg => log_failed msg
          | HolbuildCacheBackend.Skipped => log_failed "the cache skipped it"
      end
    fun upload_log_from capped scan_bounds path =
      let
        val _ = uploaded_scan_log := NONE
        fun publish path bounds =
          let val log = publish_log path
          in if isSome log then uploaded_scan_log := bounds else (); log end
      in
        if not (Checkpoints.file_exists path) then NONE
        else if capped orelse OS.FileSys.fileSize path <= Position.fromInt Diagnostics.log_upload_limit then
          publish path scan_bounds
        else
          (* Staged outside the root, where the child could have put a
             link in its place. *)
          let val upload = Base.temp_near (OS.Path.concat (cache, "action-log"))
          in
            (publish upload (Diagnostics.write_truncated_log path upload scan_bounds)) before Base.remove_file upload
            handle e => (Base.remove_file upload; raise e)
          end
      end
      handle HolbuildRemoteCache.Unavailable msg => (log_unavailable := SOME msg; log_failed msg)
           | e => log_failed (General.exnMessage e)
    fun log_failure_kind () =
      if Option.isSome (!log_unavailable) then Inputs.UnavailableFailure else Inputs.PublishFailure
    (* A marked action's log ends with its block of handles. *)
    fun append_to_log path line =
      if isSome (!marked_checkout) then () else
      let
        val _ = Base.ensure_parent path
        val out = TextIO.openAppend path
      in
        (HolbuildBoundedOutput.text (out, "\n" ^ line ^ "\n");
         TextIO.closeOut out)
        handle e => (TextIO.closeOut out; raise e)
      end
      handle e => Base.warn ("could not write the action diagnostic: " ^ General.exnMessage e)
    fun append_cone_hints path render =
      if isSome (!marked_checkout) then ()
      else
        let
          val bytes = Checkpoints.file_size path
          val inline_limit = Position.fromInt HolbuildFileUtil.inline_max_bytes
          val upload_limit = Position.fromInt Diagnostics.log_upload_limit
          val budget =
            if inline_log andalso bytes <= inline_limit then Position.toInt (inline_limit - bytes)
            else if bytes <= upload_limit then Position.toInt (upload_limit - bytes)
            else Diagnostics.log_tail_bytes
          val (omitted, line) = render (budget - 2)
        in
          if omitted > 0 then phases := ("conewhintdropn", LargeInt.fromInt omitted) :: !phases else ();
          Option.app (append_to_log path) line
        end
    fun append_cone_diagnostics path =
      List.app (fn ConeJournal line => append_to_log path line | ConeHints render => append_cone_hints path render)
        (rev (!cone_diagnostics))
    fun upload_cached_cone_diagnostics () =
      if isSome (!marked_checkout) then NONE
      else
        let val diagnostics = rev (!cone_diagnostics)
        in
          case List.mapPartial (fn ConeJournal line => SOME line | ConeHints _ => NONE) diagnostics of
              [] => NONE
            | lines =>
                let val path = Base.temp_near (OS.Path.concat (cache, "action-log"))
                in
                  (HolbuildFileUtil.write_text path (String.concatWith "\n" lines ^ "\n");
                   List.app (fn ConeHints render => append_cone_hints path render | ConeJournal _ => ()) diagnostics;
                   upload_log_from false NONE path) before Base.remove_file path
                  handle e => (Base.remove_file path; raise e)
                end
        end
        handle e => log_failed (General.exnMessage e)
    fun upload_log () =
      if !HolbuildActionSandbox.child_completed then
        let val path = build_log ()
        in
          append_cone_diagnostics path;
          upload_log_from false (!scan_log_bounds) path
        end
      else NONE
    fun dependency_file (spec : Inputs.action_spec) name =
      let val base = OS.Path.base (OS.Path.file name)
      in List.exists (fn {stem, ...} => OS.Path.file stem = base) (#deps spec) end
    fun needs_light_rerun spec msg log =
      Option.isSome (!light_records) andalso
      (Diagnostics.names_missing_file (dependency_file spec) msg orelse
       (Diagnostics.log_names_missing_file (dependency_file spec) log handle _ => false))
    val pending_checked = ref (fn (_ : bool) => ())
    val checked_saves = ref 0
    fun finish_checked accepted =
      let val finish = !pending_checked
      in pending_checked := (fn _ => ()); finish accepted end
    fun record_checked_bytes identity =
      let
        val file_bytes =
          Shared.Checked.with_slot cache checkout identity (fn slot =>
            Option.getOpt (Shared.Checked.with_retained_paths slot CacheMaintenance.retained_bytes, 0))
          handle e => (Base.warn ("could not measure the retained checked index: " ^ General.exnMessage e); 0)
        val host_bytes = CacheMaintenance.checked_store_bytes cache
      in
        phases := ("keptfilebytes", Position.toLarge file_bytes) ::
                  ("kepthostbytes", Position.toLarge host_bytes) ::
                  ("checkpointsaves", LargeInt.fromInt (!checked_saves)) :: !phases
      end
    fun final_failure kind =
      List.exists (fn final => kind = final)
        [Inputs.ProofFailure, Inputs.TacticTimeoutFailure, Inputs.ScriptFailure, Inputs.TimeoutFailure]
    (* A final failure's log, when small, rides in its result too, if it
       still holds the bytes uploaded from LOG_PATH. *)
    fun inline_log_hex failure log log_path =
      case (inline_log, failure, log) of
          (true, SOME (kind, _), SOME (sha, _)) =>
            if not (final_failure kind) then NONE
            else
              ((if Checkpoints.file_size log_path > Position.fromInt HolbuildFileUtil.inline_max_bytes then NONE
                else
                  let val bytes = Base.read_text log_path
                  in if HolbuildHash.string_sha256 bytes = sha then SOME (HolbuildFileUtil.bytes_to_hex bytes) else NONE end)
               handle e => (Base.warn ("could not read the action log back: " ^ General.exnMessage e); NONE))
        | _ => NONE
    fun report_result {status, failure, log, pending, early, log_path, child_start, elapsed,
                       admission = (admitted, admission_ms), extra_phases} =
      let
        val wall_ms = Time.toMilliseconds (Time.- (Time.now (), start))
        val hol_phases =
          if early orelse !HolbuildActionSandbox.child_completed
          then
            let
              val wait =
                case preload_window () of
                    NONE => 0
                  | SOME (loaded, released) => released - loaded
              val load_start = Option.map (fn t => t + wait) child_start
              val child_end = if early then NONE else Option.map #ended (#outcome (observed_child ()))
            in Diagnostics.hol_log_phases early log_path load_start child_end end
          else []
        fun count (name, n) = if !n > 0 then [(name, LargeInt.fromInt (!n))] else []
        val drops = count ("rstdropn", Actions.dropped_checkpoints) @ count ("rstmodrejn", Actions.rejected_heap_modules) @
                    count ("pubckptn", Actions.published_checkpoints) @ count ("pubgetn", Actions.publish_remote_reads) @
                    count ("pubrecwhy", Actions.published_record) @
                    (if null (HolbuildCache.manifest_bumps ()) then [] else manifest_bump_phases ())
        val admission = if admitted = 0 then [] else [("holadmit", admission_ms)]
        val active =
          case if early then !hol_phase_start else NONE of
              SOME t0 => [("holstart", Time.toMilliseconds t0), ("holend", Time.toMilliseconds elapsed),
                          ("hol", Time.toMilliseconds (Time.- (elapsed, t0)) - !hol_hydrate_ms)]
            | NONE => []
        val overlap =
          case (preload_window (), child_start, !hol_phase_start) of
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
        val finished = Time.now ()
        val phases = merged @ driver @ tool_cache_fields @ heap_key_fields @ Stats.fields cache_stats @
          [("started", Time.toMilliseconds start),
           ("finished", Time.toMilliseconds finished)] @
          (if !theory_action then [("rebuilt", if status = "built" then 1 else 0)] else [])
        val proof = if status = "cached" orelse isSome log then !Base.proof_source else NONE
        val toolchain_exact = if isSome proof then Option.map Base.exact_toolchain_key (!marked_toolchain) else NONE
        val text =
          Diagnostics.result_text (spec_sha256, !input_key)
            {status = status, failure = failure, memory_cause = !Diagnostics.memory_cause, wall_ms = wall_ms, phases = phases,
             peak = !peak, log = log, log_inline = inline_log_hex failure log log_path, log_error = !log_error,
             fallback = !fallback, pending = pending,
             proof = proof, toolchain_exact = toolchain_exact,
             proof_attempt = attempt_id, heap_key = !result_heap_key,
             deps_heap = !launched_deps_heap, outputs = if isSome failure then NONE else !outputs,
             scan_log = if isSome log andalso isSome failure then !uploaded_scan_log else NONE}
      in
        (case failure of
             SOME (_, msg) => HolbuildStatus.message_stderr ("holbuild: exec-action failed: " ^ msg ^ "\n")
           | NONE => ());
        HolbuildStatus.message_stderr
          ("holbuild: exec-action phases (ms): " ^ Diagnostics.phases_text " " "=" (phases @ [("wall", wall_ms)]) ^ "\n");
        (* The worker reports the result as soon as it is written, so
           what follows is off the client's path. *)
        (case result_file of
             SOME path => Base.write_text path text
           | NONE => HolbuildBoundedOutput.print text);
        (case !cone_fill of
             Hinted hints =>
               if (case failure of NONE => true | SOME (kind, _) => final_failure kind)
               then cone_fill := Answered (hints, finished) else ()
           | _ => ())
      end
    fun empty_all () =
      (Base.remove_file resident_file;
       resident := Inputs.Resident.fresh resident_file;
       HolbuildRemoveTree.remove_untrusted_strict root)
    (* The writable directories, empty, and the root's records; with no
       records for it, the root is emptied too. *)
    fun reset () =
      (case if Checkpoints.file_exists resident_marker then Inputs.Resident.read resident_file else NONE of
           SOME records => resident := records
         | NONE => empty_all ();
       empty_writable true;
       List.app Base.ensure_dir (root :: checkpoint_root :: writable_dirs);
       Base.write_text resident_marker "")
    fun verified_toolchain resolve exact expected kind =
      let
        val tc = resolve ()
          handle e as HolbuildRemoteCache.Unavailable _ => raise e
               | e as Inputs.ActionFailed _ => raise e
               (* Host trust or launch failures are retryable. *)
               | HolbuildActionSandbox.Error msg => raise Inputs.action_failed Inputs.InternalFailure msg
               | e => raise Inputs.action_failed Inputs.ToolchainFailure (General.exnMessage e)
        val _ = Run.require_exact_toolchain tc exact
      in
        if HolbuildToolchain.action_toolchain_key tc Base.exact_toolchain_key = expected () then tc
        else raise Inputs.ActionFailed (Inputs.ToolchainFailure, "the toolchain's identity does not match the " ^ kind ^ " text")
      end
    fun keep_blob_file file =
      case HolbuildCache.publish_blob cache {hash = HolbuildHash.file_sha256 file, src = file} of
          HolbuildCacheBackend.Conflict msg => Base.warn ("could not keep blob file " ^ file ^ ": " ^ msg)
        | _ => ()
    val hydrate_source = Option.map (fn ({file, source, ...} : Edit.request) => (file, source)) edit_request
    val trace_edit = isSome edit andalso isSome (OS.Process.getEnv "HOLBUILD_REMOTE_PREPARATION_TRACE")
    fun trace_edit_result () = trace_edit andalso isSome (!edit_verdict)
    fun time_edit event f =
      if trace_edit_result () then Json.edit_check_timed event f else f ()
    fun keep_edit_source ({file = hash, source, ...} : Edit.request) =
      let
        val file = HolbuildTempPath.temporary "edit-source"
        val blob = {hash = hash, src = file}
        datatype put_clock = Pending | Started of LargeInt.int | Closed
        val clock = ref Pending
        val clock_mutex = Mutex.mutex ()
        fun with_clock f =
          (Mutex.lock clock_mutex; (f () before Mutex.unlock clock_mutex)
           handle e => (Mutex.unlock clock_mutex; raise e))
        fun finish_put () =
          with_clock (fn () =>
            let val previous = !clock
                val _ = clock := Closed
            in case previous of Started start => Json.edit_check_timing "put" start | _ => () end)
        fun publish () =
          case HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.publish_hashed_blob remote blob) of
              HolbuildCacheBackend.Published => ()
            | HolbuildCacheBackend.AlreadyPresent => ()
            | _ => raise Edit.Decline (Edit.SourceUnavailable, "could not keep the submitted source in the shared cache")
        fun timed_put () =
          let val begun = with_clock (fn () =>
                case !clock of
                    Pending => (clock := Started (Time.toMicroseconds (Time.now ())); true)
                  | _ => false)
          in
            if begun then ((publish () before finish_put ()) handle e => (finish_put (); raise e))
            else raise Thread.Interrupt
          end
        fun start () =
          let
            val _ = Base.write_text file source
            val _ =
              case HolbuildCache.publish_blob cache blob of
                  HolbuildCacheBackend.Conflict msg => raise Edit.Decline (Edit.SourceUnavailable, msg)
                | _ => ()
            val started = Time.now ()
            val {wait, stop, done} = Actions.start_in_background (fn () =>
              let
                val result =
                  (HolbuildProcessGroup.with_cancellation_token
                     (fn _ => (check_cancelled (); timed_put ()));
                   HolbuildDependencies.Done ())
                  handle e => HolbuildDependencies.Failed e
              in result before Base.remove_file file end)
            val measured = ref false
            fun record elapsed =
              (phases := ("editsourcepublish", Time.toMilliseconds elapsed) :: !phases;
               measured := true)
            fun await () =
              let val (result, elapsed) = phase "editsourcewait" wait
              in record elapsed; HolbuildDependencies.outcome_value result end
            fun close () =
              if !measured then ()
              else if done () then record (#2 (wait ()))
              else (finish_put (); Base.remove_file file; stop (); record (Time.- (Time.now (), started)))
          in edit_source_upload := SOME {await = await, close = close} end
      in
        start () handle e => (Base.remove_file file; raise e)
      end
    fun edit_spec parse spec_text (request : Edit.request) =
      let
        val seed = phase "validate" (fn () =>
          let
            val spec = parse spec_text
            val _ = Inputs.verify_action_spec spec
            val _ =
              if not (Edit.eligible spec) then raise Edit.Decline (Edit.IneligibleSeed, "the seed isn't a marked plain check")
              else if #package spec ^ ":" ^ #logical spec <> #theory request
              then raise Edit.Decline (Edit.StaleSeed, "the seed is for a different theory")
              else ()
          in spec end)
        val tc = verified_toolchain (fn () => toolchain (#toolchain seed)) NONE
                   (fn () => Inputs.action_text_value seed "toolchain") "edit seed"
        val _ = HolbuildDependencies.configure_analyser_for_holdir (#holdir tc)
        val identity = {package = #package seed, relative_path = #path (#source seed)}
        val source_file = Base.in_root root (Inputs.action_source_path (#package identity) (#relative_path identity))
        fun old_text hash =
          let
            val file = HolbuildTempPath.temporary "edit-previous"
            fun read () =
              Inputs.fetch_spec_text remote {hash = hash, dst = file}
              handle HolbuildRemoteCache.Unavailable msg => raise Edit.Decline (Edit.SourceUnavailable, msg)
                   | Inputs.ActionFailed (_, msg) => raise Edit.Decline (Edit.SourceUnavailable, msg)
          in
            (Json.edit_check_timed "pull" read before Base.remove_file file)
            handle e => (Base.remove_file file; raise e)
          end
        val previous = old_text (#previous_source request)
        val _ = first_changed := Edit.first_change previous (#source request)
        fun scan source =
          let
            val scratch = HolbuildTempPath.temporary "edit-analysis"
            val path = OS.Path.concat (scratch, OS.Path.file source_file)
            fun analyse () =
              (Base.write_text path source; HolbuildTheorySpans.scan_with_proof_ir_plans true path source)
              handle HolbuildTheoryCheckpoints.Error msg => raise Edit.Decline (Edit.AnalysisFailed, msg)
          in
            OS.FileSys.mkDir scratch;
            (analyse () before Base.remove_tree scratch)
            handle e => (Base.remove_tree scratch; raise e)
          end
        val (assembled, scanned) = phase "analyse" (fn () =>
          let
            val prior_inputs = Shared.Checked.with_slot cache checkout identity (fn slot =>
              Shared.Checked.edit_dependencies slot
                {input_key = #previous_action request, source_hash = #previous_source request})
            val prior_deps =
              case prior_inputs of
                  SOME deps => deps
                | NONE =>
                    let val seed_text = if #sha256 (#source seed) = #previous_source request then previous
                                        else old_text (#sha256 (#source seed))
                    in valOf (#deps (scan seed_text)) end
            val recipe = Shared.Checked.inputs {edit_goal_differences = SOME (#goal_differences request), edit_scan_failures = SOME (#scan_failures request)}
                           spec_text seed prior_deps
            val scanned = scan (#source request)
            val _ = if #deps scanned = SOME prior_deps then ()
                    else raise Edit.Decline (Edit.DependenciesChanged, "the script's dependency facts changed")
          in
            (Shared.Checked.assemble recipe {source_hash = #file request, source_size = Position.fromInt (size (#source request))}, scanned)
          end)
        val _ = keep_edit_source request
        val _ = edit_scan := SOME scanned
      in (#spec assembled, tc) end

    val used_edit_state = ref (NONE : string option)

    fun edit_result verdict decline detail =
      Option.app (fn ({request, admit_ms, emit, ...} : Edit.observer) =>
        if !edit_answered then () else
          let
            val rows = getOpt (Option.map (#executions o #1) (!edit_verdict), "")
            val counts = length (String.tokens (fn c => c = #"\n") rows)
            val log = getOpt (Option.map (#log o #1) (!edit_verdict), build_log ())
            val evidence =
              if verdict <> "failed" then []
              else
                let
                  val handles = getOpt (Option.map (#handles o #1) (!edit_verdict), [])
                  fun quote row = "\"" ^ Json.json_escape row ^ "\""
                in
                  ["\"handles\":[" ^ String.concatWith "," (map quote handles) ^ "]",
                   Json.json_string_field "goal_log" (HolbuildTheoryDiagnostics.failed_goal_log log)] @
                  Json.scan_summary_fields (Option.mapPartial (#scan o #1) (!edit_verdict))
                end
            val view = Diagnostics.hol_log_phases true log (#started (observed_child ()))
                         (Option.map #ended (#outcome (observed_child ())))
            val display = Diagnostics.merge_phases (!phases @ view @ !Actions.resume_steps)
            fun measured name = getOpt (Option.map #2 (List.find (fn (key, _) => key = name) display), 0)
            val prefix_setup_ms = measured "holreplay"
            fun replay_ms ({replay_timing_path, resumed_declaration, ...} : Actions.verdict_event) =
              let
                val timing = Base.read_probe_sidecar replay_timing_path 128 "edit replay timing exceeds 128 bytes"
              in
                case String.tokens Char.isSpace timing of
                    [first, elapsed] =>
                      (case (Int.fromString first, LargeInt.fromString elapsed) of
                           (SOME start, SOME us) => us div 1000 +
                             (if resumed_declaration = SOME start then 0 else prefix_setup_ms)
                         | _ => prefix_setup_ms)
                  | _ => prefix_setup_ms
              end
              handle Base.Error _ => prefix_setup_ms | IO.Io _ => prefix_setup_ms | OS.SysErr _ => prefix_setup_ms
            val replay = getOpt (Option.map (replay_ms o #1) (!edit_verdict), prefix_setup_ms)
            val answer_ms = case !edit_verdict of
                NONE => 0 | SOME (_, start) => Time.toMilliseconds (Time.- (Time.now (), start))
            val timings =
              [("validate", measured "validate"), ("analyse", measured "analyse"), ("select", measured "select"),
               ("source_publish", measured "editsourcepublish"), ("source_wait", measured "editsourcewait"),
               ("cone", measured "editcone"), ("parents", measured "editparents"),
               ("parents_precheck", measured "editparentsprecheck"), ("parents_recheck", measured "editparentsrecheck"),
               ("hydrate", measured "hydrate"), ("restore", measured "restore"), ("resume_modules", measured "editmodules"),
               ("admit", admit_ms + #2 (Cache.admission_since edit_admission_before)), ("start_hol", measured "holload"),
               ("replay", replay), ("run", measured "holscript"),
               ("print_goal", measured "holprint"), ("answer", answer_ms)]
            val body = "{" ^ String.concatWith ","
              ([Json.json_string_field "verdict" verdict,
                Json.json_string_field "file" (#file request),
                Json.json_string_field "record" (#record request),
                Json.json_bool_field "prepare" (#prepare request),
                Json.json_string_field "detail" (Diagnostics.result_detail detail),
                Json.json_string_field "execution_rows" rows,
                Json.json_object_field "statistics"
                  [Json.json_object_field "phases_ms"
                     (map (fn (name, ms) => "\"" ^ name ^ "\":" ^ LargeInt.toString (LargeInt.max (0, ms))) timings),
                   Json.json_int_field "executions" counts]] @
                evidence @ Json.json_optional_string_field "used_state"
                  (if List.exists (fn (phase, _) => phase = "resctxn" orelse phase = "resfpn") (!Actions.resume_steps)
                   then !used_edit_state else NONE) @ Json.json_optional_string_field "reason" (Option.map Edit.reason decline) @
                Json.json_optional_string_field "action" (if !input_key = "" then NONE else SOME (!input_key))) ^ "}"

          in
            time_edit "verdict" (fn () => emit "edit-result" body);
            edit_answered := true;
            if verdict = "passed" then edit_passed_at := SOME (Time.now ()) else ()
          end) edit

    fun edit_publication failure =
      case (edit, !edit_passed_at) of
          (SOME {emit, ...}, SOME passed) =>
            let
              val ended = Time.now ()
              val child = observed_child ()
              val phases = Diagnostics.merge_phases (!phases @ Diagnostics.hol_log_phases true
                (build_log ()) (#started child) (Option.map #ended (#outcome child)))
              fun duration name = getOpt (Option.map #2 (List.find (fn (key, _) => key = name) phases), 0)
              fun number (name, ms) = "\"" ^ name ^ "\":" ^ LargeInt.toString (LargeInt.max (0, ms))
              val result =
                case failure of
                    SOME (_, message) => [Json.json_string_field "status" "not_stored",
                                           Json.json_string_field "error" (Diagnostics.result_detail message)]
                  | NONE => [Json.json_string_field "status" "ready",
                             "\"outputs\":" ^ valOf (!outputs),
                             Json.json_string_field "proof_attempt" attempt_id,
                             Json.json_string_field "proof_deps" (#2 (valOf (!Base.proof_source)))] @
                            Json.json_optional_string_field "toolchain_exact"
                              (Option.map Base.exact_toolchain_key (!marked_toolchain)) @
                            Json.json_optional_string_field "heap_key" (!result_heap_key) @
                            Json.json_optional_string_field "log" (Option.map #1 (!published_log))
            in
              emit "edit-publication" ("{" ^ String.concatWith ","
                (Json.json_string_field "action" (!input_key) ::
                 Json.json_object_field "phases_ms"
                   (map number ([("export", duration "holexport"), ("publish", duration "publish")] @
                     (case failure of
                          SOME _ => []
                        | NONE => [("passed_to_ready", Time.toMilliseconds (Time.- (ended, passed)))]))) ::
                 result) ^ "}")
            end
        | _ => ()

    fun run () =
      let
        val _ = phase "reset" reset
        val _ = List.app keep_blob_file blob_files
        val spec_path = OS.Path.concat(root, ".holbuild/action-spec")
        (* Only a spec the cache doesn't have is rejected; a failed fetch is
           retryable.  The worker hands over the spec it fetched already
           (--spec-file), which must have the digest it was claimed by. *)
        fun fetch_spec () =
          case HolbuildRemoteCache.required (fn () =>
                 HolbuildRemoteCache.fetch_unlisted_blob remote {hash = spec_sha256, dst = spec_path}) of
              HolbuildCacheBackend.Hit => ()
            | HolbuildCacheBackend.Miss => Inputs.reject_spec ("the cache has no spec " ^ spec_sha256)
            | HolbuildCacheBackend.Corrupt msg => raise Inputs.action_failed Inputs.InternalFailure ("cannot fetch the spec: " ^ msg)
        fun take_spec file =
          let val text = Base.read_text file
          in
            if HolbuildHash.string_sha256 text = spec_sha256 then Base.write_text spec_path text
            else Inputs.reject_spec ("the spec file " ^ file ^ " does not have digest " ^ spec_sha256)
          end
        val _ =
          phase "spec" (fn () =>
            (Base.ensure_parent spec_path;
             case spec_file of SOME file => take_spec file | NONE => fetch_spec ()))
        val spec_text = Base.read_text spec_path
      in
        if not (String.isPrefix (Remote.run_spec_header ^ "\n") spec_text) then run_theory spec_text
        else if isSome edit_request then raise Edit.Decline (Edit.IneligibleSeed, "the seed is a run action")
        else run_script spec_text
      end
    and run_script spec_text =
      let
        (* A run's script may load any theory under the root by name, so
           it starts from an empty one, and leaves no records. *)
        val _ = (empty_all (); resident := Inputs.Resident.empty (); Base.ensure_dir root)
        val _ = HolbuildActionSandbox.action_write_dirs := NONE
        val _ = check_cancelled ()
        val spec = Run.parse_run_spec spec_text
        val _ = input_key := #run_key spec
        val _ = Run.verify_run_spec spec
      in
        (* The coordinator may have checked the cache already; a run that
           another worker finished since needs no HOL. *)
        if not (#streams spec) andalso null (#staged spec) andalso Remote.run_already_done remote (#run_key spec) (#outputs spec)
        then "cached"
        else
          let
            val _ = check_cancelled ()
            val tc = verified_toolchain
              (fn () => toolchain (#toolchain spec)) (#toolchain_exact spec)
              (fn () => Run.run_text_value spec "toolchain") "run"
            val log = OS.Path.concat(root, ".holbuild/run.log")
            fun record_usage {cpu_ms, peak_mb} =
              (peak := SOME peak_mb; phases := ("holcpu", cpu_ms) :: !phases)
          in
            run_log := SOME log;
            Run.exec_run (phase "hol", phase "publish")
              check_cancelled remote root tc spec log
              {set_stream_log = fn result => run_stream_log := SOME result, record_usage = record_usage};
            "built"
          end
      end
    and run_theory spec_text =
      let
        val _ = theory_action := true
        val _ = HolbuildActionSandbox.action_write_dirs := SOME writable_dirs
        val parse = Inputs.parse_action_spec
            (fn hash => Inputs.fetch_spec_text remote {hash = hash, dst = OS.Path.concat(root, ".holbuild/action-spec-deps")})
        val prepared = Option.map (edit_spec parse spec_text) edit_request
        val spec_text = getOpt (Option.map #1 prepared, spec_text)
        val spec = parse spec_text
        val _ = input_key := #input_key spec
        val _ = Inputs.verify_action_spec spec
        val _ =
          if isSome edit_request orelse not (isSome (#scan_failures spec)) then ()
          else if isSome (#tool_cache spec) then
            Inputs.reject_spec "scan-failures excludes a persistent tool cache for ordinary builds"
          else if not scan_frames orelse not (isSome result_file) then
            Inputs.reject_spec "scan-failures requires a worker that follows scan frames"
          else if #probe_points spec then
            (case HolbuildCache.publish_blob cache
               {hash = spec_sha256, src = OS.Path.concat (root, ".holbuild/action-spec")} of
                 HolbuildCacheBackend.Published => ()
               | HolbuildCacheBackend.AlreadyPresent => ()
               | _ => raise Inputs.ActionFailed (Inputs.PublishFailure, "could not store the scan's action spec"))
          else ()
        val _ = Option.app (fn ({emit, ...} : Edit.observer) =>
          let
            val hash = HolbuildHash.string_sha256 spec_text
            fun with_spec use =
              let
                val file = HolbuildTempPath.temporary "edit-spec"
                fun place () = (Base.write_text file spec_text; use {hash = hash, src = file})
              in (place () before Base.remove_file file) handle e => (Base.remove_file file; raise e) end
            fun require result =
              case result of
                  HolbuildCacheBackend.Published => ()
                | HolbuildCacheBackend.AlreadyPresent => ()
                | _ => raise Inputs.ActionFailed (Inputs.PublishFailure, "could not store the edited action spec")
            val stored = ref false
            fun store () =
              if !stored then ()
              else (with_spec (require o HolbuildCache.publish_blob cache); stored := true)
            fun publish () = with_spec (fn blob =>
              require (HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.publish_hashed_blob remote blob)))
          in
            emit "edit-build" ("{" ^ String.concatWith ","
              [Json.json_string_field "input_key" (#input_key spec), Json.json_string_field "spec_sha256" hash] ^ "}");
            store_edit_spec := store;
            publish_edit_spec := (fn () => time_edit "edit_spec_remote" publish)
          end) edit
        (* Names the build log, so only once the names are known safe. *)
        val _ = target := (#package spec, #logical spec)
        val _ = Base.source_load_timing_option := #source_load_timing spec
        val forced = #force spec orelse #trace_steps spec
        val _ = log_required := (forced orelse #probe_points spec)
        val _ = if #probe_points spec then
                  (marked_checkout := SOME {package = #package spec, relative_path = #path (#source spec)};
                   marked_spec := spec_text)
                else ()
        val _ = Base.probe_attempt := SOME attempt_id
        val _ = Base.probe_storage_failed := false
        val _ = Cache.publish_builds_remotely := false
        val tc = case prepared of
            SOME (_, tc) => tc
          | NONE => verified_toolchain
          (fn () => phase "toolchain" (fn () => toolchain (#toolchain spec))) NONE
          (fn () => Inputs.action_text_value spec "toolchain") "action"
        val _ = if #probe_points spec then marked_toolchain := SOME tc else ()
        (* The client marks what only it knows (targets, --all-checkpoints);
           what the spec shows is checked here too, so an ineligible spec builds plain. *)
        val pipelined =
          not (isSome edit) andalso pipeline andalso #pipeline spec andalso not forced andalso not (#probe_points spec) andalso null (#extra_outputs spec) andalso
          not (#check_only spec) andalso
          LocalBuild.has_context_tactics tc
        val _ = phase "baseload" (fn () =>
          base_loaded := Run.base_loaded_modules
            {check_cancelled = check_cancelled, record_phase = fn entry => phases := entry :: !phases} tc)
      in
        if forced orelse null ahead_parents then run_plain spec tc forced pipelined else run_ahead spec tc pipelined
      end
    (* Deferred proofs run after the script's later declarations. They can
       time out or exhaust the heap even when they fit in place. *)
    and or_plain started admission attempt plain =
      attempt ()
      handle Inputs.ActionFailed (kind, msg) =>
        let
          val heap_exhaustion = kind = Inputs.MemoryFailure andalso !Diagnostics.memory_cause = SOME "poly-out-of-store"
        in
          if heap_exhaustion orelse kind = Inputs.ProofFailure orelse
             kind = Inputs.TacticTimeoutFailure orelse kind = Inputs.ScriptFailure then
            let
              val cause = HolbuildStatus.local_failure_kind
                {tactic_timed_out = kind = Inputs.TacticTimeoutFailure, message = msg}
              val timings = Diagnostics.fallback_phases started (admission ()) cause
              val hol = getOpt (Option.map #2 (List.find (fn (name, _) => name = "hol") (!phases)), 0)
            in
              withdraw_outline ();
              HolbuildStatus.message_stderr ("holbuild: pipeline: building plain: " ^ msg ^ "\n");
              phases := ("fallbackhol", hol) :: rev timings @ !phases;
              if heap_exhaustion then phases := ("fallbackmemory", 1) :: !phases else ();
              fallback := SOME msg;
              discard_build ();
              plain ()
            end
          else raise Inputs.ActionFailed (kind, msg)
        end
    and run_plain spec tc forced pipelined =
      let
        fun stop () = (stop_early_scan (); stop_preloaded (); Actions.set_preloaded_child NONE; saved_preload := NONE)
      in
        (run_plain_scanning spec tc forced pipelined before stop ())
        handle e => (stop (); raise e)
      end
    and run_plain_scanning spec tc forced pipelined =
      let
        val _ = Inputs.hydrate_steps := []
        (* A check-only action, or a target, which resumes from a checkpoint
           when it can, reads no dependency file then: they are installed
           only when it doesn't, or once it passes (build_light). *)
        val editing = isSome edit
        val record_marked = cone_records andalso Edit.eligible spec
        fun bundle () =
          case #deps_bundle spec of SOME hash => hash
            | NONE => Inputs.inline_cone_key (!marked_spec)
        val light_hydrate =
          not (#install_dependencies_first spec) andalso
          (editing orelse (not forced andalso not pipelined andalso not (#probe_points spec) andalso
           (#check_only spec orelse (#checkpoint_target spec andalso not (#skip_checkpoints spec) andalso share_heaps))))
        (* A cone's cutoff the host recorded: the light hydrate then
           leaves the dependencies' records unread until they are wanted. *)
        val cone_record =
          if editing orelse record_marked then SOME (Run.cone_record_path cache root tc (bundle ()))
          else if cone_records andalso light_hydrate then Option.map (Run.cone_record_path cache root tc) (#deps_bundle spec)
          else NONE
        fun cone_phase phase = phases := phase :: !phases
        fun mark_cone_phase name = cone_phase (name, 1)
        fun mark_cone_bundle () = Option.app (CacheMaintenance.note_cone_bundle cache) (#deps_bundle spec)
        fun note_cone path event fields =
          Option.app (fn bundle =>
            let
              val note = "holbuild: cone journal\t" ^
                String.concatWith "\t" (event :: OS.Path.file path :: bundle ::
                  IntInf.toString (Time.toNanoseconds (Time.now ())) :: fields)
            in cone_diagnostics := ConeJournal note :: !cone_diagnostics end)
            (#deps_bundle spec)
        fun note_cone_hints hints =
          (if null (!base_loaded) then () else cone_fill := Hinted hints;
           Option.app (fn bundle =>
            cone_diagnostics := ConeHints (Diagnostics.cone_hint_line bundle (#deps spec) hints) :: !cone_diagnostics)
            (#deps_bundle spec))
        fun fence_columns (SOME ({epoch, ordinal, generation} : HolbuildCacheBackend.manifest_fence)) =
              [epoch, IntInf.toString ordinal, String.toString generation]
          | fence_columns NONE = ["-", "-", "-"]
        fun skip_cone path reason = (mark_cone_phase "coneskip"; note_cone path "skip" [reason])
        fun start_manifest_fence path checked =
          case checked of
              HolbuildCacheBackend.ManifestFenced {fence, ...} => SOME fence
            | HolbuildCacheBackend.ManifestUnfenced reason =>
                (case HolbuildCache.settle_manifest_fence cache of
                     HolbuildCacheBackend.ManifestFenced {fence, ...} => SOME fence
                   | HolbuildCacheBackend.ManifestUnfenced failure =>
                       (skip_cone path (reason ^ "/" ^ failure); NONE)
                   | HolbuildCacheBackend.ManifestsBusy => (skip_cone path reason; NONE))
            | HolbuildCacheBackend.ManifestsBusy => NONE
        fun read_cone path =
          let
            open HolbuildCacheBackend
            val {record, checked, stored} =
              if editing then Run.read_edit_cone_record cache path (cone_intersects spec) NONE check_cancelled
              else Run.read_cone_record cache path (cone_intersects spec)
            val current = case checked of ManifestFenced {fence, ...} => SOME fence | _ => NONE
            val known =
              case record of
                  Run.ConeRecorded (_, cone) =>
                    (mark_cone_bundle (); mark_cone_phase "conehit";
                     if stored <> current then mark_cone_phase "coneadvance" else ();
                     SOME cone)
                | Run.ConeStale reason =>
                    (mark_cone_phase "conestale";
                     note_cone path "stale" (reason :: fence_columns stored @ fence_columns current);
                     NONE)
                | Run.ConeUnsettled => (skip_cone path "busy"; NONE)
                | Run.ConeAbsent => NONE
            val fence =
              if editing then
                let
                  val (fence, cone) = require_edit_cone record
                  val _ = edit_cone := SOME {path = path, fence = fence, key = #deps_output_key cone}
                in SOME fence end
              else start_manifest_fence path checked
            val _ = case (record, fence) of (Run.ConeAbsent, SOME _) => mark_cone_phase "coneabsent" | _ => ()
          in (known, fence) end
        val (known_cone, start_fence) =
          case cone_record of
              SOME path =>
                phase (if editing then "editcone" else "coneguard") (fn () =>
                  if editing orelse light_hydrate then read_cone path
                  else (NONE, start_manifest_fence path (HolbuildCache.check_manifest_fence cache NONE (fn _ => false))))
            | NONE =>
                (if cone_records andalso light_hydrate then mark_cone_phase "conenopath" else ();
                 (NONE, NONE))
        (* The saved state starts loading once the source is in place: on a
           recorded cone, before the light hydrate's dependency walk. *)
        fun start_preload () =
          if not last_host orelse not share_heaps orelse deps_heap_only orelse #skip_checkpoints spec orelse #probe_points spec
             orelse isSome (#scan_failures spec)
          then ()
          else
            let val action = Inputs.spec_theory_action root spec (Run.cutoff_context spec NONE)
            in
              case Shared.prefix_preload acquire_record (Checkpoints.share_store cache) checkout checkpoint_root tc action of
                  NONE => ()
                | SOME {states, predict} =>
                    (let
                      val stage = Actions.action_stage root action
                      val _ = Actions.prepare_theory_stage false (#check_only spec) (ProofSetup.preparation_recheck ()) tc root action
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
                          (* It launches from this host's saved state, before the restore that keeps it. *)
                          deps_heap_start := SOME "local";
                          (Cache.source_load_context (ProofSetup.checkpoint_target_enabled (Inputs.spec_policy spec)) start, Cache.HolState chosen, files)
                        end
                      fun child_time (started, ended) =
                        case preload_window () of
                            NONE => 0
                          | SOME (loaded, released) =>
                              let val began = getOpt (Option.map Time.toMilliseconds (!hol_phase_start), started)
                              in LargeInt.max (0, loaded - LargeInt.max (started, began)) + ended - released end
                      val started = Time.toNanoseconds (Time.now ())
                      val observation = ref Cache.unstarted_child
                      val child = Actions.start_in_background
                        (fn () => HolbuildProcessGroup.with_cancellation_token
                          (fn token => Cache.run_hol_files_to_log_prepared
                             {token = SOME token, on_lease = fn await => await_lease := await,
                              child_time = child_time, tools = Option.map tool_path (#tool_cache spec),
                              scratch = map scratch_path (#scratch_inputs spec), ready = Option.map Cache.PrefixFailure ready, missing_loads = true, monitor = NONE}
                             observation tc Cache.theory_child_oom_score stage stage prepare Base.script_build_log_file
                             (SOME (Checkpoints.current_build_log (Checkpoints.current_log_dir root (#package spec) (#logical spec))))
                             "hol run failed while building theory script"))
                      fun stop () =
                        (Mutex.lock mutex;
                         (if !stopped orelse !released andalso #done child () then ()
                          else
                            (stopped := true; #stop child (); ignore (#wait child ()) handle _ => ();
                             if !released then () else
                               (HolbuildActionSandbox.child_completed := false;
                                if isSome (!choice) then phases := ("preloadmiss", 1) :: !phases else ();
                                !await_lease ())))
                         before Mutex.unlock mutex)
                        handle e => (Mutex.unlock mutex; raise e)
                      fun release () =
                        (check_cancelled (); preload_timing := SOME (loaded, Time.now ()); released := true;
                         (Base.write_text gate "" handle e => (released := false; preload_timing := NONE; raise e));
                         phases := ("preloaded", 1) :: !phases)
                      val run = {context = fn () => !choice, ready = ready, release = release, stop = stop,
                                 active = fn () => not (!stopped) andalso not (#done child ()),
                                 child = child, admission = admission, observation = observation}
                      val _ = saved_preload := SOME {states = states, deps = #1 (hd states), started = started, run = run}
                    in () end
                    handle _ => (discard_unselected states []; saved_preload := NONE))
            end
        val light = trace_hydrate "hydrate" (fn () =>
          hydrate_phase (fn () => Inputs.hydrate_action_root (SOME cache_stats) remote hydrate_source root (!resident) spec
            (if light_hydrate andalso isSome known_cone then Inputs.LightKnown start_preload
             else if light_hydrate then Inputs.Light else Inputs.Full)))
        val _ = if isSome known_cone orelse not (isSome light) then () else start_preload ()
        (* The script's analysis with proof steps, which the build needs
           before it restores, runs while the lookups below do; one nobody
           takes is stopped.  Without proof steps the boundary scan runs
           after them, as before. *)
        val _ =
          if editing orelse not (ProofSetup.proof_steps_enabled (Inputs.spec_policy spec)) then ()
          else
            let
              val source_file = Base.in_root root (Inputs.action_source_path (#package spec) (#path (#source spec)))
              val source_text = Base.read_text source_file
              val {wait, stop, ...} =
                Actions.start_in_background (fn () => HolbuildTheorySpans.scan_with_proof_ir_plans
                  (ProofSetup.timed_declarations (Inputs.spec_policy spec)) source_file source_text)
            in
              early_scan := SOME {source_file = source_file, source_text = source_text, wait = wait, stop = stop}
            end
            (* The scan is only a head start: if the source can't be read
               or no thread started, the build scans after the lookups, and
               says what is wrong. *)
            handle _ => ()
        fun known path = Option.mapPartial (fn {records, ...} => Inputs.Resident.file_hash (records ()) path) (!light_records)
        val (done, cutoff, earlier) =
          phase "cutoff" (fn () =>
            let
              val (cutoff, cutoff_inputs) = phase "cutofflocal" (fn () =>
                case if light_hydrate then known_cone else NONE of
                    SOME cone => (Run.known_early_cutoff spec cone, NONE)
                  | NONE =>
                      let
                        val {snapshots, cone, disk_manifest} =
                          walked_cone spec ((case light of SOME {records, ...} => [records ()] | NONE => []) @ [!resident])
                        val cutoff = Option.mapPartial (Run.known_early_cutoff spec) cone
                        val _ =
                          if not editing orelse Option.map #deps_output_key cone = Option.map #deps_output_key known_cone
                          then ()
                          else
                            (Option.app (Run.forget_cone_record cache o #path) (!edit_cone);
                             raise Edit.Decline (Edit.ConeChanged, "the installed outputs differ from the dependency cone"))
                        fun write_cone path start cone =
                          let
                            val _ = Actions.test_pause "HOLBUILD_TEST_CONE_WRITE_PAUSE"
                            val started = Time.toNanoseconds (Time.now ())
                          in
                            case Run.write_cone_record cache path start (cone_intersects spec) cone of
                                Run.ConeWritten fence =>
                                  (mark_cone_bundle (); mark_cone_phase "conewrite";
                                   note_cone path "write" (IntInf.toString started :: fence_columns (SOME fence)))
                              | Run.ConeWriteRefused reason =>
                                  (mark_cone_phase "coneskip"; note_cone path "write-skip" [reason])
                          end
                        val _ =
                          if editing then ()
                          else if record_marked then
                            (case (cone_record, start_fence, cone) of
                                 (SOME path, SOME start, SOME current) =>
                                   if disk_manifest then () else write_cone path start current
                               | _ => ())
                          else Run.when_cone_record_writable
                            {enabled = cone_records, path = cone_record, fence = start_fence, cone = cone,
                             light = light, disk_manifest = disk_manifest, base_loaded = not (null (!base_loaded)),
                             mark = cone_phase, note_hints = note_cone_hints}
                            write_cone
                      in
                        (cutoff, if disk_manifest then NONE
                                 else Option.map (fn {deps_key, ...} => (deps_key, snapshots)) cutoff)
                      end)
              val cone_hit = if isSome known_cone then cone_record else NONE
              val _ = light_records := Option.map
                (fn {records, hints} =>
                    {records = records, hints = hints, cutoff_inputs = cutoff_inputs, cone_hit = cone_hit}) light
              (* The action's own entry and the earlier build's are looked up
                 side by side. *)
              val done = ref false
              val earlier = ref (fn () => NONE)
              fun look_up_earlier ({pair_key, ...} : Run.early_cutoff) =
                let val entry = HolbuildRemoteCache.get_action remote pair_key
                in earlier := (fn () => entry) end
                handle e => earlier := (fn () => raise e)
              val done_ms = ref NONE and pair_ms = ref NONE
              fun timed took f =
                let val t0 = Time.now ()
                    fun record () = took := SOME (Time.toMilliseconds (Time.- (Time.now (), t0)))
                in (f () before record ()) handle e => (record (); raise e) end
              fun record_lookups () =
                phases := List.mapPartial (fn (name, took) => Option.map (fn ms => (name, ms)) (!took))
                                          [("cutoffdone", done_ms), ("cutoffpair", pair_ms)] @ !phases
              val _ =
                if forced orelse editing then ()
                else
                  ((phase "cutoffremote" (fn () =>
                      ProofSetup.parallel_all 2 (fn look_up => look_up ())
                        [fn () => timed done_ms (fn () => done := Inputs.action_already_done known remote root spec),
                         fn () => Option.app (fn c => timed pair_ms (fn () => look_up_earlier c)) cutoff])
                    handle e => (record_lookups (); raise e));
                   record_lookups ())
              val alias = not (#check_only spec) andalso not (Option.isSome light)
            in
              (* A failed pair lookup raises here, as it did inside
                 reuse_earlier_build, whose handler covers only its last case. *)
              (!done orelse
               (not forced andalso
                phase "cutoffreuse" (fn () => Run.reuse_earlier_build known remote root spec {alias = alias} (!earlier ()))),
               cutoff, !earlier)
            end)
        (* After a light hydrate's install, which empties the action's own
           outputs: restored again, now checked against the installed
           dependencies, and the early cutoff's entry written. *)
        fun restored_again () =
          not (Option.isSome light) orelse
          phase "cutoff" (fn () =>
            Inputs.action_already_done known remote root spec orelse
            Run.reuse_earlier_build known remote root spec {alias = true} (earlier ()))
        fun cached_result () =
          let
            val _ =
              if #probe_points spec then
                Base.proof_source := SOME (#sha256 (#source spec), #deps_key (Run.cutoff_context spec cutoff))
              else ()
            fun retain identity (cone : Run.early_cutoff) =
              let
                val generation = checked_generation
                val action = Inputs.spec_theory_action root spec (Run.cutoff_context spec (SOME cone))
                val heap_key = Shared.shared_heap_key tc root action
                val deps_output_key = #deps_output_key cone
                fun refresh slot =
                  if Shared.Checked.accept_cached slot
                       {generation = generation, deps_output_key = deps_output_key, heap_key = heap_key}
                       (!marked_spec) spec then ()
                  else
                    let
                      val policy = Inputs.spec_policy spec
                      val source_file = #source_file action
                      val source = Base.read_text source_file
                      val early = take_early_scan policy source_file source
                      val checkpoints =
                        phase "analyse" (fn () => LocalBuild.action_checkpoints_with early tc policy checkpoint_root action source)
                      val parents = Binarymap.listItems
                        (Actions.read_dat_parent_hashes (Base.in_root root (#data_path (#outputs spec))))
                      val store = Checkpoints.share_store cache
                      val portable_inputs = Inputs.replay_portable_inputs spec
                      val source_hash = #sha256 (#source spec)
                      val scoped = LocalBuild.host_heap_location store
                        (Shared.source_preload_family heap_key action)
                      val {heap, stored, ...} =
                        LocalBuild.host_heap_location store (Shared.checked_preload_family_for portable_inputs heap_key)
                      fun publish deps preload_family =
                        ignore (Shared.Checked.write slot
                          {generation = generation, carry_previous = true, edit_base = NONE, attempt = attempt_id,
                           inputs = SOME (Shared.Checked.inputs {edit_goal_differences = NONE, edit_scan_failures = NONE} (!marked_spec) spec deps),
                           context_use = Shared.Checked.CheckedOnly,
                           action = action, base_state = HolbuildToolchain.base_state tc,
                           source = source, source_hash = source_hash, context_paths = [],
                           resumed = NONE, resume_before = size source, prefix_complete = true,
                           declaration_ends = map #2 (#spans (#declarations checkpoints)),
                           theorem_checkpoints = #theorem_checkpoints checkpoints, evidence = Shared.Checked.cached_evidence parents,
                           points = [], deps_output_key = deps_output_key, heap_key = heap_key, timeouts = ProofSetup.proof_timeouts policy,
                           preload_family = preload_family})
                      fun retain_preload deps =
                        case Shared.with_verified_source_preload scoped (Shared.source_script source_hash action)
                               (fn _ => SOME (publish deps (SOME (#heap scoped)))) of
                            SOME () => ()
                          | NONE =>
                              if Checkpoints.file_exists stored then
                                Checkpoints.with_store_family_lease store heap
                                  (fn () => publish deps (if Checkpoints.file_exists stored then SOME heap else NONE))
                              else publish deps NONE
                    in
                      Option.app (fn deps =>
                        if !cancelled orelse not (Inputs.remote_parent_hashes_match remote (Inputs.theory_spec_deps spec) parents) then ()
                        else retain_preload deps) (#deps checkpoints)
                    end
              in Shared.Checked.with_slot cache checkout identity refresh end
          in
            ((case (!marked_checkout, cutoff) of
                  (SOME identity, SOME cone) => if !cancelled then () else retain identity cone
                | _ => ())
             handle e => Base.warn ("could not retain cached checked states: " ^ General.exnMessage e));
            if share_heaps andalso ProofSetup.checkpoint_enabled (Inputs.spec_policy spec) then
              result_heap_key :=
                (let
                   val action = Inputs.spec_theory_action root spec (Run.cutoff_context spec cutoff)
                   val ordinary = Shared.shared_heap_key tc root action
                   val scoped = Shared.source_heap_key ordinary action
                   val _ = result_heap_key := SOME ordinary
                 in
                   SOME (if Shared.lookup_heap remote ordinary = "miss" andalso
                            Shared.lookup_heap remote scoped <> "miss" then scoped else ordinary)
                 end)
                handle e => Base.warn ("could not compute the shared heap key: " ^ General.exnMessage e)
            else ();
            if #probe_points spec andalso not (#check_only spec) then
              outputs := SOME (Run.output_identities root spec)
            else ();
            "cached"
          end
      in
        if editing then build_light spec tc false cutoff
        else if done then
          (* The entry may have come from the worker's local cache, so make
             sure the remote, where the result counts, holds it too.  A
             light hydrate's dependencies are installed first, which checks
             that each fits its parents, as no heap vouches for them here. *)
          (discard_preloaded [];
           install_light spec tc cutoff;
           if #check_only spec then cached_result ()
           else if restored_again () then
             (phase "check" (fn () => phase "publish" (fn () => Inputs.check_remote_publication remote root spec));
              cached_result ())
           else build spec tc forced cutoff NONE false)
        else if pipelined then
          let val admission_before = !Cache.hol_children_admission_ms
          in
            or_plain (Time.now ()) (fn () => !Cache.hol_children_admission_ms - admission_before)
              (fn () => build spec tc forced cutoff NONE true)
              (fn () => (reset_build_dirs (); build spec tc forced cutoff NONE false))
          end
        else if Option.isSome light then build_light spec tc forced cutoff
        else build spec tc forced cutoff NONE false
      end
    (* A build on a light hydrate: the dependencies are installed before
       HOL starts from a fresh preload, which loads them, and before a
       passing run's outputs are checked and installed (a check-only run
       has none).  A run resuming from a
       checkpoint reads none, unless its script loads one the preload that
       saved its heap didn't: HOL then finds no file, which the child
       writes on a line of its own even for a quiet load (missing_loads_line),
       and the build runs again on every dependency installed.  The installed files must give
       the records' hashes: the context the build restored, and publishes
       a failed prefix under, is keyed by those. *)
    and build_light spec tc forced cutoff =
      let
        fun light () = Option.isSome (!light_records)
        (* A child on every dependency installed finds what a full install
           gives, and writes no more than one. *)
        fun before_preload () =
          (install_light spec tc cutoff;
           Base.report_missing_loads := false;
           if #check_only spec then ()
           else Modules.prefetch_modules remote root tc (action_cone tc {deps = #deps spec, loads = #loads spec}))
        (* A file a full install gives: one of a dependency's, by its
           stem's name, wherever the script looked for it.  A file no
           dependency has stays missing on a full install. *)
        fun after_pass log =
          if light () andalso Diagnostics.log_names_missing_file (dependency_file spec) log then
            if isSome (!edit_passed_at) then
              raise Inputs.ActionFailed (Inputs.PublishFailure, "a dependency file was missing after the edit passed")
            else raise Actions.RetryMissingLoad
          else if #check_only spec then check_cone_hit spec cutoff
          else install_light spec tc cutoff
        fun set_hooks preload passed report =
          (Base.before_fresh_preload := preload; Base.after_child_passed := passed; Base.report_missing_loads := report)
        fun clear_hooks () = set_hooks (fn () => ()) (fn _ => ()) false
        fun light_build () =
          (set_hooks before_preload after_pass true;
           build spec tc forced cutoff NONE false before clear_hooks ())
          handle e => (clear_hooks (); raise e)
        (* Nothing of the light run is kept: its failure, checkpoints and
           publications were of a script that lacked a file. *)
        fun rerun () =
          (trace_hydrate "hydretry" (fn () =>
             (stop_preloaded (); saved_preload := NONE; Actions.set_preloaded_child NONE;
              discard_build ();
              reset_build_dirs ();
              install_light spec tc cutoff));
           phases := ("lightrerun", 1) :: !phases;
           build spec tc forced cutoff NONE false)
      in
        if isSome edit_scan_failures orelse isSome (#scan_failures spec) then (before_preload (); build spec tc forced cutoff NONE false)
        else
          light_build ()
          handle Actions.RetryMissingLoad => rerun ()
               | e as Inputs.ActionFailed (kind, msg) =>
                   if not (isSome (!edit_passed_at)) andalso
                      (kind = Inputs.ProofFailure orelse kind = Inputs.TacticTimeoutFailure) andalso
                      needs_light_rerun spec msg (build_log ())
                   then rerun ()
                   else raise e
      end
    (* The early cutoff from the dependencies' records in RECORDS, and
       whether a manifest was read from disk for it. *)
    and walked_cone spec records =
      let
        val snapshots = map Inputs.Resident.snapshot records
        val disk_manifest = ref false
        val manifest = Inputs.resident_manifests root (Inputs.theory_spec_deps spec) snapshots
        fun known_manifest path =
          case manifest path of
              NONE => (disk_manifest := true; NONE)
            | lines => lines
        val cone =
          Run.spec_cone_cutoff
            {dep_hashes = Run.resident_hashes root snapshots,
             skip_loaded = {base_loaded = !base_loaded, follow = true, known_manifest = known_manifest}}
            root spec
      in
        {snapshots = snapshots, cone = cone, disk_manifest = !disk_manifest}
      end
    (* A passing check-only run installs nothing, so a cone record it took
       is checked against the dependencies' records instead, as an install
       would check it. *)
    and check_cone_hit spec cutoff =
      case !light_records of
          SOME {records, cone_hit = SOME hit, ...} =>
            let val {cone, ...} = walked_cone spec [records (), !resident]
            in
              if Option.map #deps_key (Option.mapPartial (Run.known_early_cutoff spec) cone) = Option.map #deps_key cutoff
              then ()
              else (Run.forget_cone_record cache hit;
                    raise Inputs.action_failed Inputs.InternalFailure
                            "the dependencies' records differ from the cone record the build started from")
            end
        | _ => ()
    (* Installs the dependencies a light hydrate left out, whose files must
       give the records' hashes, and forgets the cone's modules found
       before they were installed. *)
    and install_light spec tc cutoff =
      case !light_records of
          NONE => ()
        | SOME {hints, cutoff_inputs, cone_hit, ...} =>
            let
              val _ = cone_fill := NoFill
              val _ = light_records := NONE
              val _ = Inputs.hydrate_steps := []
              val deps_key = Option.map #deps_key cutoff
              fun install () =
                let
                  val _ = Inputs.hydrate_action_root (SOME cache_stats) remote hydrate_source root (!resident) spec (Inputs.Install (hints ()))
                  val installed = Inputs.Resident.snapshot (!resident)
                  fun recompute () =
                    Option.map #deps_key (Run.spec_early_cutoff_with
                      {dep_hashes = Run.resident_hashes root [installed],
                       skip_loaded = {base_loaded = !base_loaded, follow = true,
                         known_manifest = Inputs.resident_manifests root (Inputs.theory_spec_deps spec) [installed]}}
                      root spec)
                  fun same_context () =
                    (* With no disk manifest reads, the context is a function
                       of the spec, base modules and these output hashes. *)
                    (case cutoff_inputs of
                         SOME (key, initial) => SOME key = deps_key andalso Run.same_resident_outputs root spec initial installed
                       | NONE => false) orelse
                    trace_hydrate "hydcutofffull" (fn () => Inputs.hydrate_step "hydcutofffull" recompute) = deps_key
                in
                  trace_hydrate "hydcutoff" (fn () => Inputs.hydrate_step "hydcutoff" same_context)
                end
            in
              if trace_hydrate "hydinstall" (fn () => hydrate_phase install) then ()
              else (Option.app (Run.forget_cone_record cache) cone_hit;
                    let val message = "the dependencies installed differ from the records the build started from"
                    in if isSome edit then raise Edit.Decline (Edit.ConeChanged, message)
                       else raise Inputs.action_failed Inputs.InternalFailure message
                    end);
              cone_modules := NONE;
              Modules.store_missing_modules := NONE
            end
    (* Publishes the outline the pipelined theory child in STAGE published
       there, for children loading ahead of the theory.  A failure costs
       them only the wait for its entry. *)
    and publish_outline (action : Base.theory_action) policy stage =
      let
        val {key, manifest} =
          case Modules.cache_outline (#input_key action) (#logical action) policy stage outline_snapshot of
              SOME entry => entry
            | NONE => raise Base.Error "the local cache refused its outline"
      in
        ignore (Inputs.upload_entry_blobs remote (fn _ => false) manifest);
        (case HolbuildRemoteCache.replace_action_unconditionally remote {key = key, text = manifest} of
             HolbuildCacheBackend.Published => ()
           | HolbuildCacheBackend.AlreadyPresent => ()
           | _ => raise Base.Error "the remote cache refused its entry");
        HolbuildStatus.message_stderr "holbuild: pipeline: published the outline\n";
        (* The worker tells the coordinator, which then lets the theory's
           children be claimed ahead beyond the batch's cap. *)
        Option.app (fn file => Base.write_text (file ^ ".outline") "") (!HolbuildActionSandbox.result_file)
      end
      handle e => Base.warn ("not publishing the outline: " ^ General.exnMessage e)
    (* The build of an action whose own entry the cache doesn't hold, from
       the deps context CUTOFF names; AHEAD is the child exec-action started
       ahead of the action's parents, with what it set up before, PIPELINED
       whether the action builds pipelined. *)
    and build spec tc forced cutoff ahead pipelined =
      let
        val wanted = {deps = #deps spec, loads = #loads spec}
        val cone = action_cone tc wanted
        fun module_count_inputs () =
          let
            fun source {stem, target, ...} =
              let
                val path = Base.in_root root stem
                val installed = Inputs.Resident.theory (!resident) path
                val record = if isSome installed then installed
                             else Option.mapPartial (fn {records, ...} => Inputs.Resident.theory (records ()) path) (!light_records)
              in
                Option.map (fn {source, ...} => stem ^ " " ^ target ^ " " ^ source) record
              end
            val deps = List.mapPartial source (#deps spec)
          in
            if length deps = length (#deps spec)
            then SOME (List.mapPartial (fn Base.LoadTheory name => SOME ("load=" ^ name) | _ => NONE) (#loads spec) @ deps)
            else NONE
          end
        fun resident_cone () =
          if Option.getOpt (Option.map (fn {records, ...} => null (Inputs.Resident.keys (records ()))) (!light_records), true)
          then Modules.cone_module_names tc cone
          else NONE
        fun infer_missing (ctx : Shared.shared_context) =
          Modules.inferred_heap_missing tc (#heap_key ctx) module_count_inputs resident_cone
        fun set_write_modules () =
          if !HolbuildActionSandbox.child_completed andalso Shared.module_writer_supported tc
          then write_modules := SOME (fn () => Modules.prepare_module_writer remote root tc cone) else ()
        val action = Inputs.spec_theory_action root spec (Run.cutoff_context spec cutoff)
        val _ = note_heap_key_inputs tc spec cutoff action
        val _ = (cone_modules := NONE; Modules.store_missing_modules := NONE)
        val policy = Inputs.spec_policy spec
        (* A local entry that didn't restore must not stand in for this
           build's when the publication is checked, and, as in a local
           build, its theory's checkpoints may hold parents other than
           the ones now restored.  A forced check-only action replaces no
           entry, so it keeps the one it skipped. *)
        val _ =
          case if isSome edit then NONE else HolbuildCache.get_action cache (#input_key spec) of
              SOME _ =>
                ((if forced andalso #check_only spec then () else HolbuildCache.remove_action cache HolbuildCacheBackend.Rerun (#input_key spec));
                 if forced orelse not (ProofSetup.checkpoint_saves_enabled policy) then ()
                 else (discard_preloaded []; Checkpoints.remove_checkpoint_family (Actions.action_checkpoint_base checkpoint_root action)))
            | NONE => ()
        val policy =
          if pipelined then LocalBuild.speculative_policy policy
          else if not (#probe_points spec) andalso (not share_heaps orelse deps_heap_only) then LocalBuild.unshared_checkpoints_policy share_heaps policy
          else policy
        val source_stage = ref (NONE : Source.t option)
        val ordinary_stage = Checkpoints.stage_root_at root (#input_key action)
        fun stage_root () =
          case !source_stage of
              SOME source => Source.stage_root source_store source
            | NONE => ordinary_stage
        fun stage () = Actions.action_stage_at (stage_root ()) action
        fun start_source_stage digest =
          (Source.stage_io (fn () =>
             let
               val source = Source.create source_store digest (#script_dir action) (OS.Path.file (#source_file action))
               val _ = ignore (Source.stage_root source_store source)
               val _ = Checkpoints.lease_store_family source_store (Source.family source)
             in source_stages := source :: !source_stages; source_stage := SOME source end)
           handle Source.StageUnavailable msg => Base.warn ("could not stage a reusable call source: " ^ msg))
        fun drop_source_stage msg =
          (Base.warn ("could not stage a reusable call source: " ^ msg);
           Option.app (fn source =>
             (Source.stage_io (fn () => Source.discard source_store source)
              handle Source.StageUnavailable _ => ())) (!source_stage);
           source_stage := NONE)
        val log_dir = Checkpoints.current_log_dir root (#package spec) (#logical spec)
        val oom_before = Diagnostics.cgroup_oom_kills ()
        fun validated_child_failure scan status log_path msg =
          let
            val (failure, text) =
              if isSome scan
              then (Inputs.ProofFailure, msg)
              else Diagnostics.classify_run_failure_with_status status (stage ()) log_path oom_before msg
            val failure_log = if isSome scan then Actions.first_scan_failure_log (stage ()) else log_path
          in
            if failure = Inputs.ProofFailure andalso Diagnostics.lost_restored_file (!resident) root msg failure_log then
              (Base.remove_file resident_file;
               (Inputs.InternalFailure, "the action root lost a file the hydrate restored:\n" ^ text))
            else if (failure = Inputs.ProofFailure orelse failure = Inputs.TacticTimeoutFailure) andalso scratch_input_lost () then
              (Inputs.InternalFailure, "a scratch input left the worker's cache while the action ran:\n" ^ text)
            else (failure, text)
          end
        val _ = Actions.dropped_checkpoints := 0
        val _ = Actions.rejected_heap_modules := 0
        val _ = Actions.published_checkpoints := 0
        val _ = Actions.published_record := 0
        val _ = Actions.record_blobs := []
        val _ = Actions.record_attempt := NONE
        val _ = Actions.publish_remote_reads := 0
        val _ = Actions.discarded_deps_heap := false
        val _ = Actions.preloaded_deps_heap := false
        val outlined = getOpt (Option.map #outlined ahead, false)
        (* An outline failure must be retried plain, with no pending uploads. *)
        fun build_failure e =
          if not outlined then raise e else
            (deferred := (fn () => ());
             claim_heap := (fn () => ());
             stage_failed := (fn _ => NONE);
             tools_first := (fn () => ());
             raise Inputs.ActionFailed (Inputs.AheadAbandoned, "built on an outline: " ^
                                 (case e of Inputs.ActionFailed (_, msg) => msg | _ => General.exnMessage e)))
        fun child_failure scan msg =
          (peak := Diagnostics.peak_rss_mb (stage ());
           if not (!HolbuildActionSandbox.child_completed) orelse !Base.probe_storage_failed then
             raise Inputs.action_failed Inputs.InternalFailure msg
           else
             let
               val status =
                 case #outcome (observed_child ()) of
                     SOME {status, ...} => (not (OS.Process.isSuccess status), Cache.death_signal status)
                   | NONE => (false, NONE)
             in raise Inputs.ActionFailed (validated_child_failure scan status (build_log ()) msg) end)
        val generated_metadata =
          (let
            (* A child loading ahead can write the source by now. *)
            val original_source =
              case ahead of SOME {source_text, ...} => source_text | NONE => Base.read_text (#source_file action)
            val source_text =
              if not pipelined orelse ProofSetup.proof_steps_enabled policy then original_source
              else
                LocalBuild.deferred_source (ProofSetup.has_suspension_pruning tc) original_source
                  (ProofSetup.discover_theorem_boundaries_strict (#source_file action) original_source)
                handle Base.Error msg => raise Inputs.ActionFailed (Inputs.ScriptFailure, "cannot defer the proofs: " ^ msg)
            val early = case !edit_scan of SOME scanned => SOME (fn () => scanned)
                                       | NONE => take_early_scan policy (#source_file action) source_text
            val checkpoints =
              phase "analyse" (fn () => LocalBuild.action_checkpoints_with early tc policy checkpoint_root action source_text)
            val _ = Actions.test_pause "HOLBUILD_TEST_BUILD_PAUSE"
            val shared =
              if not share_heaps orelse not (ProofSetup.checkpoint_enabled policy) then NONE
              else
                SOME (Shared.shared_context Shared.OrdinaryHeap deps_heap_only checkout cache checkpoint_root tc root policy action checkpoints)
                handle e => (Base.warn ("not sharing heaps: " ^ General.exnMessage e); NONE)
            val _ = result_heap_key := Option.map #heap_key shared
            val marked = ProofSetup.probe_points_enabled policy
            val marked_check_only = ProofSetup.checks_only policy andalso marked
            val retains_checked = marked andalso isSome cutoff andalso not (isSome ahead)
            val portable_inputs = Inputs.replay_portable_inputs spec
            fun checked_heap_key () =
              case shared of SOME ctx => #heap_key ctx | NONE => Shared.shared_heap_key tc root action
            val base_context = Cache.toolchain_base_context tc
            val deps_loaded = Checkpoints.deps_loaded_path (Actions.action_checkpoint_base checkpoint_root action) (#deps_key action)
            val unscoped_heap =
              if retains_checked andalso (portable_inputs orelse marked_check_only) andalso ProofSetup.saves_progress policy then
                SOME (LocalBuild.host_heap_location (Checkpoints.share_store cache)
                        (Shared.checked_preload_family_for portable_inputs (checked_heap_key ())))
              else NONE
            val digest = #sha256 (#source spec)
            val script = Shared.source_script digest action
            fun scoped_context captured = Shared.shared_context (Shared.SourceHeap {script = script, captured = captured})
              deps_heap_only checkout cache checkpoint_root tc root policy action checkpoints
            val resumes = Actions.resumes_from_checkpoints policy action
            val source_heap = LocalBuild.host_heap_location source_store (Shared.source_preload_family (checked_heap_key ()) action)
            val can_use_source = retains_checked andalso portable_inputs andalso
                                 Actions.checkpoint_source_reusable policy action
            fun place location =
              LocalBuild.restore_local_heap (fn () => ()) location base_context checkpoint_root action
            fun place_scoped () = Shared.with_source_preload (fn source => fn restore => restore source)
              source_heap script deps_loaded (fn () => place source_heap)
              (fn source => fn placed => (source, placed))
            val _ = Actions.capture_deps_heap :=
              (if retains_checked orelse (isSome shared andalso not marked_check_only)
               then Actions.CaptureHeapAndModules else Actions.NoCapture)
            val _ = if retains_checked then Actions.captured_deps_heap := NONE else ()
            (* Loading ahead found no heap to restore before it went on. *)
            fun restore_shared context placed =
              case (context, ahead, placed) of
                  (SOME ctx, NONE, NONE) =>
                    let
                      (* The restore turns its failures into a fresh
                         preload; a failed install fails the action. *)
                      val install_failure = ref (NONE : exn option)
                      fun install () =
                        if Option.isSome (!light_records) then
                          ((stop_preloaded (); install_light spec tc cutoff; true)
                           handle e => (install_failure := SOME e; raise e))
                        else false
                      val restored =
                        (Shared.restore_steps := [];
                         Modules.declining_heap := NONE;
                         (phase "restore" (fn () => Stats.phase (SOME cache_stats) Stats.Restore (fn () =>
                            Shared.restore_shared_checkpoints_with_preload keep_preloaded stop_preloaded
                              (Option.map #started (!saved_preload))
                              acquire_record remote ctx resumes
                              (* A throwaway run only reads the host's records. *)
                              last_host (not (ProofSetup.checkpoint_saves_enabled policy))
                              (Modules.fetch_heap_modules remote tc)
                              (fn found =>
                                 not (#check_only spec) andalso ProofSetup.saves_progress policy andalso
                                 Modules.declines_short_heap tc cone install (infer_missing ctx) found)))
                          before add_restore_steps ())
                         handle e => (add_restore_steps (); Modules.release_heap_decline (); raise e))
                    in
                      case !install_failure of
                          SOME e => raise e
                        | NONE => restored
                    end
                | _ => Shared.nothing_restored
            fun deps_link () = SOME (Posix.FileSys.readlink deps_loaded) handle OS.SysErr _ => NONE
            fun restore_build_heap allow_scoped =
              let
                val local_heap = if marked_check_only then Option.mapPartial place unscoped_heap else NONE
                val ordinary = restore_shared shared local_heap
                fun wipe () = Checkpoints.remove_checkpoint_tree false checkpoint_root
                val ordinary_prefix = List.exists (fn (path, _) => path <> deps_loaded) (#files ordinary)
                val scoped_ctx = Option.map (fn _ => scoped_context NONE) shared
                fun scoped_prefix ctx =
                  resumes andalso Shared.has_source_prefix remote ctx
                  handle HolbuildRemoteCache.Unavailable _ => false
                fun select ctx =
                  (* A decline reserves a fresh load with the modules this host has. *)
                  if ordinary_prefix orelse isSome local_heap orelse isSome (!Modules.declining_heap) orelse
                     (isSome (#heap ordinary) andalso not (scoped_prefix ctx))
                  then (shared, ordinary, NONE, local_heap)
                  else
                    let
                      val _ = discard_preloaded (#files ordinary)
                      val _ = Modules.release_heap_decline ()
                      val _ = if null (#files ordinary) then () else wipe ()
                      val restored = restore_shared (SOME ctx) NONE
                      val scoped =
                        if null (#files restored) andalso can_use_source andalso not (isSome (#heap ordinary))
                        then place_scoped () else NONE
                    in
                      if not (null (#files restored)) orelse isSome scoped then
                        (SOME ctx, restored, Option.map #1 scoped, Option.map #2 scoped)
                      else (shared, if isSome (#heap ordinary) then restore_shared shared NONE else ordinary, NONE, local_heap)
                    end
                val (context, restored, local_source, placed) =
                  case scoped_ctx of
                      SOME ctx => if allow_scoped andalso not (isSome ahead) then select ctx
                                  else (shared, ordinary, NONE, local_heap)
                    | NONE =>
                        (case if allow_scoped andalso can_use_source andalso not (isSome local_heap)
                              then place_scoped () else NONE of
                             SOME (source, placed) => (NONE, ordinary, SOME source, SOME placed)
                           | NONE => (shared, ordinary, NONE, local_heap))
                val _ = result_heap_key := Option.map #heap_key context
                val _ = deps_heap_start :=
                  (if validate_preloaded (#files restored) orelse isSome placed then SOME "local"
                   else if #staged restored then SOME "staged"
                   else if not (null (#files restored)) then SOME "remote" else NONE)
                val deps =
                  if retains_checked andalso ProofSetup.deps_checkpoint_exists deps_loaded (#deps_key action)
                  then
                    case List.find (fn (path, _) => path = deps_loaded) (#files restored) of
                        SOME (_, sha) => SOME {sha = sha, link = deps_link ()}
                      | NONE => SOME {sha = HolbuildHash.file_sha256 deps_loaded, link = NONE}
                  else NONE
                val sources = case local_source of SOME source => [source] | NONE => #sources restored
              in {context = context, sources = sources, placed = placed, restored = restored, deps = deps} end
            (* A generic restore would otherwise occupy the dependency checkpoint
               before the edit can select a state or the seed's scoped heap. *)
            val defer_build_heap = isSome edit andalso can_use_source
            val build_heap = ref (if defer_build_heap then NONE else SOME (restore_build_heap true))
            fun restored () = getOpt (Option.map #restored (!build_heap), Shared.nothing_restored)
            fun inherited_sources () = getOpt (Option.map #sources (!build_heap), [])
            fun selected_context () = Option.join (Option.map #context (!build_heap))
            fun portable_replay_state () = portable_inputs andalso
              List.all (fn (path, _) => path = deps_loaded) (#files (restored ())) andalso
              (not (null (inherited_sources ())) orelse null (#files (restored ())))
            val _ =
              if not (isSome edit) andalso not pipelined andalso
                 ProofSetup.saves_progress policy andalso not (null (#spans (#declarations checkpoints))) andalso
                 (not (null (inherited_sources ())) orelse
                  (can_use_source andalso portable_replay_state () andalso not (LocalBuild.has_local_checkpoint checkpoint_root action)))
              then start_source_stage digest else ()
            val run_sources = ref ([] : Source.t list)
            fun publication_context () =
              case (shared, selected_context (), !source_stage) of
                  (SOME _, selected, SOME source) =>
                    if null (#files (restored ())) andalso null (inherited_sources ())
                    then SOME (scoped_context (SOME source)) else selected
                | (_, selected, _) => selected
            fun set_result_heap () = result_heap_key := Option.map #heap_key (publication_context ())
            fun captured_missing () =
              case !Actions.captured_heap_modules of
                  SOME {modules, ...} =>
                    (Option.map
                       (fn names => {missing = length (Modules.unstored_modules (map (OS.Path.file o #2) modules) names),
                                     cone = length names, infer = SOME o Modules.heap_modules_missing names})
                       (resident_cone ())
                     handle e => (Base.warn ("theory modules not counted: " ^ General.exnMessage e); NONE))
                | NONE => NONE
            fun restored_missing text =
              Shared.heap_entry_missing_with (fn text => Option.mapPartial (fn ctx => infer_missing ctx text) shared) text
              handle e => (Base.warn ("theory modules not counted: " ^ General.exnMessage e); NONE)
            fun heap_phases () =
              deps_heap_phases
                {captured = isSome (!Actions.captured_deps_heap), captured_missing = Option.map #missing o captured_missing,
                 restored_missing = restored_missing,
                 discarded = !Actions.discarded_deps_heap, preloaded = !Actions.preloaded_deps_heap,
                 deps_loaded = Checkpoints.deps_loaded_path (Actions.action_checkpoint_base checkpoint_root action) (#deps_key action)}
                (restored ())
            fun finish_deps_heap_phases () =
              (if !Actions.preloaded_deps_heap then Modules.declining_heap := NONE else Modules.release_heap_decline ();
               if isSome (!early_result) then () else phases := heap_phases () @ !phases)
            fun release_decline_on_error f = f () handle e => (Modules.release_heap_decline (); raise e)
            val _ =
              if not (isSome ahead) andalso not (isSome (#heap (restored ()))) andalso
                 not (#check_only spec) andalso not (Option.isSome (!light_records))
              then release_decline_on_error (fn () => Modules.prefetch_modules remote root tc cone)
              else ()
            (* Under --no-checkpoint-saves the action restores shared
               checkpoints but publishes none, nor refreshes an index. *)
            fun publish_line verdict =
              Option.app (fn ctx => Shared.shared_heap_line "publish" (#theory ctx) (#heap_key ctx)
                           (verdict ^ " checkpoints=" ^ Int.toString (!Actions.published_checkpoints))) (publication_context ())
            fun publish_checkpoints ctx failed mode =
              let
                val sources = case #scope ctx of Shared.OrdinaryHeap => [] | Shared.SourceHeap _ => !run_sources
                val mode = if marked_check_only andalso
                              (mode = Shared.PublishEarly orelse mode = Shared.PublishNow)
                           then Shared.PublishStandalone else mode
              in
                Shared.publish_shared_checkpoints (fn () => !cancelled) acquire_record remote ctx (restored ())
                  {sources = sources, commit_sources = commit_sources} (captured_missing ()) failed mode
              end
            fun publish_shared failed mode =
              ((if not (!HolbuildActionSandbox.child_completed) then publish_line "unvalidated"
                else if not (ProofSetup.checkpoint_saves_enabled policy) then publish_line "no-checkpoint-saves" else
                case publication_context () of
                    SOME ctx =>
                      (publishing_checkpoints := true;
                       publish_line (phase "publish" (fn () => publish_checkpoints ctx failed mode)
                                     before publishing_checkpoints := false)
                       handle e => (publishing_checkpoints := false; publish_line "failed"; raise e))
                  | NONE => ())
               before Actions.drop_heap_snapshot ())
              handle e => (Actions.drop_heap_snapshot (); raise e)
            fun claim_heap_upload () =
              if !HolbuildActionSandbox.child_completed andalso ProofSetup.checkpoint_saves_enabled policy andalso
                 ProofSetup.checkpoint_target_enabled policy
              then Option.app (fn ctx => if not marked_check_only orelse
                                            (case #scope ctx of Shared.SourceHeap _ => true | _ => false)
                                         then Shared.claim_heap_upload remote ctx (restored ()) else ()) (publication_context ())
              else ()
            fun stage_shared attempt =
              if not (!HolbuildActionSandbox.child_completed andalso ProofSetup.checkpoint_saves_enabled policy) then NONE
              else
                case publication_context () of
                    NONE => NONE
                  | SOME ctx => phase "stage" (fn () =>
                      let
                        fun stage_prefix fresh =
                          publish_checkpoints ctx true (Shared.StageOnly (attempt, fresh))
                        fun publish_later mode verdict pending =
                          (deferred := (fn () => publish_shared true mode); publish_line verdict; SOME pending)
                        fun stage_heap ({file, sha}, cleanup) =
                          let val verdict = stage_prefix (SOME sha)
                          in
                            if verdict = "staged" orelse verdict = "no-prefix" then
                              ((case #scope ctx of Shared.SourceHeap _ => claim_heap_upload () | _ => ());
                               drop_staged_heap := cleanup;
                               publish_later (Shared.PublishStagedHeap {file = file, sha = sha, attempt = attempt,
                                                                prefix = verdict = "staged"}) "staged-deps" Diagnostics.PendingDeps)
                            else (cleanup (); NONE)
                          end
                      in
                        if marked_check_only andalso isSome (Shared.standalone_failed_prefix true ctx) then
                          (* The action root stays locked through the result and upload. *)
                          (claim_heap_upload ();
                           publish_later Shared.PublishStandalone "pending-standalone" Diagnostics.PendingPrefix)
                        else if marked_check_only andalso (case #scope ctx of Shared.OrdinaryHeap => true | _ => false)
                        then NONE
                        else if not (Option.isSome (!early_result)) andalso
                           Option.isSome (!Actions.captured_deps_heap) andalso !Actions.captured_deps_heap <> #heap (restored ())
                        then Option.mapPartial stage_heap (Shared.stage_deps_heap ctx attempt)
                        else
                          case stage_prefix NONE of
                              "staged" => publish_later (Shared.PublishStaged attempt) "staged" Diagnostics.PendingPrefix
                            | "standalone" =>
                                if isSome (!early_result) then NONE
                                else publish_later Shared.PublishNow "pending-standalone" Diagnostics.PendingPrefix
                            | _ => NONE
                      end)
            (* A load-ahead child is still behind the preload barrier.
               Restore using the dependency outputs before its join lets
               it run the theory script. *)
            val tool_cache = release_decline_on_error (fn () => setup_tool_cache spec cutoff)
            val _ = if isSome ahead then () else release_decline_on_error (fn () => stage_scratch_input spec)
            fun publish_tools completed =
              if not completed then () else
              case tool_cache of
                  SOME (key, dir, restored) =>
                    phase "toolpublish" (fn () => Modules.publish_tool_cache (fn () => !cancelled) remote (Checkpoints.share_store cache) key dir restored)
                | NONE => ()
            fun publish_failed_tools () =
              if !cancelled orelse ProofSetup.checks_only policy orelse isSome (!early_result) then ()
              else publish_tools (!HolbuildActionSandbox.child_completed)
            val _ = Actions.set_attached_child (Option.map #join ahead)
            fun early_report lock_path record_path {ready, log, resume, detail, timed_out, admission} =
              let
                val ready_at = Time.now ()
                val child_start = #started (observed_child ())
                val failure as (kind, msg) =
                  Diagnostics.classify_run_failure_with_status (true, NONE) (stage ()) log oom_before detail
                (* Classify this as if the already failed proof had just
                   exited. A missing input still takes the ordinary retry. *)
                val final = (kind = Inputs.ProofFailure orelse kind = Inputs.TacticTimeoutFailure) andalso
                  (not timed_out orelse kind = Inputs.TacticTimeoutFailure) andalso
                  not (needs_light_rerun spec msg log orelse Diagnostics.lost_restored_file (!resident) root msg log orelse
                       scratch_input_lost ())
                fun report snapshot =
                  let
                    val capped = Checkpoints.file_size log > Position.fromInt Diagnostics.log_upload_limit
                    val _ = if capped then ignore (Diagnostics.write_truncated_log log snapshot NONE) else Base.copy_binary log snapshot
                    val _ = append_to_log snapshot ("holbuild: exec-action failed: " ^ msg)
                    val _ = append_cone_diagnostics snapshot
                  in
                    if not (Checkpoints.file_exists ready) then () else
                      let
                        (* The stable diagnostic lets HOL save the prefix while we upload the log. *)
                        val uploaded = (resume (); phase "log" (fn () => upload_log_from capped NONE snapshot))
                      in
                        if isSome uploaded andalso not (!cancelled) then
                          (if ProofSetup.checks_only policy orelse not (isSome tool_cache) then ()
                           else (tools_first := (fn () => publish_tools true); publish_tools_now ());
                           check_cancelled ();
                           report_result {status = "failed", failure = SOME failure, log = uploaded,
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
                         then
                           let val snapshot = Base.temp_near (OS.Path.concat (cache, "action-log"))
                           in
                             (report snapshot before Base.remove_file snapshot)
                             handle e => (Base.remove_file snapshot; raise e)
                           end
                         else ())
              end
            val early_failure =
              case (selected_context (), #heap (restored ()), result_file) of
                  (SOME ctx, SOME heap, SOME _) =>
                    if answer_before_upload andalso not pipelined andalso not outlined andalso
                       not (isSome (ProofSetup.scan_failures policy)) andalso
                       not (Option.isSome (!fallback)) andalso
                       (* The older publication tests pause before staging only. *)
                       not (Option.isSome (OS.Process.getEnv "HOLBUILD_TEST_SHARE_PAUSE")) andalso
                       not (Option.isSome ahead) andalso not (#heap_only ctx) andalso Option.isSome (#entry (restored ())) andalso
                       (OS.FileSys.access (OS.Path.concat (#store ctx, heap), [OS.FileSys.A_WRITE]) handle OS.SysErr _ => false)
                    then SOME (early_report (Shared.local_record_lock_path (#store ctx) heap (#record_key ctx))
                                            (Shared.local_record_path (#store ctx) heap (#record_key ctx)))
                    else NONE
                | _ => NONE
            val verified_edit_parents = ref ([] : (string * string) list)
            val seeded_preload = ref (NONE : string option)
            fun observe_checked inherited sources exact {publishable, context_paths, resumed, declaration_path, handles, continuations,
                                 resume_before, prefix_complete, source_hash, saves_before_contexts, fresh_preload} =
              (checked_saves := !checked_saves + length context_paths + saves_before_contexts;
               finish_checked false;
               if not publishable then () else
              let
                val store = Checkpoints.share_store cache
                val family = Actions.probe_family (#deps_key action) source_hash
                val identity = {package = #package action, relative_path = #relative_path action}
                val previous =
                  case getOpt (Option.map Actions.resume_chain resumed, []) of
                      leaf :: _ => SOME (OS.Path.file (OS.Path.dir leaf))
                    | [] => NONE
                fun release () =
                  (Option.app (Checkpoints.release_store_family store) previous;
                   Checkpoints.release_store_family store family)
                fun retain_heap location verified source placed sha =
                  if Shared.retain_checked_deps_heap verified location
                       {deps_loaded = deps_loaded, source = source, deps_key = #deps_key action, sha = sha, placed = placed,
                        base_state = OS.FileSys.fullPath (HolbuildToolchain.base_state tc), module_store = Base.module_store tc}
                  then SOME (Option.map #heap location)
                  else NONE
                (* Only follow the link the shared restore placed before the child ran. *)
                fun restored_source NONE = deps_loaded
                  | restored_source (SOME path) = if deps_link () = SOME path then path else deps_loaded
                val active_stage = !source_stage
                val retained_source =
                  if fresh_preload then active_stage
                  else
                    case Option.mapPartial (Shared.heap_source store script) (#entry (restored ())) of
                        SOME captured =>
                          List.find (fn source => Source.family source = Source.family captured) inherited
                      | NONE => if isSome (Option.mapPartial #placed (!build_heap)) then List.find (fn _ => true) inherited else NONE
                fun retain_scoped source heap_file sha =
                  let
                    val location = source_heap
                    val saved = retain_heap (SOME location) (Shared.stamp_source_preload (#stored location) source sha)
                                  heap_file (if fresh_preload then NONE else Option.mapPartial #placed (!build_heap)) sha
                    val _ = if isSome saved then commit_sources [source] else ()
                  in saved end
                fun retain_preload () =
                  if isSome edit andalso not (null inherited) andalso not fresh_preload then SOME (!seeded_preload)
                  else if portable_inputs andalso not (portable_replay_state ()) then
                    SOME (Option.mapPartial (fn {heap, stored, ...} =>
                      if Checkpoints.file_exists stored then SOME heap else NONE) unscoped_heap)
                  else
                    case (!Actions.captured_deps_heap, Option.mapPartial #deps (!build_heap), retained_source) of
                        (SOME sha, _, SOME source) => retain_scoped source deps_loaded sha
                      | (NONE, SOME {sha, link}, SOME source) =>
                          if !Actions.preloaded_deps_heap then NONE else retain_scoped source (restored_source link) sha
                      | (SOME sha, _, NONE) => retain_heap unscoped_heap ignore deps_loaded NONE sha
                      | (NONE, SOME {sha, link}, NONE) =>
                          if !Actions.preloaded_deps_heap then NONE
                          else retain_heap unscoped_heap ignore (restored_source link) (Option.mapPartial #placed (!build_heap)) sha
                      | _ => if Checkpoints.path_exists deps_loaded then NONE else SOME NONE
                fun context_use () =
                  case active_stage of
                      SOME _ => if exact then Shared.Checked.Portable sources else Shared.Checked.EditOnly sources
                    | NONE =>
                        if not (null sources) andalso isSome edit then Shared.Checked.EditOnly sources
                        else if portable_inputs andalso (not (null sources) orelse
                                (not marked_check_only andalso not (isSome edit))) then
                          Shared.Checked.LocationOnly {input_key = #input_key action, sources = sources}
                        else Shared.Checked.CheckedOnly
                fun offer_build_preparation slot =
                  Option.app (fn result =>
                    if isSome edit orelse not (portable_inputs andalso ProofSetup.context_checkpoints_enabled policy andalso
                                               Actions.checkpoint_source_reusable policy action) then ()
                    else Shared.Checked.offer_preparation slot {attempt = attempt_id, spec = spec_sha256} (fn offer =>
                      case HolbuildCache.publish_blob cache
                             {hash = spec_sha256, src = OS.Path.concat (root, ".holbuild/action-spec")} of
                          HolbuildCacheBackend.Published => HolbuildFileUtil.write_text_atomic (result ^ ".prepare") offer
                        | HolbuildCacheBackend.AlreadyPresent => HolbuildFileUtil.write_text_atomic (result ^ ".prepare") offer
                        | _ => Base.warn "could not store the marked build's action spec for preparation")) result_file
                fun publish slot =
                  case cutoff of
                      NONE => ()
                    | SOME {deps_output_key, ...} =>
                        let
                          val evidence = Shared.Checked.read_evidence declaration_path
                          val points = Shared.Checked.read_points store family
                            {action = action, deps_output_key = deps_output_key, handles = handles, continuations = continuations}
                        in
                          if Inputs.remote_parent_hashes_match remote (Inputs.theory_spec_deps spec)
                               (List.filter (fn parent => not (List.exists (fn verified => verified = parent) (!verified_edit_parents)))
                                 (Shared.Checked.recorded_parents evidence points))
                          then
                            case retain_preload () of
                                SOME preload_family =>
                                  ((case Shared.Checked.write slot
                                  {generation = checked_generation, carry_previous = true,
                                   edit_base = Option.map #previous_source edit_request, attempt = attempt_id,
                                   inputs = SOME (Shared.Checked.inputs {edit_goal_differences = NONE, edit_scan_failures = NONE}
                                                    (!marked_spec) spec (valOf (#deps checkpoints))),
                                   context_use = context_use (),
                                   action = action, base_state = HolbuildToolchain.base_state tc,
                                   source = original_source, source_hash = source_hash, context_paths = context_paths,
                                   resumed = resumed, resume_before = resume_before, prefix_complete = prefix_complete,
                                   declaration_ends = map #2 (#spans (#declarations checkpoints)),
                                   theorem_checkpoints = #theorem_checkpoints checkpoints, evidence = evidence,
                                   points = points, deps_output_key = deps_output_key, heap_key = checked_heap_key (),
                                   timeouts = ProofSetup.proof_timeouts policy, preload_family = preload_family}
                                   of
                                       SOME record =>
                                         (List.app (commit_sources o Shared.Checked.state_sources)
                                            (#contexts record @ #points record);
                                          offer_build_preparation slot)
                                     | NONE => ());
                                   Option.app (fn ({request, emit, ...} : Edit.observer) =>
                                     if not (#prepare request andalso ProofSetup.context_checkpoints_enabled policy andalso
                                             Actions.checkpoint_source_reusable policy action) orelse
                                        OS.Process.getEnv "HOLBUILD_REMOTE_EDIT_PREPARATION" <> SOME "1" then ()
                                     else
                                       ignore (Shared.Checked.with_record slot (fn current =>
                                         if #attempt current <> attempt_id then ()
                                         else ((!store_edit_spec) ();
                                           emit "prepare-edit" ("{" ^ String.concatWith ","
                                             [Json.json_string_field "file" source_hash,
                                              Json.json_string_field "attempt" attempt_id,
                                              Json.json_string_field "spec" (HolbuildHash.string_sha256 (!marked_spec))] ^ "}"))))) edit)
                              | NONE => Base.warn "not retaining the deps-loaded heap or its checked index: it doesn't match the verified preload"
                          else ()
                        end
                fun finish false = ()
                  | finish true =
                      (time_edit "checked_index" (fn () => Shared.Checked.with_slot cache checkout identity publish)
                       handle e => Base.warn ("could not retain checked states: " ^ General.exnMessage e))
                fun publish_points () = time_edit "probe_state_remote" (fn () =>
                  HolbuildRemoteCallState.publish trace_edit remote tc
                    {store = store, family = family, handles = handles, stop = check_cancelled})
                fun report_ready emit offered =
                  if null offered then ()
                  else if offered <> handles then Base.warn "the saved edit probe points differ from the verdict"
                  else
                    ((time_edit "edit_spec_local" (!store_edit_spec);
                      time_edit "probes_ready" (fn () => emit "edit-probes-ready" ""))
                     handle Thread.Interrupt => raise Thread.Interrupt
                          | e => (check_cancelled ();
                                  Base.warn ("could not ready edit probe points: " ^ General.exnMessage e)))
                fun publish_spec offered =
                  if null offered then ()
                  else
                    ((!publish_edit_spec) ()
                     handle Thread.Interrupt => raise Thread.Interrupt
                          | e => (check_cancelled ();
                                  Base.warn ("could not publish the edited action spec: " ^ General.exnMessage e)))
                fun retain_build () =
                  let
                    val _ = Checkpoints.lease_store_family store family
                    val _ = Option.app (Checkpoints.lease_store_family store) previous
                      handle e => (Checkpoints.release_store_family store family; raise e)
                    val _ = publish_points () handle e => (release (); raise e)
                  in
                    pending_checked := (fn accepted =>
                      (finish accepted handle e => (release (); raise e)) before release ())
                  end
              in
                case (edit, !edit_verdict) of
                    (NONE, _) => retain_build ()
                  | (SOME {emit, ...}, SOME (({failure, handles = offered, ...}, _))) =>
                      if not (!edit_answered) orelse !cancelled then ()
                      else pending_checked := HolbuildEditCheckPublication.stage
                        {store = store, family = family, previous = previous,
                         ready = fn () => if isSome failure then report_ready emit offered else (),
                         write = fn () => finish true,
                         publish = fn () => if isSome failure then publish_spec offered else publish_points ()}
                  | _ => ()
              end)
            fun reset_checked () =
              (finish_checked false; active_child := NONE; preload_timing := NONE;
               if retains_checked then (Actions.captured_deps_heap := NONE; Actions.preloaded_deps_heap := false) else ())
            fun cone_at_verdict () =
              let
                val {path, fence, key} = valOf (!edit_cone)
                val {record, ...} =
                  Run.read_edit_cone_record cache path (cone_intersects spec) (SOME fence) check_cancelled
                val (_, {deps_output_key, ...}) = require_edit_cone record
              in
                if deps_output_key = key then ()
                else raise Edit.Decline (Edit.ConeChanged, "the worker's dependency outputs changed")
              end
            val chosen_parents = ref (NONE : ((string * string) list * (unit -> bool) * (unit -> unit)) option)
            fun parent_checks () =
              let
                val by_name = Inputs.deps_by_parent_name (Inputs.theory_spec_deps spec)
                fun check_dep (hash, key) =
                  let
                    val local_text = HolbuildCache.get_action cache key
                    fun drop_if stale =
                      Option.app (fn text => if stale text then
                        ignore (Cache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.Mismatch key text)
                        else ()) local_text
                    fun invalid () = (drop_if (fn _ => true); false)
                  in
                    case Inputs.revalidated_parent remote key of
                        HolbuildRemoteCache.ActionFound (current_hash, current_text) =>
                          if current_hash = SOME hash then true
                          else (drop_if (fn old => not (Cache.cache_manifest_outputs_equal key old current_text)); false)
                      | HolbuildRemoteCache.ActionMissing => invalid ()
                      | HolbuildRemoteCache.ActionCorrupt => invalid ()
                      | HolbuildRemoteCache.ActionUnreadable => false
                  end
                  handle HolbuildRemoteCache.Unavailable _ => false | IO.Io _ => false
                fun check (_, []) = true
                  | check (hash, (dep : {target : string, stem : string, key : string}) :: rest) =
                      let val ok = check_dep (hash, #key dep) in check (hash, rest) andalso ok end
              in fn parent as (name, hash) =>
                case Binarymap.peek (by_name, name) of
                    NONE => Checkpoints.installed_parent_matches (#holdir tc) parent
                  | SOME deps => check (hash, deps)
              end
            val check_parent = if isSome edit then parent_checks () else fn _ => true
            fun check_all parents =
              let val results = map (fn parent => (parent, ref false)) parents
                  val _ = ProofSetup.parallel_all Scheduling.remote_probe_width
                    (fn (parent, result) => result := check_parent parent) results
              in List.all (fn (_, result) => !result) results end
            fun start_parent_checks parents =
              let
                val {wait, stop, ...} = Actions.start_in_background (fn () => check_all parents)
                (* Only the verdict's parent check is awaited here. Work abandoned
                   with a light rerun stays in the round-trip wall time. *)
                fun await_check () =
                  let val (valid, elapsed) = wait ()
                  in phases := ("editparentsprecheck", Time.toMilliseconds elapsed) :: !phases; valid end
              in chosen_parents := SOME (parents, await_check, stop) end
            fun stop_parent_checks () =
              (Option.app (fn (_, _, stop) => stop ()) (!chosen_parents); chosen_parents := NONE)
            fun report_edit record_verdict (event as {log, parents, failure, scan, ...} : Actions.verdict_event) =
              let
                val _ = edit_verdict := SOME (event, Time.now ())
                val _ = check_cancelled ()
                val detail = getOpt (failure, "")
                val _ = if needs_light_rerun spec detail log then raise Actions.RetryMissingLoad else ()
                fun classify detail =
                  let
                    val status =
                      case #outcome (observed_child ()) of
                          SOME {status, ...} => (not (OS.Process.isSuccess status), Cache.death_signal status)
                        | NONE => (true, NONE)
                    val result as (kind, _) = validated_child_failure scan status log detail
                  in if kind = Inputs.ProofFailure orelse kind = Inputs.TacticTimeoutFailure then ()
                     else raise Inputs.ActionFailed result
                  end
                val _ = Option.app classify failure
                val _ = Option.app (fn {await, ...} => await ()) (!edit_source_upload)
                val _ = phase "editparents" (fn () =>
                  let
                    val (old, valid) =
                      case !chosen_parents of NONE => ([], true) | SOME (prior, wait, _) => (prior, wait ())
                    fun previous name = List.find (fn (checked, _) => checked = name) old
                    fun new (name, _) = not (isSome (previous name))
                    fun agrees (name, hash) =
                      case previous name of NONE => true | SOME (_, old_hash) => old_hash = hash
                    val rechecked = phase "editparentsrecheck" (fn () => check_all (List.filter new parents))
                    val all_valid = rechecked andalso valid andalso List.all agrees parents
                  in
                    if all_valid then verified_edit_parents := old @ List.filter new parents
                    else
                      (Option.app (Run.forget_cone_record cache o #path) (!edit_cone);
                       raise Edit.Decline (Edit.ParentChanged, "a parent differs from the current cache entry or cannot be read"))
                  end)
                val _ = phase "editcone" cone_at_verdict
                val _ = check_cancelled ()
              in
                record_verdict ();
                edit_result (if isSome failure then "failed" else "passed") NONE detail
              end
            fun report_point emit fields =
              let
                val stored =
                  ((!store_edit_spec) (); true)
                  handle Thread.Interrupt => raise Thread.Interrupt
                       | e => (check_cancelled ();
                               Base.warn ("could not ready the edited spec: " ^ General.exnMessage e);
                               false)
                val fields = if stored then Json.json_bool_field "local_spec" true :: fields else fields
              in emit "edit-point-ready" (Json.json_fields fields) end
            val scan_observer =
              if not (isSome edit) andalso isSome (ProofSetup.scan_failures policy) then
                let
                  val emit = report_build_scan (#sha256 (#source spec)) (#deps_key action)
                in
                  SOME {edit = false, report_parents = false, time_steps = false, report = NONE, validate = NONE,
                    replay_until = NONE, scan_report = SOME (emit "edit-failure"), proof_failure = NONE,
                    scan_log = SOME {row_limit = SOME (Base.fleet_scan_row_limit (#probe_points spec)),
                                     ready = fn bounds => scan_log_bounds := bounds},
                    point_ready = SOME (fn fields => emit "edit-point-ready" (Json.json_bool_field "local_spec" true :: fields))}
                end
              else NONE
            fun execute resume inherited exact =
              let
                val started = ref false
                fun observe observation = (started := true; observe_child observation)
                fun run () =
                  let
                    val sources =
                      case !source_stage of NONE => inherited | SOME source => Source.add source inherited
                    val _ = List.app lease_inherited_source inherited
                    val _ = run_sources := sources
                    val _ = set_result_heap ()
                  in
                  LocalBuild.run_theory_action_checkpoints check_cancelled reset_checked observe
                (if #probe_points spec then SOME (observe_checked inherited sources exact) else NONE)
                (case edit of NONE => scan_observer | SOME {emit, ...} =>
                  SOME {edit = true, report_parents = true, time_steps = false, report = SOME report_edit, validate = NONE,
                   replay_until = SOME (!first_changed),
                   scan_report = SOME (emit "edit-failure" o Json.json_fields), proof_failure = NONE,
                   scan_log = SOME {row_limit = NONE, ready = fn bounds => scan_log_bounds := bounds},
                   point_ready =
                     if OS.Process.getEnv "HOLBUILD_EDIT_POINT_READY" = SOME "1"
                     then SOME (report_point emit) else NONE})
                early_failure (if pipelined then SOME {log_dir = log_dir, time_steps = false} else NONE) true policy tc
                root (stage_root ()) (getOpt (checkout, root)) checkpoint_root base_context resume action
                {original_source = original_source, script_source = source_text, completion_checkout = checkout,
                 call_sources = sources, commit_sources = commit_sources} checkpoints
                  end
                fun scoped_run source =
                  Source.with_stage source_store root source run
                  handle e as Source.StageUnavailable msg =>
                    if !started then raise e
                    else (drop_source_stage msg; run ())
              in
                case !source_stage of
                    SOME source => scoped_run source
                  | NONE => run ()
              end
            fun run_with_views resume sources exact =
              if null sources then execute resume [] exact
              else
                (start_source_stage digest;
                 execute resume sources exact)
            fun with_available use =
              SOME (use ()) handle Source.Unavailable => NONE
            fun edit_run (request : Edit.request) =
              let
                val at = Time.now ()
                fun record_selection () = phases :=
                  ("select", Time.toMilliseconds (Time.- (Time.now (), at))) :: !phases
                fun in_edit_view sources run =
                  Source.with_edited_files check_cancelled source_store {digest = digest, text = original_source} sources run
                val script = Shared.source_script digest action
                fun read_scoped () =
                  let
                    val temp = HolbuildTempPath.near checkpoint_root ".source-deps"
                    val scope = Shared.SourceHeap {script = script, captured = NONE}
                    val ctx = Shared.shared_context scope true checkout cache temp tc root policy action checkpoints
                  in
                    phase "restore" (fn () =>
                      Shared.restore_source_preload check_cancelled acquire_record remote
                        (Modules.fetch_heap_modules remote tc) ctx source_heap)
                  end
                fun replay () =
                  let
                    fun ordinary () =
                      (if isSome (!build_heap) then () else build_heap := SOME (restore_build_heap false);
                       execute (SOME Actions.ReplayEdit) [] true)
                    fun pin source run = in_edit_view [source] run
                    fun try_scoped kind =
                      Shared.with_source_preload pin source_heap script deps_loaded (fn () => place source_heap)
                        (fn current => fn _ =>
                          (seeded_preload := SOME (#heap source_heap); deps_heap_start := SOME kind;
                           run_with_views (SOME Actions.ReplayEdit) current true))
                      handle Source.Unavailable =>
                        (Base.remove_checkpoint deps_loaded; deps_heap_start := NONE; seeded_preload := NONE; NONE)
                    val _ = record_selection ()
                  in
                    if not can_use_source orelse LocalBuild.has_local_checkpoint checkpoint_root action then ordinary ()
                    else
                      case try_scoped "local" of
                          SOME result => result
                        | NONE =>
                            (case if isSome shared andalso read_scoped () then try_scoped "remote" else NONE of
                                 SOME result => result
                               | NONE => ordinary ())
                  end
                fun select ({resume, modules, parents, id, sources} : Shared.Checked.edit_state) =
                  if not (null sources) andalso not can_use_source then NONE
                  else
                  let
                    val started = Time.now ()
                    fun record_modules () = phases :=
                      ("editmodules", Time.toMilliseconds (Time.- (Time.now (), started))) :: !phases
                    fun using_sources current =
                      HolbuildSavedPoint.with_modules check_cancelled NONE (Actions.resume_chain resume) modules
                        (fn () =>
                          (record_modules (); used_edit_state := SOME id; start_parent_checks parents;
                           run_with_views (SOME resume) current false))
                    fun abandon () = (used_edit_state := NONE; stop_parent_checks (); NONE)
                  in
                    record_selection ();
                    (case with_available (fn () => in_edit_view sources using_sources) of
                         SOME result => SOME result
                       | NONE => abandon ())
                    handle HolbuildSavedPoint.Unavailable _ => (record_modules (); abandon ())
                  end
                fun choose () =
                  if not (ProofSetup.checkpoint_enabled policy andalso Actions.checkpoint_source_reusable policy action) then replay ()
                  else Shared.Checked.with_slot cache checkout {package = #package action, relative_path = #relative_path action}
                    (fn slot => Shared.Checked.with_edit_resume slot (#previous_source request)
                      {action = action, source = original_source, first_changed = !first_changed,
                       deps_output_key = #key (valOf (!edit_cone)), heap_key = checked_heap_key (),
                       declaration_ends = map #2 (#spans (#declarations checkpoints)),
                       requested_timeouts = ProofSetup.proof_timeouts policy,
                       theorem_checkpoints = #theorem_checkpoints checkpoints, parents_match = fn _ => true}
                      {resume = select, replay = replay})
              in (choose () before stop_parent_checks ()) handle e => (stop_parent_checks (); raise e) end
            fun from_build_heap () =
              if null (inherited_sources ()) then execute NONE [] true
              else
                let
                  fun run sources = execute NONE sources (portable_replay_state ())
                in
                  case with_available (fn () => Source.with_edited_files check_cancelled source_store
                         {digest = digest, text = original_source} (inherited_sources ()) run) of
                      SOME result => result
                    | NONE =>
                        (drop_source_stage "the dependency source view is unavailable";
                         Checkpoints.remove_checkpoint_tree false checkpoint_root;
                         build_heap := SOME (restore_build_heap false);
                         execute NONE [] true)
                end
            fun run_hol () =
              (finish_checked false;
               case edit_request of SOME request => edit_run request | NONE => from_build_heap ())
            val metadata =
              phase "hol" (fn () =>
                if pipelined then LocalBuild.with_outline_watch (stage ()) (fn () => publish_outline action policy (stage ())) run_hol
                else run_hol ())
              handle e =>
                (finish_deps_heap_phases ();
                 Actions.set_attached_child NONE;
                 tools_first := (fn () => ());
                 (* Only the checked edit keeps its prefix host-local. A
                    build's ordinary saves precede its diagnostic continuation. *)
                 (if isSome edit_scan_failures then () else
                 (deferred := (fn () =>
                   (publish_shared true (if isSome (!early_result) then Shared.PublishEarly else Shared.PublishNow);
                    publish_failed_tools ()));
                 stage_failed := (fn attempt =>
                   case stage_shared attempt of
                       NONE => NONE
                     | pending =>
                         (publish_failed_tools (); if !cancelled then NONE else pending));
                 (case e of
                      Inputs.ActionFailed (Inputs.AheadAbandoned, _) => ()
                    | _ => if outlined orelse ProofSetup.checks_only policy orelse Option.isSome (!light_records) orelse
                              isSome (ProofSetup.scan_failures policy) then ()
                           else set_write_modules ())));
                 raise e)
          in
            finish_deps_heap_phases ();
            (* The resumed run has released its module-store pin. *)
            (if isSome edit then finish_checked (not (!cancelled)) else ());
            tools_first := (fn () => if !cancelled orelse ProofSetup.checks_only policy then ()
                                    else publish_tools (!HolbuildActionSandbox.child_completed));
            claim_heap := claim_heap_upload;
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
          handle Base.Error msg => child_failure NONE msg
               | Base.BuildFailure {message, artifacts, ...} => child_failure (#scan artifacts) message)
          handle e => build_failure e
        val _ = peak := Diagnostics.peak_rss_mb (stage ())
        val cutoff =
          (if not pipelined orelse Checkpoints.file_exists (Base.stage_finalized_marker (stage ())) then ()
           else raise Inputs.ActionFailed (Inputs.ProofFailure, "the pipelined build ended before its deferred proofs were finalized");
           case ahead of SOME {finals, ...} => finals cutoff | NONE => cutoff)
          handle e => build_failure e
        val _ =
          if not pipelined then ()
          else
            Actions.install_theory_stage check_cancelled true policy
              {stage = stage (), logical = #logical action, source_file = #source_file action,
               input_key = #input_key action, outputs = Actions.action_outputs root action, staged_extra_outputs = [],
               generated_metadata = generated_metadata, log_dir = log_dir}
      in
        if ProofSetup.checks_only policy then () else
          (phase "check" (fn () =>
             (* The retry restores the remote's parents when local copies are stale. *)
             (if Inputs.drop_stale_dep_copies NONE remote (Inputs.theory_spec_deps spec)
                   (Inputs.dat_records_parent (Base.in_root root (#data_path (#outputs spec))))
              then raise Inputs.ActionFailed (Inputs.PublishFailure, "built against out-of-date local copies of its parents")
              else ();
              (* A marked action's log holds the handles: uploaded before the
                 entry is published, and the worker's own entry dropped when
                 it fails, so that the retry runs the action. *)
              (if #probe_points spec andalso (uploaded_before_publication := true; published_log := phase "log" upload_log; not (Option.isSome (!published_log)))
               then
                 (ignore (Cache.drop_cache_manifest_if_unchanged (Cache.cache_root ()) HolbuildCacheBackend.Drop (#input_key spec)
                            (Inputs.local_entry_manifest (#input_key spec)));
                  raise Inputs.ActionFailed (log_failure_kind (), "could not upload the required build log"))
               else ());
              check_cancelled ();
              phase "publish" (fn () => (!publish_edit_spec (); Inputs.check_remote_publication remote root spec));
              if #probe_points spec then outputs := SOME (Run.output_identities root spec) else ();
              Option.app (fn {pair_key, ...} => Run.publish_early_cutoff remote pair_key (#input_key spec)) cutoff));
           set_write_modules ());
        "built"
      end
    (* Ahead of the late parents the claim named: built plain when none is
       late any more, and given up when the action is built already, since
       the coordinator then finds it in the cache once its parents are. *)
    and run_ahead spec tc pipelined =
      let
        fun dependency key =
          case List.find (fn dep => #key dep = key) (#deps spec) of
              SOME dep => dep
            | NONE => Inputs.reject_spec ("ahead parent " ^ key ^ " is not a dependency of the action")
        val named = map (fn {input_key, spec_sha256} => (dependency input_key, spec_sha256)) ahead_parents
        fun cached key = Option.isSome (HolbuildRemoteCache.get_action remote key)
        val _ = if Inputs.action_built remote spec then raise Inputs.ActionFailed (Inputs.AheadAbandoned, "the action is built already")
                else ()
        val late = List.filter (fn (dep, _) => not (cached (#key dep))) named
      in
        if null late then run_plain spec tc false pipelined
        else if #check_only spec then
          raise Inputs.ActionFailed (Inputs.AheadAbandoned, "a check-only action does not load ahead of its parents")
        else if #probe_points spec then
          raise Inputs.ActionFailed (Inputs.AheadAbandoned, "a marked action does not load ahead of its parents")
        else if not pipelined andalso isSome (#scan_failures spec) then
          raise Inputs.ActionFailed (Inputs.AheadAbandoned, "a plain failure scan waits for its parents")
        else load_ahead spec tc late pipelined
      end
    (* PIPELINED: the action builds pipelined, so it may load a late
       parent's outline (see outline_action_key). *)
    and load_ahead spec tc late pipelined =
      let
        val package = #package spec
        fun abandon msg = raise Inputs.ActionFailed (Inputs.AheadAbandoned, msg)
        fun is_late key = List.exists (fn (dep, _) => #key dep = key) late
        val present = List.filter (fn dep => not (is_late (#key dep))) (#deps spec)
        fun file {path, sha256, ...} = {hash = sha256, dst = Base.in_root root (Inputs.action_source_path package path)}
        val _ = Inputs.hydrate_steps := []
        val _ = hydrate_phase (fn () =>
          Inputs.hydrate_spec_deps (SOME cache_stats) remote root (!resident)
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
                 if not (Checkpoints.file_exists uo) then () else
                 if List.exists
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
        val source_text = Base.read_text (Base.in_root root (Inputs.action_source_path package (#path (#source spec))))
        val _ = Option.app (ignore o prepare_tool_cache_dir) (#tool_cache spec)
        val _ = stage_scratch_input spec
        (* The stage's names don't depend on the deps context. *)
        val action = Inputs.spec_theory_action root spec (Run.cutoff_context spec NONE)
        val stage = Actions.action_stage root action
        val dir = Base.in_root root ".holbuild/ahead"
        val _ = (Actions.prepare_theory_stage pipelined false (ProofSetup.preparation_recheck ()) tc root action;
                 Base.remove_tree dir; Base.ensure_dir dir)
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
            (dep, Inputs.parse_action_spec
                    (fn hash =>
                       Inputs.fetch_spec_text remote {hash = hash, dst = OS.Path.concat (staging, name ^ ".deps")}
                       handle Inputs.ActionFailed (_, msg) =>
                         abandon ("cannot fetch the dependencies of " ^ name ^ ": " ^ msg))
                    (Base.read_text parent_spec))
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
        val {launch, observation} =
          Scheduling.prepare_ahead_child tc root (#loads spec)
            {stage = stage, dir = dir,
             share = not pipelined andalso share_heaps andalso ProofSetup.saves_progress (Inputs.spec_policy spec) andalso
                     Checkpoints.env_bool "HOLBUILD_SHARE_COMMON_DATA" true}
        val outcome : exn option option ref = ref NONE
        val started = Time.now ()
        val admission_before = !HolbuildMachineMemory.admission_ms
        val _ = Modules.prefetch_modules remote root tc
          (Modules.cached_module_cone (ref NONE) installed_parents root tc {deps = #deps spec, loads = #loads spec})

        val _ =
          Thread.fork
            (fn () =>
                launch outcome (fn () =>
                  {load_context = Cache.source_load_context (not pipelined andalso #checkpoint_target spec) "cold",
                   base_context = Cache.toolchain_base_context tc,
                   log = Checkpoints.current_build_log (Checkpoints.current_log_dir root package (#logical spec))}),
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
        fun fallback_admission () =
          (if isSome (!released) then () else record_timings ();
           !HolbuildMachineMemory.admission_ms - admission_before)
        val deadline = Time.+ (started, !Modules.ahead_wait_limit)
        fun stopped what = (record_timings (); abandon (Scheduling.stopped_ahead_child marker outcome what))
        fun wait_until ready interval =
          Scheduling.wait_for_ahead
            {ready = ready, outcome = outcome, check = check_cancelled,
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
          else (check_cancelled (); Scheduling.ahead_pause (); await_preload ())
        val arrived = ref ([] : string list)
        val staged_manifests = ref (Binarymap.mkDict String.compare)
        fun staged_cutoff () =
          let
            val resident_manifest = Inputs.resident_manifests root (Inputs.theory_spec_deps spec)
                                      [Inputs.Resident.snapshot (!resident)]
            fun known_manifest path =
              case Binarymap.peek (!staged_manifests, path) of
                  SOME staged =>
                    SOME (LocalBuild.lines_of
                            (Base.read_text (if Checkpoints.file_exists staged then staged
                                             else Base.hfs_remapped_path staged)))
                | NONE => resident_manifest path
          in
            Run.spec_early_cutoff_with
              {dep_hashes = Run.dep_hashes_with hash_of hash_of,
               skip_loaded = {base_loaded = !base_loaded, follow = true, known_manifest = known_manifest}}
              root spec
          end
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
            val recorded = Actions.read_dat_parent_hashes (staged ^ ".dat")
              handle Actions.DatParentHeaderError msg =>
                if dir = outline_staging then
                  (Cache.cache_trace ("ignoring outline for " ^ target ^ ": " ^ msg);
                   raise Inputs.ActionFailed (Inputs.InputMissing ["theory " ^ key], msg))
                else abandon ("dependency " ^ target ^ ": " ^ msg)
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
            List.app (fn suffix => record (base ^ suffix) (Base.dependency_file_hash root (staged ^ suffix)))
              Inputs.Resident.hashed_suffixes;
            (* The root can still hold the child's stand-ins. *)
            List.app (fn suffix => staged_manifests := Binarymap.insert (!staged_manifests, base ^ suffix, staged ^ suffix))
              [".ui", ".uo"];
            List.app copy [".dat", ".sig", ".sml", ".tr.gz"]
          end
        fun arrive_from dir ({stem, key, ...} : {target : string, stem : string, key : string}) =
          let val name = OS.Path.file stem
          in
            place dir stem;
            Scheduling.deliver_ahead_parent marker (Base.in_root dir stem) name;
            arrived := key :: !arrived;
            arrivals := (name, Time.now ()) :: !arrivals;
            touch_scratch_blobs ()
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
            HolbuildCache.remove_action cache HolbuildCacheBackend.Outline outline;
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
                       else if cached (#key dep) then arrive parent
                       else if pipelined andalso not (List.exists (fn k => k = #key dep) (!ignored)) andalso
                               cached (Modules.outline_action_key (#key dep))
                       then arrive_outline parent
                       else ())
                    late;
           length (!arrived) = length late)
        and cached key = Option.isSome (HolbuildRemoteCache.get_action remote key)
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
                      (check_cancelled ();
                       if cached key then ()
                       else if Time.>= (Time.now (), deadline) then abandon ("the entry of " ^ target ^ " did not arrive in time")
                       else (OS.Process.sleep Modules.ahead_poll_interval; await ()))
                    fun timed_await () =
                      let
                        val t0 = Time.now ()
                        fun record () = finals_waited := !finals_waited + Time.toMilliseconds (Time.- (Time.now (), t0))
                      in
                        (await () before record ()) handle e => (record (); raise e)
                      end
                    fun files dir =
                      let val staged = Base.in_root dir stem
                      in
                        {sig_path = staged ^ ".sig", sml_path = staged ^ ".sml", data_path = staged ^ ".dat",
                         uo_lines = fn () => LocalBuild.lines_of (Base.read_text (staged ^ ".uo"))}
                      end
                  in
                    if not (is_outlined key) then ()
                    else
                      (timed_await ();
                       if restore_late staging dep key then ()
                       else abandon ("dependency " ^ target ^ " does not match its parents");
                       case LocalBuild.export_mismatch (files staging) (files outline_staging) of
                           SOME why => abandon ("the outline of " ^ target ^ " failed the gate: " ^ why)
                         | NONE => place staging stem)
                  end)
               late
             handle e => (phases := ("finalswait", !finals_waited) :: !phases; raise e);
             phases := ("finalswait", !finals_waited) :: ("outlined", LargeInt.fromInt (length (!outlined))) :: !phases;
             staged_cutoff ())
        fun continue_ahead () =
          let
            val cutoff =
              (wait_until (fn () => Checkpoints.file_exists (marker "base-loaded")) (Time.fromMilliseconds 50);
               Scheduling.publish_ahead_stand_ins marker stand_in late;
               wait_until poll Modules.ahead_poll_interval;
               staged_cutoff ())
            val built_action =
              Inputs.spec_theory_action root spec (Run.cutoff_context spec cutoff)
            val _ = note_heap_key_inputs tc spec cutoff built_action
            (* What a plain build would take instead of running the script:
               the action's own entry, an earlier build's, a shared heap
               (whose checkpoints may resume inside the script), or a failed
               prefix a theory with no heap shared.  A plain run starts over
               from an empty root. *)
            val shared_key = Shared.shared_heap_key tc root built_action
            val scoped_key = Shared.source_heap_key shared_key built_action
            val probes_shared = share_heaps andalso ProofSetup.checkpoint_enabled (Inputs.spec_policy spec)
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
            (* Probed only when no build was found to reuse.  The line is
               the heap's: a failed prefix published without one is a miss.
               A claimed heap is on its way: the plain build waits for it.
               On a hit the plain build that follows reports its own lookup. *)
            fun lookup key =
              let val result = Shared.lookup_heap remote key
              in Shared.shared_heap_line "lookup" heap_label key result; result <> "miss" end
              handle e as HolbuildRemoteCache.Unavailable _ =>
                (Shared.shared_heap_line "lookup" heap_label key "unavailable"; raise e)
            fun standalone key =
              Option.isSome (HolbuildRemoteCache.revalidating (fn () =>
                HolbuildRemoteCache.fetch_action remote (Shared.shared_standalone_key key built_action)))
            val heap_hit = not built andalso probes_shared andalso (lookup shared_key orelse lookup scoped_key)
            val hit =
              built orelse heap_hit orelse
              (probes_shared andalso not deps_heap_only andalso
               Actions.resumes_from_checkpoints (Inputs.spec_policy spec) built_action andalso
               (* Only a restore that checks its key= line records its blobs. *)
               (standalone shared_key orelse standalone scoped_key))
            (* The root's records still hold: the child wrote none of it,
               and the stems written here are the hydrate's scratch. *)
            fun restart () =
              (stop_child ();
               reset_build_dirs ();
               run_plain spec tc false false)
            fun joined () =
              (record_timings ();
               (* holload leaves out the waits aheadwait reports. *)
               Cache.delay_child_start observation (!waited_ms);
               observe_child observation;
               Cache.hol_children_ms := NONE)
            fun join () =
              (await_preload ();
               if Checkpoints.file_exists (marker "finishing") then () else stopped "before the end of its preload";
               Scheduling.finish_ahead_child marker outcome late
                 {replace = replace,
                  released = fn () => released := SOME (Time.now ()), joined = joined, abandon = abandon})
            fun build_ahead pipelined =
              build spec tc false cutoff
                (SOME {source_text = source_text, outlined = not (null (!outlined)), finals = finals, join = join})
                pipelined
          in
            (* What a hit takes may not be what the parents' outlines
               suggest: the action builds plain once they are built. *)
            if hit andalso not (null (!outlined)) then
              (stop_child ();
               record_timings ();
               abandon "loading ahead found a build to reuse on its parents' outlines")
            else if hit then
              (stop_child ();
               record_timings ();
               HolbuildStatus.message_stderr "holbuild: loading ahead found a build to reuse; building plain\n";
               restart ())
            else if pipelined andalso null (!outlined) then
              or_plain started fallback_admission (fn () => build_ahead true) restart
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
             | Inputs.ActionFailed (_, msg) => if null (!outlined) then raise e else abandon ("built on an outline: " ^ msg)
             | _ => if null (!outlined) then raise e else abandon ("built on an outline: " ^ General.exnMessage e))
      end
    fun attempt () =
      let
        fun close_source () =
          (Option.app (fn {close, ...} => close ()) (!edit_source_upload);
           edit_source_upload := NONE)
        fun run_with_source () =
          (run () handle e => (close_source (); raise e)) before close_source ()
        val result =
          ((run_with_source (), NONE)
           handle Edit.Decline (why, msg) =>
                    (edit_result "declined" (SOME why) msg;
                     ("failed", SOME (Inputs.InputMissing [], msg)))
                | Inputs.ActionFailed failure => ("failed", SOME failure)
                | Actions.DatParentHeaderError msg => ("failed", SOME (Inputs.PublishFailure, msg))
                | HolbuildRemoteCache.Unavailable msg => ("failed", SOME (Inputs.classify_failure Inputs.UnavailableFailure msg))
                | e => ("failed", SOME (Diagnostics.exception_failure e)))
      in
        if !cancelled then ("failed", SOME (Inputs.UnavailableFailure, "interrupted")) else result
      end
    fun sweep checkpoint_root refresh =
      let val {limit_bytes, reserve_bytes, min_free_bytes} = cache_cap
      in
        HolbuildBuildExecWorkerCache.enforce_cache_cap
          {cache = cache, private_root = checkpoint_root, limit_bytes = limit_bytes,
           reserve_bytes = reserve_bytes, min_free_bytes = min_free_bytes, refresh = refresh}
      end
    fun publish_deferred () =
      !deferred () handle e => Base.warn ("deferred publishing failed: " ^ General.exnMessage e)
    fun record_share t0 =
      phases := ("share", Time.toMilliseconds (Time.-(Time.now (), t0))) :: !phases
    fun share_failed () =
      let val t0 = Time.now ()
      in
        (* Tests hold a failed action here before its pre-result upload. *)
        Actions.test_pause "HOLBUILD_TEST_UPLOAD_PAUSE";
        publish_deferred ();
        deferred := (fn () => ());
        publish_tools_now ();
        record_share t0
      end
    fun report_outcome status normal_failure =
      let
        val reported = Option.isSome (!early_result)
        val failure = if reported then !early_result else normal_failure
        (* A plain rerun overwrote the log from the pipelined attempt. *)
        val _ =
          if reported orelse not (!HolbuildActionSandbox.child_completed) then () else
          (Option.app (fn msg => append_to_log (build_log ()) ("holbuild: pipeline: building plain: " ^
             (if isSome (!scan_log_bounds) then Diagnostics.result_detail msg else msg))) (!fallback);
           Option.app (fn (kind, msg) =>
             if isSome (!scan_log_bounds) andalso
                (kind = Inputs.ProofFailure orelse kind = Inputs.TacticTimeoutFailure) then ()
             else append_to_log (build_log ()) ("holbuild: exec-action failed: " ^ msg)) failure)
        val log =
          if reported then NONE
          else if !uploaded_before_publication then !published_log
          else case !run_stream_log of
                   SOME result => SOME result
                 | NONE => if status = "cached" andalso not (!HolbuildActionSandbox.child_completed)
                           then phase "log" upload_cached_cone_diagnostics
                           else phase "log" upload_log
        (* The share pause holds after log upload and before staging.
           Upload the log before checkpoints can trip the cache breaker.
           Interrupted actions report before sharing because the worker
           can kill them shortly after cancellation. *)
        val _ = if not reported andalso Option.isSome failure andalso not (!cancelled)
                then Actions.test_pause "HOLBUILD_TEST_SHARE_PAUSE" else ()
        val staged =
          if answer_before_upload andalso Option.isSome failure andalso not (!cancelled) then
            let val t0 = Time.now ()
            in
              (!stage_failed attempt_id
               handle e => (Base.warn ("could not stage shared checkpoints: " ^ General.exnMessage e); NONE))
              before record_share t0
            end
          else NONE
        val _ = !release_prefix_save ()
        val pending = if reported then SOME Diagnostics.PendingPrefix else staged
        val _ =
          if Option.isSome failure andalso not (!cancelled) andalso not (Option.isSome pending)
          then share_failed () else ()
        (* A final failure's log is its only diagnostic. *)
        val failure =
          if reported then failure else
          case (failure, log) of
              (SOME (kind, msg), NONE) =>
                if final_failure kind andalso Checkpoints.file_exists (build_log ()) then
                  SOME (log_failure_kind (), "could not upload the build log of a " ^ Inputs.failure_name kind ^ " failure: " ^ msg)
                else failure
            | (NONE, NONE) =>
                if status = "built" andalso !log_required then
                  SOME (log_failure_kind (), "could not upload the required build log")
                else NONE
            | _ => failure
        val status = if Option.isSome failure then "failed" else status
        val accepted =
          not (!cancelled) andalso
          (case failure of NONE => status = "built" | SOME (kind, _) => final_failure kind)
        val _ = finish_checked accepted
        val _ = List.app (fn source =>
          if List.exists (fn saved => Source.family saved = Source.family source) (!committed_sources)
          then finish_stage source else ()) (!source_stages)
        val _ = Option.app record_checked_bytes (!marked_checkout)
        val _ = if Option.isSome failure orelse !cancelled then () else publish_tools_now ()
        val _ =
          if reported orelse Option.isSome failure orelse !cancelled then ()
          else !claim_heap () handle e => Base.warn ("could not claim the shared deps-loaded heap's upload: " ^ General.exnMessage e)
        val _ =
          if Option.isSome (!early_result) then ()
          else (report_result {status = status, failure = failure, log = log, pending = pending,
                               early = false, log_path = build_log (), child_start = #started (observed_child ()),
                               elapsed = Time.now (), extra_phases = [],
                               admission = (!Cache.hol_children_admitted, !Cache.hol_children_admission_ms)}
                handle e => (!drop_staged_heap (); Actions.drop_heap_snapshot () handle _ => (); raise e))
      in
        (failure, pending)
      end
    fun finish_publication pending =
      let
        val t0 = Time.now ()
        val _ = Actions.pending_checkpoint_published := false
        (* Tests pause pending uploads separately from other deferred work. *)
        val _ = Actions.test_pause (if Option.isSome pending then "HOLBUILD_TEST_PUBLISH_PAUSE" else "HOLBUILD_TEST_DEFERRED_PAUSE")
        val _ = time_edit "deferred_publish" publish_deferred
        val _ = Shared.release_heap_claim remote
        val _ = !drop_staged_heap ()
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
        val _ = time_edit "deferred_tools" publish_tools_now
        val _ = Actions.drop_heap_snapshot () handle _ => ()
        val writer = time_edit "writer_stage" (fn () =>
          if !cancelled then NONE else Option.mapPartial stage_writer (!write_modules))
      in
        time_edit "empty_root" empty_root;
        (t0, writer)
      end
    fun run_locked () =
      let
        val defer_sweep =
          isSome edit andalso #reserve_bytes cache_cap > 0 andalso
          HolbuildCacheMaintenance.worker_disk_floor_met {cache = cache, min_free_bytes = #min_free_bytes cache_cap}
        val _ =
          if defer_sweep then ()
          else phase "cap" (fn () => sweep checkpoint_root false)
        val (status, normal_failure) = attempt ()
        val (failure, pending) =
          (if isSome edit then
             let
               fun decline_input (Inputs.InputMissing _, msg) =
                     edit_result "declined" (SOME Edit.SourceUnavailable) msg
                 | decline_input (Inputs.UnavailableFailure, msg) =
                     edit_result "declined" (SOME Edit.SourceUnavailable) msg
                 | decline_input (Inputs.SpecRejected, msg) =
                     edit_result "declined" (SOME Edit.IneligibleSeed) msg
                 | decline_input (kind, msg) = Base.warn ("edit check " ^ Inputs.failure_name kind ^ ": " ^ msg)
               val _ = if not (!edit_answered) andalso not (!cancelled) then
                         Option.app decline_input normal_failure
                       else ()
               val _ = finish_checked (!edit_answered andalso not (!cancelled))
               val _ = if !cancelled then () else time_edit "edit_publication" (fn () => edit_publication normal_failure)
             in (normal_failure, NONE) end
           else report_outcome status normal_failure)
          handle e => (finish_checked false; Shared.release_heap_claim remote; raise e)
        val (t0, writer) = finish_publication pending
        (* The reaper can drop optional work after the action root is released. *)
        val _ = if defer_sweep andalso not (!cancelled) then
                  time_edit "post_verdict_cap" (fn () => sweep checkpoint_root false)
                else ()
      in
        (failure, t0, writer)
      end
    val (failure, t0, writer) = HolbuildCacheMaintenance.with_action_root_lock cache run_locked
    val _ = time_edit "action_unlocked" close_record_locks
    val _ = if !edit_answered andalso not (!cancelled) then Option.app (fn {complete, ...} => complete ()) edit else ()
    val tail_start = if trace_edit_result () then Time.toMicroseconds (Time.now ()) else 0
    (* "busy" means an earlier action still holds the post-result lock.
       "cancelled" means the worker stopped this action. "unscheduled" means no
       writer was staged: outputs were unvalidated, HOL lacked support,
       or staging could not finish. *)
    fun none why =
      {ms = LargeInt.fromInt 0, installed = 0, missing = 0, probed = 0, fetched = 0, published = 0,
       trace = " modules_writer=none:" ^ why}
    val post_result_path = OS.Path.concat (cache, "post-result.lock")
    fun post_result_lock deadline =
      case HolbuildFileLock.try_acquire_path {path = post_result_path, obsolete_kind = NONE} of
          SOME lock => SOME lock
        | NONE =>
            if !cancelled then NONE
            else if Time.>= (Time.now (), deadline) then
              (Base.warn "the previous action's work after its result still runs: skipping the cache sweep and the module writer";
               NONE)
            else (OS.Process.sleep (Time.fromMilliseconds 100); post_result_lock deadline)
    fun deadline () = Time.+ (t0, Modules.module_writer_budget)
    val post_result = if !cancelled then NONE else post_result_lock (deadline ())
    fun sweep_and_write () =
      (* The next action owns the checkpoint root. *)
      (sweep writer_checkpoints true;
       if !cancelled then none "cancelled" else
       case writer of
           SOME (staged, write) =>
             (if staged then HolbuildActionSandbox.enable (writer_root, writer_checkpoints) else ();
              write writer_root (deadline ()))
         | NONE => none "unscheduled")
    val {ms, installed, missing, probed, fetched, published, trace} =
      case post_result of
          SOME _ => sweep_and_write ()
        | NONE => none (if !cancelled then "cancelled" else "busy")
    val _ = case writer of SOME (true, _) => HolbuildRemoveTree.remove_untrusted writer_root | _ => ()
    val _ = Option.app HolbuildFileLock.release post_result
    val _ =
      HolbuildStatus.message_stderr
        ("holbuild: exec-action after the result (ms): " ^
         LargeInt.toString (Time.toMilliseconds (Time.-(Time.now (), t0))) ^
         " modules_ms=" ^ LargeInt.toString ms ^
         " modules_installed=" ^ Int.toString installed ^ "/" ^ Int.toString missing ^
         " modules_probed=" ^ Int.toString probed ^ " modules_fetched=" ^ Int.toString fetched ^
         " modules_published=" ^ Int.toString published ^
         " " ^ Diagnostics.phases_text " " "=" (manifest_bump_phases ()) ^
         trace ^ "\n")
    val _ =
      case !cone_fill of
          Answered (hints, finished) =>
            HolbuildBuildExecWorkerCache.fill_cone_hints
              {cache = cache, remote = remote, hints = hints, deadline = Time.+ (finished, Modules.module_writer_budget),
               cancelled = fn () => !cancelled, attempt = attempt_id}
        | _ => ()
    val _ = if trace_edit_result () then Json.edit_check_timing "post_result_tail" tail_start else ()
  in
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
    val status = HolbuildToolchain.run_hol_in_dir_to_file (#root project) argv log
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

structure HolbuildBuildExecWorkerAction =
struct
local
  open HolbuildBuildExecBase
       HolbuildBuildExecCheckpointStorage
       HolbuildBuildExecTheoryCache
       HolbuildBuildExecProofSetup
       HolbuildBuildExecTheoryActions
       HolbuildBuildExecLocalBuild
       HolbuildBuildExecScheduling
       HolbuildBuildExecRemoteClient
       HolbuildBuildExecWorkerInputs
       HolbuildBuildExecWorkerSupport
       HolbuildBuildExecSharedCheckpoints
       HolbuildBuildExecWorkerRun
       HolbuildBuildExecWorkerModules
in
(* Runs one ActionSpec, writes its result record and returns the exit code.
   `toolchain` ensures the spec's HOL toolchain and returns it; AHEAD_PARENTS are
   the late parents (--ahead-parent), each its input key and spec; PIPELINE
   lets the theory build pipelined if its spec allows it; CHECKOUT
   (--checkout) names the client checkout whose failed-prefix record the
   host keeps (local_record_key). *)
fun exec_action {spec_sha256, spec_file, result_file, cache_cap, share_heaps, deps_heap_only, toolchain, ahead_parents, pipeline,
                 last_host, checkout, answer_before_upload} =
  let
    val cancelled = ref false
    val publishing_checkpoints = ref false
    (* Publishing for later actions, which the client fetches neither. The
       tool cache of a passing action goes first, before its result, since
       the next build often starts as soon as the client has the result
       and would miss the entry (publish_tools_now).  A failed action
       publishes both before its result (share).  A passing action's
       shared checkpoints, and anything left over, run after the result:
       DEFERRED. *)
    val deferred = ref (fn () => ())
    val stage_failed = ref (fn (_ : string) => NONE : pending_publication option)
    val drop_staged_heap = ref (fn () => ())
    val early_result = ref (NONE : (action_failure * string) option)
    val release_prefix_save = ref (fn () => ())
    val attempt_id = HolbuildTempPath.new_token ()
    val tools_first = ref (fn () => ())
    fun publish_tools_now () =
      let val publish = !tools_first
      in
        tools_first := (fn () => ());
        publish () handle e => warn ("tool cache publishing failed: " ^ General.exnMessage e)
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
      if !cancelled then raise ActionFailed (UnavailableFailure, "interrupted") else ()
    val {acquire = acquire_record, close = close_record_locks} = record_locks cancelled
    val _ = HolbuildOffline.require_online "execute a remote action"
    val _ = HolbuildRemoteCache.fail_closed := true
    val start = Time.now ()
    (* The attempt's place among this host's: when its driver started, not
       when its build began, which hydration and reruns delay. *)
    val _ = run_started := start
    val remote =
      case HolbuildRemoteCacheConfig.url () of
          SOME url => HolbuildRemoteCache.remote url
        | NONE => raise Error "exec-action needs a remote cache: pass --remote-cache URL"
    val cache = cache_root ()
    val root = Path.concat(cache, "action")
    val checkpoint_root = Path.concat(cache, "checkpoints")
    val _ = HolbuildActionSandbox.enable (root, checkpoint_root)
    val _ = HolbuildActionSandbox.result_file :=
              Option.map (fn file => if Path.isAbsolute file then file else FS.getDir () ^ "/" ^ file) result_file
    val input_key = ref ""
    val target = ref ("", "")
    val peak = ref NONE
    (* Each phase's wall time, in the order they ran, for the result. *)
    val phases = ref ([] : (string * LargeInt.int) list)
    (* The hydrate time inside the current hol phase: a light hydrate's
       install before HOL starts from a fresh preload or after it passed,
       which is not HOL's and is left out of the phase's time, not its
       span. *)
    val hol_hydrate_ms = ref (0 : LargeInt.int)
    val hol_phase_start = ref NONE
    val preload_timing = ref NONE
    fun preload_window () =
      Option.map
        (fn (loaded, released) =>
            let
              val at = modified_time loaded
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
    val log_required = ref false
    (* Why the pipelined attempt was given up for a plain build, if it was. *)
    val fallback = ref NONE
    (* The records of the dependencies a light hydrate didn't install,
       until they are. *)
    val light_records = ref (NONE : HolbuildActionResident.t option)
    (* A light build that passed though HOL found no file it asked for. *)
    exception LightRerun
    (* The analyser's scan of the action's script, started alongside the
       cache lookups (run_plain) for the build to take (take_early_scan):
       the source it scans, WAIT and STOP as start_in_background gives. *)
    val early_scan = ref NONE
    val saved_preload = ref (NONE : {states : (string * string) list, deps : string, started : LargeInt.int, run : preloaded_child} option)
    fun stop_preloaded () = Option.app (fn {run, ...} => #stop run ()) (!saved_preload)
    fun discard_unselected states restored =
      List.app (fn (path, _) =>
        if List.exists (fn (kept, _) => kept = path) restored then () else remove_file path) states
    fun discard_preloaded restored =
      Option.app (fn {states, ...} => (stop_preloaded (); discard_unselected states restored;
                                       saved_preload := NONE)) (!saved_preload)
    fun keep_preloaded (path, sha) =
      case !saved_preload of
          NONE => false
        | SOME {states, run, ...} =>
            case List.find (fn (dst, _) => dst = path) states of
                SOME (_, expected) =>
                  if #active run () andalso expected = sha andalso file_exists path then true
                  else (stop_preloaded (); false)
              | NONE => false
    fun validate_preloaded restored =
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
              if keep then (discard_unselected states restored; set_preloaded_child (SOME run))
              else discard_preloaded restored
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
               scans_with_proof_ir_plans policy then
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
    val ahead_staging = Path.concat(cache, "action-ahead")
    val outline_staging = Path.concat(cache, "action-ahead-outline")
    val outline_snapshot = Path.concat(cache, "action-outline")
    (* The action root keeps its dependencies for the next action, recorded
       here, outside it; a theory child writes only these directories of it.
       Never reuse a writable directory inode across actions.  Shared heaps
       are linked from the store, where the child may only read them. *)
    val resident_file = Path.concat(cache, "action-resident")
    (* Only a root holding this marker is the one the records describe: a
       release that doesn't keep them removes the root, marker included,
       around its actions. *)
    val resident_marker = Path.concat(root, ".holbuild/resident")
    val resident = ref (Resident.empty ())
    (* What the theory child starts with (base_loaded_modules), found
       before any child runs: a load-ahead child holds the memory
       reservation the probe would wait for. *)
    val base_loaded = ref ([] : string list)
    val writable_dirs = map (fn dir => Path.concat(root, ".holbuild/" ^ dir)) ["stage", "logs", "tool-cache", "ahead"]
    (* Everything in the root but the trees the hydrate keeps and its marker:
       the writable directories and the files an action writes beside them. *)
    fun empty_writable strict =
      let
        val holbuild = Path.concat (root, ".holbuild")
        val kept = holbuild :: map (fn dir => Path.concat (holbuild, dir))
                                   ["obj", "packages", "action-src", "action-extra", "resident"]
        fun entries dir =
          map (fn name => Path.concat (dir, name))
              (HolbuildBuildPlan.list_dir dir handle HolbuildBuildPlan.Error _ => [])
      in
        List.app (if strict then HolbuildRemoveTree.remove_untrusted_strict else HolbuildRemoveTree.remove_untrusted)
          (checkpoint_root :: ahead_staging :: outline_staging :: outline_snapshot ::
           List.filter (fn path => not (List.exists (fn k => k = path) kept)) (entries root @ entries holbuild))
      end
    val theory_action = ref false
    (* After the result: only a theory action's root keeps anything. *)
    fun empty_root () =
      (if !theory_action then () else HolbuildRemoveTree.remove_untrusted root;
       empty_writable false)
    (* After the result, the module writer reads its inputs from a root of
       its own, as the worker's next action takes the action root over once
       this one lets go of its lock.  Per process: the previous action's
       writer may still be running. *)
    val writer_root = Path.concat (cache, writer_root_prefix ^ HolbuildFileLock.current_pid_text ())
    val writer_checkpoints = Path.concat (writer_root, "checkpoints")
    (* Links the writer's INPUTS from the action root into the writer root,
       before empty_root, and removes the roots of writers killed before
       they removed their own: SOME WRITE once they are there. *)
    fun stage_writer {inputs, write} =
      let
        fun stale path =
          let val name = Path.file path
          in
            String.isPrefix writer_root_prefix name andalso
            not (path_exists ("/proc/" ^ String.extract (name, size writer_root_prefix, NONE)))
          end
        fun stage path =
          let val (src, dst) = (in_root root path, in_root writer_root path)
          in ensure_parent dst; Posix.FileSys.link {old = src, new = dst} handle OS.SysErr _ => copy_binary src dst end
      in
        List.app HolbuildRemoveTree.remove_untrusted (List.filter stale (HolbuildCache.children cache));
        HolbuildRemoveTree.remove_untrusted writer_root;
        ensure_dir (Path.concat (writer_root, ".holbuild"));
        List.app stage inputs;
        SOME write
      end
      handle e =>
        (warn ("theory modules not written: " ^ General.exnMessage e);
         HolbuildRemoveTree.remove_untrusted writer_root;
         NONE)
    (* The hydrate's steps, after it in the report, also when it fails. *)
    fun add_hydrate_steps () = phases := !hydrate_steps @ !phases
    fun add_restore_steps () = phases := !restore_steps @ !phases
    fun tool_path name = FS.fullPath root ^ "/.holbuild/tool-cache/" ^ name
    fun scratch_path sha = FS.fullPath root ^ "/.holbuild/scratch/" ^ sha
    fun prepare_tool_cache_dir name =
      let val dir = tool_path name
      in
        ensure_dir dir;
        tool_cache_dir := SOME dir;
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
    fun note_heap_key_inputs tc (spec : action_spec) (cutoff : early_cutoff option) (action : theory_action) =
      let val {preload, rest} = shared_heap_key_parts tc root action
      in
        heap_key_inputs :=
          SOME {deps_key = #deps_key action, deps_output = Option.map #deps_output_key cutoff,
                preload = preload, skipped = length (#loads spec) - length (#loads action),
                rest = HolbuildHash.string_sha256 (KV.render rest)}
      end
      handle e => (heap_key_inputs := NONE;
                   warn ("could not compute the shared heap key's inputs: " ^ General.exnMessage e))
    fun setup_tool_cache (spec : action_spec) cutoff =
      case #tool_cache spec of
          NONE => NONE
        | SOME name =>
            let
              val (deps_key, context) = tool_cache_deps_keys (#deps_key spec) cutoff
              val key = tool_cache_key spec deps_key name
              val dir = prepare_tool_cache_dir name
              val restored = phase "toolrestore" (fn () => restore_tool_cache remote (share_store cache) key dir)
              val context_key = Option.map (fn k => tool_cache_key spec k name) context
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
    fun scratch_input_lost () = List.exists (fn (path, id) => file_id path <> id) (!scratch_symlinked)
    fun touch_scratch_blobs () = List.app HolbuildCache.touch (!scratch_blobs)
    fun stage_scratch_input (spec : action_spec) =
      let
        val read_only = Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.irgrp, Posix.FileSys.S.iroth]
        val copied = ref 0
        fun fetch_into_cache sha blob =
          let val tmp = HolbuildCacheTransfer.temp_blob_path (HolbuildCache.blobs_dir cache) sha
          in
            (ensure_parent blob;
             case HolbuildRemoteCache.required (fn () =>
                    HolbuildRemoteCache.fetch_unlisted_blob remote {hash = sha, dst = tmp}) of
                 HolbuildCacheBackend.Hit =>
                   (Posix.FileSys.chmod (tmp, read_only);
                    (* EEXIST: another action published it first. *)
                    Posix.FileSys.link {old = tmp, new = blob} handle OS.SysErr _ => ())
               | HolbuildCacheBackend.Miss =>
                   raise ActionFailed (InputMissing ["blob " ^ sha], "blob " ^ sha ^ " is not in the cache")
               (* Also a failed write into the cache, so the root is tried. *)
               | HolbuildCacheBackend.Corrupt msg => raise Error ("cannot fetch blob " ^ sha ^ " into the cache: " ^ msg);
             remove_file tmp)
            handle e => (remove_file tmp; raise e)
          end
        fun stage sha =
          let
            val path = scratch_path sha
            val blob = HolbuildCache.blob_path cache sha
            (* Set when this input is fetched, counted once. *)
            val fetched = ref false
            fun across_mounts () =
              let
                val target = FS.fullPath blob
                (* Gone already: without its identity a later loss would go unseen. *)
                val id = case file_id target of
                             NONE => raise Error ("blob " ^ sha ^ " left the cache")
                           | id => id
              in
                Posix.FileSys.symlink {old = target, new = path};
                scratch_symlinked := (target, id) :: !scratch_symlinked
              end
            fun in_place () =
              (if HolbuildCache.is_regular_entry blob then () else (fetched := true; fetch_into_cache sha blob);
               if HolbuildCache.is_regular_entry blob then () else raise Error ("blob " ^ sha ^ " is not a file of the cache");
               Posix.FileSys.chmod (blob, read_only);
               HolbuildCache.touch blob;
               scratch_blobs := blob :: !scratch_blobs;
               ensure_parent path;
               remove_file path;
               Posix.FileSys.link {old = blob, new = path}
               handle e as OS.SysErr (_, SOME err) => if err = Posix.Error.xdev then across_mounts () else raise e)
            fun in_root () =
              (fetched := true; remove_file path; fetch_spec_blob remote {hash = sha, dst = path};
               Posix.FileSys.chmod (path, read_only))
          in
            (in_place ()
             handle OS.SysErr _ => in_root ()
                  | IO.Io _ => in_root ()
                  | Error _ => in_root ());
            if !fetched then copied := !copied + 1 else ();
            path
          end
      in
        scratch_blobs := [];
        scratch_symlinked := [];
        case #scratch_inputs spec of
            [] => scratch_input_paths := []
          | inputs =>
              phase "scratch" (fn () =>
                (scratch_input_paths := map stage inputs;
                 phases := ("scratchcopyn", LargeInt.fromInt (!copied)) :: !phases))
      end
    val run_log = ref NONE
    fun build_log () =
      case !run_log of
          SOME path => path
        | NONE => current_build_log (current_log_dir root (#1 (!target)) (#2 (!target)))
    (* Why the log upload failed, for the result of an action that didn't. *)
    val log_error = ref NONE
    fun log_failed msg =
      let val msg = "could not upload the action log: " ^ msg
      in warn msg; log_error := SOME msg; NONE end
    fun publish_log path =
      let val sha = HolbuildHash.file_sha256 path
      in
        case HolbuildRemoteCache.publish_blob remote {hash = sha, src = path} of
            HolbuildCacheBackend.Published => SOME (sha, Position.toString (FS.fileSize path))
          | HolbuildCacheBackend.AlreadyPresent => SOME (sha, Position.toString (FS.fileSize path))
          | HolbuildCacheBackend.Conflict msg => log_failed msg
          | HolbuildCacheBackend.Skipped => log_failed "the cache skipped it"
      end
    fun upload_log_from capped path =
      (if not (file_exists path) then NONE
       else if capped orelse FS.fileSize path <= Position.fromInt log_upload_limit then publish_log path
       else
         (* Staged outside the root, where the child could have put a
            link in its place. *)
         let val upload = temp_near (Path.concat (cache, "action-log"))
         in
           (write_truncated_log path upload; publish_log upload) before remove_file upload
           handle e => (remove_file upload; raise e)
         end)
      handle HolbuildRemoteCache.Unavailable msg => (log_unavailable := SOME msg; log_failed msg)
           | e => log_failed (General.exnMessage e)
    fun upload_log () =
      if !HolbuildActionSandbox.child_completed then upload_log_from false (build_log ()) else NONE
    fun append_to_log path line =
      let
        val _ = ensure_parent path
        val out = TextIO.openAppend path
      in
        (HolbuildBoundedOutput.text (out, "\n" ^ line ^ "\n");
         TextIO.closeOut out)
        handle e => (TextIO.closeOut out; raise e)
      end
      handle e => warn ("could not write the action diagnostic: " ^ General.exnMessage e)
    fun dependency_file (spec : action_spec) name =
      let val base = Path.base (Path.file name)
      in List.exists (fn {stem, ...} => Path.file stem = base) (#deps spec) end
    fun needs_light_rerun spec msg log =
      Option.isSome (!light_records) andalso
      (names_missing_file (dependency_file spec) msg orelse
       (log_names_missing_file (dependency_file spec) log handle _ => false))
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
            in hol_log_phases early log_path load_start (if early then NONE else !last_child_end) end
          else []
        fun count (name, n) = if !n > 0 then [(name, LargeInt.fromInt (!n))] else []
        val drops = count ("rstdropn", dropped_checkpoints) @ count ("rstmodrejn", rejected_heap_modules) @
                    count ("pubckptn", published_checkpoints) @ count ("pubgetn", publish_remote_reads) @
                    count ("pubrecwhy", published_record)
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
          merge_phases (rev (!phases) @ extra_phases @ active @ admission @ overlap @ hol_phases @ !resume_steps @ drops)
        (* The hol phases' time outside their HOL children: the
           driver's own, around and between the children. *)
        val driver =
          case (List.find (fn (name, _) => name = "hol") merged, !hol_children_ms) of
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
          result_text (spec_sha256, !input_key)
            {status = status, failure = failure, memory_cause = !memory_cause, wall_ms = wall_ms, phases = phases,
             peak = !peak, log = log, log_error = !log_error, fallback = !fallback, pending = pending}
      in
        (case failure of
             SOME (_, msg) => HolbuildStatus.message_stderr ("holbuild: exec-action failed: " ^ msg ^ "\n")
           | NONE => ());
        HolbuildStatus.message_stderr
          ("holbuild: exec-action phases (ms): " ^ phases_text " " "=" (phases @ [("wall", wall_ms)]) ^ "\n");
        (* The worker reports the result as soon as it is written, so
           what follows is off the client's path. *)
        (case result_file of
             SOME path => write_text path text
           | NONE => HolbuildBoundedOutput.print text)
      end
    fun empty_all () =
      (remove_file resident_file;
       resident := Resident.fresh resident_file;
       HolbuildRemoveTree.remove_untrusted_strict root)
    (* The writable directories, empty, and the root's records; with no
       records for it, the root is emptied too. *)
    fun reset () =
      (case if file_exists resident_marker then Resident.read resident_file else NONE of
           SOME records => resident := records
         | NONE => empty_all ();
       empty_writable true;
       List.app ensure_dir (root :: checkpoint_root :: writable_dirs);
       write_text resident_marker "")
    fun run () =
      let
        val _ = phase "reset" reset
        val spec_path = Path.concat(root, ".holbuild/action-spec")
        (* Only a spec the cache doesn't have is rejected; a failed fetch is
           retryable.  The worker hands over the spec it fetched already
           (--spec-file), which must have the digest it was claimed by. *)
        fun fetch_spec () =
          case HolbuildRemoteCache.required (fn () =>
                 HolbuildRemoteCache.fetch_unlisted_blob remote {hash = spec_sha256, dst = spec_path}) of
              HolbuildCacheBackend.Hit => ()
            | HolbuildCacheBackend.Miss => reject_spec ("the cache has no spec " ^ spec_sha256)
            | HolbuildCacheBackend.Corrupt msg => raise action_failed InternalFailure ("cannot fetch the spec: " ^ msg)
        fun take_spec file =
          let val text = read_text file
          in
            if HolbuildHash.string_sha256 text = spec_sha256 then write_text spec_path text
            else reject_spec ("the spec file " ^ file ^ " does not have digest " ^ spec_sha256)
          end
        val _ =
          phase "spec" (fn () =>
            (ensure_parent spec_path;
             case spec_file of SOME file => take_spec file | NONE => fetch_spec ()))
        val spec_text = read_text spec_path
      in
        if String.isPrefix (run_spec_header ^ "\n") spec_text then run_script spec_text
        else run_theory spec_text
      end
    and run_script spec_text =
      let
        (* A run's script may load any theory under the root by name, so
           it starts from an empty one, and leaves no records. *)
        val _ = (empty_all (); resident := Resident.empty (); ensure_dir root)
        val _ = HolbuildActionSandbox.action_write_dirs := NONE
        val _ = check_cancelled ()
        val spec = parse_run_spec spec_text
        val _ = input_key := #run_key spec
        val _ = verify_run_spec spec
      in
        (* The coordinator may have checked the cache already; a run that
           another worker finished since needs no HOL. *)
        if run_already_done remote (#run_key spec) (#outputs spec) then "cached"
        else
          let
            val _ = check_cancelled ()
            val tc =
              toolchain (#toolchain spec)
              handle e as HolbuildRemoteCache.Unavailable _ => raise e
                   | e as ActionFailed _ => raise e
                   | HolbuildActionSandbox.Error msg => raise action_failed InternalFailure msg
                   | e => raise action_failed ToolchainFailure (General.exnMessage e)
            val _ =
              if HolbuildToolchain.action_toolchain_key tc exact_toolchain_key =
                 run_text_value spec "toolchain" then ()
              else raise ActionFailed (ToolchainFailure, "the toolchain's identity does not match the run text")
            val log = Path.concat(root, ".holbuild/run.log")
          in
            run_log := SOME log;
            exec_run ((fn f => phase "hol" f), (fn f => phase "publish" f)) check_cancelled remote root tc spec log;
            "built"
          end
      end
    and run_theory spec_text =
      let
        val _ = theory_action := true
        val _ = HolbuildActionSandbox.action_write_dirs := SOME writable_dirs
        val spec = parse_action_spec spec_text
        val _ = input_key := #input_key spec
        val _ = verify_action_spec spec
        (* Names the build log, so only once the names are known safe. *)
        val _ = target := (#package spec, #logical spec)
        val _ = source_load_timing_option := #source_load_timing spec
        val forced = #force spec orelse #trace_steps spec
        val _ = log_required := forced
        val _ = publish_builds_remotely := false
        val tc =
          phase "toolchain" (fn () => toolchain (#toolchain spec))
          handle e as HolbuildRemoteCache.Unavailable _ => raise e
               | e as ActionFailed _ => raise e
               (* The host's trust check or a launch, not the toolchain, failed: retryable. *)
               | HolbuildActionSandbox.Error msg => raise action_failed InternalFailure msg
               | e => raise action_failed ToolchainFailure (General.exnMessage e)
        val _ =
          if HolbuildToolchain.action_toolchain_key tc exact_toolchain_key =
             action_text_value spec "toolchain" then ()
          else raise ActionFailed (ToolchainFailure, "the toolchain's identity does not match the action text")
        (* The client marks what only it knows (targets, --all-checkpoints);
           what the spec shows is checked here too, so an ineligible spec builds plain. *)
        val pipelined =
          pipeline andalso #pipeline spec andalso not forced andalso null (#extra_outputs spec) andalso
          not (#check_only spec) andalso
          (not (#proof_steps spec) orelse #new_ir spec) andalso has_context_tactics tc
        val _ = base_loaded := base_loaded_modules tc
      in
        if forced orelse null ahead_parents then run_plain spec tc forced pipelined else run_ahead spec tc pipelined
      end
    (* ATTEMPT, a pipelined build with every dependency built; PLAIN if it
       fails in a way a plain build might not.  A deferred proof runs after
       the script's later top-level code, which can slow its tactic past the
       step timeout though it ran in time in place. *)
    and or_plain attempt plain =
      attempt ()
      handle ActionFailed (kind, msg) =>
        if kind = ProofFailure orelse kind = TacticTimeoutFailure orelse kind = ScriptFailure then
          (HolbuildStatus.message_stderr ("holbuild: pipeline: building plain: " ^ msg ^ "\n");
           phases := ("fallback", 1) :: !phases;
           fallback := SOME msg;
           plain ())
        else raise ActionFailed (kind, msg)
    and run_plain spec tc forced pipelined =
      let
        fun stop () = (stop_early_scan (); stop_preloaded (); set_preloaded_child NONE; saved_preload := NONE)
      in
        (run_plain_scanning spec tc forced pipelined before stop ())
        handle e => (stop (); raise e)
      end
    and run_plain_scanning spec tc forced pipelined =
      let
        val _ = hydrate_steps := []
        (* A check-only action, or a target, which resumes from a checkpoint
           when it can, reads no dependency file then: they are installed
           only when it doesn't, or once it passes (build_light). *)
        val light_hydrate =
          not forced andalso not pipelined andalso not (#install_dependencies_first spec) andalso
          (#check_only spec orelse (#checkpoint_target spec andalso not (#skip_checkpoints spec) andalso share_heaps))
        val light =
          (phase "hydrate" (fn () => hydrate_action_root remote root (!resident) spec light_hydrate)
           before add_hydrate_steps ())
          handle e => (add_hydrate_steps (); raise e)
        val _ = light_records := Option.map #records light
        val _ =
          if not last_host orelse not share_heaps orelse deps_heap_only orelse not (isSome light) orelse
             #skip_checkpoints spec
          then ()
          else
            let val action = spec_theory_action root spec (cutoff_context spec NONE)
            in
              case prefix_preload acquire_record (share_store cache) checkout checkpoint_root tc action of
                  NONE => ()
                | SOME {states, predict} =>
                    (let
                      val stage = action_stage root action
                      val _ = prepare_theory_stage false (#check_only spec) tc root action
                      val state = temp_near (Path.concat (checkpoint_root, "holbuild-preload"))
                      val path = state ^ ".sml"
                      val gate = state ^ ".release"
                      val loaded = state ^ ".loaded"
                      val _ = write_text path
                        ("val _ = let fun wait () = if OS.FileSys.access (" ^ HolbuildToolchain.sml_string gate ^
                         ", []) then () else (OS.Process.sleep (Time.fromMilliseconds 1); wait ()) in " ^
                         "TextIO.closeOut (TextIO.openOut " ^ HolbuildToolchain.sml_string loaded ^ "); wait () end;\n")
                      val files = path :: map (fn name => Path.concat (stage, name))
                                         ["holbuild-child-policy.sml", script_start_file, "holbuild-export-theory.sml"]
                      val choice = ref NONE
                      val ready = if answer_before_upload andalso not (#no_checkpoint_saves spec) then
                                    SOME (temp_near (Path.concat (stage, "holbuild-failure-ready"))) else NONE
                      val stopped = ref false
                      val released = ref false
                      val mutex = Mutex.mutex ()
                      val await_lease = ref (fn () => ())
                      val admission = (admission_totals (), (!hol_children_admitted, !hol_children_admission_ms))
                      fun prepare () =
                        let val (chosen, start) = predict (#source_file action)
                        in
                          choice := SOME chosen;
                          (source_load_context (checkpoint_target_enabled (spec_policy spec)) start, HolState chosen, files)
                        end
                      fun child_time (started, ended) =
                        case preload_window () of
                            NONE => 0
                          | SOME (loaded, released) =>
                              let val began = getOpt (Option.map Time.toMilliseconds (!hol_phase_start), started)
                              in LargeInt.max (0, loaded - LargeInt.max (started, began)) + ended - released end
                      val started = Time.toNanoseconds (Time.now ())
                      val child = start_in_background
                        (fn () => HolbuildProcessGroup.with_cancellation_token
                          (fn token => run_hol_files_to_log_prepared
                             {token = SOME token, on_lease = fn await => await_lease := await,
                              child_time = child_time, tools = Option.map tool_path (#tool_cache spec),
                              scratch = map scratch_path (#scratch_inputs spec), ready = ready, missing_loads = true}
                             tc theory_child_oom_score stage stage prepare "holbuild-build.log"
                             (SOME (current_build_log (current_log_dir root (#package spec) (#logical spec))))
                             "hol run failed while building theory script"))
                      fun stop () =
                        (Mutex.lock mutex;
                         (if !stopped orelse !released andalso #done child () then ()
                          else
                            (stopped := true; #stop child (); ignore (#wait child ()) handle _ => ();
                             if !released then () else
                               (last_child_start := NONE; last_child_end := NONE; last_child_status := NONE;
                                HolbuildActionSandbox.child_completed := false;
                                if isSome (!choice) then phases := ("preloadmiss", 1) :: !phases else ();
                                !await_lease ())))
                         before Mutex.unlock mutex)
                        handle e => (Mutex.unlock mutex; raise e)
                      fun release () =
                        (check_cancelled (); preload_timing := SOME (loaded, Time.now ()); released := true;
                         (write_text gate "" handle e => (released := false; preload_timing := NONE; raise e));
                         phases := ("preloaded", 1) :: !phases)
                      val run = {context = fn () => !choice, ready = ready, release = release, stop = stop,
                                 active = fn () => not (!stopped) andalso not (#done child ()),
                                 child = child, admission = admission}
                      val _ = saved_preload := SOME {states = states, deps = #1 (hd states), started = started, run = run}
                    in () end
                    handle _ => (discard_unselected states []; saved_preload := NONE))
            end
        (* The script's analysis with proof steps, which the build needs
           before it restores, runs while the lookups below do; one nobody
           takes is stopped.  Without proof steps the boundary scan runs
           after them, as before. *)
        val _ =
          if not (scans_with_proof_ir_plans (spec_policy spec)) then ()
          else
            let
              val source_file = in_root root (action_source_path (#package spec) (#path (#source spec)))
              val source_text = read_text source_file
              val {wait, stop, ...} =
                start_in_background (fn () => HolbuildTheorySpans.scan_with_proof_ir_plans source_file source_text)
            in
              early_scan := SOME {source_file = source_file, source_text = source_text, wait = wait, stop = stop}
            end
            (* The scan is only a head start: if the source can't be read
               or no thread started, the build scans after the lookups, and
               says what is wrong. *)
            handle _ => ()
        fun known path = Option.mapPartial (fn records => Resident.file_hash records path) (!light_records)
        val (done, cutoff, earlier) =
          phase "cutoff" (fn () =>
            let
              val {dat_hash, file_hashes} = resident_hashes ((case light of SOME {records, ...} => [records] | NONE => []) @ [!resident])
              val cutoff =
                spec_early_cutoff_with
                  {dat_hash = dat_hash, file_hashes = file_hashes,
                   skip_loaded = {base_loaded = !base_loaded, follow = true,
                                  known_manifest = case light of SOME {manifest, ...} => manifest | NONE => (fn _ => NONE)}}
                  root spec
              (* The action's own entry and the earlier build's are looked up
                 side by side. *)
              val done = ref false
              val earlier = ref (fn () => NONE)
              fun look_up_earlier ({pair_key, ...} : early_cutoff) =
                let val entry = HolbuildRemoteCache.get_action remote pair_key
                in earlier := (fn () => entry) end
                handle e => earlier := (fn () => raise e)
              val _ =
                if forced then ()
                else
                  parallel_all 2 (fn look_up => look_up ())
                    [fn () => done := action_already_done known remote root spec,
                     fn () => Option.app look_up_earlier cutoff]
              val alias = not (#check_only spec) andalso not (Option.isSome light)
            in
              (* A failed pair lookup raises here, as it did inside
                 reuse_earlier_build, whose handler covers only its last case. *)
              (!done orelse (not forced andalso reuse_earlier_build known remote root spec {alias = alias} (!earlier ())),
               cutoff, !earlier)
            end)
        (* After a light hydrate's install, which empties the action's own
           outputs: restored again, now checked against the installed
           dependencies, and the early cutoff's entry written. *)
        fun restored_again () =
          not (Option.isSome light) orelse
          phase "cutoff" (fn () =>
            action_already_done known remote root spec orelse
            reuse_earlier_build known remote root spec {alias = true} (earlier ()))
      in
        if done then
          (* The entry may have come from the worker's local cache, so make
             sure the remote, where the result counts, holds it too.  A
             light hydrate's dependencies are installed first, which checks
             that each fits its parents, as no heap vouches for them here. *)
          (discard_preloaded [];
           install_light spec tc cutoff;
           if #check_only spec then "cached"
           else if restored_again () then
             (phase "check" (fn () => phase "publish" (fn () => check_remote_publication remote root spec));
              "cached")
           else build spec tc forced cutoff NONE false)
        else if pipelined then
          or_plain (fn () => build spec tc forced cutoff NONE true) (fn () => build spec tc forced cutoff NONE false)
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
           report_missing_loads := false;
           if #check_only spec then ()
           else prefetch_modules remote root tc {deps = #deps spec, loads = #loads spec})
        (* A file a full install gives: one of a dependency's, by its
           stem's name, wherever the script looked for it.  A file no
           dependency has stays missing on a full install. *)
        fun after_pass log =
          if light () andalso log_names_missing_file (dependency_file spec) log then raise LightRerun
          else if #check_only spec then ()
          else install_light spec tc cutoff
        fun set_hooks preload passed report =
          (before_fresh_preload := preload; after_child_passed := passed; report_missing_loads := report)
        fun clear_hooks () = set_hooks (fn () => ()) (fn _ => ()) false
        fun light_build () =
          (set_hooks before_preload after_pass true;
           build spec tc forced cutoff NONE false before clear_hooks ())
          handle e => (clear_hooks (); raise e)
        (* Nothing of the light run is kept: its failure, checkpoints and
           publications were of a script that lacked a file. *)
        fun rerun () =
          (stop_preloaded (); saved_preload := NONE; set_preloaded_child NONE; preload_timing := NONE;
           deferred := (fn () => ());
           stage_failed := (fn _ => NONE);
           tools_first := (fn () => ());
           write_modules := NONE;
           drop_heap_snapshot ();
           empty_writable true;
           List.app ensure_dir (checkpoint_root :: writable_dirs);
           install_light spec tc cutoff;
           phases := ("lightrerun", 1) :: !phases;
           build spec tc forced cutoff NONE false)
      in
        light_build ()
        handle LightRerun => rerun ()
             | e as ActionFailed (kind, msg) =>
                 if (kind = ProofFailure orelse kind = TacticTimeoutFailure) andalso
                    needs_light_rerun spec msg (build_log ())
                 then rerun ()
                 else raise e
      end
    (* Installs the dependencies a light hydrate left out, whose files must
       give the records' hashes, and forgets the cone's modules found
       before they were installed. *)
    and install_light spec tc cutoff =
      if not (Option.isSome (!light_records)) then ()
      else
        let
          val _ = light_records := NONE
          val _ = hydrate_steps := []
          fun install () =
            let
              val _ = hydrate_action_root remote root (!resident) spec false
              val {dat_hash, file_hashes} = resident_hashes [!resident]
            in
              spec_early_cutoff_with
                {dat_hash = dat_hash, file_hashes = file_hashes,
                 skip_loaded = {base_loaded = !base_loaded, follow = true, known_manifest = fn _ => NONE}}
                root spec
            end
          val installed =
            (phase "hydrate" install before add_hydrate_steps ())
            handle e => (add_hydrate_steps (); raise e)
        in
          if Option.map #deps_key installed = Option.map #deps_key cutoff then ()
          else raise action_failed InternalFailure "the dependencies installed differ from the records the build started from";
          cone_modules := NONE;
          store_missing_modules := NONE
        end
    (* Publishes the outline the pipelined theory child in STAGE published
       there, for children loading ahead of the theory.  A failure costs
       them only the wait for its entry. *)
    and publish_outline (action : theory_action) policy stage =
      let
        val logical = #logical action
        val key = outline_action_key (#input_key action)
        fun file name = Path.concat (outline_snapshot, name)
        val _ = snapshot_outline stage logical outline_snapshot
        val published_sml = file "published.sml"
        val _ = copy_rewriting_path {src = file (logical ^ ".sml"), dst = published_sml,
                                     replacements = stage_dat_replacements stage logical
                                                      (#data_path (action_outputs root action))}
        val metadata =
          read_generated_load_metadata {parents_report = file "holbuild-theory-parents.txt",
                                        mldeps_report = file "holbuild-theory-mldeps.txt"}
      in
        (* An entry left from an earlier outline would stay in its place. *)
        HolbuildCache.remove_action cache key;
        publish_theory_cache (cache_warning_subject logical (#source_file action)) key (tactic_timeout policy)
          (file (logical ^ ".sig")) published_sml (file (logical ^ ".dat")) NONE [] metadata;
        (case HolbuildRemoteCache.replace_action_unconditionally remote {key = key, text = upload_entry_blobs remote key} of
             HolbuildCacheBackend.Published => ()
           | HolbuildCacheBackend.AlreadyPresent => ()
           | _ => raise Error "the remote cache refused its entry");
        HolbuildStatus.message_stderr "holbuild: pipeline: published the outline\n";
        (* The worker tells the coordinator, which then lets the theory's
           children be claimed ahead beyond the batch's cap. *)
        Option.app (fn file => write_text (file ^ ".outline") "") (!HolbuildActionSandbox.result_file)
      end
      handle e => warn ("not publishing the outline: " ^ General.exnMessage e)
    (* The build of an action whose own entry the cache doesn't hold, from
       the deps context CUTOFF names; AHEAD is the child exec-action started
       ahead of the action's parents, with what it set up before, PIPELINED
       whether the action builds pipelined. *)
    and build spec tc forced cutoff ahead pipelined =
      let
        (* After the result, so that no action waits for the writer: this
           one loads from .dat files what the store lacks, and later ones
           on the host find the modules.  By now a load ahead has its late
           parents in the root too. *)
        fun set_write_modules () =
          if not (!HolbuildActionSandbox.child_completed) orelse not (module_writer_supported tc) then ()
          else
            write_modules :=
              (* holbuild reads a theory's files by their names, HOL by
                 the names it maps them to. *)
              SOME {inputs = List.concat (map (fn {stem, ...} =>
                                                  List.concat (map (fn file => [file, hfs_remapped_path file])
                                                                   [stem ^ ".dat", stem ^ ".sml"]))
                                              (#deps spec)),
                    write = fn writer_root =>
                              fill_module_store remote writer_root tc {deps = #deps spec, loads = #loads spec}}
        val action =
          spec_theory_action root spec (cutoff_context spec cutoff)
        val _ = note_heap_key_inputs tc spec cutoff action
        val _ = (cone_modules := NONE; store_missing_modules := NONE)
        (* A local entry that didn't restore must not stand in for this
           build's when the publication is checked, and, as in a local
           build, its theory's checkpoints may hold parents other than
           the ones now restored.  A forced check-only action replaces no
           entry, so it keeps the one it skipped. *)
        val _ =
          case HolbuildCache.get_action cache (#input_key spec) of
              SOME _ =>
                ((if forced andalso #check_only spec then () else HolbuildCache.remove_action cache (#input_key spec));
                 if forced orelse not (checkpoint_saves_enabled (spec_policy spec)) then ()
                 else (discard_preloaded []; remove_checkpoint_family (action_checkpoint_base checkpoint_root action)))
            | NONE => ()
        val stage = action_stage root action
        val policy =
          if pipelined then speculative_policy (spec_policy spec)
          else if not share_heaps then unshared_checkpoints_policy false (spec_policy spec)
          else if deps_heap_only then unshared_checkpoints_policy true (spec_policy spec)
          else spec_policy spec
        val log_dir = current_log_dir root (#package spec) (#logical spec)
        val oom_before = cgroup_oom_kills ()
        val _ = last_child_status := NONE
        (* A load ahead's child is already running: it set the start. *)
        val _ = if isSome ahead orelse isSome (!saved_preload) then ()
                else (last_child_start := NONE; last_child_end := NONE)
        val _ = dropped_checkpoints := 0
        val _ = rejected_heap_modules := 0
        val _ = published_checkpoints := 0
        val _ = published_record := 0
        val _ = record_blobs := []
        val _ = record_attempt := NONE
        val _ = publish_remote_reads := 0
        val _ = discarded_deps_heap := false
        val _ = preloaded_deps_heap := false
        (* Built on a late parent's outline, the run is the load ahead's:
           whatever stops it, nothing of it is published, and the action
           builds again plain. *)
        val outlined = case ahead of SOME {outlined, ...} => outlined | NONE => false
        fun abandon_failure e =
          (deferred := (fn () => ());
           stage_failed := (fn _ => NONE);
           tools_first := (fn () => ());
           raise ActionFailed (AheadAbandoned,
                               "built on an outline: " ^
                               (case e of ActionFailed (_, msg) => msg | _ => General.exnMessage e)))
        val generated_metadata =
          (let
            (* A child loading ahead can write the source by now. *)
            val original_source =
              case ahead of SOME {source_text, ...} => source_text | NONE => read_text (#source_file action)
            val source_text =
              if not pipelined orelse proof_steps_enabled policy then original_source
              else
                deferred_source (has_suspension_pruning tc) original_source
                  (discover_theorem_boundaries_strict (#source_file action) original_source)
                handle Error msg => raise ActionFailed (ScriptFailure, "cannot defer the proofs: " ^ msg)
            val early = take_early_scan policy (#source_file action) source_text
            val checkpoints =
              phase "analyse" (fn () => action_checkpoints_with early policy checkpoint_root action source_text)
            val _ = test_pause "HOLBUILD_TEST_BUILD_PAUSE"
            val shared =
              if not share_heaps orelse not (checkpoint_enabled policy) then NONE
              else
                SOME (shared_context deps_heap_only checkout cache checkpoint_root tc root policy action checkpoints)
                handle e => (warn ("not sharing heaps: " ^ General.exnMessage e); NONE)
            val _ = capture_deps_heap := Option.isSome shared
            (* Loading ahead found no heap to restore before it went on. *)
            val restored =
              case (shared, ahead) of
                  (SOME ctx, NONE) =>
                    let
                      (* The restore turns its failures into a fresh
                         preload; a failed install fails the action. *)
                      val install_failure = ref (NONE : exn option)
                      fun install () =
                        (stop_preloaded (); install_light spec tc cutoff; true)
                        handle e => (install_failure := SOME e; raise e)
                      val restored =
                        (restore_steps := [];
                         declining_heap := NONE;
                         (phase "restore" (fn () =>
                            restore_shared_checkpoints_with_preload keep_preloaded stop_preloaded
                              (Option.map #started (!saved_preload))
                              acquire_record remote ctx (resumes_from_checkpoints policy action)
                              (* A throwaway run only reads the host's records. *)
                              last_host (not (checkpoint_saves_enabled policy))
                              (fetch_heap_modules remote tc)
                              (* A check-only action has no store to
                                 judge, and a non-target, or a run under
                                 --no-checkpoint-saves, publishes no heap:
                                 they restore it.  A light action's
                                 dependencies, whose files name the
                                 modules the decline counts, are installed
                                 first, only for a heap it may decline. *)
                              (fn found =>
                                 not (#check_only spec) andalso saves_progress policy andalso
                                 (not (Option.isSome (!light_records)) orelse
                                  not (may_decline_short_heap tc found) orelse
                                  install ()) andalso
                                 declines_short_heap root tc {deps = #deps spec, loads = #loads spec} found))
                          before add_restore_steps ())
                         handle e => (add_restore_steps (); release_heap_decline (); raise e))
                    in
                      case !install_failure of
                          SOME e => raise e
                        | NONE => restored
                    end
                | _ => nothing_restored
            val _ = validate_preloaded (#files restored)
            (* How many of its cone's expected modules the heap this run's
               preload saved doesn't load, and how many the cone expects. *)
            fun captured_missing () =
              case !captured_heap_modules of
                  SOME {modules, ...} =>
                    (Option.map
                       (fn names => {missing = length (unstored_modules (map (Path.file o #2) modules) names),
                                     cone = length names})
                       (cone_module_names root tc {deps = #deps spec, loads = #loads spec})
                     handle e => (warn ("theory modules not counted: " ^ General.exnMessage e); NONE))
                | NONE => NONE

            (* The deps heap the run started from, the one its preload
               saved or else the one restored: how many of its cone's
               modules it doesn't load (depsmissn), when known, and its
               size (rstdepskb); and how many of the cone's modules the
               host's store lacked when it was looked at (modstoremissn). *)
            fun deps_heap_phases () =
              let
                val captured = Option.isSome (!captured_deps_heap)
                val deps_loaded = deps_loaded_path (action_checkpoint_base checkpoint_root action) (#deps_key action)
                (* A restored heap discarded at load isn't the one the
                   action ran on. *)
                val missing =
                  if captured then Option.map #missing (captured_missing ())
                  else if !discarded_deps_heap then NONE
                  else Option.mapPartial heap_entry_missing (#entry restored)
                val kb =
                  if !preloaded_deps_heap orelse Option.isSome (#heap restored)
                  then SOME (file_kb deps_loaded) handle OS.SysErr _ => NONE
                  else NONE
                fun count name = Option.map (fn n => (name, LargeInt.fromInt n))
              in
                List.mapPartial (fn p => p)
                  [count "depsmissn" missing, Option.map (fn kb => ("rstdepskb", kb)) kb,
                   count "modstoremissn" (!store_missing_modules)]
              end
            fun finish_deps_heap_phases () =
              (if !preloaded_deps_heap then declining_heap := NONE else release_heap_decline ();
               if Option.isSome (!early_result) then () else phases := deps_heap_phases () @ !phases)
            (* It fills the host's module store for later actions, which a
               check-only action leaves to them: it takes only the modules a
               checkpoint it restores needs.  A light action, whose
               dependencies' files aren't there yet, does so once they are
               installed before a fresh preload (build_light).  A decline is
               given back if the run fails before HOL starts. *)
            val _ =
              if not (Option.isSome ahead) andalso not (Option.isSome (#heap restored)) andalso
                 not (#check_only spec) andalso not (Option.isSome (!light_records))
              then prefetch_modules remote root tc {deps = #deps spec, loads = #loads spec}
                   handle e => (release_heap_decline (); raise e)
              else ()
            (* Under --no-checkpoint-saves the action restores shared
               checkpoints but publishes none, nor refreshes an index. *)
            fun publish_line verdict =
              case shared of
                  SOME ctx =>
                    shared_heap_line "publish" (#theory ctx) (#heap_key ctx)
                      (verdict ^ " checkpoints=" ^ Int.toString (!published_checkpoints))
                | NONE => ()
            fun publish_shared failed mode =
              ((if not (!HolbuildActionSandbox.child_completed) then publish_line "unvalidated"
                else if not (checkpoint_saves_enabled policy) then publish_line "no-checkpoint-saves" else
                case shared of
                    SOME ctx =>
                      (publishing_checkpoints := true;
                       publish_line (phase "publish" (fn () =>
                                       publish_shared_checkpoints acquire_record remote ctx restored (captured_missing ()) failed mode)
                                     before publishing_checkpoints := false)
                       handle e => (publishing_checkpoints := false; publish_line "failed"; raise e))
                  | NONE => ())
               before drop_heap_snapshot ())
              handle e => (drop_heap_snapshot (); raise e)
            fun stage_shared attempt =
              if not (!HolbuildActionSandbox.child_completed andalso checkpoint_saves_enabled policy) then NONE
              else
                case shared of
                    NONE => NONE
                  | SOME ctx => phase "stage" (fn () =>
                      let
                        fun stage_prefix fresh =
                          publish_shared_checkpoints acquire_record remote ctx restored (captured_missing ()) true
                            (StageOnly (attempt, fresh))
                        fun stage_heap ({file, sha}, cleanup) =
                          let val verdict = stage_prefix (SOME sha)
                          in
                            if verdict = "staged" orelse verdict = "no-prefix" then
                              (drop_staged_heap := cleanup;
                               deferred := (fn () => publish_shared true
                                 (PublishStagedHeap {file = file, sha = sha, attempt = attempt, prefix = verdict = "staged"}));
                               publish_line "staged-deps"; SOME PendingDeps)
                            else (cleanup (); NONE)
                          end
                      in
                        if not (Option.isSome (!early_result)) andalso
                           Option.isSome (!captured_deps_heap) andalso !captured_deps_heap <> #heap restored
                        then Option.mapPartial stage_heap (stage_deps_heap ctx attempt)
                        else if stage_prefix NONE = "staged" then
                          (deferred := (fn () => publish_shared true (PublishStaged attempt));
                           publish_line "staged"; SOME PendingPrefix)
                        else NONE
                      end)
            (* A load-ahead child is still behind the preload barrier.
               Restore using the dependency outputs before its join lets
               it run the theory script. *)
            val tool_cache = setup_tool_cache spec cutoff
              handle e => (release_heap_decline (); raise e)
            val _ = (if Option.isSome ahead then () else stage_scratch_input spec)
                    handle e => (release_heap_decline (); raise e)
            fun publish_tools completed =
              if not completed then () else
              case tool_cache of
                  SOME (key, dir, restored) =>
                    phase "toolpublish" (fn () => publish_tool_cache (fn () => !cancelled) remote (share_store cache) key dir restored)
                | NONE => ()
            val _ = set_attached_child (Option.map #join ahead)
            fun early_report lock_path record_path {ready, log, resume, detail, timed_out, admission_ms, admission} =
              let
                val ready_at = Time.now ()
                val child_start = Option.map (fn began => began + admission_ms) (!last_child_start)
                val failure as (kind, msg) =
                  classify_run_failure_with_status (true, NONE) stage log oom_before detail
                (* Classify this as if the already failed proof had just
                   exited. A missing input still takes the ordinary retry. *)
                val final = (kind = ProofFailure orelse kind = TacticTimeoutFailure) andalso
                  (not timed_out orelse kind = TacticTimeoutFailure) andalso
                  not (needs_light_rerun spec msg log orelse lost_restored_file (!resident) root msg log orelse
                       scratch_input_lost ())
                fun report () =
                  let
                    val snapshot = temp_near (Path.concat (cache, "action-log"))
                    fun publish () =
                      let
                        val capped = file_size log > Position.fromInt log_upload_limit
                        val _ = if capped then write_truncated_log log snapshot else copy_binary log snapshot
                        val _ = append_to_log snapshot ("holbuild: exec-action failed: " ^ msg)
                        (* The diagnostic is stable and the host will wait
                           for the new prefix. Let HOL start saving now. *)
                      in
                        if not (file_exists ready) then ()
                        else
                          let
                            val _ = resume ()
                            val uploaded = phase "log" (fn () => upload_log_from capped snapshot)
                          in
                            if Option.isSome uploaded andalso not (!cancelled) then
                              (if checks_only policy orelse not (Option.isSome tool_cache) then ()
                               else (tools_first := (fn () => publish_tools true); publish_tools_now ());
                               check_cancelled ();
                               report_result {status = "failed", failure = SOME failure, log = uploaded,
                                              pending = SOME PendingPrefix, early = true, log_path = snapshot,
                                              child_start = child_start, elapsed = ready_at, admission = admission,
                                              extra_phases = deps_heap_phases ()};
                               early_result := SOME failure;
                               write_text (ready ^ ".reported") "")
                            else ()
                          end
                      end
                  in
                    (publish () before remove_file snapshot)
                    handle e => (remove_file snapshot; raise e)
                  end
              in
                if not final orelse !cancelled then ()
                else
                  case acquire_record lock_path 0 Posix.IO.F_WRLCK true of
                      NONE => ()
                    | SOME release =>
                        (release_prefix_save := release;
                         if file_exists ready andalso not (!cancelled) andalso
                            not (later_run (read_text record_path) handle _ => false)
                         then report () else ())
              end
            val early_failure =
              case (shared, #heap restored, result_file) of
                  (SOME ctx, SOME heap, SOME _) =>
                    if answer_before_upload andalso not pipelined andalso not outlined andalso
                       not (Option.isSome (!fallback)) andalso
                       (* The older publication tests pause before staging only. *)
                       not (Option.isSome (OS.Process.getEnv "HOLBUILD_TEST_SHARE_PAUSE")) andalso
                       not (Option.isSome ahead) andalso not (#heap_only ctx) andalso Option.isSome (#entry restored) andalso
                       (FS.access (Path.concat (#store ctx, heap), [FS.A_WRITE]) handle OS.SysErr _ => false)
                    then SOME (early_report (local_record_lock_path (#store ctx) heap (#record_key ctx))
                                            (local_record_path (#store ctx) heap (#record_key ctx)))
                    else NONE
                | _ => NONE
            (* A pipelined run leaves its outputs in the stage. *)
            fun run_hol () =
              run_theory_action_checkpoints check_cancelled (fn () => preload_timing := NONE)
                early_failure (if pipelined then SOME log_dir else NONE) true policy tc
                root checkpoint_root (toolchain_base_context tc) action
                {original_source = original_source, script_source = source_text} checkpoints
            val metadata =
              phase "hol" (fn () =>
                if pipelined then with_outline_watch stage (fn () => publish_outline action policy stage) run_hol
                else run_hol ())
              handle e =>
                (finish_deps_heap_phases ();
                 set_attached_child NONE;
                 tools_first := (fn () => ());
                 deferred :=
                   (fn () =>
                      (publish_shared true (if Option.isSome (!early_result) then PublishEarly else PublishNow);
                       if !cancelled orelse checks_only policy orelse Option.isSome (!early_result)
                       then () else publish_tools (!HolbuildActionSandbox.child_completed)));
                 (* Its tool cache goes before its result either way. *)
                 stage_failed := (fn attempt =>
                   case stage_shared attempt of
                       NONE => NONE
                     | pending =>
                         (if !cancelled orelse checks_only policy orelse Option.isSome (!early_result)
                          then () else publish_tools (!HolbuildActionSandbox.child_completed);
                          if !cancelled then NONE else pending));
                 (* An abandoned load ahead is built plain later, which
                    writes the modules after its own result. *)
                 (case e of
                      ActionFailed (AheadAbandoned, _) => ()
                    | _ => if outlined orelse checks_only policy orelse Option.isSome (!light_records) then ()
                           else set_write_modules ());
                 raise e)
          in
            finish_deps_heap_phases ();
            tools_first := (fn () => if !cancelled orelse checks_only policy then ()
                                    else publish_tools (!HolbuildActionSandbox.child_completed));
            deferred :=
              (fn () =>
                 ((* A passing non-target has no checkpoint to share. *)
                  if checkpoint_target_enabled policy then publish_shared false PublishNow
                  else (publish_line "non-target"; drop_heap_snapshot ());
                  if !cancelled orelse not (checkpoint_saves_enabled policy) then () else
                  (* After the publish: the checkpoints saved after
                     resuming from a failed prefix are its children. *)
                  remove_failed_prefix_checkpoints (#theorem_checkpoints checkpoints)));
            metadata
          end
          handle Error msg =>
            (* The child's exporter may have recorded its peak before
               a later step failed. *)
            (peak := peak_rss_mb stage;
             if not (!HolbuildActionSandbox.child_completed) then
               raise action_failed InternalFailure msg
             else
             let
               val log_path = build_log ()
               val (failure, text) = classify_run_failure stage log_path oom_before msg
             in
               (* HOL found a file of the root missing, which the hydrate
                  left in place: no fault of the proof.  The records can't
                  be trusted, so the next action starts from an empty root. *)
               if failure = ProofFailure andalso lost_restored_file (!resident) root msg log_path then
                 (remove_file resident_file;
                  raise ActionFailed (InternalFailure, "the action root lost a file the hydrate restored:\n" ^ text))
               (* The child may have failed for want of it; the retry
                  fetches it again. *)
               else if (failure = ProofFailure orelse failure = TacticTimeoutFailure) andalso scratch_input_lost () then
                 raise ActionFailed (InternalFailure, "a scratch input left the worker's cache while the action ran:\n" ^ text)
               else raise ActionFailed (failure, text)
             end))
          handle e => if outlined then abandon_failure e else raise e
        val _ = peak := peak_rss_mb stage
        val cutoff =
          (if not pipelined orelse file_exists (stage_finalized_marker stage) then ()
           else raise ActionFailed (ProofFailure, "the pipelined build ended before its deferred proofs were finalized");
           case ahead of SOME {finals, ...} => finals cutoff | NONE => cutoff)
          handle e => if outlined then abandon_failure e else raise e
        val _ =
          if not pipelined then ()
          else
            install_theory_stage check_cancelled true policy
              {stage = stage, logical = #logical action, source_file = #source_file action,
               input_key = #input_key action, outputs = action_outputs root action, staged_extra_outputs = [],
               generated_metadata = generated_metadata, log_dir = log_dir}
        (* A check-only run's verdict is its result: it publishes no
           outputs, and writes no modules from them. *)
        val _ = if checks_only policy then () else
          phase "check" (fn () =>
            (* Outputs built against out-of-date local copies of the parents
               never reach the remote; the retry restores the remote's. *)
            (if drop_stale_dep_copies false remote (theory_spec_deps spec) (dat_records_parent (in_root root (#data_path (#outputs spec))))
             then raise ActionFailed (PublishFailure, "built against out-of-date local copies of its parents")
             else ();
             phase "publish" (fn () => check_remote_publication remote root spec);
             case cutoff of
                 SOME {pair_key, ...} => publish_early_cutoff remote pair_key (#input_key spec)
               | NONE => ()))
        val _ = if checks_only policy then () else set_write_modules ()
      in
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
            | NONE => reject_spec ("ahead parent " ^ key ^ " is not a dependency of the action")
        val named = map (fn {input_key, spec_sha256} => (dependency input_key, spec_sha256)) ahead_parents
        fun cached key = Option.isSome (HolbuildRemoteCache.get_action remote key)
        val _ = if action_built remote spec then raise ActionFailed (AheadAbandoned, "the action is built already")
                else ()
        val late = List.filter (fn (dep, _) => not (cached (#key dep))) named
      in
        if null late then run_plain spec tc false pipelined
        else if #check_only spec then
          raise ActionFailed (AheadAbandoned, "a check-only action does not load ahead of its parents")
        else load_ahead spec tc late pipelined
      end
    (* PIPELINED: the action builds pipelined, so it may load a late
       parent's outline (see outline_action_key). *)
    and load_ahead spec tc late pipelined =
      let
        val package = #package spec
        fun abandon msg = raise ActionFailed (AheadAbandoned, msg)
        fun is_late key = List.exists (fn (dep, _) => #key dep = key) late
        val present = List.filter (fn dep => not (is_late (#key dep))) (#deps spec)
        fun file {path, sha256, ...} = {hash = sha256, dst = in_root root (action_source_path package path)}
        val _ = hydrate_steps := []
        val _ =
          (phase "hydrate" (fn () =>
             hydrate_spec_deps remote root (!resident)
               (own_scratch spec :: map (fn ({stem, key, ...}, _) => (stem, key)) late)
               (map file (#source spec :: #inputs spec))
               {libraries = #libraries spec, deps = present, libs = #libs spec, orders = #orders spec}
               (fn {stem, ...} => List.exists (fn loaded => loaded = stem) (spec_loaded_stems spec)) false)
           before add_hydrate_steps ())
          handle e => (add_hydrate_steps (); raise e)
        (* A dependency built on an earlier build of a late parent names it
           in its manifest; its parents are checked by a plain build. *)
        val _ =
          List.app
            (fn {stem, target, ...} =>
               let val uo = in_root root stem ^ ".uo"
               in
                 if not (file_exists uo) then () else
                 if List.exists
                      (fn line => List.exists (fn (dep, _) => line = Path.file (#stem dep) orelse
                                                              line = in_root root (#stem dep)) late)
                      (String.tokens (fn c => c = #"\n") (read_text uo))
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
            | NONE => Resident.file_hash (!resident) path
        fun hash_of path =
          case known_hash path of
              SOME hash => hash
            | NONE => raise Error ("no hash recorded for " ^ path)
        val source_text = read_text (in_root root (action_source_path package (#path (#source spec))))
        val _ = Option.app (ignore o prepare_tool_cache_dir) (#tool_cache spec)
        val _ = stage_scratch_input spec
        (* The stage's names don't depend on the deps context. *)
        val action = spec_theory_action root spec (cutoff_context spec NONE)
        val stage = action_stage root action
        val dir = in_root root ".holbuild/ahead"
        val _ = (prepare_theory_stage pipelined false tc root action; remove_tree dir; ensure_dir dir)
        val dir = FS.fullPath dir
        val staging = ahead_staging
        val _ = List.app (fn dir => (HolbuildRemoveTree.remove_untrusted_strict dir; ensure_dir dir))
                         [staging, outline_staging]
        fun fetch_spec (dep as {stem, ...} : {target : string, stem : string, key : string}, parent_sha) =
          let
            val name = Path.file stem
            val parent_spec = Path.concat (staging, name ^ ".spec")
          in
            case HolbuildRemoteCache.required (fn () =>
                   HolbuildRemoteCache.fetch_unlisted_blob remote {hash = parent_sha, dst = parent_spec}) of
                HolbuildCacheBackend.Hit => ()
              | _ => abandon ("the cache has no spec " ^ parent_sha ^ " for " ^ name);
            (dep, parse_action_spec (read_text parent_spec))
          end
        val late = map fetch_spec late
        (* The late parents each late parent depends on.  Dependencies are
           transitive, so an ancestor has fewer: ordered by their count, each
           comes after its ancestors, in the claim's order otherwise. *)
        fun late_ancestors ((_, parent) : {target : string, stem : string, key : string} * action_spec) =
          List.filter (fn ({key, ...}, _) => List.exists (fn dep => #key dep = key) (#deps parent)) late
        val late =
          List.concat
            (List.tabulate (length late, fn n => List.filter (fn parent => length (late_ancestors parent) = n) late))
        fun marker name = Path.concat (dir, name)
        val launch =
          prepare_ahead_child tc root (#loads spec)
            {stage = stage, dir = dir,
             share = not pipelined andalso share_heaps andalso saves_progress (spec_policy spec) andalso
                     env_bool "HOLBUILD_SHARE_COMMON_DATA" true}
        val outcome : exn option option ref = ref NONE
        val started = Time.now ()
        val admission_before = !HolbuildMachineMemory.admission_ms
        val _ = prefetch_modules remote root tc {deps = #deps spec, loads = #loads spec}

        val _ =
          Thread.fork
            (fn () =>
                launch outcome (fn () =>
                  {load_context = source_load_context (not pipelined andalso #checkpoint_target spec) "cold",
                   base_context = toolchain_base_context tc,
                   log = current_build_log (current_log_dir root package (#logical spec))}),
             [])
        fun child_done () = ahead_child_done outcome
        fun stop_child () = if child_done () then () else (HolbuildToolchain.cleanup_active_children (); await_ahead_child outcome)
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
            fun entered name = if file_exists (marker name) then SOME (FS.modTime (marker name)) else NONE
            fun ms (a, b) = LargeInt.max (0, Time.toMilliseconds (Time.- (a, b)))
            fun waited (name, ended) = case entered name of SOME t => ms (ended, t) | NONE => 0
            val parents =
              map (fn (dep, _) =>
                     let val name = Path.file (#stem dep)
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
        val deadline = Time.+ (started, !ahead_wait_limit)
        fun stopped what = (record_timings (); abandon (stopped_ahead_child marker outcome what))
        fun wait_until ready interval =
          wait_for_ahead
            {ready = ready, outcome = outcome, check = check_cancelled,
             stopped = fn () => stopped "before its parents arrived",
             pause = fn () =>
               if Time.>= (Time.now (), deadline) then abandon "a late parent did not arrive in time"
               else OS.Process.sleep interval}
        val resolver = spec_resolver (theory_spec_deps spec)
        fun resolve name = Option.map (fn (s, order) => (in_root root s, order)) (resolver name)
        fun lib_load load = if CharVector.exists (fn c => c = #"/") load then in_root root load else load
        fun stand_in base parents_memo ({stem, ...} : {target : string, stem : string, key : string}, parent : action_spec) =
          let
            val name = Path.file stem
            val parent_source = Path.concat (staging, name ^ ".source")
            (* Missing only for loading ahead: a plain run never fetches it. *)
            val _ =
              fetch_spec_blob remote {hash = #sha256 (#source parent), dst = parent_source}
              handle ActionFailed (InputMissing _, msg) => abandon ("cannot fetch the source of " ^ name ^ ": " ^ msg)
            val predicted =
              predicted_theory_loads
                {root = root, cwd = FS.fullPath stage, holdir = FS.fullPath (#holdir tc), base = base,
                 resolve = resolve, parents_memo = parents_memo,
                 parent = {logical = #logical parent, loads = #loads parent,
                           lib_manifests = map (fn {stem, suffix, loads, ...} =>
                                                  (in_root root stem ^ suffix, map lib_load loads))
                                               (#libs parent)},
                 source_text = read_text parent_source}
          in
            write_stand_in {dir = dir, name = name, stem = in_root root stem, predicted = predicted}
          end
          handle e as ActionFailed _ => raise e
               | e as HolbuildRemoteCache.Unavailable _ => raise e
               | e => abandon ("cannot predict the load manifest of " ^ Path.file stem ^ ": " ^ General.exnMessage e)
        val outlined = ref ([] : string list)
        val ignored = ref ([] : string list)
        fun is_outlined key = List.exists (fn k => k = key) (!outlined)
        fun replace ({stem, key, ...}, _) suffix =
          let
            val staged = in_root (if is_outlined key then outline_staging else staging) stem ^ suffix
            val base = in_root root stem ^ suffix
          in copy_binary staged base; copy_binary staged (hfs_remapped_path base) end
        fun await_preload () =
          if file_exists (marker "finishing") orelse child_done () then ()
          else (check_cancelled (); ahead_pause (); await_preload ())
        val arrived = ref ([] : string list)
        (* Restores the entry KEY of a late parent, its own or its outline's,
           in DIR: true if it records the parents the root has. *)
        fun restore_late dir ({target, stem, ...} : {target : string, stem : string, key : string}) key =
          let
            val staged = in_root dir stem
            val _ =
              (ensure_parent staged;
               HolbuildRemoteCache.required (fn () =>
                 restore_spec_theory_in remote {files = dir, named = root} resolver
                   {key = key, subject = target, stem = stem, extra_outputs = NONE, requested_timeout = NONE}))
              handle e as HolbuildRemoteCache.Unavailable _ => raise e
                   | e as ActionFailed (DiskFailure, _) => raise e
                   | e as ActionFailed (InternalFailure, _) => raise e
                   | e => raise action_failed (InputMissing ["theory " ^ key])
                                  ("dependency " ^ target ^ " (" ^ key ^ ") is not restorable from the cache: " ^
                                   General.exnMessage e)
            val recorded = parse_dat_parent_hashes (read_dat_header (staged ^ ".dat"))
          in
            List.all
              (fn dep =>
                 case Binarymap.peek (recorded, theory_name_from_logical (#2 (target_name (#target dep)))) of
                     NONE => true
                   | SOME hash => known_hash (in_root root (#stem dep) ^ ".dat") = SOME hash)
              (#deps spec)
          end
        (* Puts the entry of STEM restored in DIR in the action root,
           recording its files' hashes. *)
        fun place dir stem =
          let
            val staged = in_root dir stem
            val base = in_root root stem
            fun copy suffix =
              if not (file_exists (staged ^ suffix)) then () else
              (copy_binary (staged ^ suffix) (base ^ suffix);
               if file_exists (hfs_remapped_path (staged ^ suffix)) then
                 (ensure_parent (hfs_remapped_path (base ^ suffix));
                  copy_binary (hfs_remapped_path (staged ^ suffix)) (hfs_remapped_path (base ^ suffix)))
               else ())
          in
            record (base ^ ".dat") (hol_dat_hash (staged ^ ".dat"));
            List.app (fn suffix => record (base ^ suffix) (HolbuildHash.file_sha256 (staged ^ suffix)))
              [".sig", ".sml", ".ui", ".uo"];
            List.app copy [".dat", ".sig", ".sml", ".tr.gz"]
          end
        fun arrive_from dir ({stem, key, ...} : {target : string, stem : string, key : string}) =
          let val name = Path.file stem
          in
            place dir stem;
            deliver_ahead_parent marker (in_root dir stem) name;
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
          let val outline = outline_action_key key
          in
            (* A copy the host kept may be of an earlier outline. *)
            HolbuildCache.remove_action cache outline;
            if restore_late outline_staging dep outline then (arrive_from outline_staging dep; outlined := key :: !outlined)
            else ignored := key :: !ignored
          end
          handle ActionFailed (InputMissing _, _) => ignored := key :: !ignored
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
                               cached (outline_action_key (#key dep))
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
                       else (OS.Process.sleep ahead_poll_interval; await ()))
                    fun timed_await () =
                      let
                        val t0 = Time.now ()
                        fun record () = finals_waited := !finals_waited + Time.toMilliseconds (Time.- (Time.now (), t0))
                      in
                        (await () before record ()) handle e => (record (); raise e)
                      end
                    fun files dir =
                      let val staged = in_root dir stem
                      in
                        {sig_path = staged ^ ".sig", sml_path = staged ^ ".sml", data_path = staged ^ ".dat",
                         uo_lines = fn () => lines_of (read_text (staged ^ ".uo"))}
                      end
                  in
                    if not (is_outlined key) then ()
                    else
                      (timed_await ();
                       if restore_late staging dep key then ()
                       else abandon ("dependency " ^ target ^ " does not match its parents");
                       case export_mismatch (files staging) (files outline_staging) of
                           SOME why => abandon ("the outline of " ^ target ^ " failed the gate: " ^ why)
                         | NONE => place staging stem)
                  end)
               late
             handle e => (phases := ("finalswait", !finals_waited) :: !phases; raise e);
             phases := ("finalswait", !finals_waited) :: ("outlined", LargeInt.fromInt (length (!outlined))) :: !phases;
             spec_early_cutoff_with
               {dat_hash = hash_of, file_hashes = map hash_of,
                skip_loaded = {base_loaded = !base_loaded, follow = false, known_manifest = fn _ => NONE}}
               root spec)
        fun continue_ahead () =
          let
            val cutoff =
              (wait_until (fn () => file_exists (marker "base-loaded")) (Time.fromMilliseconds 50);
               publish_ahead_stand_ins marker stand_in late;
               wait_until poll ahead_poll_interval;
               (* The late parents' manifests in the root are stand-ins. *)
               spec_early_cutoff_with
                 {dat_hash = hash_of, file_hashes = map hash_of,
                  skip_loaded = {base_loaded = !base_loaded, follow = false, known_manifest = fn _ => NONE}}
                 root spec)
            val built_action =
              spec_theory_action root spec (cutoff_context spec cutoff)
            val _ = note_heap_key_inputs tc spec cutoff built_action
            (* What a plain build would take instead of running the script:
               the action's own entry, an earlier build's, a shared heap
               (whose checkpoints may resume inside the script), or a failed
               prefix a theory with no heap shared.  A plain run starts over
               from an empty root. *)
            val shared_key = shared_heap_key tc root built_action
            val probes_shared = share_heaps andalso checkpoint_enabled (spec_policy spec)
            val built =
              action_built remote spec orelse
              (* Only an earlier build's key: a record naming the action's
                 own key is what action_built judged. *)
              (case cutoff of
                   SOME {pair_key, ...} =>
                     Option.isSome (Option.mapPartial (earlier_build_key spec)
                                      (HolbuildRemoteCache.get_action remote pair_key))
                 | NONE => false)
            val heap_label = #package built_action ^ ":" ^ #logical built_action
            val heap_hit =
              not built andalso probes_shared andalso
              (Option.isSome (read_heap_entry remote shared_key)
               handle e as HolbuildRemoteCache.Unavailable _ =>
                 (shared_heap_line "lookup" heap_label shared_key "unavailable"; raise e))
            (* Probed only when no build was found to reuse.  The line is
               the heap's: a failed prefix published without one is a miss.
               On a hit the plain build that follows reports its own lookup. *)
            val _ =
              if probes_shared andalso not built then
                shared_heap_line "lookup" heap_label shared_key (if heap_hit then "hit" else "miss")
              else ()
            val hit =
              built orelse heap_hit orelse
              (probes_shared andalso not deps_heap_only andalso
               resumes_from_checkpoints (spec_policy spec) built_action andalso
               (* Only a restore that checks its key= line records its blobs. *)
               Option.isSome (HolbuildRemoteCache.revalidating (fn () =>
                                HolbuildRemoteCache.fetch_action remote
                                  (shared_standalone_key shared_key built_action))))
            (* The root's records still hold: the child wrote none of it,
               and the stems written here are the hydrate's scratch. *)
            fun restart () =
              (stop_child ();
               empty_writable true;
               List.app ensure_dir (checkpoint_root :: writable_dirs);
               run_plain spec tc false false)
            fun joined () =
              (record_timings ();
               (* holload leaves out the waits aheadwait reports. *)
               last_child_start := Option.map (fn start => start + !waited_ms) (!last_child_start);
               hol_children_ms := NONE)
            fun join () =
              (await_preload ();
               if file_exists (marker "finishing") then () else stopped "before the end of its preload";
               finish_ahead_child marker outcome late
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
            else if pipelined andalso null (!outlined) then or_plain (fn () => build_ahead true) restart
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
               ActionFailed (AheadAbandoned, _) => raise e
             | ActionFailed (_, msg) => if null (!outlined) then raise e else abandon ("built on an outline: " ^ msg)
             | _ => if null (!outlined) then raise e else abandon ("built on an outline: " ^ General.exnMessage e))
      end
    fun attempt () =
      let
        val result =
          ((run (), NONE)
           handle ActionFailed failure => ("failed", SOME failure)
                | HolbuildRemoteCache.Unavailable msg => ("failed", SOME (classify_failure UnavailableFailure msg))
                | e => ("failed", SOME (exception_failure e)))
      in
        if !cancelled then ("failed", SOME (UnavailableFailure, "interrupted")) else result
      end
    val (failure, t0, writer) =
      with_action_root_lock cache
        (fn () =>
            let
              val _ =
                let val {limit_bytes, reserve_bytes, min_free_bytes} = cache_cap
                in
                  phase "cap" (fn () =>
                    enforce_worker_cache_cap
                      {cache = cache, checkpoint_root = checkpoint_root, limit_bytes = limit_bytes,
                       reserve_bytes = reserve_bytes, min_free_bytes = min_free_bytes, refresh = false})
                end
              val (status, normal_failure) = attempt ()
              val reported = Option.isSome (!early_result)
              val failure = if reported then !early_result else normal_failure
              (* The plain build's child rewrote the log, so the reason its
                 pipelined attempt was given up goes after it. *)
              val _ =
                if reported orelse not (!HolbuildActionSandbox.child_completed) then () else
                (Option.app (fn msg => append_to_log (build_log ()) ("holbuild: pipeline: building plain: " ^ msg)) (!fallback);
                 Option.app (fn (_, msg) => append_to_log (build_log ()) ("holbuild: exec-action failed: " ^ msg)) failure)
              fun share () =
                let val t0 = Time.now ()
                in
                  (* Tests hold an upload before the result here. *)
                  test_pause "HOLBUILD_TEST_UPLOAD_PAUSE";
                  !deferred () handle e => warn ("deferred publishing failed: " ^ General.exnMessage e);
                  deferred := (fn () => ());
                  (* A run that failed after its HOL passed still holds its
                     tool cache; it goes after the checkpoints. *)
                  publish_tools_now ();
                  phases := ("share", Time.toMilliseconds (Time.-(Time.now (), t0))) :: !phases
                end
              val log = if reported then NONE else phase "log" upload_log
              (* A failed action's go after its log, whose upload they could
                 otherwise stop by tripping the breaker, but before its
                 result so the next build can resume from them. With
                 --answer-before-upload, a failed prefix or a fresh deps
                 heap that is ready to use on this host can go out after
                 the result. The coordinator can hold followers for the
                 host while publication is pending. An interrupted
                 action's go after its result: it has a few seconds to stop
                 in and is killed once they pass, so its log and result go
                 first. *)
              (* Tests hold a failed attempt here, before it stages or
                 uploads, while a later one fails. *)
              val _ = if not reported andalso Option.isSome failure andalso not (!cancelled)
                      then test_pause "HOLBUILD_TEST_SHARE_PAUSE" else ()
              val staged =
                if answer_before_upload andalso Option.isSome failure andalso not (!cancelled) then
                  let val t0 = Time.now ()
                  in
                    (!stage_failed attempt_id handle e => (warn ("could not stage shared checkpoints: " ^ General.exnMessage e); NONE))
                    before phases := ("share", Time.toMilliseconds (Time.-(Time.now (), t0))) :: !phases
                  end
                else NONE
              val _ = !release_prefix_save ()
              val pending = if reported then SOME PendingPrefix else staged
              val _ = if Option.isSome failure andalso not (!cancelled) andalso not (Option.isSome pending) then share () else ()
              (* A final failure's log is its only diagnostic and nothing
                 retries the action to recover it. *)
              val failure =
                if reported then failure else
                case (failure, log) of
                    (SOME (kind, msg), NONE) =>
                      if List.exists (fn final => kind = final)
                           [ProofFailure, TacticTimeoutFailure, ScriptFailure, TimeoutFailure] andalso
                         file_exists (build_log ()) then
                        SOME (if Option.isSome (!log_unavailable) then UnavailableFailure else PublishFailure,
                              "could not upload the build log of a " ^ failure_name kind ^ " failure: " ^ msg)
                      else failure
                  | (NONE, NONE) =>
                      if status = "built" andalso !log_required then
                        SOME (if Option.isSome (!log_unavailable) then UnavailableFailure else PublishFailure,
                              "could not upload the required build log")
                      else NONE
                  | _ => failure
              val status = if Option.isSome failure then "failed" else status
              (* A passing action's tool cache goes before its result, as a
                 failed one's does. *)
              val _ = if Option.isSome failure orelse !cancelled then () else publish_tools_now ()
              val _ =
                if Option.isSome (!early_result) then ()
                else (report_result {status = status, failure = failure, log = log, pending = pending,
                                     early = false, log_path = build_log (), child_start = !last_child_start,
                                     elapsed = Time.now (), extra_phases = [],
                                     admission = (!hol_children_admitted, !hol_children_admission_ms)}
                      handle e => (!drop_staged_heap (); drop_heap_snapshot () handle _ => (); raise e))
            in
              let
                val t0 = Time.now ()
                val _ = pending_checkpoint_published := false
                (* Tests hold a pending upload (HOLBUILD_TEST_PUBLISH_PAUSE)
                   to run followers, or kill the action, before it starts;
                   any other action's publish after its result, a passing
                   one's, with HOLBUILD_TEST_DEFERRED_PAUSE. *)
                val _ = test_pause (if Option.isSome pending then "HOLBUILD_TEST_PUBLISH_PAUSE" else "HOLBUILD_TEST_DEFERRED_PAUSE")
                val _ = !deferred () handle e => warn ("deferred publishing failed: " ^ General.exnMessage e)
                val _ = !drop_staged_heap ()
                (* The worker tells the coordinator how the upload ended. *)
                val _ =
                  case (pending, result_file) of
                      (SOME _, SOME path) =>
                        (let val tmp = path ^ ".published.tmp"
                         in
                           write_text tmp (if !pending_checkpoint_published then "ok\n" else "failed\n");
                           FS.rename {old = tmp, new = path ^ ".published"}
                         end
                         handle e => warn ("could not report the upload's end: " ^ General.exnMessage e))
                    | _ => ()
                (* After the checkpoints, as in share (): this is a passing
                   action whose log upload failed, or one with no tool cache
                   to publish. *)
                val _ = publish_tools_now ()
                (* An abandoned or unpublished run's snapshot goes too. *)
                val _ = drop_heap_snapshot () handle _ => ()
                val writer = if !cancelled then NONE else Option.mapPartial stage_writer (!write_modules)
              in
                empty_root ();
                (failure, t0, writer)
              end
            end)
    val _ = close_record_locks ()
    (* Past the action-root lock, the worker's next action can start in the
       root.  A worker draining after the result has a few seconds left for
       the publish, not for a cache scan or the writer.  The writer goes
       last: it only saves later actions loading time, and stops before the
       worker's kill. *)
    (* Why no writer ran: `cancelled`; `busy`: the previous action's work
       after its result held the lock; `unscheduled`: this action set up
       no writer (its outputs weren't validated, the HOL can't write
       modules, or its writer couldn't be staged). *)
    fun none why =
      {ms = LargeInt.fromInt 0, installed = 0, missing = 0, probed = 0, fetched = 0, published = 0,
       trace = " modules_writer=none:" ^ why}
    (* One exec-action of a worker at a time sweeps and writes modules after
       its result: the previous one may still be at it, until the worker
       stops it once it has this one's result. *)
    val post_result_path = Path.concat (cache, "post-result.lock")
    fun post_result_lock deadline =
      case HolbuildFileLock.try_acquire_path {path = post_result_path, obsolete_kind = NONE} of
          SOME lock => SOME lock
        | NONE =>
            if !cancelled then NONE
            else if Time.>= (Time.now (), deadline) then
              (warn "the previous action's work after its result still runs: skipping the cache sweep and the module writer";
               NONE)
            else (OS.Process.sleep (Time.fromMilliseconds 100); post_result_lock deadline)
    val post_result = if !cancelled then NONE else post_result_lock (Time.+ (t0, module_writer_budget))
    val {ms, installed, missing, probed, fetched, published, trace} =
      if not (Option.isSome post_result) then none (if !cancelled then "cancelled" else "busy") else
      let val {limit_bytes, reserve_bytes, min_free_bytes} = cache_cap
      in
        (* The checkpoint root is the next action's now: this sweep is
           given an empty one instead. *)
        enforce_worker_cache_cap
          {cache = cache, checkpoint_root = writer_checkpoints, limit_bytes = limit_bytes,
           reserve_bytes = reserve_bytes, min_free_bytes = min_free_bytes, refresh = true};
        case writer of
            SOME write =>
              if !cancelled then none "cancelled"
              else (HolbuildActionSandbox.enable (writer_root, writer_checkpoints);
                    write writer_root (Time.+ (t0, module_writer_budget)))
          | NONE => none (if !cancelled then "cancelled" else "unscheduled")
      end
    val _ = if Option.isSome writer then HolbuildRemoveTree.remove_untrusted writer_root else ()
    val _ = Option.app HolbuildFileLock.release post_result
    val _ =
      HolbuildStatus.message_stderr
        ("holbuild: exec-action after the result (ms): " ^
         LargeInt.toString (Time.toMilliseconds (Time.-(Time.now (), t0))) ^
         " modules_ms=" ^ LargeInt.toString ms ^
         " modules_installed=" ^ Int.toString installed ^ "/" ^ Int.toString missing ^
         " modules_probed=" ^ Int.toString probed ^ " modules_fetched=" ^ Int.toString fetched ^
         " modules_published=" ^ Int.toString published ^ trace ^ "\n")
  in
    case failure of
        NONE => 0
      | SOME (kind, _) => failure_exit_code kind
  end

fun buildheap_arg heap_kind node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => load_stem node
    | HolbuildSourceIndex.Sml => load_stem node
    | HolbuildSourceIndex.Sig =>
      (case heap_kind of
           HolbuildProject.ExecutableImage _ => #source_path (HolbuildBuildPlan.source_of node)
         | HolbuildProject.HeapImage =>
           raise Error ("heap objects cannot be signature targets: " ^
                        HolbuildBuildPlan.logical_name node))

fun buildheap_external_args plan =
  unique_strings
    (List.concat
      (map (direct_external_loads plan)
           (HolbuildBuildPlan.selected_nodes plan)))

fun buildheap_args heap_kind plan =
  buildheap_external_args plan @
  map (buildheap_arg heap_kind) (HolbuildBuildPlan.selected_nodes plan)

fun export_heap tc (project : HolbuildProject.t) plan output heap_kind =
  let
    val stage = Path.concat(Path.concat(project_artifact_root project, ".holbuild/stage"), "heap")
    val log = Path.concat(stage, "holbuild-heap.log")
    val base_args = HolbuildToolchain.hol_subcommand_argv tc "buildheap" @
                    ["--noconfig", "--holstate", HolbuildToolchain.base_state tc, "-F"]
    val exe_args =
      case heap_kind of
          HolbuildProject.HeapImage => []
        | HolbuildProject.ExecutableImage {main} => ["--exe=" ^ main]
    val argv = base_args @ exe_args @ ["-o", output] @ buildheap_args heap_kind plan
    val _ = ensure_dir stage
    val _ = ensure_parent output
    val status = HolbuildToolchain.run_in_dir_to_file (#root project) argv log
                 handle HolbuildToolchain.Error msg => raise Error msg
  in
    if HolbuildToolchain.success status then
      (if echo_child_logs () then HolbuildStatus.message_stdout (read_text log handle _ => "") else ();
       remove_tree stage;
       HolbuildStatus.count_project_work ())
    else
      raise Error (String.concatWith "\n"
        ["hol buildheap failed while exporting heap: " ^ output,
         child_log_detail log])
  end

end
end

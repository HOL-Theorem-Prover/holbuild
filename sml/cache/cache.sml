structure HolbuildCache : sig
  type gc_counts =
     {actions: int,
       analysis: int,
       blobs: int,
       checkouts: int,
       checkouts_busy: int,
       locks: int, modules: int, tmp: int, toolchains: int, toolchains_busy: int}
  type gc_lock
  exception Error of string
  val action_dir : string -> string -> string
  val action_inventory_time : string -> Time.time
  val action_live_blobs : string -> string Redblackset.set
  val action_locks_dir : string -> string
  val action_manifest : string -> string -> string
  val actions_dir : string -> string
  val blob_path : string -> string -> string
  val blobs_dir : string -> string
  val cache_root : unit -> string
  val check_manifest_fence :
     string ->
       HolbuildCacheBackend.manifest_fence option ->
         (string Binaryset.set -> bool) -> HolbuildCacheBackend.manifest_check
  val children : string -> string list
  val children_of : bool -> string -> string list
  val collect_root : string -> int -> gc_lock -> gc_counts
  val default_retention_days : int
  val ensure_layout : string -> unit
  val fetch_blob : string -> {dst: string, hash: string} -> HolbuildCacheBackend.fetch_result
  val gc_counts_removed : gc_counts -> bool
  val gc_counts_text : gc_counts -> string
  val gc_lock_path : string -> string
  val gc_root : string -> int -> unit
  val gc_toolchains_root : string -> int -> unit
  val get_action : string -> string -> string option
  val growth_since_gc : string -> Position.int
  val is_regular_entry : string -> bool
  val locks_dir : string -> string
  val manifest_bumps : unit -> (HolbuildCacheBackend.manifest_bump * int) list
  val manifest_path : string -> string
  val missing_file : exn -> bool
  val module_store_lease_path : string -> string
  val parse_days : string -> int
  val publish_blob : string -> {hash: string, src: string} -> HolbuildCacheBackend.publish_result
  val put_action :
     string ->
       HolbuildCacheBackend.action_publish_policy ->
         {key: string, text: string} -> HolbuildCacheBackend.publish_result
  val remove_action : string -> HolbuildCacheBackend.manifest_bump -> string -> unit
  val remove_unheld_action_lock : string -> string -> bool
  val restore_blob : string -> {dst: string, hash: string} -> HolbuildCacheBackend.fetch_result
  val settle_manifest_fence : string -> HolbuildCacheBackend.manifest_check
  val theory_modules_dir : string -> string
  val touch : string -> unit
  val touch_action : string -> string -> unit
  val try_evict_action_blobs : string -> (unit -> 'a) -> 'a option
  val try_retire_module_store : bool -> string -> string option
  val try_with_lock_value : string -> (gc_lock -> 'a) -> 'a option
  val try_with_module_store_mutation : string -> (unit -> 'a) -> 'a option
  val verified_blobs : string -> string list -> string list
  val verify_blob : string -> string -> bool
  val with_action_publish_lock : bool -> string -> string -> (unit -> 'a) -> (unit -> 'a) -> 'a
  val with_action_publish_lock_wait : string -> string -> (unit -> 'a) -> 'a
  val with_lock : string -> (unit -> 'a) -> 'a
  val with_manifest_mutation :
     string ->
       {cause: HolbuildCacheBackend.manifest_bump, entry: HolbuildCacheBackend.manifest_entry} ->
         (unit -> 'a) -> 'a
  val with_module_store_pin : string -> (unit -> 'a) -> (unit -> 'b) -> 'b
  val with_module_store_writer : string -> {busy: unit -> 'a, held: HolbuildFileLock.t -> 'a} -> 'a
  val write_action : string -> {key: string, text: string} -> unit
  val write_action_repair :
     string -> (string -> string option) -> {key: string, text: string} -> unit
end =
struct

open HolbuildFSCacheBackend

structure Path = OS.Path
structure File = HolbuildFileUtil
structure FS = OS.FileSys

exception Error of string

val default_retention_days = 7

fun cache_root () =
  HolbuildFSCacheBackend.default ()
  handle HolbuildFSCacheBackend.Error msg => raise Error msg

fun remove_unheld_action_lock root key =
  HolbuildFSCacheBackend.remove_unheld_action_lock (action_lock root key)

fun theory_modules_dir root = Path.concat(root, "theory-modules")
fun module_store_lease_path store = Path.concat (store, "pin.lock")

fun with_module_store_pin store stop f =
  (stop ();
   case HolbuildFileLock.try_acquire_shared_removable {path = module_store_lease_path store} of
       SOME lock =>
         ((f () before HolbuildFileLock.release lock)
          handle e => (HolbuildFileLock.release lock; raise e))
     | NONE => (OS.Process.sleep (Time.fromMilliseconds 50); with_module_store_pin store stop f))

fun try_with_module_store_mutation store f =
  case HolbuildFileLock.try_acquire_removable {path = module_store_lease_path store} of
      NONE => NONE
    | SOME lock =>
        (SOME (f () before HolbuildFileLock.release lock))
        handle e => (HolbuildFileLock.release lock; raise e)

local
  val claims = HolbuildSyncSet.create ()
  val claim = HolbuildSyncSet.try_add claims
  val unclaim = HolbuildSyncSet.remove claims
in
  (* fcntl locks are per process. Claim the path before opening it, since
     even closing a probe descriptor would drop the writer's lock. *)
  fun with_module_store_writer store {busy, held} =
    let
      val path = Path.concat (store, "writer.lock")
      val key = Path.mkCanonical (Path.mkAbsolute {path = path, relativeTo = FS.getDir ()})
    in
      if not (claim key) then busy ()
      else
        case (HolbuildFileLock.try_acquire_path {path = path, obsolete_kind = NONE}
              handle e => (unclaim key; raise e)) of
            NONE => (unclaim key; busy ())
          | SOME lock =>
              let fun release () = (HolbuildFileLock.release lock; unclaim key)
              in (held lock handle e => (release (); raise e)) before release () end
    end
end

fun try_retire_module_store strict store =
  let
    fun retire () =
      with_module_store_writer store
        {busy = fn () => NONE,
         held = fn _ =>
           let val retired = store ^ ".evicted-" ^ HolbuildTempPath.suffix ()
           in FS.rename {old = store, new = retired}; SOME retired end}
  in Option.join (try_with_module_store_mutation store retire) end
  handle e as HolbuildFileLock.Error _ => if strict then raise e else NONE

fun analysis_dir root = Path.concat(root, "analysis")
fun children_of strict dir =
  if not (File.entry_exists strict dir) then []
  else map (fn name => Path.concat (dir, name)) (File.directory_names dir)

val children = children_of false

fun is_link path = FS.isLink path handle OS.SysErr _ => false

fun remove_error path msg = Error ("failed to remove cache path: " ^ path ^ ": " ^ msg)

fun trim_newline s =
  if size s > 0 andalso String.sub(s, size s - 1) = #"\n" then
    String.substring(s, 0, size s - 1)
  else s

(* One `rm -rf` for all of dirs, which descends through directories it has
   opened, so a subdirectory swapped for a symlink while it runs cannot
   redirect it outside the cache; its messages name the paths that failed. *)
fun remove_dir_trees dirs =
  let
    val proc = Unix.execute ("/bin/sh", ["-c", "exec rm -rf -- \"$@\" 2>&1", "sh"] @ dirs)
    val output = TextIO.inputAll (Unix.textInstreamOf proc)
  in
    if OS.Process.isSuccess (Unix.reap proc) then ()
    else raise Error ("failed to remove cache path: " ^ trim_newline output)
  end

fun check_safe path =
  if path = "" orelse path = "." orelse path = "/" then
    raise Error ("refusing to remove unsafe cache path: " ^ path)
  else ()

fun is_dir_entry path = not (is_link path) andalso File.is_dir path

(* Regular files and symlinks, which include every blob, are unlinked
   in-process, since spawning a process per entry dominated GC time on large
   caches. An entry that has already disappeared counts as removed. *)
fun remove_file path =
  FS.remove path
  handle e as OS.SysErr (msg, _) => if File.missing_entry e then () else raise remove_error path msg

fun remove_tree path =
  (check_safe path;
   if is_dir_entry path then remove_dir_trees [path] else remove_file path)

(* Directories GC found stale wait here and go to one `rm -rf` per batch, since
   a process per action directory took tens of minutes on a large cache. A GC
   stage empties the queue before it returns. *)
val max_batch = 1000
val pending : string list ref = ref []
val pending_count = ref 0

fun flush_pending () =
  case !pending of
      [] => ()
    | dirs => (pending := []; pending_count := 0; remove_dir_trees (rev dirs))

fun defer_tree path =
  (check_safe path;
   if is_dir_entry path then
     (pending := path :: !pending;
      pending_count := !pending_count + 1;
      if !pending_count >= max_batch then flush_pending () else ())
   else remove_file path)

(* Progress for long GC stages goes to stderr, leaving stdout to the summary,
   and is off under --quiet. A stage reports only after running for one
   interval, then once per interval: every second on a terminal, every ten
   seconds otherwise. An ANSI terminal gets one line redrawn in place, anything
   else a line per report. *)
datatype progress =
  Progress of {stage : string, total : int, in_place : bool, interval : Time.time,
               started : Time.time, next : Time.time ref, scanned : int ref,
               removed : int ref, shown : bool ref}

fun progress_interval terminal =
  case Option.mapPartial Real.fromString (OS.Process.getEnv "HOLBUILD_TEST_GC_PROGRESS_INTERVAL") of
      SOME seconds => Time.fromReal seconds
    | NONE => Time.fromReal (if terminal then 1.0 else 10.0)

fun start_progress steps_print stage total =
  let
    val terminal = terminal_primitives.strmIsTTY TextIO.stdErr
    val interval = progress_interval terminal
    val now = Time.now ()
  in
    Progress {stage = stage, total = total,
              in_place = terminal andalso terminal_primitives.TERM_isANSI () andalso not steps_print,
              interval = interval, started = now,
              next = ref (Time.+(now, interval)), scanned = ref 0, removed = ref 0,
              shown = ref false}
  end

fun show_progress (Progress {stage, total, in_place, started, scanned, removed, shown, ...}) final =
  let
    val elapsed = Real.fmt (StringCvt.FIX (SOME 1)) (Time.toReal (Time.-(Time.now (), started)))
    val text = "cache gc: " ^ stage ^ ": " ^ Int.toString (!scanned) ^ "/" ^ Int.toString total ^
               " scanned, " ^ Int.toString (!removed) ^ " removed, " ^ elapsed ^ "s"
  in
    shown := true;
    HolbuildBoundedOutput.text (TextIO.stdErr,
                   if in_place then "\r" ^ text ^ HolbuildStatus.clear_to_eol ^ (if final then "\n" else "")
                   else text ^ "\n");
    TextIO.flushOut TextIO.stdErr
  end

fun tick (progress as Progress {next, interval, scanned, removed, ...}) was_removed =
  let val now = Time.now ()
  in
    scanned := !scanned + 1;
    if was_removed then removed := !removed + 1 else ();
    if Time.>=(now, !next) then (next := Time.+(now, interval); show_progress progress false) else ()
  end

fun finish_progress (progress as Progress {shown, ...}) =
  if !shown then show_progress progress true else ()

(* Folds step over paths as one reported GC stage; step returns the new
   accumulator and whether it removed the entry. When steps_print, steps may
   write to stderr themselves, so each report gets a line of its own rather
   than one redrawn in place that their output would be appended to. *)
fun run_gc_stage steps_print stage paths step init =
  let
    fun finished acc = (flush_pending (); acc)
    fun abandon e = (pending := []; pending_count := 0; raise e)
  in
    if HolbuildStatus.quiet_mode () orelse HolbuildStatus.json_mode () then
      finished (List.foldl (fn (path, acc) => #1 (step (path, acc))) init paths)
      handle e => abandon e
    else
      let
        val progress = start_progress steps_print stage (length paths)
        fun one (path, acc) =
          let val (acc, was_removed) = step (path, acc)
          in tick progress was_removed; acc end
      in
        (finished (List.foldl one init paths) before finish_progress progress)
        handle e => (finish_progress progress; abandon e)
      end
  end

fun gc_stage stage = run_gc_stage false stage

(* Toolchain removal runs `rm -rf` with inherited stderr, and taking an
   entry's lock may warn about an obsolete directory lock. *)
fun gc_toolchain_stage stage = run_gc_stage true stage

fun stale cutoff path =
  Time.<(FS.modTime path, cutoff) handle OS.SysErr _ => false

fun retention_cutoff days =
  if days < 0 then raise Error "retention days must be non-negative"
  else Time.-(Time.now(), Time.fromSeconds (IntInf.fromInt (days * 86400)))

fun empty_blob_set () = Redblackset.empty String.compare

fun add_blob (blob, blobs) = Redblackset.add(blobs, blob)

fun manifest_path action_dir = Path.concat(action_dir, "manifest")

fun missing_file (IO.Io {cause = OS.SysErr (_, SOME err), ...}) =
      err = Posix.Error.noent orelse err = Posix.Error.notdir
  | missing_file _ = false

(* Folds over the blobs a manifest names; a missing manifest, or an action entry
   that is not a directory, leaves the set unchanged. Any other read failure stops GC, which
   would otherwise delete the blobs it names. *)
fun fold_manifest_blobs update (action_dir, blobs) =
  case SOME (TextIO.openIn (manifest_path action_dir))
       handle e => if missing_file e then NONE else raise e of
      NONE => blobs
    | SOME input =>
        let
          fun loop blobs =
            case TextIO.inputLine input of
                NONE => blobs
              | SOME line =>
                  loop (case HolbuildFSCacheBackend.blob_ref line of
                            NONE => blobs
                          | SOME blob => update (blob, blobs))
        in
          loop blobs before TextIO.closeIn input
          handle e => (TextIO.closeIn input; raise e)
        end

fun add_manifest_blobs entry = fold_manifest_blobs add_blob entry

fun action_live_blobs action_dir = add_manifest_blobs (action_dir, empty_blob_set ())

(* An action's age is its manifest's, or its directory's when it has none. *)
fun action_modified action_dir =
  SOME (FS.modTime (manifest_path action_dir))
  handle OS.SysErr _ => (SOME (FS.modTime action_dir) handle OS.SysErr _ => NONE)

fun entry_exists path =
  ((ignore (Posix.FileSys.lstat path); true)
   handle e => if File.missing_entry e then false else raise e)

fun collect_live_actions cutoff root candidates =
  let
    fun keep_blob (blob, candidates) =
      if Redblackset.member (candidates, blob) then
        (* Heal old blobs kept alive by clients that only touched manifests. *)
        (touch (blob_path root blob); Redblackset.delete (candidates, blob))
      else candidates
    (* The key's path is vacated under the manifest lock, so the batched
       removal can't take a manifest written there afterwards. *)
    val _ = ensure_layout root
    fun vacate action_dir =
      let val tombstone = Path.concat(tmp_dir root, Path.file action_dir ^ "." ^ HolbuildTempPath.suffix ())
      in
        (with_manifest_mutation root {cause = HolbuildCacheBackend.Stale, entry = HolbuildCacheBackend.Key (Path.file action_dir)}
           (fn () => FS.rename {old = action_dir, new = tombstone});
         defer_tree tombstone)
        handle e => if File.missing_entry e andalso not (entry_exists action_dir) then () else raise e
      end
    fun one (action_dir, (candidates, removed)) =
      case action_modified action_dir of
          SOME time =>
            if Time.< (time, cutoff) then
              (vacate action_dir; ((candidates, removed + 1), true))
            else
              ((if Redblackset.isEmpty candidates then candidates
                else fold_manifest_blobs keep_blob (action_dir, candidates), removed), false)
        | NONE => ((candidates, removed), false)
  in
    gc_stage "actions" (children (actions_dir root)) one (candidates, 0)
  end

fun remove_stale_children stage cutoff dir =
  gc_stage stage (children dir)
    (fn (path, removed) =>
        if stale cutoff path then (defer_tree path; (removed + 1, true)) else (removed, false))
    0

fun remove_stale_module_stores root cutoff =
  let
    fun vacate path =
      (case try_retire_module_store false path of
           SOME retired => (defer_tree retired; true)
         | NONE => false)
      handle e => if File.missing_entry e andalso not (entry_exists path) then true else raise e
    fun remove path =
      if is_dir_entry path then vacate path
      else (remove_file path; true)
  in
    gc_stage "theory modules" (children (theory_modules_dir root))
      (fn (path, count) =>
        if stale cutoff path andalso remove path then (count + 1, true) else (count, false))
      0
  end

fun is_regular_entry path =
  Posix.FileSys.ST.isReg (Posix.FileSys.lstat path) handle OS.SysErr _ => false

(* Legacy action locks were flat in locks/. Since 0.14.87 they are dead, so
   regular files can be removed under their own fcntl lock. A nonempty gc.lock
   records that a conventional locks/ directory was drained. *)
fun remove_obsolete_action_lock_dirs cutoff dir gc_lock_path mark_drained clear_marker =
  let
    fun conventional_links () =
      (Posix.FileSys.ST.nlink (Posix.FileSys.stat dir) = 2 handle OS.SysErr _ => false)
    val drained = (FS.fileSize gc_lock_path > 0 handle OS.SysErr _ => false)
  in
    if conventional_links () andalso drained then 0
    else
      let
        (* Invalidate an old marker before gc_stage can flush a directory
           removal. If the process stops between that flush and the next
           marker write, a surviving flat lock must still be scanned later. *)
        val _ = if drained then clear_marker () else ()
        val paths = List.filter (fn path => File.has_prefix "action-" (Path.file path)) (children dir)
        fun step (path, (removed, survived)) =
          if is_regular_entry path then
            if HolbuildFileLock.remove_unheld {path = path} then
              ((removed + 1, survived), true)
            else
              ((removed, survived orelse entry_exists path), false)
          else if File.is_dir path andalso stale cutoff path then
            (defer_tree path; ((removed + 1, survived), true))
          else
            ((removed, survived orelse entry_exists path), false)
        val (removed, survived) = gc_stage "locks" paths step (0, false)
        val _ = if not survived andalso conventional_links () then mark_drained () else ()
      in
        removed
      end
  end

(* Never follows a symlinked shard or lock out of the cache. *)
fun remove_stale_action_locks cutoff dir =
  gc_stage "action locks" (List.concat (map children (List.filter is_dir_entry (children dir))))
    (fn (path, removed) =>
        if is_regular_entry path andalso stale cutoff path andalso
           HolbuildFSCacheBackend.remove_unheld_action_lock path then
          (removed + 1, true)
        else (removed, false))
    0

fun blob_name path = Path.file path

fun stale_blob_candidates cutoff paths =
  gc_stage "blob candidates" paths
    (fn (path, candidates) =>
        ((if stale cutoff path then add_blob (blob_name path, candidates) else candidates), false))
    (empty_blob_set ())

fun sweep_blobs cutoff candidates paths =
  gc_stage "blobs" paths
    (fn (path, removed) =>
        (* Preserve #541's pre-unlink mtime recheck when a concurrent publisher
           refreshed a candidate. This is not an atomic stat-and-unlink. *)
        if Redblackset.member (candidates, blob_name path) andalso stale cutoff path then
          (remove_tree path; (removed + 1, true))
        else (removed, false))
    0

fun gc_toolchains cutoff =
  (gc_toolchain_stage "toolchain-trash" (HolbuildHolSharedCache.toolchain_trash false)
     (fn (path, ()) => (HolbuildHolSharedCache.remove_unlocked_tree false path; ((), true)))
     ();
   gc_toolchain_stage "toolchains" (HolbuildHolSharedCache.toolchain_keys false)
     (fn (k, {removed, busy}) =>
         case HolbuildHolSharedCache.gc_entry false (SOME cutoff) k of
             HolbuildHolSharedCache.GcRemoved => ({removed = removed + 1, busy = busy}, true)
           | HolbuildHolSharedCache.GcBusy => ({removed = removed, busy = busy + 1}, false)
           | HolbuildHolSharedCache.GcKept => ({removed = removed, busy = busy}, false))
     {removed = 0, busy = 0})
  handle HolbuildHolSharedCache.Error msg => raise Error msg

(* Shared dependency checkouts, collected like toolchains: unused for the
   retention period and leased by no running holbuild process. *)
fun gc_checkouts cutoff =
  (gc_stage "checkout-trash" (HolbuildGitCache.checkout_trash ())
     (fn (path, ()) => (HolbuildGitCache.remove_tree path; ((), true)))
     ();
   gc_stage "checkouts" (HolbuildGitCache.checkout_keys ())
     (fn (k, {removed, busy}) =>
         case HolbuildGitCache.gc_checkout cutoff k of
             HolbuildGitCache.GcRemoved => ({removed = removed + 1, busy = busy}, true)
           | HolbuildGitCache.GcBusy => ({removed = removed, busy = busy + 1}, false)
           | HolbuildGitCache.GcKept => ({removed = removed, busy = busy}, false))
     {removed = 0, busy = 0})
  handle HolbuildGitCache.Error msg => raise Error msg

fun gc_lock_path root = Path.concat(locks_dir root, "gc.lock")
fun gc_lock_owner_path lock = lock ^ ".owner"

datatype gc_lock = GcLock of HolbuildFileLock.t

val flat_action_locks_drained = "holbuild-flat-action-locks-drained-v1\n"

fun mark_flat_action_locks_drained (GcLock lock) =
  HolbuildFileLock.write_held lock flat_action_locks_drained

fun clear_flat_action_locks_drained (GcLock lock) =
  HolbuildFileLock.truncate_held lock

fun gc_lock_owner () =
  HolbuildKVCodec.render
    ["holbuild-cache-gc-lock-v1",
     "command=cache gc",
     "pid=" ^ HolbuildFileLock.current_pid_text (),
     "pid_ns=" ^ HolbuildFileLock.current_pid_namespace (),
     "starttime=" ^ HolbuildFileLock.proc_starttime "self",
     "boot_id=" ^ HolbuildFileLock.current_boot_id (),
     "cwd=" ^ FS.getDir (),
     "host=" ^ HolbuildFileLock.current_host (),
     "started=" ^ Time.toString (Time.now ())]

fun current_gc_lock_owner lock =
  SOME (File.read_text (gc_lock_owner_path lock)) handle _ => NONE

fun unavailable_gc_lock_owner () =
  HolbuildKVCodec.render
    ["holbuild-cache-gc-lock-v1",
     "command=cache gc",
     "pid=unknown",
     "cwd=unknown"]

fun cache_gc_lock_error lock owner =
  Error ("cache gc already running\n" ^
         "lock: " ^ lock ^ "\n" ^
         "owner: " ^ HolbuildFileLock.owner_summary owner)

fun try_acquire_lock root =
  let val lock_path = gc_lock_path root
  in
    case HolbuildFileLock.try_acquire_path {path = lock_path, obsolete_kind = SOME "cache gc"} of
        SOME lock =>
          (* The owner note only names the holder in errors; a locks/ directory
             that refuses new names must not stop GC. *)
          ((File.write_text (gc_lock_owner_path lock_path) (gc_lock_owner ())
            handle IO.Io _ => () | OS.SysErr _ => ());
           SOME (GcLock lock))
      | NONE => NONE
  end
  handle HolbuildFileLock.Error msg => raise Error ("could not acquire cache gc lock: " ^ msg)

fun acquire_lock root =
  case try_acquire_lock root of
      SOME lock => lock
    | NONE =>
        let
          val lock_path = gc_lock_path root
          val owner = Option.getOpt(current_gc_lock_owner lock_path, unavailable_gc_lock_owner ())
        in raise cache_gc_lock_error lock_path owner end

fun release_gc_lock (GcLock lock) =
  (File.remove_file (gc_lock_owner_path (HolbuildFileLock.path lock));
   HolbuildFileLock.release lock)

fun with_gc_lock lock f =
  (f () before release_gc_lock lock)
  handle e => (release_gc_lock lock; raise e)

fun with_gc_lock_value lock f =
  (f lock before release_gc_lock lock)
  handle e => (release_gc_lock lock; raise e)

fun with_lock root f = with_gc_lock (acquire_lock root) f

(* NONE, without running f, while another process holds the lock. *)
fun try_with_lock root f = Option.map (fn lock => with_gc_lock lock f) (try_acquire_lock root)

(* As try_with_lock, passing the held lock to a caller that must write through
   its descriptor without opening the lock path again. *)
fun try_with_lock_value root f =
  Option.map (fn lock => with_gc_lock_value lock f) (try_acquire_lock root)

type gc_counts =
  {tmp : int, locks : int, actions : int, blobs : int, modules : int, analysis : int,
   toolchains : int, toolchains_busy : int, checkouts : int, checkouts_busy : int}

(* One full collection; the caller holds the GC lock. Writes made while it runs
   count towards the next automatic GC. *)
fun collect_root root days gc_lock : gc_counts =
  let
    val cutoff = retention_cutoff days
    val _ = reset_growth root
    val tmp = remove_stale_children "tmp" cutoff (tmp_dir root)
    val modules = remove_stale_module_stores root cutoff
    val analysis = remove_stale_children "analysis" cutoff (analysis_dir root)
    val locks = remove_obsolete_action_lock_dirs cutoff (locks_dir root) (gc_lock_path root)
                  (fn () => mark_flat_action_locks_drained gc_lock)
                  (fn () => clear_flat_action_locks_drained gc_lock) +
                remove_stale_action_locks cutoff (action_locks_dir root)
    val blob_paths = children (blobs_dir root)
    val candidates = stale_blob_candidates cutoff blob_paths
    val (candidates, actions) = collect_live_actions cutoff root candidates
    val blobs = sweep_blobs cutoff candidates blob_paths
    val {removed = toolchains, busy = toolchains_busy} = gc_toolchains cutoff
    val {removed = checkouts, busy = checkouts_busy} = gc_checkouts cutoff
  in
    {tmp = tmp, locks = locks, actions = actions, blobs = blobs, modules = modules,
     analysis = analysis, toolchains = toolchains, toolchains_busy = toolchains_busy,
     checkouts = checkouts, checkouts_busy = checkouts_busy}
  end

fun gc_counts_removed ({tmp, locks, actions, blobs, modules, analysis, toolchains, checkouts, ...} : gc_counts) =
  tmp + locks + actions + blobs + modules + analysis + toolchains + checkouts > 0

fun gc_counts_text ({tmp, locks, actions, blobs, modules, analysis, toolchains, toolchains_busy,
                     checkouts, checkouts_busy} : gc_counts) =
  "removed tmp=" ^ Int.toString tmp ^
  " locks=" ^ Int.toString locks ^
  " actions=" ^ Int.toString actions ^
  " blobs=" ^ Int.toString blobs ^
  " modules=" ^ Int.toString modules ^
  " analysis=" ^ Int.toString analysis ^
  " toolchains=" ^ Int.toString toolchains ^
  " toolchains-busy=" ^ Int.toString toolchains_busy ^
  " checkouts=" ^ Int.toString checkouts ^
  " checkouts-busy=" ^ Int.toString checkouts_busy

fun gc_root root days =
  if not (File.path_exists root) then
    print ("cache not found: " ^ root ^ "\n")
  else
    with_gc_lock_value (acquire_lock root)
      (fn lock => print ("cache gc: " ^ gc_counts_text (collect_root root days lock) ^ "\n"))

(* Toolchain-only GC: gc_root's lock and toolchain stages, without the tmp,
   locks, actions, or blobs stages. *)
fun gc_toolchains_root root days =
  if not (File.path_exists root) then
    print ("cache not found: " ^ root ^ "\n")
  else
    with_lock root (fn () =>
      let val {removed, busy} = gc_toolchains (retention_cutoff days)
      in
        print ("cache gc: removed toolchains=" ^ Int.toString removed ^
               " toolchains-busy=" ^ Int.toString busy ^ "\n")
      end)

fun parse_days text =
  case Int.fromString text of
      SOME n => n
    | NONE => raise Error ("invalid retention days: " ^ text)

end

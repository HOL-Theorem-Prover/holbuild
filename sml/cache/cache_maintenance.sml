structure HolbuildCacheMaintenance =
struct
local
  structure Base = HolbuildBuildExecBase
  structure Checkpoints = HolbuildBuildExecCheckpointStorage
  structure File = HolbuildFileUtil
  structure Stat = HolbuildStatCache
  structure FileStat = Posix.FileSys.ST
  structure FS = OS.FileSys
  structure KV = HolbuildKVCodec
  structure Path = OS.Path

  fun evict_path remove path =
    let val bytes = Checkpoints.tree_bytes path
    in
      remove path;
      if File.path_exists path then NONE else SOME bytes
    end

  fun evict_paths remove =
    List.foldl (fn (path, freed) => freed + getOpt (evict_path remove path, 0)) 0
in
(* The worker cache cap covers everything a worker keeps between
   actions (its checkpoint tree, the toolchains with their analysers, and the
   local cache), swept before each action.  It extends the checkpoint budget
   sweep's family eviction to the whole cache root: a family goes whole, and a
   toolchain another process is using is pinned. *)
(* A family's eviction returns the bytes it freed, or NONE if it was kept. *)
type cache_family = {mtime : Time.time, evict : unit -> Position.int option}

fun checkpoint_cache_families families =
  List.map
    (fn ({base, mtime, bytes} : Checkpoints.checkpoint_family) =>
        {mtime = mtime,
         evict = fn () => (Checkpoints.remove_checkpoint_family_base_without_store_eviction base;
                           if Checkpoints.checkpoint_family_root_exists base then NONE else SOME bytes)})
    families

fun toolchain_cache_families strict =
  let
    (* Any cutoff after now makes every entry stale, so gc_entry removes it
       unless a process holds its usage lease. *)
    val cutoff = Time.+(Time.now (), Time.fromSeconds 86400)
    fun family k =
      {mtime = Option.getOpt (HolbuildHolSharedCache.last_use_time k, Time.zeroTime),
       evict = fn () =>
         let val bytes = Checkpoints.tree_bytes (HolbuildHolSharedCache.entry_dir_for_key k)
         in
           if HolbuildHolSharedCache.gc_entry cutoff k = HolbuildHolSharedCache.GcRemoved then SOME bytes
           else NONE
         end}
  in
    List.map family (HolbuildHolSharedCache.toolchain_keys strict)
  end

fun by_age families = Checkpoints.sort_by_mtime_ascending (fn ({mtime, ...} : cache_family) => mtime) families

(* A cone record's dependency bundle, marked on each write or hit so that
   eviction takes the entries a live cone depends on last. *)
fun cone_bundles_dir cache = Path.concat (HolbuildCache.action_locks_dir cache, "cone-deps")

fun note_cone_bundle cache bundle =
  let val path = Path.concat (cone_bundles_dir cache, bundle)
  in
    if File.path_exists path then HolbuildCache.touch path
    else (File.ensure_parent path; TextIO.closeOut (TextIO.openOut path))
  end
  handle e as IO.Io _ => Base.warn ("cone bundle not marked: " ^ General.exnMessage e)
       | e as OS.SysErr _ => Base.warn ("cone bundle not marked: " ^ General.exnMessage e)

(* The bundles marked within a day, and the action keys they name; older
   marks are removed. *)
fun bundle_theory_keys text =
  List.mapPartial
    (fn line => case String.tokens (fn c => c = #" ") line of ["dep", "theory", _, _, key] => SOME key | _ => NONE)
    (KV.lines text)

fun live_cone_bundles cache =
  let
    val cutoff = Time.-(Time.now (), Time.fromSeconds 86400)
    val (live, old) =
      List.partition (fn path => Time.>=(Checkpoints.modified_time path, cutoff))
                     (HolbuildCache.children (cone_bundles_dir cache) handle OS.SysErr _ => [])
    val bundles = map Path.file live
    fun keys bundle =
      bundle_theory_keys (Base.read_text (HolbuildCache.blob_path cache bundle))
      handle IO.Io _ => []
  in
    List.app File.remove_file old;
    {bundles = Redblackset.addList (Redblackset.empty String.compare, bundles),
     keys = List.foldl (fn (bundle, acc) => Redblackset.addList (acc, keys bundle))
                       (Redblackset.empty String.compare) bundles}
  end

(* Local cache entries, and a family of the blobs no entry names.  Evicting an
   entry removes the blobs no remaining entry names, whatever order the
   entries go in.  Entries come by age, those a live cone depends on last and
   then the live cones' bundles. *)
local
fun local_cache_families_at cache action_scan_start scanned_at =
  let
    val action_cutoff_ns = Time.toNanoseconds action_scan_start - 1000000000
    val blobs_dir = HolbuildCache.blobs_dir cache
    fun entry_stamp dir =
      case Stat.stat_ident (HolbuildCache.manifest_path dir) of
          SOME stamp => SOME (true, stamp)
        | NONE => Option.map (fn stamp => (false, stamp)) (Stat.stat_ident dir)
    val entries =
      List.mapPartial
        (fn dir => Option.map (fn stamp => (dir, stamp, HolbuildCache.action_live_blobs dir)) (entry_stamp dir))
        (HolbuildCache.children (HolbuildCache.actions_dir cache))
    fun count_blob (blob, users) =
      Redblackmap.insert (users, blob, 1 + Option.getOpt (Redblackmap.peek (users, blob), 0))
    val users = ref (List.foldl (fn ((_, _, blobs), users) => Redblackset.foldl count_blob users blobs)
                                (Redblackmap.mkDict String.compare) entries)
    (* Publication touches referenced blobs before writing the manifest. *)
    fun remove_blob path =
      if HolbuildCache.stale scanned_at path then HolbuildRemoveTree.remove path else ()
    fun evict_blobs [] = 0
      | evict_blobs paths =
          getOpt (HolbuildCache.try_evict_action_blobs cache (fn () => evict_paths remove_blob paths), 0)
    fun release blob =
      case Redblackmap.peek (!users, blob) of
          SOME 1 => (users := #1 (Redblackmap.remove (!users, blob)); [Path.concat(blobs_dir, blob)])
        | SOME n => (users := Redblackmap.insert (!users, blob, n - 1); [])
        | NONE => []
    fun entry_family (dir, stamp as (_, {mtime_ns, ...} : Stat.ident), blobs) =
      let
        val key = Path.file dir
        fun evict_locked () =
          if entry_stamp dir <> SOME stamp then NONE
          else
            Option.map
              (fn freed => freed + evict_blobs (List.concat (map release (Redblackset.listItems blobs))))
              (HolbuildCache.with_manifest_mutation cache HolbuildCacheBackend.Evict (fn () => evict_path HolbuildRemoveTree.remove dir))
        fun evict () =
          (* An in-place refresh in the same timestamp tick may keep its stamp. *)
          if mtime_ns >= action_cutoff_ns then NONE
          else
            case HolbuildCache.with_action_publish_lock cache key (SOME o evict_locked) (fn () => NONE) of
                NONE => NONE
              | SOME result => (ignore (HolbuildCache.remove_unheld_action_lock cache key); result)
      in
        (key, {mtime = Time.fromNanoseconds mtime_ns, evict = evict})
      end
    (* An unpublished blob may belong to a sibling's in-flight transfer.
       Prefer all other families until its five-minute grace has elapsed. *)
    fun orphan_family path =
      {mtime = Checkpoints.modified_time path,
       evict = fn () => getOpt (HolbuildCache.try_evict_action_blobs cache (fn () => evict_path remove_blob path), NONE)}
    val orphans =
      List.filter (fn path => not (Option.isSome (Redblackmap.peek (!users, Path.file path))))
                  (HolbuildCache.children blobs_dir)
    val cutoff = Time.-(Time.now (), Time.fromSeconds 300)
    val (young, old) = List.partition (fn path => Time.>=(Checkpoints.modified_time path, cutoff)) orphans
    val {bundles, keys} = live_cone_bundles cache
    val (live_entries, other_entries) =
      List.partition (fn (key, _) => Redblackset.member (keys, key)) (List.map entry_family entries)
    val (live_bundles, other_orphans) = List.partition (fn path => Redblackset.member (bundles, Path.file path)) old
  in
    {entries = by_age (map #2 other_entries) @ by_age (map #2 live_entries) @ by_age (map orphan_family live_bundles),
     old_orphans = by_age (map orphan_family other_orphans), young_orphans = by_age (map orphan_family young)}
  end
in
fun local_cache_families_for_cap strict cache action_scan_start =
  let
    fun unavailable e =
      if strict then raise e
      else (Base.warn ("could not inventory actions for eviction: " ^ General.exnMessage e); NONE)
    val cutoff =
      SOME (HolbuildCache.action_inventory_time cache)
      handle e as HolbuildFileLock.Error _ => unavailable e
           | e as OS.SysErr _ => unavailable e
  in
    case cutoff of
        SOME scanned_at => local_cache_families_at cache action_scan_start scanned_at
      | NONE => {entries = [], old_orphans = [], young_orphans = []}
  end

val local_cache_families = local_cache_families_for_cap false
end

fun retained_bytes paths =
  let
    val seen = ref (Redblackset.empty (fn ((a, b), (c, d)) =>
      case SysWord.compare (a, c) of EQUAL => SysWord.compare (b, d) | order => order))
    fun count stat =
      let val id = (Posix.FileSys.devToWord (FileStat.dev stat), Posix.FileSys.inoToWord (FileStat.ino stat))
      in
        if Redblackset.member (!seen, id) then 0
        else (seen := Redblackset.add (!seen, id); FileStat.size stat)
      end
  in
    List.foldl (fn (path, total) => total + Checkpoints.tree_bytes_with count path) 0 paths
  end

fun checked_store_bytes cache =
  let val store = Checkpoints.share_store cache
  in
    retained_bytes (Checkpoints.checked_index_store store ::
                    List.filter Checkpoints.is_probe_family (HolbuildCache.children store))
  end

fun store_cache_families cache =
  List.map (fn dir => {mtime = Checkpoints.modified_time dir, evict = fn () => Checkpoints.evict_store_family dir})
           (Checkpoints.evictable_store_families (Checkpoints.share_store cache))

(* The store's families no build used within DAYS, except one a running
   process leases or a heap a tree still links: removing that frees nothing.
   The caller holds the cache's GC lock. *)
fun collect_checkpoint_store cache days =
  let
    val cutoff = Checkpoints.retention_cutoff days
    fun removable dir = Time.<(Checkpoints.modified_time dir, cutoff) andalso Checkpoints.store_heap_links dir <= 1
  in
    if not (File.path_exists (Checkpoints.share_store cache)) then 0
    else
      List.foldl
        (fn (dir, n) =>
            if removable dir andalso Option.isSome (Checkpoints.try_evict_store_family_if (fn () => removable dir) dir)
            then n + 1 else n)
        0 (Checkpoints.evictable_store_families (Checkpoints.share_store cache))
  end

fun gc_checkpoint_store days =
  let val cache = HolbuildCache.cache_root ()
  in
    if File.path_exists (Checkpoints.share_store cache) then
      HolbuildCache.with_lock cache (fn () =>
        let val removed = collect_checkpoint_store cache days
        in
          (* stderr: gc's stdout is its one summary line. *)
          if removed = 0 then ()
          else HolbuildBoundedOutput.text (TextIO.stdErr, "checkpoint store gc: removed families=" ^
                                             Int.toString removed ^ "\n")
        end)
    else ()
  end

(* After a command that wrote to the cache: the collections `holbuild gc`
   runs on the cache and its checkpoint store, once THRESHOLD bytes were
   written since the last cache GC. Skipped while another process holds the
   GC lock; a failure only warns. Reports on stderr, only what it removed. *)
fun auto_cache_gc threshold =
  let val cache = HolbuildCache.cache_root ()
  in
    if not (File.path_exists cache) orelse HolbuildCache.growth_since_gc cache < threshold then ()
    else
      case HolbuildCache.try_with_lock_value cache (fn lock =>
             (HolbuildCache.collect_root cache HolbuildCache.default_retention_days lock,
              collect_checkpoint_store cache HolbuildCache.default_retention_days)) of
          SOME (counts, families) =>
            if HolbuildCache.gc_counts_removed counts orelse families > 0 then
              (if HolbuildStatus.quiet_mode () orelse HolbuildStatus.json_mode () then ()
               else HolbuildStatus.message_stderr
                      ("holbuild: automatic cache gc: " ^ HolbuildCache.gc_counts_text counts ^
                       " checkpoint-families=" ^ Int.toString families ^ "\n"))
            else ()
        | NONE => ()
  end
  handle HolbuildCache.Error msg => Base.warn ("automatic gc failed: " ^ msg)
       | e => Base.warn ("automatic gc failed: " ^ General.exnMessage e)

fun read_gc_state project =
  Option.getOpt (Int.fromString (Base.read_text (Checkpoints.gc_state_path project)), 0)
  handle IO.Io _ => 0

(* After a command that built in PROJECT: the collection `holbuild gc` runs on
   the project, once THRESHOLD theories were built, restored or exported there
   since its last GC. The count since the last GC is kept in
   .holbuild/gc.state. Skipped while another
   process holds the project lock, as auto_cache_gc is for the GC lock. *)
fun auto_project_gc project threshold =
  let
    val work = !HolbuildStatus.project_work
    val since_gc = read_gc_state project + work
    fun collect () =
      Checkpoints.collect_project project HolbuildCache.default_retention_days
        (HolbuildBuildExecLocalBuild.project_checkpoint_limit_gb project)
    fun removed_any ({stage, logs, action_specs, run_specs, checkpoints, eviction, ...} : Checkpoints.project_gc_counts) =
      stage + logs + action_specs + run_specs + checkpoints + #evicted eviction > 0
  in
    HolbuildStatus.project_work := 0;
    if since_gc < threshold then
      (if work > 0 then Base.write_text (Checkpoints.gc_state_path project) (Int.toString since_gc ^ "\n") else ())
    else
      case HolbuildProjectLock.try_with_lock project "automatic gc" collect of
          SOME counts =>
            if removed_any counts andalso
               not (HolbuildStatus.quiet_mode () orelse HolbuildStatus.json_mode ()) then
              HolbuildStatus.message_stderr ("holbuild: automatic project gc: " ^ Checkpoints.project_gc_text counts ^ "\n")
            else ()
        | NONE => Base.write_text (Checkpoints.gc_state_path project) (Int.toString since_gc ^ "\n")
  end
  handle HolbuildProjectLock.Error msg => Base.warn ("automatic gc failed: " ^ msg)
       | e => Base.warn ("automatic gc failed: " ^ General.exnMessage e)

(* Factory modules have no on-disk module parents.  Once loaded their code
   is resident, so concurrent eviction only makes a later load use source.
   A store whose writer is filling it is skipped; a file is no store. *)
fun module_cache_families cache =
  List.map
    (fn path =>
       {mtime = Checkpoints.modified_time path,
        evict = fn () =>
          let
            val remove = evict_path HolbuildRemoveTree.remove
            (* Moved aside under the lock, so that a writer arriving while
               it is removed starts a new store instead of filling this one. *)
            fun move_aside () =
              let val gone = path ^ ".evicted-" ^ HolbuildTempPath.suffix ()
              in
                if (FS.rename {old = path, new = gone}; true) handle OS.SysErr _ => false
                then remove gone else NONE
              end
          in
            if not (FS.isDir path handle OS.SysErr _ => false) then remove path
            else
              case HolbuildFileLock.try_acquire_path
                     {path = Path.concat (path, Base.module_store_writer_lock), obsolete_kind = NONE} of
                  NONE => NONE
                | SOME lock => (move_aside () before HolbuildFileLock.release lock)
                               handle e => (HolbuildFileLock.release lock; raise e)
          end})
    (HolbuildCache.children (HolbuildCache.theory_modules_dir cache))

(* A toolchain retired but not yet removed when its remover stopped. *)
fun toolchain_trash_family strict =
  {mtime = Time.zeroTime,
   evict = fn () =>
     SOME (evict_paths HolbuildHolSharedCache.remove_unlocked_tree (HolbuildHolSharedCache.toolchain_trash strict))}

fun measurement_failed strict path fallback e =
  if not strict orelse File.missing_entry e then fallback
  else raise Base.Error ("could not measure cache path " ^ path ^ ": " ^ General.exnMessage e)

(* A linked toolchain cache belongs to its target's owner, not this cap. *)
fun toolchains_owned_by_cache strict =
  let val dir = HolbuildHolSharedCache.toolchains_dir ()
  in
    not (Posix.FileSys.ST.isLink (Posix.FileSys.lstat dir))
    handle e as OS.SysErr _ => measurement_failed strict dir false e
  end

(* Follow other configured root aliases, but never links found inside a tree. *)
fun cache_root_bytes strict path =
  (if strict then ignore (Posix.FileSys.stat path) else ();
   Checkpoints.measure_tree strict Posix.FileSys.ST.size (FS.fullPath path))
  handle e as OS.SysErr _ => measurement_failed strict path 0 e

fun cache_root_id path =
  case Checkpoints.file_id path of
      NONE => "-"
    | SOME (dev, ino) =>
        SysWord.toString (Posix.FileSys.devToWord dev) ^ ":" ^
        SysWord.toString (Posix.FileSys.inoToWord ino)

fun worker_cache_roots strict cache =
  let
    fun tree name path = {name = name, id = fn () => cache_root_id path, measure = fn () => cache_root_bytes strict path}
    fun toolchain_id () =
      let val path = HolbuildHolSharedCache.toolchains_dir ()
      in
        if (Posix.FileSys.ST.isLink (Posix.FileSys.lstat path) handle OS.SysErr _ => false)
        then "excluded" else cache_root_id path
      end
    fun toolchain_bytes () =
      let
        val measure = Checkpoints.measure_tree strict Posix.FileSys.ST.size
        fun sum paths = List.foldl (fn (path, total) => total + measure path) (0 : Position.int) paths
      in
        if not (toolchains_owned_by_cache strict) then 0
        else sum (HolbuildHolSharedCache.toolchain_trash strict) +
             sum (map HolbuildHolSharedCache.entry_dir_for_key (HolbuildHolSharedCache.toolchain_keys strict))
      end
  in
    [tree "store" (Checkpoints.share_store cache), {name = "toolchain", id = toolchain_id, measure = toolchain_bytes},
     tree "actions" (HolbuildCache.actions_dir cache), tree "blobs" (HolbuildCache.blobs_dir cache),
     tree "modules" (HolbuildCache.theory_modules_dir cache)]
  end

(* Reuse a recent scan while the cache fits its limit. Background refresh
   starts at half the stamp's lifetime and skips a held lock. A stamp that
   handled the disk floor prevents repeat scans for space held outside the
   evictable cache. *)
fun enforce_worker_cache_cap strict {cache, checkpoint_root, limit_bytes, reserve_bytes, min_free_bytes, refresh} =
  let
    fun private_bytes () = cache_root_bytes strict checkpoint_root
    val roots = worker_cache_roots strict cache
    fun root_ids () = map (fn {id, ...} => id ()) roots
    fun sum sizes = List.foldl (op +) (0 : Position.int) sizes
    val target = limit_bytes - reserve_bytes
    (* Releases before the theory-modules root keep their four-root stamp in
       worker-cache-cap.state, so a host running both doesn't thrash either. *)
    val state_path = Path.concat(HolbuildCache.locks_dir cache, "worker-cache-cap-v3.state")
    val state_header = "holbuild-worker-cache-cap-v3"
    (* Bytes to evict to bring the disk back over the floor with an 8 GiB
       buffer, or 0 when it is over. *)
    fun floor_deficit () =
      if min_free_bytes <= 0 then 0
      else
        case HolbuildCacheTransfer.disk_free cache of
            NONE => if strict then raise Base.Error "could not determine free space for the cache sweep" else 0
          | SOME {bytes = free, inodes} =>
              if free >= min_free_bytes andalso (strict orelse (case inodes of SOME n => n >= 65536 | NONE => true)) then 0
              else
                let val buffer = Checkpoints.gb_to_bytes 8
                in LargeInt.max (buffer, min_free_bytes + buffer - free) end
    fun parse_sizes [] = SOME []
      | parse_sizes (id :: bytes :: rest) =
          (case (IntInf.fromString bytes, parse_sizes rest) of
               (SOME bytes, SOME entries) => if bytes >= 0 then SOME ((id, bytes) :: entries) else NONE
             | _ => NONE)
      | parse_sizes _ = NONE
    val stamp_life = 60000000000 : LargeInt.int
    fun stamp_age () =
      (case String.tokens Char.isSpace (Base.read_text state_path) of
           header :: measured :: _ =>
             if header <> state_header then NONE else
             Option.map (fn measured => Time.toNanoseconds (Time.now ()) - measured) (LargeInt.fromString measured)
         | _ => NONE)
      handle IO.Io _ => NONE
           | OS.SysErr _ => NONE
    fun recent_scan_fits private_bytes =
      reserve_bytes > 0 andalso
      (case String.tokens Char.isSpace (Base.read_text state_path) of
           header :: measured :: floor_state :: entries =>
             (case (header = state_header, LargeInt.fromString measured, parse_sizes entries) of
                  (true, SOME measured, SOME entries) =>
                    let val age = Time.toNanoseconds (Time.now ()) - measured
                    in
                      age >= 0 andalso age < stamp_life andalso length entries = length roots andalso
                      sum (ListPair.map
                             (* A private root can differ while its siblings
                                are shared. Keep their hits without stamp churn. *)
                             (fn (({id = identify, measure, ...}), (id, bytes)) =>
                                 if identify () = id then bytes else measure ())
                             (roots, entries)) + private_bytes () <= limit_bytes andalso
                      (floor_state = "floor-handled" orelse (floor_state = "floor-ok" andalso floor_deficit () = 0))
                    end
                | _ => false)
         | _ => false)
      handle IO.Io _ => false
           | OS.SysErr _ => false
    val steps : (string * LargeInt.int) list ref = ref []
    fun timed name f =
      let
        val start = Time.now ()
        val result = f ()
      in
        steps := !steps @ [(name, Time.toMilliseconds (Time.-(Time.now (), start)))];
        result
      end
    val evicted_any = ref false
    fun unmet_cap detail = if strict then raise Base.Error detail else Base.warn detail
    fun evict_family ({evict, ...} : cache_family) =
      (case evict () of
           NONE => NONE
         | freed => (evicted_any := true; freed))
      handle e => if strict then raise e
                  else (Base.warn ("worker cache eviction failed: " ^ General.exnMessage e); NONE)
    val evicted : (string * int * Position.int) list ref = ref []
    fun note kind freed =
      evicted :=
        (case List.partition (fn (k, _, _) => k = kind) (!evicted) of
             ([], rest) => (kind, 1, freed) :: rest
           | ((_, families, bytes) :: _, rest) => (kind, families + 1, bytes + freed) :: rest)
    fun kind name : cache_family list -> cache_family list =
      map (fn {mtime, evict} =>
        {mtime = mtime,
         evict = fn () =>
           case evict () of
               NONE => NONE
             | result as SOME bytes =>
                 (if bytes > 0 then note name bytes else ();
                  result)})
    (* The last walk's sizes and action and blob entry counts, for the sweep line. *)
    val resident : (Position.int list * int * int) option ref = ref NONE
    fun entries dir = length (HolbuildCache.children dir) handle OS.SysErr _ => 0
    fun measure_shared () =
      let
        val measured = Time.toNanoseconds (Time.now ())
        val ids = root_ids ()
        val sizes = map (fn {measure, ...} => measure ()) roots
      in
        resident := SOME (sizes, entries (HolbuildCache.actions_dir cache), entries (HolbuildCache.blobs_dir cache));
        {measured = measured, ids = ids, sizes = sizes}
      end
    fun publish floor_handled {measured, ids, sizes} =
      if ids <> root_ids () then File.remove_file state_path
      else Base.write_text state_path
        (KV.render
           (state_header :: LargeInt.toString measured ::
            (if floor_handled then "floor-handled" else "floor-ok") ::
            ListPair.map (fn (id, bytes) => id ^ " " ^ IntInf.toString bytes) (ids, sizes)))
    fun scan reuse =
      let val private_size = private_bytes ()
      in
        if reuse andalso recent_scan_fits (fn () => private_size) then ()
        else
          let
            val shared = timed "walk" measure_shared
            val total = sum (#sizes shared) + private_size
            val deficit = floor_deficit ()
            val goal = LargeInt.min (target, total - deficit)
            val local_bytes =
              ListPair.foldl (fn ({name, ...}, bytes, n) => if name = "actions" orelse name = "blobs" then n + bytes else n)
                             0 (roots, #sizes shared)
            (* Evicting a local entry invalidates every cone record on the
               host, so entries go only when the heaps can't make the goal,
               or in a rare prune once they pass 5% of the limit. *)
            val prune = local_bytes > limit_bytes div 20
          in
            if total <= goal andalso not prune then publish false shared
            else
              let
                (* Eviction can outlast the stamp's life. The fresh walk
                   only overestimates while it runs, so siblings within the
                   limit reuse it instead of waiting on gc.lock. Stamped
                   when the walk ends, so eviction gets the stamp's whole
                   life. *)
                fun restamp () =
                  {measured = Time.toNanoseconds (Time.now ()), ids = #ids shared, sizes = #sizes shared}
                val _ = publish (deficit > 0) (restamp ())
                (* Hard links and sparse files can leave the disk below the
                   free-space floor even after the byte estimate reaches the goal. *)
                fun needs_eviction bytes =
                  bytes > goal orelse (deficit > 0 andalso floor_deficit () > 0)
                val routine =
                  if total <= goal then total
                  else
                    let
                      val families =
                        timed "families" (fn () =>
                          by_age (kind "toolchain" (if toolchains_owned_by_cache strict then
                                                      toolchain_trash_family strict :: toolchain_cache_families strict else []) @
                                  kind "checkpoint" (checkpoint_cache_families (Checkpoints.collect_checkpoint_families checkpoint_root)) @
                                  kind "store" (store_cache_families cache) @ kind "module" (module_cache_families cache)))
                    in
                      timed "evict" (fn () => Checkpoints.evict_to_budget needs_eviction evict_family total families)
                    end
                fun needs_local bytes =
                  needs_eviction bytes orelse (prune andalso local_bytes - (routine - bytes) > limit_bytes div 40)
                val after =
                  if not (needs_local routine) then routine
                  else
                    let
                      val {entries, old_orphans, young_orphans} =
                        timed "local_families" (fn () => local_cache_families_for_cap strict cache (Time.now ()))
                    in
                      timed "local_evict" (fn () =>
                        let
                          val after_prune = Checkpoints.evict_to_budget needs_local evict_family routine
                            (kind "orphan" old_orphans @ kind "local" entries)
                        in
                          Checkpoints.evict_to_budget needs_eviction evict_family after_prune (kind "orphan" young_orphans)
                        end)
                    end
                fun current () = if !evicted_any then timed "rewalk" measure_shared else restamp ()
                fun over_cap bytes =
                  unmet_cap ("cache holds " ^ Checkpoints.gb_decimal_text bytes ^ " GB of entries in use, over the " ^
                    Checkpoints.gb_decimal_text target ^ " GB left under the cap after its reserve")
                fun under_floor bytes =
                  unmet_cap ("the disk stays under the " ^ Checkpoints.gb_decimal_text min_free_bytes ^
                    " GB free-space floor with the worker cache down to " ^ Checkpoints.gb_decimal_text bytes ^
                    " GB of entries in use")
              in
                (* Measure again rather than publish an estimate derived from
                   the mixed private and shared freed total, so a waiter on
                   gc.lock reuses the result rather than repeating the scan.
                   Until then siblings keep reusing the pre-eviction walk. *)
                if strict then
                  let
                    val measured = current ()
                    val bytes = sum (#sizes measured) + private_bytes ()
                    val unmet = floor_deficit () > 0
                  in
                    if bytes > target then (File.remove_file state_path; over_cap bytes)
                    else (publish unmet measured; if unmet then under_floor bytes else ())
                  end
                else if after <= target then
                  let val unmet = needs_eviction after
                  in publish unmet (current ()); if unmet then under_floor after else () end
                else (File.remove_file state_path; over_cap after)
              end
          end
      end
    (* gc.lock is also shared by explicit cache gc. The action-root
       lock lives outside locks/ and can be container-private. *)
    val lock_path = HolbuildCache.gc_lock_path cache
    fun locked lock reuse =
      (((scan reuse before HolbuildFileLock.release lock)
        handle e => (HolbuildFileLock.release lock; raise e));
       if null (!steps) then ()
       else HolbuildStatus.message_stderr
              ("holbuild: worker cache sweep (ms): " ^
               String.concatWith " " (map (fn (name, ms) => name ^ "=" ^ LargeInt.toString ms) (!steps)) ^
               (if null (!evicted) then ""
                else "; evicted (families/apparent bytes): " ^
                     String.concatWith " " (map (fn (kind, families, bytes) =>
                                                   kind ^ "=" ^ Int.toString families ^ "/" ^ Position.toString bytes)
                                                (rev (!evicted)))) ^
               (case !resident of
                    NONE => ""
                  | SOME (sizes, actions, blobs) =>
                      "; resident (apparent bytes): " ^
                      String.concatWith " " (ListPair.map (fn ({name, ...}, bytes) => name ^ "=" ^ Position.toString bytes)
                                                          (roots, sizes)) ^
                      " action_entries=" ^ Int.toString actions ^ " blob_entries=" ^ Int.toString blobs) ^
               "\n"))
  in
    if refresh then
      let
        val fresh =
          case stamp_age () of SOME age => age >= 0 andalso age < stamp_life div 2 | NONE => false
      in
        (* Only caps that reuse a stamp gain from refreshing it. *)
        if fresh orelse reserve_bytes <= 0 then ()
        else
          Option.app (fn lock => locked lock false)
            (HolbuildFileLock.try_acquire_path {path = lock_path, obsolete_kind = SOME "cache gc"})
      end
    else if recent_scan_fits private_bytes then ()
    else
      let
        val _ = HolbuildFileLock.remove_obsolete_lock_dir "cache gc" lock_path
        val lock = timed "wait" (fn () => HolbuildFileLock.acquire_exclusive_path_wait {path = lock_path})
      in
        locked lock true
      end
  end

end
end

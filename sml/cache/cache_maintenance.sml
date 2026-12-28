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

  fun cache_remover strict = if strict then HolbuildRemoveTree.remove_strict else HolbuildRemoveTree.remove

  fun path_bytes strict = Checkpoints.measure_tree strict FileStat.size

  (* An explicit sweep credits only a path it sees is gone. *)
  fun evict_path strict remove path =
    let val bytes = path_bytes strict path
    in
      remove path;
      if File.entry_exists strict path then NONE else SOME bytes
    end

  fun evict_paths strict remove =
    List.foldl (fn (path, freed) => freed + getOpt (evict_path strict remove path, 0)) 0
in
(* The worker cache cap covers everything a worker keeps between
   actions (its checkpoint tree, the toolchains with their analysers, and the
   local cache), swept before each action.  It extends the checkpoint budget
   sweep's family eviction to the whole cache root: a family goes whole, and a
   toolchain another process is using is pinned. *)
(* A family's eviction returns the bytes it freed, or NONE if it was kept. *)
type cache_family = {mtime : Time.time, evict : unit -> Position.int option}

(* An explicit sweep credits every file the removal takes; the worker keeps
   the scan's estimate to spare a second tree walk. *)
fun checkpoint_cache_families strict families =
  List.map
    (fn ({base, mtime, bytes} : Checkpoints.checkpoint_family) =>
        {mtime = mtime,
         evict = fn () =>
           let
             val freed =
               if strict then List.foldl (fn (path, total) => total + path_bytes true path) 0
                                         (Checkpoints.checkpoint_family_artifact_roots base)
               else bytes
           in
             Checkpoints.remove_checkpoint_family_base_without_store_eviction strict base;
             if List.exists (File.entry_exists strict) (Checkpoints.checkpoint_family_artifact_roots base)
             then NONE else SOME freed
           end})
    families

fun toolchain_cache_families strict =
  let
    (* gc_entry removes a stale entry unless a process holds its usage lease.
       An explicit sweep takes every entry as stale; the worker's cutoff a day
       after now does for any recorded use. *)
    val cutoff = if strict then NONE else SOME (Time.+(Time.now (), Time.fromSeconds 86400))
    fun family k =
      {mtime = Option.getOpt (HolbuildHolSharedCache.last_use_time k, Time.zeroTime),
       evict = fn () =>
         let val bytes = path_bytes strict (HolbuildHolSharedCache.entry_dir_for_key k)
         in
           if HolbuildHolSharedCache.gc_entry strict cutoff k = HolbuildHolSharedCache.GcRemoved then SOME bytes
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

fun live_cone_bundles strict cache =
  let
    val cutoff = Time.-(Time.now (), Time.fromSeconds 86400)
    val (live, old) =
      List.partition (fn path => Time.>=(Checkpoints.modified_time path, cutoff))
                     (HolbuildCache.children_of strict (cone_bundles_dir cache)
                      handle e as OS.SysErr _ => if strict then raise e else [])
    val bundles = map Path.file live
    fun keys bundle =
      bundle_theory_keys (Base.read_text (HolbuildCache.blob_path cache bundle))
      handle e as IO.Io {cause, ...} => if not strict orelse File.missing_entry cause then [] else raise e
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
fun local_cache_families_at strict cache action_scan_start scanned_at =
  let
    val action_cutoff_ns = Time.toNanoseconds action_scan_start - 1000000000
    val blobs_dir = HolbuildCache.blobs_dir cache
    val remove = cache_remover strict
    fun ident path =
      SOME (Stat.ident_of_stat (Posix.FileSys.stat path))
      handle e as OS.SysErr (_, err) =>
        if not strict orelse File.missing_entry e orelse err = SOME Posix.Error.notdir then NONE
        else raise Base.Error ("could not stat cache path " ^ path ^ ": " ^ General.exnMessage e)
    fun entry_stamp dir =
      case ident (HolbuildCache.manifest_path dir) of
          SOME stamp => SOME (true, stamp)
        | NONE => Option.map (fn stamp => (false, stamp)) (ident dir)
    val entries =
      List.mapPartial
        (fn dir => Option.map (fn stamp => (dir, stamp, HolbuildCache.action_live_blobs dir)) (entry_stamp dir))
        (HolbuildCache.children_of strict (HolbuildCache.actions_dir cache))
    fun count_blob (blob, users) =
      Redblackmap.insert (users, blob, 1 + Option.getOpt (Redblackmap.peek (users, blob), 0))
    val users = ref (List.foldl (fn ((_, _, blobs), users) => Redblackset.foldl count_blob users blobs)
                                (Redblackmap.mkDict String.compare) entries)
    (* Publication touches referenced blobs before writing the manifest.  The
       worker keeps a blob whose age it cannot read; an explicit sweep fails. *)
    fun remove_blob path =
      if (Time.<(FS.modTime path, scanned_at)
          handle e as OS.SysErr _ =>
            if not strict orelse File.missing_entry e then false
            else raise Base.Error ("could not stat cache blob " ^ path ^ ": " ^ General.exnMessage e))
      then remove path else ()
    fun evict_blobs [] = 0
      | evict_blobs paths =
          getOpt (HolbuildCache.try_evict_action_blobs cache (fn () => evict_paths strict remove_blob paths), 0)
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
              (HolbuildCache.with_manifest_mutation cache
                 {cause = HolbuildCacheBackend.Evict, entry = HolbuildCacheBackend.Key key}
                 (fn () => evict_path strict remove dir))
        fun evict () =
          (* An in-place refresh in the same timestamp tick may keep its stamp. *)
          if mtime_ns >= action_cutoff_ns then NONE
          else
            case HolbuildCache.with_action_publish_lock strict cache key (SOME o evict_locked) (fn () => NONE) of
                NONE => NONE
              | SOME result => (ignore (HolbuildCache.remove_unheld_action_lock cache key); result)
      in
        (key, {mtime = Time.fromNanoseconds mtime_ns, evict = evict})
      end
    (* An unpublished blob may belong to a sibling's in-flight transfer.
       Prefer all other families until its five-minute grace has elapsed. *)
    fun orphan_family path =
      {mtime = Checkpoints.modified_time path,
       evict = fn () => getOpt (HolbuildCache.try_evict_action_blobs cache (fn () => evict_path strict remove_blob path), NONE)}
    val orphans =
      List.filter (fn path => not (Option.isSome (Redblackmap.peek (!users, Path.file path))))
                  (HolbuildCache.children_of strict blobs_dir)
    val cutoff = Time.-(Time.now (), Time.fromSeconds 300)
    val (young, old) = List.partition (fn path => Time.>=(Checkpoints.modified_time path, cutoff)) orphans
    val {bundles, keys} = live_cone_bundles strict cache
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
        SOME scanned_at => local_cache_families_at strict cache action_scan_start scanned_at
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

fun store_cache_families strict include_completions cache =
  let
    val store = Checkpoints.share_store cache
    val completions =
      if include_completions then Checkpoints.store_families strict (Checkpoints.completed_proofs_store store)
      else []
  in
    List.map (fn dir => {mtime = Checkpoints.modified_time dir, evict = fn () => Checkpoints.evict_store_family strict dir})
      (Checkpoints.evictable_store_families strict store @ completions)
  end

(* The store's families no build used within DAYS, except one a running
   process leases or a heap a tree still links: removing that frees nothing.
   The caller holds the cache's GC lock. *)
fun collect_checkpoint_store cache days =
  let
    val store = Checkpoints.share_store cache
    val cutoff = Checkpoints.retention_cutoff days
    fun removable dir = Time.<(Checkpoints.modified_time dir, cutoff) andalso Checkpoints.store_heap_links dir <= 1
    val _ = Checkpoints.reclaim_store_leases false store
  in
    List.foldl
      (fn (dir, n) =>
          if removable dir andalso Option.isSome (Checkpoints.try_evict_store_family_if (fn () => removable dir) dir)
          then n + 1 else n)
      0 (Checkpoints.evictable_store_families false store)
  end

fun gc_checkpoint_store days =
  let
    val cache = HolbuildCache.cache_root ()
    val store = Checkpoints.share_store cache
    val completed_proofs = Checkpoints.completed_proofs_store store
  in
    if File.path_exists store then
      HolbuildCache.with_lock cache (fn () =>
        let
          val removed = collect_checkpoint_store cache days
          val completed = Checkpoints.remove_stale_children (Checkpoints.retention_cutoff days) completed_proofs
        in
          (* stderr: gc's stdout is its one summary line. *)
          if removed = 0 then ()
          else HolbuildBoundedOutput.text (TextIO.stdErr, "checkpoint store gc: removed families=" ^
                                             Int.toString removed ^ "\n");
          if completed = 0 then ()
          else HolbuildBoundedOutput.text (TextIO.stdErr, "completion record gc: removed families=" ^
                                             Int.toString completed ^ "\n")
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
        (HolbuildBuildExecLocalBuild.project_checkpoint_limit_gb project) {keep_current_logs = true}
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
fun module_cache_families strict cache pinned =
  let
    fun store_name path =
      FS.fullPath path handle e as OS.SysErr _ => if File.missing_entry e then path else raise e
    val pinned = map store_name pinned
    (* Even closing a probe descriptor drops this process's fcntl lease. *)
    fun evictable path = not (List.exists (fn path' => path' = store_name path) pinned)
    val remove = evict_path strict HolbuildRemoveTree.remove_strict
    fun evict path =
      if FileStat.isDir (Posix.FileSys.lstat path) then
        Option.mapPartial remove (HolbuildCache.try_retire_module_store true path)
      else remove path
      handle e as OS.SysErr _ => if File.missing_entry e then NONE else raise e
  in
    map (fn path => {mtime = Checkpoints.modified_time path, evict = fn () => evict path})
        (List.filter evictable (HolbuildCache.children_of strict (HolbuildCache.theory_modules_dir cache)))
  end

(* Toolchains retired but not yet removed when their remover stopped. *)
fun toolchain_trash_families strict =
  map (fn path => {mtime = Time.zeroTime,
                   evict = fn () => evict_path strict (HolbuildHolSharedCache.remove_unlocked_tree strict) path})
      (HolbuildHolSharedCache.toolchain_trash strict)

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
fun cache_root_measure strict measure path =
  (if strict then ignore (Posix.FileSys.stat path) else ();
   measure (FS.fullPath path))
  handle e as OS.SysErr _ => measurement_failed strict path 0 e

fun cache_root_bytes strict = cache_root_measure strict (Checkpoints.measure_tree strict Posix.FileSys.ST.size)

fun cache_root_id path =
  case Checkpoints.file_id path of
      NONE => "-"
    | SOME (dev, ino) =>
        SysWord.toString (Posix.FileSys.devToWord dev) ^ ":" ^
        SysWord.toString (Posix.FileSys.inoToWord ino)

fun cache_roots strict include_completions cache =
  let
    fun tree name path = {name = name, path = path, id = fn () => cache_root_id path,
                          measure = fn () => cache_root_bytes strict path}
    val store = Checkpoints.share_store cache
    fun store_bytes () =
      if include_completions then cache_root_bytes strict store
      else cache_root_measure false (fn path =>
        let
          val completed = Checkpoints.completed_proofs_store path
          val children = List.filter (fn child => child <> completed) (HolbuildCache.children path)
        in List.foldl (fn (child, sum) => sum + Checkpoints.tree_bytes child) 0 children end) store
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
    [{name = "store", path = store, id = fn () => cache_root_id store, measure = store_bytes},
     {name = "toolchain", path = HolbuildHolSharedCache.toolchains_dir (), id = toolchain_id, measure = toolchain_bytes},
     tree "actions" (HolbuildCache.actions_dir cache), tree "blobs" (HolbuildCache.blobs_dir cache),
     tree "modules" (HolbuildCache.theory_modules_dir cache)]
  end

fun with_action_root_lock cache f =
  (File.ensure_dir cache;
   HolbuildFileLock.with_exclusive_path_wait {path = Path.concat (cache, "action.lock")} f)

local
fun sum sizes = List.foldl (op +) (0 : Position.int) sizes

fun cache_sweep strict label {cache, private_root, checkpoint_root, pinned_module_stores, include_completions} =
  let
    fun private_bytes () = getOpt (Option.map (cache_root_bytes strict) private_root, 0)
    val roots = cache_roots strict include_completions cache
    fun root_ids () = map (fn {id, ...} => id ()) roots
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
    val attempted = ref (Redblackset.empty String.compare)
    val local_tier = ref false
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
           (attempted := Redblackset.add (!attempted, name);
            case evict () of
                NONE => NONE
              | result as SOME bytes =>
                  (if bytes > 0 then note name bytes else ();
                   result))})
    (* The last walk's sizes and action and blob entry counts, for the sweep line. *)
    val resident : (Position.int list * int * int) option ref = ref NONE
    fun entries dir =
      if File.path_exists dir then (length (File.directory_names dir) handle OS.SysErr _ => 0) else 0
    fun measure_shared () =
      let
        val measured = Time.toNanoseconds (Time.now ())
        val ids = root_ids ()
        val sizes = map (fn {measure, ...} => measure ()) roots
      in
        resident := SOME (sizes, entries (HolbuildCache.actions_dir cache), entries (HolbuildCache.blobs_dir cache));
        {measured = measured, ids = ids, sizes = sizes}
      end
    fun evict needs_eviction needs_prune total =
      let
        val routine =
          if not (needs_eviction total) then total
          else
            let
              val families =
                timed "families" (fn () =>
                  by_age (kind "toolchain" (if toolchains_owned_by_cache strict then
                                              toolchain_trash_families strict @ toolchain_cache_families strict else []) @
                          kind "checkpoint"
                            (case checkpoint_root of
                                 SOME root => checkpoint_cache_families strict
                                   (Checkpoints.collect_checkpoint_families_for_sweep strict root)
                               | NONE => []) @
                          kind "store" (store_cache_families strict include_completions cache) @
                          kind "module" (module_cache_families strict cache pinned_module_stores)))
            in
              timed "evict" (fn () => Checkpoints.evict_to_budget needs_eviction evict_family total families)
            end
        fun needs_local bytes = needs_eviction bytes orelse needs_prune (routine - bytes)
      in
        if not (needs_local routine) then routine
        else
          let
            val _ = local_tier := true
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
      end
    (* A configured root can be an alias into another measured tree. *)
    fun disjoint_roots ids =
      let
        fun present path =
          (ignore (Posix.FileSys.lstat path); true)
          handle e as OS.SysErr (_, err) =>
            if File.missing_entry e orelse err = SOME Posix.Error.notdir then false else raise e
        val shared_paths = List.mapPartial
          (fn ({path, ...}, id) => if id = "excluded" then NONE else SOME path)
          (ListPair.zip (roots, ids))
        val paths = case private_root of SOME path => path :: shared_paths | NONE => shared_paths
        val paths = map FS.fullPath (List.filter present paths)
        fun contains dir path = dir = path orelse String.isPrefix (if dir = "/" then dir else dir ^ "/") path
        fun disjoint [] = true
          | disjoint (path :: rest) =
              not (List.exists (fn other => contains path other orelse contains other path) rest) andalso disjoint rest
      in
        disjoint paths
      end
      handle OS.SysErr _ => false
    fun measure_evicted {measured, ids, sizes} =
      case !resident of
          SOME (_, actions, blobs) =>
            if !local_tier orelse ids <> root_ids () orelse not (disjoint_roots ids) then measure_shared ()
            else
              let
                val sizes = ListPair.map
                  (fn ({name, measure, ...}, bytes) =>
                    if Redblackset.member (!attempted, if name = "modules" then "module" else name)
                    then measure () else bytes) (roots, sizes)
              in
                resident := SOME (sizes, actions, blobs);
                {measured = measured, ids = ids, sizes = sizes}
              end
        | NONE => measure_shared ()
    (* Concurrent publication can grow a root while an explicit sweep finds
       every candidate busy, so it always walks again. *)
    fun remeasure shared =
      if strict then timed "rewalk" measure_shared
      else if !evicted_any then timed "rewalk" (fn () => measure_evicted shared)
      else shared
    (* gc.lock is also shared by explicit cache gc. The action-root
       lock lives outside locks/ and can be container-private. *)
    val lock_path = HolbuildCache.gc_lock_path cache
    fun locked lock scan =
      (((scan () before HolbuildFileLock.release lock)
        handle e => (HolbuildFileLock.release lock; raise e));
       if null (!steps) then ()
       else HolbuildStatus.message_stderr
              (("holbuild: " ^ label ^ " cache sweep (ms): ") ^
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
    fun wait_for_lock scan =
      let
        val _ = HolbuildFileLock.remove_obsolete_lock_dir "cache gc" lock_path
        val lock = timed "wait" (fn () => HolbuildFileLock.acquire_exclusive_path_wait {path = lock_path})
      in
        locked lock scan
      end
  in
    {roots = roots, root_ids = root_ids, private_bytes = private_bytes,
     measure = fn () => timed "walk" (fn () =>
       (Checkpoints.reclaim_store_leases strict (Checkpoints.share_store cache); measure_shared ())),
     remeasure = remeasure, evict = evict,
     lock_path = lock_path, locked = locked, wait_for_lock = wait_for_lock}
  end
fun meets_worker_floor min_free_bytes {bytes : LargeInt.int, inodes : LargeInt.int option} =
  bytes >= min_free_bytes andalso (case inodes of SOME n => n >= 65536 | NONE => true)
in
fun worker_disk_floor_met {cache, min_free_bytes} =
  min_free_bytes > 0 andalso
  (case HolbuildCacheTransfer.disk_free cache of
       SOME free => meets_worker_floor min_free_bytes free
     | NONE => false)

(* Reuse a recent scan while the cache fits its limit. Background refresh
   starts at half the stamp's lifetime and skips a held lock. A stamp that
   handled the disk floor prevents repeat scans for space held outside the
   evictable cache. *)
fun enforce_worker_cache_cap {pinned_module_stores, evict_checkpoints, include_completions}
    {cache, private_root, limit_bytes, reserve_bytes, min_free_bytes, refresh} =
  let
    val {roots, root_ids, private_bytes, measure, remeasure, evict, lock_path, locked, wait_for_lock} =
      cache_sweep false "worker"
        {cache = cache, private_root = SOME private_root,
         checkpoint_root = if evict_checkpoints then SOME private_root else NONE,
         pinned_module_stores = pinned_module_stores, include_completions = include_completions}
    val target = limit_bytes - reserve_bytes
    (* Releases before the theory-modules root keep their four-root stamp in
       worker-cache-cap.state, so a host running both doesn't thrash either. *)
    val state_file =
      if include_completions then "worker-cache-cap-dedicated-v3.state" else "worker-cache-cap-v3.state"
    val state_path = Path.concat(HolbuildCache.locks_dir cache, state_file)
    val state_header = "holbuild-worker-cache-cap-v3"
    (* Bytes to evict to bring the disk back over the floor with an 8 GiB
       buffer, or 0 when it is over. *)
    fun floor_deficit () =
      if min_free_bytes <= 0 then 0
      else
        case HolbuildCacheTransfer.disk_free cache of
            NONE => 0
          | SOME (disk as {bytes = free, ...}) =>
              if meets_worker_floor min_free_bytes disk then 0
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
    fun read_stamp () =
      case String.tokens Char.isSpace (Base.read_text state_path) of
          header :: measured :: fields =>
            if header = state_header then
              Option.map (fn time => (time, fields)) (LargeInt.fromString measured)
            else NONE
        | _ => NONE
    fun stamp_age () =
      Option.map (fn (measured, _) => Time.toNanoseconds (Time.now ()) - measured) (read_stamp ())
      handle IO.Io _ => NONE
           | OS.SysErr _ => NONE
    fun recent_scan_fits private_bytes =
      reserve_bytes > 0 andalso
      (case read_stamp () of
           SOME (measured, floor_state :: entries) =>
             (case parse_sizes entries of
                  SOME sizes =>
                    let val age = Time.toNanoseconds (Time.now ()) - measured
                    in
                      age >= 0 andalso age < stamp_life andalso length sizes = length roots andalso
                      sum (ListPair.map
                             (* A private root can differ while its siblings
                                are shared. Keep their hits without stamp churn. *)
                             (fn ({id = identify, measure, ...}, (id, bytes)) =>
                                 if identify () = id then bytes else measure ())
                             (roots, sizes)) + private_bytes () <= limit_bytes andalso
                      (floor_state = "floor-handled" orelse (floor_state = "floor-ok" andalso floor_deficit () = 0))
                    end
                | NONE => false)
         | _ => false)
      handle IO.Io _ => false
           | OS.SysErr _ => false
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
            val shared = measure ()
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
                fun restamp () =
                  {measured = Time.toNanoseconds (Time.now ()), ids = #ids shared, sizes = #sizes shared}
                (* The walk overestimates during eviction, so siblings that
                   fit the limit can reuse it while we hold gc.lock. *)
                val _ = publish (deficit > 0) (restamp ())
                (* Hard links and sparse files may free less disk than their
                   apparent size. *)
                fun needs_eviction bytes =
                  bytes > goal orelse (deficit > 0 andalso floor_deficit () > 0)
                fun needs_prune freed = prune andalso local_bytes - freed > limit_bytes div 40
                val after = evict needs_eviction needs_prune total
              in
                if after <= target then
                  let val unmet = needs_eviction after
                  in
                    publish unmet (remeasure (restamp ()));
                    if unmet then Base.warn ("the disk stays under the " ^ Checkpoints.gb_decimal_text min_free_bytes ^
                      " GB free-space floor with the worker cache down to " ^ Checkpoints.gb_decimal_text after ^
                      " GB of entries in use") else ()
                  end
                else
                  (File.remove_file state_path;
                   Base.warn ("cache holds " ^ Checkpoints.gb_decimal_text after ^ " GB of entries in use, over the " ^
                     Checkpoints.gb_decimal_text target ^ " GB left under the cap after its reserve"))
              end
          end
      end
  in
    if refresh then
      let
        val fresh =
          case stamp_age () of SOME age => age >= 0 andalso age < stamp_life div 2 | NONE => false
      in
        (* Only caps that reuse a stamp gain from refreshing it. *)
        if fresh orelse reserve_bytes <= 0 then ()
        else
          Option.app (fn lock => locked lock (fn () => scan false))
            (HolbuildFileLock.try_acquire_path {path = lock_path, obsolete_kind = SOME "cache gc"})
      end
    else if recent_scan_fits private_bytes then ()
    else wait_for_lock (fn () => scan true)
  end

fun sweep_cache {cache, limit_bytes, min_free_bytes} =
  with_action_root_lock cache (fn () =>
    let
      val checkpoint_path = Path.concat (cache, "checkpoints")
      (* A linked checkpoint tree can belong to a worker holding another action lock. *)
      val checkpoint_root =
        (if FileStat.isLink (Posix.FileSys.lstat checkpoint_path) then NONE else SOME (FS.fullPath checkpoint_path))
        handle e as OS.SysErr _ => measurement_failed true checkpoint_path NONE e
      val {private_bytes, measure, remeasure, evict, wait_for_lock, ...} =
        cache_sweep true "explicit"
          {cache = cache, private_root = checkpoint_root, checkpoint_root = checkpoint_root, pinned_module_stores = [],
           include_completions = true}
      fun floor_short () =
        min_free_bytes > 0 andalso
        (case HolbuildCacheTransfer.disk_free cache of
             SOME {bytes, ...} => bytes < min_free_bytes
           | NONE => raise Base.Error "could not determine free space for the cache sweep")
      (* The floor is probed first, so a failed probe is reported even over the cap. *)
      fun needs_eviction bytes = floor_short () orelse bytes > limit_bytes
      fun scan () =
        let
          val shared = measure ()
          val total = sum (#sizes shared) + private_bytes ()
        in
          if not (needs_eviction total) then ()
          else
            let
              val _ = evict needs_eviction (fn _ => false) total
              val after = sum (#sizes (remeasure shared)) + private_bytes ()
            in
              if after > limit_bytes then
                raise Base.Error ("cache holds " ^ Checkpoints.gb_decimal_text after ^
                  " GB of entries, over the " ^ Checkpoints.gb_decimal_text limit_bytes ^ " GB cap")
              else if floor_short () then
                raise Base.Error ("the disk stays under the " ^ Checkpoints.gb_decimal_text min_free_bytes ^
                  " GB free-space floor with the cache down to " ^ Checkpoints.gb_decimal_text after ^ " GB")
              else ()
            end
        end
    in
      wait_for_lock scan
    end)
end

end
end

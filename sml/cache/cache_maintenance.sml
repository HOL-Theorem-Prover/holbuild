structure HolbuildCacheMaintenance : sig
  type cache_family = {mtime : Time.time, evict : unit -> Position.int option}
  val local_cache_families :
    bool -> string -> Time.time -> {entries : cache_family list, old_orphans : cache_family list,
                                    young_orphans : cache_family list}
  val note_cone_bundle : string -> string -> unit
  val with_action_root_lock : string -> (unit -> 'a) -> 'a
end =
struct

structure File = HolbuildFileUtil
structure Stat = HolbuildStatCache
structure FS = OS.FileSys
structure KV = HolbuildKVCodec
structure Path = OS.Path

fun warn msg = HolbuildStatus.message_stderr ("holbuild: warning: " ^ msg ^ "\n")

type cache_family = {mtime : Time.time, evict : unit -> Position.int option}

fun by_age families = File.sort_by_mtime_ascending (fn ({mtime, ...} : cache_family) => mtime) families

fun evict_path strict remove path =
  let val bytes = File.measure_tree strict Posix.FileSys.ST.size path
  in
    remove path;
    if File.entry_exists strict path then NONE else SOME bytes
  end

fun evict_paths strict remove =
  List.foldl (fn (path, freed) => freed + getOpt (evict_path strict remove path, 0)) 0

(* A cone record's dependency bundle, marked on each write or hit so that
   eviction takes the entries a live cone depends on last. *)
fun cone_bundles_dir cache = Path.concat (HolbuildCache.action_locks_dir cache, "cone-deps")

fun note_cone_bundle cache bundle =
  let val path = Path.concat (cone_bundles_dir cache, bundle)
  in
    if File.path_exists path then HolbuildCache.touch path
    else (File.ensure_parent path; TextIO.closeOut (TextIO.openOut path))
  end
  handle e as IO.Io _ => warn ("cone bundle not marked: " ^ General.exnMessage e)
       | e as OS.SysErr _ => warn ("cone bundle not marked: " ^ General.exnMessage e)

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
      List.partition (fn path => Time.>=(File.modified_time path, cutoff))
                     (HolbuildCache.children_of strict (cone_bundles_dir cache)
                      handle e as OS.SysErr _ => if strict then raise e else [])
    val bundles = map Path.file live
    fun keys bundle =
      bundle_theory_keys (File.read_text (HolbuildCache.blob_path cache bundle))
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
    val remove = if strict then HolbuildRemoveTree.remove_strict else HolbuildRemoveTree.remove
    fun ident path =
      SOME (Stat.ident_of_stat (Posix.FileSys.stat path))
      handle e as OS.SysErr (_, err) =>
        if not strict orelse File.missing_entry e orelse err = SOME Posix.Error.notdir then NONE
        else raise HolbuildCache.Error ("could not stat cache path " ^ path ^ ": " ^ General.exnMessage e)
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
            else raise HolbuildCache.Error ("could not stat cache blob " ^ path ^ ": " ^ General.exnMessage e))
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
      {mtime = File.modified_time path,
       evict = fn () => getOpt (HolbuildCache.try_evict_action_blobs cache (fn () => evict_path strict remove_blob path), NONE)}
    val orphans =
      List.filter (fn path => not (Option.isSome (Redblackmap.peek (!users, Path.file path))))
                  (HolbuildCache.children_of strict blobs_dir)
    val cutoff = Time.-(Time.now (), Time.fromSeconds 300)
    val (young, old) = List.partition (fn path => Time.>=(File.modified_time path, cutoff)) orphans
    val {bundles, keys} = live_cone_bundles strict cache
    val (live_entries, other_entries) =
      List.partition (fn (key, _) => Redblackset.member (keys, key)) (List.map entry_family entries)
    val (live_bundles, other_orphans) = List.partition (fn path => Redblackset.member (bundles, Path.file path)) old
  in
    {entries = by_age (map #2 other_entries) @ by_age (map #2 live_entries) @ by_age (map orphan_family live_bundles),
     old_orphans = by_age (map orphan_family other_orphans), young_orphans = by_age (map orphan_family young)}
  end
in
fun local_cache_families strict cache action_scan_start =
  let
    fun unavailable e =
      if strict then raise e
      else (warn ("could not inventory actions for eviction: " ^ General.exnMessage e); NONE)
    val cutoff =
      SOME (HolbuildCache.action_inventory_time cache)
      handle e as HolbuildFileLock.Error _ => unavailable e
           | e as OS.SysErr _ => unavailable e
  in
    case cutoff of
        SOME scanned_at => local_cache_families_at strict cache action_scan_start scanned_at
      | NONE => {entries = [], old_orphans = [], young_orphans = []}
  end

end

fun with_action_root_lock cache f =
  (File.ensure_dir cache;
   HolbuildFileLock.with_exclusive_path_wait {path = Path.concat (cache, "action.lock")} f)

end

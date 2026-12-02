structure HolbuildBuildExecWorkerSupport =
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
in
(* The OOM killer's count for this process's cgroup (v2), if readable. *)
fun cgroup_oom_kills () =
  let
    fun own_events () =
      case List.find (String.isPrefix "0::")
                     (String.fields (fn c => c = #"\n") (read_text "/proc/self/cgroup")) of
          SOME line => "/sys/fs/cgroup" ^ String.extract(line, 3, NONE) ^ "/memory.events"
        | NONE => raise Fail "no cgroup v2"
    (* Tests point HOLBUILD_TEST_MEMORY_EVENTS at a stand-in file. *)
    val path =
      case OS.Process.getEnv "HOLBUILD_TEST_MEMORY_EVENTS" of
          SOME path => path
        | NONE => own_events ()
    fun count line =
      case String.tokens Char.isSpace line of
          ["oom_kill", n] => Int.fromString n
        | _ => NONE
  in
    List.mapPartial count (String.fields (fn c => c = #"\n") (read_text path))
  end
  handle _ => []

(* Linux's getrusage(RUSAGE_CHILDREN) ru_maxrss, in KiB: the largest
   resident set of any child this process waited for, or of their children
   they waited for, as the shell around each HOL child does.  Only
   exec-action calls it, once, from one thread: Foreign resolves the symbol
   on the first call without synchronising (HolbuildHttp has the details). *)
local
  open Foreign
  val getrusage = buildCall2 (getSymbol (loadExecutable ()) "getrusage", (cInt, cPointer), cInt)
  val rusage_children = ~1
  (* struct rusage on LP64: two struct timevals, then ru_maxrss. *)
  val rusage_bytes = 0w144
  val maxrss_index = 0w4
in
  fun children_peak_rss_mb () =
    if not (file_exists "/proc/self/status") then NONE
    else
      let
        val buffer = Memory.malloc rusage_bytes
        val kb =
          (if getrusage (rusage_children, buffer) = 0
           then SOME (SysWord.toInt (Memory.get64 (buffer, maxrss_index)))
           else NONE)
          handle e => (Memory.free buffer; raise e)
      in
        Memory.free buffer;
        Option.map (fn n => n div 1024) kb
      end
      handle _ => NONE
end

fun peak_rss_mb stage =
  (case String.tokens Char.isSpace (read_text (Path.concat(stage, peak_rss_report_name))) of
      ["VmHWM:", kb, "kB"] => Option.map (fn n => n div 1024) (Int.fromString kb)
    | _ => NONE)
  handle _ => NONE

fun scan_child_log path scan =
  let val input = TextIO.openIn path
  in
    (scan input before TextIO.closeIn input) handle e => (TextIO.closeIn input; raise e)
  end
  handle IO.Io _ => false | OS.SysErr _ => false

val failure_log_chunk_size = 65536

(* A diagnostic can straddle two chunks. MATCH gets the next chunk with
   the previous chunk's tail, and whether this is the end of the log. *)
fun log_contains_with_tail keep matches path =
  scan_child_log path (fn input =>
    let
      fun scan tail =
        case TextIO.inputN (input, failure_log_chunk_size) of
            "" => matches true tail
          | chunk =>
              let val text = tail ^ chunk
              in
                matches false text orelse
                scan (String.extract (text, Int.max (0, size text - keep), NONE))
              end
    in scan "" end)

(* A checkpoint write that failed only warned, and the run went on.
   Keep the first segment's warning status and a short tail if a line
   continues into the next chunk. *)
fun child_reports_no_space path =
  scan_child_log path (fn input =>
    let
      val warning = "holbuild: warning: dropping checkpoint"
      val keep = Int.max (size warning, size no_space)
      fun should_skip (at_start, skip) line = skip orelse
        (at_start andalso Substring.isPrefix warning line)
      fun has_error state line =
        not (should_skip state line) andalso Substring.isSubstring no_space line
      fun scan (tail, state) =
        case TextIO.inputN (input, failure_log_chunk_size) of
            "" => has_error state (Substring.full tail)
          | chunk => lines state (Substring.fields (fn c => c = #"\n") (Substring.full (tail ^ chunk)))
      and lines _ [] = false
        | lines (state as (at_start, _)) [last] =
            let val drop = Int.max (0, Substring.size last - keep)
            in
              has_error state last orelse
              scan (Substring.string (Substring.triml drop last), (at_start andalso drop = 0, should_skip state last))
            end
        | lines state (line :: rest) = has_error state line orelse lines (true, false) rest
    in scan ("", (true, false)) end)

(* What the latest classify_run_failure found behind a memory failure:
   "kernel-oom" (the cgroup's OOM kill count rose), "poly-out-of-store"
   (Poly/ML ran out of store) or "both"; NONE for another failure.  A
   result record says it, so retries can be told apart. *)
val memory_cause : string option ref = ref NONE

(* The failure kind of a run that raised `msg`, and `msg` with what the
   kernel did to the child: a failed child with the cgroup's OOM kill count
   raised lost a process to the OOM killer, which the child can't report
   itself.  The peak is that of the largest child this process waited for so
   far, which a killed child, unlike the exporter's report, still has. *)
fun classify_run_failure stage log_path oom_before msg =
  let
    val (child_failed, signal) =
      case !last_child_status of
          SOME status => (not (OS.Process.isSuccess status), death_signal status)
        | NONE => (false, NONE)
    (* The victim need not be the child itself: a process it started (a
       nested HOL, a prover) can be killed while the child catches the error
       and exits 1.  A worker runs one action at a time in its container, so
       a rise in the container's count during a failed run is this action's. *)
    val oom_kills =
      if not child_failed then NONE
      else
        case (oom_before, cgroup_oom_kills ()) of
            ([earlier], [later]) => if later > earlier then SOME (earlier, later) else NONE
          | _ => NONE
    val kill_notes =
      (case oom_kills of
           SOME (earlier, later) =>
             ["the kernel's OOM killer killed a process of the action (cgroup oom_kill count " ^
              Int.toString earlier ^ " -> " ^ Int.toString later ^ ")"]
         | NONE => []) @
      (if Option.isSome signal orelse Option.isSome oom_kills then
         case children_peak_rss_mb () of
             SOME mb => ["largest child resident set so far: " ^ Int.toString mb ^ " MB"]
           | NONE => []
       else [])
    val diagnostic = HolbuildStatus.without_source_excerpts msg
    val out_of_store = String.isSubstring "Run out of store" diagnostic orelse
                       log_contains_with_tail (size "Run out of store")
                         (fn _ => String.isSubstring "Run out of store") log_path
    val _ =
      memory_cause :=
        (case (Option.isSome oom_kills, out_of_store) of
             (true, true) => SOME "both"
           | (true, false) => SOME "kernel-oom"
           | (false, true) => SOME "poly-out-of-store"
           | (false, false) => NONE)
    val failure =
      if Option.isSome oom_kills orelse out_of_store then MemoryFailure
      else if (if child_failed then child_reports_no_space log_path orelse disk_full stage
               else String.isSubstring no_space diagnostic) then DiskFailure
      else if not child_failed then InternalFailure
      else if String.isPrefix "tactic timed out" diagnostic then TacticTimeoutFailure
      else if Option.isSome signal then InternalFailure
      else ProofFailure
  in
    (failure, String.concatWith "\n" (msg :: kill_notes))
  end

(* Whether TEXT has a line HOL starts with one of those, naming a file
   WANTED holds of: it writes the message on a line of its own before
   raising it.  TEXT starts a line if STARTS_LINE. *)
fun names_missing_file_in starts_line wanted text =
  let
    fun named message =
      let
        fun from s =
          let val (_, found) = Substring.position message s
          in
            if Substring.isEmpty found then false
            else
              let
                val (whole, at, _) = Substring.base found
                val (name, rest) = Substring.splitl (not o Char.isSpace) (Substring.triml (size message) found)
                (* What the message wraps the name in: an exception's
                   quotes, a following colon. *)
                val name = Substring.dropr (fn c => c = #"\"" orelse c = #"'" orelse c = #":") name
              in
                ((if at = 0 then starts_line else String.sub (whole, at - 1) = #"\n") andalso wanted (Substring.string name))
                orelse from rest
              end
          end
      in
        from (Substring.full text)
      end
  in
    List.exists named missing_file_messages
  end

fun names_missing_file wanted text = names_missing_file_in true wanted text

(* Whether the log at PATH names a missing file WANTED holds of, read a
   chunk at a time: a passing child's log may be large.  A missing log
   names none. *)
fun log_names_missing_file wanted path =
  if not (file_exists path) then false
  else
    let
      val input = TextIO.openIn path
      (* A message and its file name split across two chunks, with the line
         break before them, lie within the kept tail, which starts a line
         only if the byte before it ends one. *)
      val keep = 4096
      fun scan (tail, starts_line) =
        case TextIO.inputN (input, 1048576) of
            "" => false
          | chunk =>
              let
                val text = tail ^ chunk
                val cut = Int.max (0, size text - keep)
              in
                names_missing_file_in starts_line wanted text orelse
                scan (String.extract (text, cut, NONE),
                      if cut = 0 then starts_line else String.sub (text, cut - 1) = #"\n")
              end
    in
      (scan ("", true) before TextIO.closeIn input) handle e => (TextIO.closeIn input; raise e)
    end

(* Whether HOL's output says it couldn't find a file under the action root
   ROOT that the records RESIDENT say the hydrate put there: a dependency's
   file, a library manifest or a fetched file. *)
fun lost_restored_file resident root text log_path =
  let
    fun restored path =
      case Resident.find resident path of
          SOME (Resident.Manifest _) => true
        | SOME (Resident.File _) => true
        | _ =>
            List.exists (fn ext => Path.ext path = SOME ext) ["sig", "sml", "dat", "ui", "uo"] andalso
            Option.isSome (Resident.theory resident (Path.base path))
    (* HOL names the path it was asked for, or the .hol/objs copy it reads
       a .ui or .uo at; the records name the path beside the source. *)
    fun unmapped path =
      if Path.file (Path.dir path) = "objs" andalso Path.file (Path.dir (Path.dir path)) = ".hol" then
        SOME (Path.concat(Path.dir (Path.dir (Path.dir path)), Path.file path))
      else NONE
    fun lost path =
      restored path orelse restored (hfs_remapped_path path) orelse
      (case unmapped path of SOME path => restored path | NONE => false)
    fun text_lost finished text =
      let
        fun paths what =
          let
            val prefix = what ^ root ^ "/"
            fun from remaining =
              let val (_, found) = Substring.position prefix remaining
              in
                if Substring.isEmpty found then false
                else
                  let
                    val (path, rest) = Substring.splitl (not o Char.isSpace) (Substring.triml (size what) found)
                    (* Exception quotes and a following colon do not name the file. *)
                    val path = Substring.dropr (fn c => c = #"\"" orelse c = #"'" orelse c = #":") path
                  in
                    ((finished orelse not (Substring.isEmpty rest)) andalso lost (Substring.string path))
                    orelse from rest
                  end
              end
          in from (Substring.full text) end
      in List.exists paths missing_file_messages end
  in
    text_lost true text orelse log_contains_with_tail (4096 + size root) text_lost log_path
  end

(* The worker cache cap covers everything a worker keeps between
   actions (its checkpoint tree, the toolchains with their analysers, and the
   local cache), swept before each action.  It extends the checkpoint budget
   sweep's family eviction to the whole cache root: a family goes whole, and a
   toolchain another process is using is pinned. *)
(* A family's eviction returns the bytes it freed, or NONE if it was kept. *)
type cache_family = {mtime : Time.time, evict : unit -> Position.int option}

fun checkpoint_cache_families families =
  List.map
    (fn ({base, mtime, bytes} : checkpoint_family) =>
        {mtime = mtime,
         evict = fn () => (remove_checkpoint_family_base base;
                           if checkpoint_family_root_exists base then NONE else SOME bytes)})
    families

fun toolchain_cache_families () =
  let
    (* Any cutoff after now makes every entry stale, so gc_entry removes it
       unless a process holds its usage lease. *)
    val cutoff = Time.+(Time.now (), Time.fromSeconds 86400)
    fun family k =
      {mtime = Option.getOpt (HolbuildHolSharedCache.last_use_time k, Time.zeroTime),
       evict = fn () =>
         let val bytes = tree_bytes (HolbuildHolSharedCache.entry_dir_for_key k)
         in
           if HolbuildHolSharedCache.gc_entry cutoff k = HolbuildHolSharedCache.GcRemoved then SOME bytes
           else NONE
         end
         handle e => (warn ("could not evict HOL toolchain " ^ k ^ ": " ^ General.exnMessage e); NONE)}
  in
    List.map family (HolbuildHolSharedCache.toolchain_keys ())
  end

(* Local cache entries, and a family of the blobs no entry names.  Evicting an
   entry removes the blobs no remaining entry names, whatever order the
   entries go in. *)
fun local_cache_families cache =
  let
    val blobs_dir = HolbuildCache.blobs_dir cache
    val entries =
      List.map (fn dir => (dir, HolbuildCache.action_live_blobs dir))
               (HolbuildCache.children (HolbuildCache.actions_dir cache))
    fun count_blob (blob, users) =
      Redblackmap.insert (users, blob, 1 + Option.getOpt (Redblackmap.peek (users, blob), 0))
    val users = ref (List.foldl (fn ((_, blobs), users) => Redblackset.foldl count_blob users blobs)
                                (Redblackmap.mkDict String.compare) entries)
    fun remove_paths paths =
      List.foldl
        (fn (path, freed) =>
            let val bytes = tree_bytes path
            in remove_tree path; if path_exists path then freed else freed + bytes end)
        (0 : Position.int) paths
    fun release blob =
      case Redblackmap.peek (!users, blob) of
          SOME 1 => (users := #1 (Redblackmap.remove (!users, blob)); [Path.concat(blobs_dir, blob)])
        | SOME n => (users := Redblackmap.insert (!users, blob, n - 1); [])
        | NONE => []
    fun entry_family (dir, blobs) =
      {mtime = modified_time (HolbuildCache.manifest_path dir),
       evict = fn () =>
         let val freed = remove_paths [dir]
         in
           if path_exists dir then NONE
           else
             (ignore (HolbuildCache.remove_unheld_action_lock cache (Path.file dir));
              SOME (freed + remove_paths (List.concat (map release (Redblackset.listItems blobs)))))
         end}
    (* An unpublished blob may belong to a sibling's in-flight transfer.
       Prefer all other families until its five-minute grace has elapsed. *)
    fun orphan_family path = {mtime = modified_time path, evict = fn () => SOME (remove_paths [path])}
    val orphans =
      List.filter (fn path => not (Option.isSome (Redblackmap.peek (!users, Path.file path))))
                  (HolbuildCache.children blobs_dir)
    val cutoff = Time.-(Time.now (), Time.fromSeconds 300)
    val (young, old) = List.partition (fn path => Time.>=(modified_time path, cutoff)) orphans
  in
    (List.map orphan_family old @ List.map entry_family entries, List.map orphan_family young)
  end

fun store_cache_families cache =
  List.map (fn dir => {mtime = modified_time dir, evict = fn () => evict_store_family dir})
           (store_families (share_store cache))

(* The store's families no build used within DAYS, except one a running
   process leases or a heap a tree still links: removing that frees nothing.
   The caller holds the cache's GC lock. *)
fun collect_checkpoint_store cache days =
  let
    val cutoff = retention_cutoff days
    fun removable dir = Time.<(modified_time dir, cutoff) andalso store_heap_links dir <= 1
  in
    if not (path_exists (share_store cache)) then 0
    else
      List.foldl
        (fn (dir, n) =>
            if removable dir andalso Option.isSome (try_evict_store_family_if (fn () => removable dir) dir)
            then n + 1 else n)
        0 (store_families (share_store cache))
  end

fun gc_checkpoint_store days =
  let val cache = HolbuildCache.cache_root ()
  in
    if path_exists (share_store cache) then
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
    if not (path_exists cache) orelse HolbuildCache.growth_since_gc cache < threshold then ()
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
  handle HolbuildCache.Error msg => warn ("automatic gc failed: " ^ msg)
       | e => warn ("automatic gc failed: " ^ General.exnMessage e)

fun read_gc_state project =
  Option.getOpt (Int.fromString (read_text (gc_state_path project)), 0)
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
      collect_project project HolbuildCache.default_retention_days (project_checkpoint_limit_gb project)
    fun removed_any ({stage, logs, action_specs, run_specs, checkpoints, eviction, ...} : project_gc_counts) =
      stage + logs + action_specs + run_specs + checkpoints + #evicted eviction > 0
  in
    HolbuildStatus.project_work := 0;
    if since_gc < threshold then
      (if work > 0 then write_text (gc_state_path project) (Int.toString since_gc ^ "\n") else ())
    else
      case HolbuildProjectLock.try_with_lock project "automatic gc" collect of
          SOME counts =>
            if removed_any counts andalso
               not (HolbuildStatus.quiet_mode () orelse HolbuildStatus.json_mode ()) then
              HolbuildStatus.message_stderr ("holbuild: automatic project gc: " ^ project_gc_text counts ^ "\n")
            else ()
        | NONE => write_text (gc_state_path project) (Int.toString since_gc ^ "\n")
  end
  handle HolbuildProjectLock.Error msg => warn ("automatic gc failed: " ^ msg)
       | e => warn ("automatic gc failed: " ^ General.exnMessage e)

(* Factory modules have no on-disk module parents.  Once loaded their code
   is resident, so concurrent eviction only makes a later load use source.
   A store whose writer is filling it is skipped; a file is no store. *)
fun module_cache_families cache =
  List.map
    (fn path =>
       {mtime = modified_time path,
        evict = fn () =>
          let
            fun remove path =
              let val bytes = tree_bytes path
              in
                remove_tree path;
                if path_exists path then NONE else SOME bytes
              end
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
                     {path = Path.concat (path, module_store_writer_lock), obsolete_kind = NONE} of
                  NONE => NONE
                | SOME lock => (move_aside () before HolbuildFileLock.release lock)
                               handle e => (HolbuildFileLock.release lock; raise e)
          end})
    (HolbuildCache.children (HolbuildCache.theory_modules_dir cache))

(* A toolchain retired but not yet removed when its remover stopped. *)
fun toolchain_trash_family () =
  {mtime = Time.zeroTime,
   evict = fn () =>
     SOME (List.foldl
             (fn (path, freed) =>
                 let val bytes = tree_bytes path
                 in
                   HolbuildHolSharedCache.remove_unlocked_tree path;
                   if path_exists path then freed else freed + bytes
                 end)
             (0 : Position.int) (HolbuildHolSharedCache.toolchain_trash ()))}

(* A linked toolchain cache belongs to its target's owner, not this cap. *)
fun toolchains_owned_by_cache () =
  let val dir = HolbuildHolSharedCache.toolchains_dir ()
  in path_exists dir andalso not (Posix.FileSys.ST.isLink (Posix.FileSys.lstat dir)) end
  handle OS.SysErr _ => false

(* Follow other configured root aliases, but never links found inside a tree. *)
fun cache_root_bytes path = tree_bytes (FS.fullPath path) handle OS.SysErr _ => 0

fun cache_root_id path =
  case file_id path of
      NONE => "-"
    | SOME (dev, ino) =>
        SysWord.toString (Posix.FileSys.devToWord dev) ^ ":" ^
        SysWord.toString (Posix.FileSys.inoToWord ino)

fun worker_cache_roots cache =
  let
    fun tree path = {id = fn () => cache_root_id path, measure = fn () => cache_root_bytes path}
    fun toolchain_id () =
      let val path = HolbuildHolSharedCache.toolchains_dir ()
      in
        if (Posix.FileSys.ST.isLink (Posix.FileSys.lstat path) handle OS.SysErr _ => false)
        then "excluded" else cache_root_id path
      end
    fun toolchain_bytes () =
      if not (toolchains_owned_by_cache ()) then 0 else
        List.foldl (fn (path, total) => total + tree_bytes path)
                   (0 : Position.int) (HolbuildHolSharedCache.toolchain_trash ()) +
        List.foldl (fn (k, total) => total + tree_bytes (HolbuildHolSharedCache.entry_dir_for_key k))
                   (0 : Position.int) (HolbuildHolSharedCache.toolchain_keys ())
  in
    [tree (share_store cache), {id = toolchain_id, measure = toolchain_bytes},
     tree (HolbuildCache.actions_dir cache), tree (HolbuildCache.blobs_dir cache),
     tree (HolbuildCache.theory_modules_dir cache)]
  end

(* Evict least recently used families until the cache leaves reserve_bytes of
   room under limit_bytes. An action reuses a recent shared scan while the
   cache stays within limit_bytes, so the reserve absorbs growth between
   evictions instead of every action waiting on one; private checkpoints
   are always measured locally. Zero reserves scan live.
   With refresh, as after
   an action's result, scan only when the stamp is past half its life and no other process holds
   gc.lock, so that busy hosts keep the stamp fresh and actions seldom wait
   on a scan.
   With min_free_bytes > 0, files outside the cache count too: when the disk
   has less free (or under 65536 free inodes), the sweep evicts to the floor
   plus a buffer. A sweep that took that on marks its stamp floor-handled, so
   that siblings don't queue behind it, nor sweep again for the floor while
   the stamp is fresh when files the cap can't evict hold the disk below it. *)
fun enforce_worker_cache_cap {cache, checkpoint_root, limit_bytes, reserve_bytes, min_free_bytes, refresh} =
  let
    (* This worker's own: its checkpoints. *)
    fun private_bytes () = cache_root_bytes checkpoint_root
    val roots = worker_cache_roots cache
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
            NONE => 0
          | SOME {bytes = free, inodes} =>
              if free >= min_free_bytes andalso (case inodes of SOME n => n >= 65536 | NONE => true) then 0
              else
                let val buffer = gb_to_bytes 8
                in LargeInt.max (buffer, min_free_bytes + buffer - free) end
    fun parse_sizes [] = SOME []
      | parse_sizes (id :: bytes :: rest) =
          (case (IntInf.fromString bytes, parse_sizes rest) of
               (SOME bytes, SOME entries) => if bytes >= 0 then SOME ((id, bytes) :: entries) else NONE
             | _ => NONE)
      | parse_sizes _ = NONE
    val stamp_life = 60000000000 : LargeInt.int
    fun stamp_age () =
      (case String.tokens Char.isSpace (read_text state_path) of
           header :: measured :: _ =>
             if header <> state_header then NONE else
             Option.map (fn measured => Time.toNanoseconds (Time.now ()) - measured) (LargeInt.fromString measured)
         | _ => NONE)
      handle IO.Io _ => NONE
           | OS.SysErr _ => NONE
    fun recent_scan_fits private_bytes =
      reserve_bytes > 0 andalso
      (case String.tokens Char.isSpace (read_text state_path) of
           header :: measured :: floor_state :: entries =>
             (case (header = state_header, LargeInt.fromString measured, parse_sizes entries) of
                  (true, SOME measured, SOME entries) =>
                    let val age = Time.toNanoseconds (Time.now ()) - measured
                    in
                      age >= 0 andalso age < stamp_life andalso length entries = length roots andalso
                      sum (ListPair.map
                             (* A private root can differ while its siblings
                                are shared. Keep their hits without stamp churn. *)
                             (fn (({id = identify, measure}), (id, bytes)) =>
                                 if identify () = id then bytes else measure ())
                             (roots, entries)) + private_bytes () <= limit_bytes andalso
                      (floor_state = "floor-handled" orelse (floor_state = "floor-ok" andalso floor_deficit () = 0))
                    end
                | _ => false)
         | _ => false)
      handle IO.Io _ => false
           | OS.SysErr _ => false
    fun by_age families = sort_by_mtime_ascending (fn ({mtime, ...} : cache_family) => mtime) families
    (* Steps a sweep or its lock wait took, logged once so a slow cap or
       post-result refresh can be attributed. *)
    val steps : (string * LargeInt.int) list ref = ref []
    fun timed name f =
      let
        val start = Time.now ()
        val result = f ()
      in
        steps := !steps @ [(name, Time.toMilliseconds (Time.-(Time.now (), start)))];
        result
      end
    (* The bytes a family held can stay in use after it goes: a heap a
       checkpoint tree still links, or a sparse file's unallocated bytes. So
       once they cover a floor deficit, statvfs says whether the disk is back
       over the floor, and eviction goes on while it isn't. *)
    fun sweep floor_short goal total remaining =
      if total <= goal andalso not (floor_short ()) then total
      else
        case remaining of
            [] => total
          | ({evict, ...} : cache_family) :: rest =>
              let
                val freed =
                  evict () handle e => (warn ("worker cache eviction failed: " ^ General.exnMessage e); NONE)
              in
                sweep floor_short goal (total - Option.getOpt (freed, 0)) rest
              end
    fun measure_shared () =
      let
        val measured = Time.toNanoseconds (Time.now ())
        val ids = root_ids ()
      in
        {measured = measured, ids = ids, sizes = map (fn {measure, ...} => measure ()) roots}
      end
    fun publish floor_handled {measured, ids, sizes} =
      if ids <> root_ids () then remove_file state_path
      else write_text state_path
        (state_header ^ "\n" ^ LargeInt.toString measured ^ "\n" ^
         (if floor_handled then "floor-handled\n" else "floor-ok\n") ^
         String.concat (ListPair.map (fn (id, bytes) => id ^ " " ^ IntInf.toString bytes ^ "\n")
                                    (ids, sizes)))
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
          in
            if total <= goal then publish false shared
            else
              let
                (* Eviction can outlast the stamp's life. The fresh walk
                   only overestimates while it runs, so siblings within the
                   limit reuse it instead of waiting on gc.lock. Stamped
                   when the walk ends, so eviction gets the stamp's whole
                   life. *)
                val _ = publish (deficit > 0) {measured = Time.toNanoseconds (Time.now ()), ids = #ids shared,
                                 sizes = #sizes shared}
                val families =
                  timed "families" (fn () =>
                    let val (local_families, young_orphans) = local_cache_families cache
                    in
                      by_age ((if toolchains_owned_by_cache () then
                                 toolchain_trash_family () :: toolchain_cache_families () else []) @
                              checkpoint_cache_families (collect_checkpoint_families checkpoint_root) @
                              store_cache_families cache @ module_cache_families cache @
                              local_families) @ by_age young_orphans
                    end)
                fun floor_short () = deficit > 0 andalso floor_deficit () > 0
                val after = timed "evict" (fn () => sweep floor_short goal total families)
                val unmet = after > goal orelse floor_short ()
              in
                (* Measure again rather than publish an estimate derived from
                   the mixed private and shared freed total, so a waiter on
                   gc.lock reuses the result rather than repeating the scan.
                   Until then siblings keep reusing the pre-eviction walk. *)
                if after <= target then
                  (publish unmet (timed "rewalk" measure_shared);
                   if unmet then
                     warn ("the disk stays under the " ^ gb_decimal_text min_free_bytes ^
                           " GB free-space floor with the worker cache down to " ^ gb_decimal_text after ^
                           " GB of entries in use")
                   else ())
                else (remove_file state_path;
                      warn ("worker cache holds " ^ gb_decimal_text after ^ " GB of entries in use, over the " ^
                           gb_decimal_text target ^ " GB left under the cap after its reserve"))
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
  handle e => warn ("worker cache sweep failed: " ^ General.exnMessage e)

fun with_action_root_lock cache f =
  let
    val _ = ensure_dir cache
    val lock = HolbuildFileLock.acquire_exclusive_path_wait {path = Path.concat(cache, "action.lock")}
  in
    (f () before HolbuildFileLock.release lock)
    handle e => (HolbuildFileLock.release lock; raise e)
  end

(* exec-action --sweep-only: the sweep an action starts with, for a worker
   short of disk space that has no action to start. *)
fun sweep_worker_cache {limit_bytes, reserve_bytes, min_free_bytes} =
  let val cache = cache_root ()
  in
    with_action_root_lock cache (fn () =>
      enforce_worker_cache_cap
        {cache = cache, checkpoint_root = Path.concat(cache, "checkpoints"), limit_bytes = limit_bytes,
         reserve_bytes = reserve_bytes, min_free_bytes = min_free_bytes, refresh = false})
  end

fun phases_text sep unit phases =
  String.concatWith sep (map (fn (name, ms) => name ^ unit ^ LargeInt.toString ms) phases)

(* One entry per phase name, where it first ran: a phase run again (the
   hydrate of a load ahead that builds plain after all) adds its time, and
   a span keeps its earliest start and latest end.  The coordinator folds
   repeated names the same way, as releases before 0.14.72 send them. *)
fun merge_phases phases =
  let
    fun combine name (a, b) =
      if String.isSuffix "start" name then LargeInt.min (a, b)
      else if String.isSuffix "end" name then LargeInt.max (a, b)
      else a + b
    fun add ((name, ms), merged) =
      if List.exists (fn (n, _) => n = name) merged then
        map (fn (n, e) => if n = name then (n, combine name (e, ms)) else (n, e)) merged
      else merged @ [(name, ms)]
  in
    List.foldl add [] phases
  end

(* The phases in the "holbuild hol-phases" lines a theory child prints: the
   proof runtime's at exit (proof_runtime.sml), and the preload's after it
   saves the deps heap and after its loads (module_statistics_line).  Only
   the names the runtime prints are taken, with their values summed over
   the lines; a value that isn't a nonnegative integer is dropped.  Each
   line in which HOL says it refused a theory's module counts one
   holmodrefusedn.  holload runs from CHILD_START, when the child that
   wrote the log was admitted to start, to its first runtime install (the
   least holloadend: a runtime loaded again later prints its line first), less
   the preload's save (holsave in a line without holloadend); without a
   runtime install, to the script's start (holscriptstart, which the stage
   prints whether or not the script is instrumented).  holscript runs from
   that start to the exporter's (holscriptend), holexport from there to the
   theory's export (holexportend); the marks themselves aren't phases.
   Each runtime's line also marks when its last top-level part ended
   (holpartend) and when the exit began (holexitmark): a runtime loaded
   again later ends the earlier one's time, the gap to its install counted
   as holgap; holtail runs from the last runtime's holpartend to the exit,
   and holexit from there to CHILD_END, when the parent saw the child end.  The log is the child's, so it is read in bounded pieces and a line
   longer than a phases line could be is skipped.  Reading stops at the
   first report a worker appends to the log
   (HolbuildTheoryDiagnostics.worker_report): what follows is holbuild's
   report on the child's output, not that output, so no phases line there
   counts. *)
val hol_log_phase_names =
  ["holloadend", "holscriptstart", "holscriptend", "holexportend", "holpartend", "holexitmark",
   "holsalvage", "holleaves", "holrewind", "holtactics", "holprint", "holsave",
   "holgap", "holplan", "holreplay", "holresume",
   "holcompiledn", "holreplayedn", "holrewoundn", "holmodhitn", "holmodmissn", "holmodwriten",
   "srclib", "srclibn", "srcrt", "srcrtn", "srcthy", "srcthyn"]

fun hol_log_phases log_file child_start child_end =
  let
    val prefix = "holbuild hol-phases "
    val max_line = 4096
    fun phase item =
      case String.fields (fn c => c = #"=") item of
          [name, value] =>
            if List.exists (fn known => known = name) hol_log_phase_names andalso
               value <> "" andalso CharVector.all Char.isDigit value
            then Option.map (fn n => (name, n)) (LargeInt.fromString value)
            else NONE
        | _ => NONE
    fun parse line =
      if String.isPrefix prefix line then
        SOME (List.mapPartial phase (String.tokens Char.isSpace (String.extract (line, size prefix, NONE))))
      else if String.isPrefix "theory modules: " line andalso
              String.isSuffix ": module refused, loading from .dat" line
      then SOME [("holmodrefusedn", 1)]
      else NONE
    (* A line read so far: its first MAX_LINE characters, and whether it is
       longer. *)
    fun extend (text, long) piece =
      if size text + size piece <= max_line then (text ^ piece, long)
      else (text ^ String.substring (piece, 0, max_line - size text), true)
    fun add (text, long) found =
      case (if long then NONE else parse text) of SOME p => p :: found | NONE => found
    (* PENDING is the current line so far. *)
    fun read ins pending found =
      let val chunk = TextIO.inputN (ins, 65536)
      in
        if chunk = "" then rev (add pending found)
        else
          let
            val pieces = String.fields (fn c => c = #"\n") chunk
            fun lines [last] pending found = (SOME (extend pending last), found)
              | lines (piece :: rest) pending found =
                  let val line = extend pending piece
                  in
                    if HolbuildTheoryDiagnostics.worker_report (#1 line) then (NONE, found)
                    else lines rest ("", false) (add line found)
                  end
              | lines [] pending found = (SOME pending, found)
          in
            case lines pieces pending found of
                (SOME pending, found) => read ins pending found
              | (NONE, found) => rev found
          end
      end
    val lines =
      let val ins = TextIO.openIn log_file
      in (read ins ("", false) [] before TextIO.closeIn ins) handle e => (TextIO.closeIn ins; raise e) end
      handle IO.Io _ => []
    fun value name line = Option.map #2 (List.find (fn (n, _) => n = name) line)
    fun sum name lines = List.foldl (fn (line, total) => total + getOpt (value name line, 0)) 0 lines
    val loads = List.mapPartial (value "holloadend") lines
    val preload = List.filter (fn line => not (isSome (value "holloadend" line))) lines
    fun mark name = List.find (fn _ => true) (List.mapPartial (value name) lines)
    val script_start = mark "holscriptstart"
    val script_end = mark "holscriptend"
    fun span name (SOME from, SOME to) = if to >= from then [(name, to - from)] else []
      | span _ _ = []
    val load =
      case (loads, script_start, child_start) of
          (first :: rest, _, SOME start) =>
            let val ms = List.foldl LargeInt.min first rest - start - sum "holsave" preload
            in if ms >= 0 then [("holload", ms)] else [] end
        | ([], SOME first, SOME start) =>
            let val ms = first - start - sum "holsave" preload
            in if ms >= 0 then [("holload", ms)] else [] end
        | _ => []
    (* The runtimes' lines, in the order they were installed. *)
    fun insert (r, []) = [r]
      | insert (r, x :: xs) = if #1 r <= #1 x then r :: x :: xs else x :: insert (r, xs)
    val runtimes =
      List.foldl insert []
        (List.mapPartial
           (fn line =>
               case (value "holloadend" line, value "holpartend" line, value "holexitmark" line) of
                   (SOME install, SOME part_end, SOME exit) => SOME (install, part_end, exit)
                 | _ => NONE)
           lines)
    fun gaps ((_, part_end, _) :: (rest as (install, _, _) :: _)) =
          LargeInt.max (0, install - part_end) + gaps rest
      | gaps _ = 0
    val exit = List.foldl (fn ((_, _, e), m) => LargeInt.max (e, m)) 0 runtimes
    val tail =
      case List.rev runtimes of
          (_, part_end, _) :: _ =>
            [("holgap", gaps runtimes), ("holtail", LargeInt.max (0, exit - part_end))] @
            (case child_end of SOME ended => [("holexit", LargeInt.max (0, ended - exit))] | NONE => [])
        | [] => []
    val marks = ["holloadend", "holscriptstart", "holscriptend", "holexportend", "holpartend", "holexitmark"]
  in
    load @ span "holscript" (script_start, script_end) @ span "holexport" (script_end, mark "holexportend") @
    List.filter (fn (name, _) => not (List.exists (fn mark => mark = name) marks)) (List.concat lines) @ tail
  end

(* A failure message as one line of a result record: printable ASCII, every
   other character a space, at most 500 characters. *)
fun result_detail msg =
  String.map (fn c => if #" " <= c andalso c <= #"~" then c else #" ")
    (if size msg > 500 then String.substring (msg, 0, 500) else msg)

(* A failure without a log says why in detail=, the client's only
   diagnostic of it; one with a log has the message in the log.  An action
   that succeeded says there why its log upload failed, and why its
   pipelined attempt was given up (FALLBACK), which its log holds too. *)
(* PENDING: the action answers before it uploads the failed prefix it left
   (publication=pending), and its worker tells the coordinator when the
   upload ends. *)
fun result_text (spec_sha256, input_key) {status, failure, memory_cause, wall_ms, phases, peak, log, log_error, fallback,
                                          pending} =
  String.concatWith "\n"
    ([action_result_header,
      "spec=" ^ spec_sha256,
      "input-key=" ^ input_key,
      "status=" ^ status] @
     (if pending then ["publication=pending"] else []) @
     (case failure of
          NONE =>
            let
              val upload = case (log, log_error) of (NONE, SOME msg) => [msg] | _ => []
              (* A long reason leaves the upload error room. *)
              fun reason msg =
                if null upload orelse size msg <= 300 then msg else String.substring (msg, 0, 300)
            in
              case (case fallback of
                        SOME msg => ["pipelined attempt failed, built plain: " ^ reason msg]
                      | NONE => []) @ upload of
                  [] => []
                | details => ["detail=" ^ result_detail (String.concatWith "; " details)]
            end
        | SOME (kind, msg) =>
            ("failure=" ^ failure_name kind) ::
            (* The first for coordinators that know one only. *)
            (case kind of
                 InputMissing (missing :: more) =>
                   ("missing=" ^ missing) :: (if null more then [] else ["missing-more=" ^ String.concatWith "," more])
               | _ => []) @
            (case (kind, memory_cause) of
                 (MemoryFailure, SOME cause) => ["memory-cause=" ^ cause]
               | _ => []) @
            (case log of NONE => ["detail=" ^ result_detail msg] | SOME _ => [])) @
     (case peak of SOME mb => ["peak-rss-mb=" ^ Int.toString mb] | NONE => []) @
     ["wall-ms=" ^ LargeInt.toString wall_ms] @
     (if null phases then [] else ["phase-ms=" ^ phases_text "," ":" phases]) @
     (case log of SOME (sha, bytes) => ["log=" ^ sha ^ " " ^ bytes] | NONE => [])) ^ "\n"

(* A fleet action's build.log goes to the cache whole up to this size.  A
   longer one goes as its first log_head_bytes, a line saying how much was
   cut, and its last log_tail_bytes: a multi-GB log is refused by the cache,
   and a client restores every action log it is given. *)
val log_upload_limit = 64 * 1024 * 1024
val log_head_bytes = 16 * 1024 * 1024
val log_tail_bytes = log_upload_limit - log_head_bytes

fun write_truncated_log src dst =
  let
    val total = FS.fileSize src
    val marker =
      "\n... [holbuild: truncated " ^ Position.toString (total - Position.fromInt log_upload_limit) ^
      " bytes of " ^ Position.toString total ^ "-byte build log] ...\n"
    val fd = Posix.FileSys.openf (src, Posix.FileSys.O_RDONLY, Posix.FileSys.O.flags [])
    val out = BinIO.openOut dst
      handle e => (Posix.IO.close fd; raise e)
    fun copy 0 = ()
      | copy n =
          let val chunk = Posix.IO.readVec (fd, Int.min (n, 65536))
          in
            if Word8Vector.length chunk = 0 then ()
            else (BinIO.output (out, chunk); copy (n - Word8Vector.length chunk))
          end
  in
    (copy log_head_bytes;
     BinIO.output (out, Byte.stringToBytes marker);
     ignore (Posix.IO.lseek (fd, total - Position.fromInt log_tail_bytes, Posix.IO.SEEK_SET));
     copy log_tail_bytes;
     BinIO.closeOut out;
     Posix.IO.close fd)
    handle e => (BinIO.closeOut out handle _ => (); Posix.IO.close fd handle _ => (); raise e)
  end

fun exception_failure e =
  let val msg = General.exnMessage e
  in
    if String.isSubstring "No space left on device" msg then (DiskFailure, msg)
    else (InternalFailure, msg)
  end

(* Shared heaps and checkpoints (exec-action --share-heaps).

   A run's checkpoints are Poly/ML child states that name their parents by
   absolute path: each context checkpoint is a child of the one before it,
   back to the deps-loaded heap, whose parent is the toolchain's hol.state.
   A published checkpoint's manifest lists that chain by SHA-256: the heap,
   the spine between the heap and the checkpoint, and each checkpoint's
   records (.ok, with .meta and .prefix for a failed prefix), so a worker
   with the same cache root restores exactly those bytes at the same paths.

   The host store, CACHE/checkpoint-store/<heap>/<sha256>, keeps the files of
   each published heap and the checkpoints built on it, one directory per
   heap, and never writes one in place; the family's records/ holds this
   host's record of the failed prefix it left (local_record_path).  The
   action's checkpoint tree is its own: emptied before and after the action
   and filled from the store, its Poly/ML states by links to the store's
   files and its records by copies.
   The run never writes into a linked state: it removes or renames over one
   before saving its own (begin_replacement, advance_failed_prefix_checkpoint). *)

end
end

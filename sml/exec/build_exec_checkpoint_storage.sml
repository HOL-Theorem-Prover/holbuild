structure HolbuildBuildExecCheckpointStorage =
struct

local
  structure KV = HolbuildKVCodec
  structure FS = OS.FileSys
  structure Path = OS.Path
  structure Base = HolbuildBuildExecBase
  structure File = HolbuildFileUtil
in

fun stage_root_at root input_key = Path.concat(Path.concat(root, ".holbuild/stage"), input_key)

fun stage_dir (project : HolbuildProject.t) input_key = stage_root_at (Base.project_artifact_root project) input_key

fun current_log_dir root package logical =
  Path.concat(Path.concat(Path.concat(Path.concat(root, ".holbuild/logs"), "current"), package), logical)

fun current_build_log dir = Path.concat(dir, "build.log")
fun current_checkpoint_failure_log dir = Path.concat(dir, "instrumented-failure.log")
fun current_proof_trace_log dir = Path.concat(dir, "proof-trace.log")

fun staged_theory_file stage logical ext = Path.concat(Path.concat(stage, ".hol/objs"), logical ^ ext)
fun canonical_path path = Path.mkCanonical path handle Path.InvalidArc => path

fun drop_trailing_newline text =
  if size text > 0 andalso String.sub(text, size text - 1) = #"\n" then
    String.substring(text, 0, size text - 1)
  else text

fun read_holpath_name dir =
  let
    val path = Path.concat(dir, ".holpath")
    val text = Base.read_text path
    val trimmed = drop_trailing_newline text
  in
    if trimmed = "" orelse CharVector.exists Char.isSpace trimmed then NONE else SOME trimmed
  end
  handle _ => NONE

fun path_under_dir path dir =
  path <> dir andalso String.isPrefix (dir ^ "/") path

fun holpath_reference path dir name =
  if path_under_dir path dir then
    SOME ("$(" ^ name ^ ")/" ^ String.extract(path, size dir + 1, NONE))
  else NONE

fun holpath_stage_references path =
  let
    val canonical = canonical_path path
    fun loop dir refs =
      let
        val dir' = canonical_path dir
        val refs' =
          case read_holpath_name dir' of
              SOME name =>
                (case holpath_reference canonical dir' name of
                     SOME path_ref => path_ref :: refs
                   | NONE => refs)
            | NONE => refs
        val parent = Path.dir dir'
      in
        if parent = dir' then refs' else loop parent refs'
      end
  in
    loop (Path.dir canonical) []
  end

fun stage_dat_replacements stage logical final_dat =
  let val path = Path.concat(stage, logical ^ ".dat")
  in map (fn path_ref => (path_ref, final_dat)) (Base.unique_strings (path :: holpath_stage_references path)) end

fun default_checkpoint_root root = Path.concat(root, ".holbuild/checkpoints")

fun local_tool_cache_key () =
  if HolbuildActionSandbox.active () then NONE
  else Option.map HolbuildHash.string_sha256 (!Base.tool_cache_dir)

val tool_cache_family_suffix = ".tools-"

fun checkpoint_base_in checkpoint_root package relative_path =
  let
    val name =
      case local_tool_cache_key () of
          SOME key => relative_path ^ tool_cache_family_suffix ^ key
        | NONE => relative_path
  in
    Path.concat(Path.concat(checkpoint_root, package), name)
  end

fun checkpoint_base (project : HolbuildProject.t) node =
  checkpoint_base_in (default_checkpoint_root (Base.project_artifact_root project)) (HolbuildBuildPlan.package node)
    (HolbuildBuildPlan.relative_path node)

fun deps_checkpoint_root base = base ^ ".deps"

fun deps_loaded_path base deps_key =
  Path.concat(Path.concat(deps_checkpoint_root base, deps_key), "deps_loaded.save")

fun theorem_checkpoint_root base = base ^ ".theorems"

fun theorem_checkpoints_for_deps_root base deps_key =
  Path.concat(theorem_checkpoint_root base, deps_key)

fun declaration_checkpoints_for_deps_root base deps_key =
  Path.concat(base ^ ".decls", deps_key)

fun remove_theorem_checkpoints_for_deps base deps_key =
  Base.remove_tree (theorem_checkpoints_for_deps_root base deps_key)

fun remove_declaration_checkpoints_for_deps base deps_key =
  Base.remove_tree (declaration_checkpoints_for_deps_root base deps_key)

(* Delete these before deleting or replacing the deps parent.  A deps heap path
   is stable for a deps_key, so surviving descendants must never outlive
   deletion of that parent path. *)
fun remove_deps_checkpoint_descendants base deps_key =
  (remove_theorem_checkpoints_for_deps base deps_key;
   remove_declaration_checkpoints_for_deps base deps_key)

val path_exists = File.path_exists

fun list_children dir = map (fn name => Path.concat (dir, name)) (File.directory_names dir)
val children = HolbuildCache.children

fun file_size path = FS.fileSize path handle OS.SysErr _ => 0

fun measure_tree strict count path =
  let val st = Posix.FileSys.lstat path
  in
    if Posix.FileSys.ST.isLink st then 0
    else if Posix.FileSys.ST.isDir st then
      List.foldl (fn (child, total) => total + measure_tree strict count child)
        (0 : Position.int) (list_children path)
    else count st
  end
  handle e as OS.SysErr (msg, _) =>
    if not strict orelse File.missing_entry e then 0
    else raise Base.Error ("could not measure cache path " ^ path ^ ": " ^ msg)

fun tree_bytes_with count = measure_tree false count
val tree_bytes = tree_bytes_with Posix.FileSys.ST.size

fun modified_time path = FS.modTime path handle OS.SysErr _ => Time.zeroTime

fun file_id path =
  let val st = Posix.FileSys.stat path
  in SOME (Posix.FileSys.ST.dev st, Posix.FileSys.ST.ino st) end
  handle OS.SysErr _ => NONE

(* Linking a heap changes ctime without replacing it. *)
fun file_stamp path =
  let val st = Posix.FileSys.stat path
  in SOME (Posix.FileSys.ST.dev st, Posix.FileSys.ST.ino st, Posix.FileSys.ST.mtime st) end
  handle OS.SysErr _ => NONE

fun share_store cache = Path.concat(cache, "checkpoint-store")

fun state_toolchain base = FS.fullPath (Path.dir (Path.dir base))

fun same_state (a, b) = FS.compare (FS.fileId a, FS.fileId b) = EQUAL

fun state_ident path =
  let val st = Posix.FileSys.lstat path
  in if Posix.FileSys.ST.isReg st then SOME (HolbuildStatCache.ident_of_stat st) else NONE end
  handle OS.SysErr _ => NONE

fun same_state_ident path ident =
  case state_ident path of
      SOME current => HolbuildStatCache.same_ident (current, ident)
    | NONE => false

exception UnusableState of string

fun state_parent path =
  PolyML.SaveState.showParent path
  handle Fail msg => raise UnusableState ("could not read checkpoint parent from " ^ path ^ ": " ^ msg)

structure Attempt : sig
  type t
  val start : {persistent : bool, base : string, deps_key : string,
               theorems : HolbuildTheoryCheckpoints.checkpoint list,
               declarations : HolbuildTheoryCheckpoints.declaration_checkpoint list} -> t
  val confirm : t -> unit
  val confirmed : t -> bool
  val run : t -> (unit -> 'a) -> 'a
end =
struct
  type t = {accepted : bool ref, discard : unit -> unit}

  fun changed path =
    let
      val companions = List.filter (fn file => file <> path) (HolbuildCheckpointStore.checkpoint_file_paths path)
      fun stamp () = (file_stamp path, map state_ident companions)
      val before_run = stamp ()
    in fn () => stamp () <> before_run end

  fun watch paths =
    map (fn path => (path, changed path)) (Base.unique_strings (List.filter (fn path => path <> "") paths))

  fun changed_paths paths =
    List.mapPartial (fn (path, changed) => if changed () then SOME path else NONE) paths

  fun discard_contexts _ [] = ()
    | discard_contexts roots changed =
        let
          fun add (path, index) =
            if Posix.FileSys.ST.isDir (Posix.FileSys.lstat path) then List.foldl add index (list_children path)
            else if Base.has_suffix ".save" path then
              (case state_parent path of
                   SOME recorded =>
                     let val parent = canonical_path (Path.mkAbsolute {path = recorded, relativeTo = Path.dir path})
                     in Binarymap.insert (index, parent, path :: getOpt (Binarymap.peek (index, parent), [])) end
                 | NONE => index)
            else index
            handle OS.SysErr _ => index | UnusableState _ => index
          val children = List.foldl add (Binarymap.mkDict String.compare) roots
          fun visit (path, seen) =
            if Binaryset.member (seen, path) then seen
            else List.foldl visit (Binaryset.add (seen, path)) (getOpt (Binarymap.peek (children, path), []))
        in
          List.app Base.remove_checkpoint
            (Binaryset.listItems (List.foldl visit (Binaryset.empty String.compare) (map canonical_path changed)))
        end

  fun start {persistent, base, deps_key, theorems, declarations} : t =
    let
      val discard =
        if not persistent then fn () => ()
        else
          let
            val deps_loaded = deps_loaded_path base deps_key
            val deps_changed = changed deps_loaded
            val contexts = watch (map #context_path (theorems : HolbuildTheoryCheckpoints.checkpoint list) @
                                  map #context_path (declarations : HolbuildTheoryCheckpoints.declaration_checkpoint list))
            val prefixes = watch (map #failed_prefix_path theorems)
          in
            fn () =>
              if deps_changed () then
                (remove_deps_checkpoint_descendants base deps_key; Base.remove_checkpoint deps_loaded)
              else
                (discard_contexts
                   [theorem_checkpoints_for_deps_root base deps_key, declaration_checkpoints_for_deps_root base deps_key]
                   (changed_paths contexts);
                 List.app Base.remove_checkpoint (changed_paths prefixes))
          end
    in {accepted = ref false, discard = discard} end

  fun confirm ({accepted, ...} : t) = accepted := true
  fun confirmed ({accepted, ...} : t) = !accepted

  fun run (attempt as {discard, ...} : t) execute =
    let
      fun finish () = if confirmed attempt then () else discard ()
      val result = execute () handle e => (finish (); raise e)
    in result before finish () end
end

fun toolchain_binding state path ident =
  (state ^ ".toolchain", HolbuildKVCodec.render [String.toString path, HolbuildStatCache.ident_text ident])

fun matches_toolchain_binding scanned state path ident =
  not (HolbuildStatCache.racy_at scanned ident) andalso
  (let val (file, text) = toolchain_binding state path ident
   in Base.read_probe_sidecar_if_present file (size text) "invalid toolchain state binding" = SOME text end)
  handle Base.Error _ => false | IO.Io _ => false | OS.SysErr _ => false

fun bind_toolchain_state state path ident =
  let val (file, text) = toolchain_binding state path ident
  in HolbuildFileUtil.write_text_atomic file text end

fun owned_parent {family, holdir} child parent =
  case state_parent child of
      NONE => false
    | SOME recorded =>
        let
          val installed = String.isPrefix (holdir ^ "/") recorded
          val scanned = Time.toNanoseconds (Time.now ())
        in
          (Path.dir recorded = family orelse installed) andalso FS.fullPath recorded = recorded andalso
          (case state_ident recorded of
               SOME ident => same_state (recorded, parent) orelse
                 (installed andalso matches_toolchain_binding scanned parent recorded ident)
             | NONE => false)
        end

fun direct_checkpoint_leaf base [] = NONE
  | direct_checkpoint_leaf base (leaf :: parents) =
      let
        val family = FS.fullPath (Path.dir leaf)
        val paths = {family = family, holdir = state_toolchain base}
        fun in_family path = FS.fullPath path = Path.concat (family, Path.file path)
        fun regular path = in_family path andalso Posix.FileSys.ST.isReg (Posix.FileSys.lstat path)
        fun verified child [] = not (isSome (state_parent child))
          | verified child (parent :: rest) =
              regular parent andalso owned_parent paths child parent andalso verified parent rest
      in
        if regular leaf andalso verified leaf parents then SOME (FS.fullPath leaf) else NONE
      end
      handle UnusableState _ => NONE | OS.SysErr _ => NONE

(* An action holds a shared lease on each store family it uses until it
   exits, so no other container's cap sweep evicts the family meanwhile; a
   build holds one only while it places or adds a heap.  fcntl locks are
   dropped when the process closes any descriptor for the file, so a family
   is leased at most once per process, as toolchains are, with a count of its
   holders. *)
fun store_lease_path dir = dir ^ ".lease"

val store_leases = ref ([] : (string * HolbuildFileLock.t * int ref) list)
val store_leases_mutex = Mutex.mutex ()

fun with_store_leases f =
  (Mutex.lock store_leases_mutex;
   (f () handle e => (Mutex.unlock store_leases_mutex; raise e))
   before Mutex.unlock store_leases_mutex)

fun find_store_lease path = List.find (fn (held, _, _) => held = path) (!store_leases)

fun lease_store_family_using acquire store heap =
  let val path = store_lease_path (Path.concat(store, heap))
  in
    with_store_leases (fn () =>
      case find_store_lease path of
          SOME (_, _, holders) => (holders := !holders + 1; true)
        | NONE =>
            case acquire {path = path} of
                SOME lock => (store_leases := (path, lock, ref 1) :: !store_leases; true)
              | NONE => false)
  end

fun lease_store_family store heap =
  ignore (lease_store_family_using (SOME o HolbuildFileLock.acquire_shared_removable_wait) store heap)

val try_lease_store_family = lease_store_family_using HolbuildFileLock.try_acquire_shared_removable

fun release_store_family store heap =
  let val path = store_lease_path (Path.concat(store, heap))
  in
    with_store_leases (fn () =>
      case find_store_lease path of
          SOME (_, lock, holders) =>
            (holders := !holders - 1;
             if !holders > 0 then ()
             else
               (store_leases := List.filter (fn (held, _, _) => held <> path) (!store_leases);
                HolbuildFileLock.release lock))
        | NONE => ())
  end

fun with_store_family_lease store heap f =
  (lease_store_family store heap;
   (f () handle e => (release_store_family store heap; raise e))
   before release_store_family store heap)

val checked_index_prefix = "checked-"

(* Older workers skip entries ending in .lease when evicting families. *)
fun checked_index_store store = Path.concat (store, "checked-index.lease")
val completed_proofs_dir = "completed-proofs.lease"
fun completed_proofs_store store = Path.concat (store, completed_proofs_dir)

fun local_record_key index_key NONE = index_key
  | local_record_key index_key (SOME checkout) =
      HolbuildHash.string_sha256 (index_key ^ "\ncheckout=" ^ checkout ^ "\n")

fun checked_index_identity checkout {package, relative_path} =
  local_record_key (HolbuildHash.string_sha256 (KV.render ["package=" ^ package, "path=" ^ relative_path])) checkout

fun checked_generation strict dir =
  let val path = Path.concat (dir, "current")
  in
    if not (File.entry_exists strict path) then NONE
    else
      let
        val input = TextIO.openIn path
        fun read () =
          (ignore (TextIO.inputLine input);
           Option.mapPartial (KV.value "run" o drop_trailing_newline) (TextIO.inputLine input))
      in (read () before TextIO.closeIn input) handle e => (TextIO.closeIn input; raise e) end
  end

fun evicted_checked_generation strict dir =
  let val path = dir ^ ".generation"
  in if File.entry_exists strict path then SOME (Base.read_text path) else NONE end

fun is_checked_index_family dir = String.isPrefix checked_index_prefix (Path.file dir)

fun remove_store_family strict dir =
  (if is_checked_index_family dir then
     Option.app (fn generation =>
       if Option.getOpt (evicted_checked_generation strict dir, "") < generation
       then HolbuildFileUtil.write_text_atomic (dir ^ ".generation") generation else ()) (checked_generation strict dir)
   else ();
   (if strict then HolbuildRemoveTree.remove_strict else Base.remove_tree) dir)

fun lease_cleanup_error strict path e =
  if File.missing_entry e then ()
  else
    let val message = "could not reclaim checkpoint store lease at " ^ path ^ ": " ^ General.exnMessage e
    in if strict then raise Base.Error message else Base.warn message end

(* Removes a store family no process leases when ELIGIBLE () holds under the
   exclusive lease lock; the bytes freed, or NONE if kept. *)
fun evict_store_family_if strict eligible dir =
  let val lease = store_lease_path dir
  in
    with_store_leases (fn () =>
      if Option.isSome (find_store_lease lease) then NONE
      else
        case HolbuildFileLock.try_acquire_removable {path = lease}
             handle e as HolbuildFileLock.Error _ => if strict then raise e else NONE of
            NONE => NONE
          | SOME lock =>
              let
                fun evict () =
                  let
                    val measure = measure_tree strict Posix.FileSys.ST.size
                    fun fence_bytes () = if strict andalso is_checked_index_family dir then measure (dir ^ ".generation") else 0
                    val removed =
                      if eligible () then SOME (measure dir, fence_bytes ()) before remove_store_family strict dir
                      else NONE
                  in
                    if File.entry_exists strict dir then NONE
                    else
                      ((FS.remove lease handle e as OS.SysErr _ => lease_cleanup_error strict lease e);
                       Option.map (fn (bytes, previous_fence) => bytes + previous_fence - fence_bytes ()) removed)
                  end
              in
                (evict () before HolbuildFileLock.release lock)
                handle e => (HolbuildFileLock.release lock; raise e)
              end)
  end

fun evict_store_family strict dir = evict_store_family_if strict (fn () => true) dir

fun try_evict_store_family_if eligible dir =
  evict_store_family_if false eligible dir
  handle e => (Base.warn ("could not remove store family " ^ dir ^ ": " ^ General.exnMessage e); NONE)

fun store_directory strict dir =
  if strict then
    (Posix.FileSys.ST.isDir (Posix.FileSys.lstat dir)
     handle e as OS.SysErr _ => if File.missing_entry e then false else raise e)
  else File.is_dir dir

fun store_families strict store =
  List.filter (fn path => not (Base.has_suffix ".lease" path) andalso store_directory strict path)
              (HolbuildCache.children_of strict store)

fun evictable_store_families strict store =
  let val checked = checked_index_store store
  in
    store_families strict store @
    (if strict andalso not (store_directory true checked) then [] else store_families strict checked)
  end

fun reclaim_store_leases strict store =
  let
    val checked = checked_index_store store
    val checked_name = Path.file checked
    fun reclaim lease family =
      with_store_leases (fn () =>
        if Option.isSome (find_store_lease lease) orelse
           not (Posix.FileSys.ST.isReg (Posix.FileSys.lstat lease)) then ()
        else
          let
            fun open_file () = Posix.FileSys.openf (lease, Posix.FileSys.O_RDWR, Posix.FileSys.O.nonblock)
            fun reclaim_if_orphan _ = if File.entry_exists true family then () else FS.remove lease
          in
            ignore (HolbuildFileLock.with_regular_exclusive {path = lease, open_file = open_file} reclaim_if_orphan)
          end)
      handle e as OS.SysErr _ => lease_cleanup_error strict lease e
    fun sweep dir =
      let
        val children = HolbuildCache.children_of strict dir
                       handle e as OS.SysErr _ => (lease_cleanup_error strict dir e; [])
        val (leases, entries) = List.partition (String.isSuffix ".lease") children
        val present = Redblackset.addList (Redblackset.empty String.compare, entries)
        fun visit lease =
          let val family = Base.drop_suffix ".lease" lease
          in
            if Redblackset.member (present, family) orelse
               Path.file lease = checked_name orelse Path.file lease = completed_proofs_dir then ()
            else reclaim lease family
          end
      in List.app visit leases end
    val checked_exists = store_directory true checked
                        handle e as OS.SysErr _ => (lease_cleanup_error strict checked e; false)
  in
    sweep store;
    if checked_exists then sweep checked else ()
  end

(* How many links a host deps heap family's heap has: the store's own, and
   one per tree that holds it.  0 for other families. *)
fun store_heap_links dir =
  Posix.FileSys.ST.nlink (Posix.FileSys.stat (Path.concat(dir, "deps_loaded.save")))
  handle OS.SysErr _ => 0

(* Marked builds keep their probe points and private preloads under this prefix. *)
val probe_family_prefix = "probe-"

fun is_probe_family path = String.isPrefix probe_family_prefix (Path.file path)

(* A family no tree holds: a deps heap only the store links, or a probe
   family, which has none. *)
fun unlinked_store_family dir =
  case store_heap_links dir of
      1 => true
    | 0 => is_probe_family dir orelse is_checked_index_family dir
    | _ => false

fun try_evict_unlinked_store_family dir =
  try_evict_store_family_if (fn () => unlinked_store_family dir) dir

fun evict_to_budget needs_space evict (total : Position.int) remaining =
  if not (needs_space total) then total
  else
    case remaining of
        [] => total
      | family :: rest =>
          evict_to_budget needs_space evict (total - getOpt (evict family, 0)) rest

fun shared_file_id path =
  let val st = Posix.FileSys.stat path
  in
    if Posix.FileSys.ST.nlink st >= 2 then
      SOME (Posix.FileSys.ST.dev st, Posix.FileSys.ST.ino st)
    else NONE
  end
  handle OS.SysErr _ => NONE

fun base_deps_loaded_paths base =
  map (fn dir => Path.concat(dir, "deps_loaded.save")) (children (deps_checkpoint_root base))

(* When removing worktree deps_loaded.save files leaves a shared store family
   with only the store's own link (st_nlink = 1) and no active lease, evict
   that store family immediately so checkpoint cleanup frees disk blocks. *)
fun with_unlinked_store_eviction deps_paths remove =
  let
    val shared_ids =
      if HolbuildActionSandbox.active () then [] else List.mapPartial shared_file_id deps_paths
    val () = remove ()
    fun matches_removed dir =
      store_heap_links dir = 1 andalso
      case file_id (Path.concat(dir, "deps_loaded.save")) of
          SOME id => List.exists (fn removed_id => removed_id = id) shared_ids
        | NONE => false
    fun evict_if_orphaned dir =
      if matches_removed dir then
        ignore (try_evict_store_family_if (fn () => matches_removed dir) dir)
      else ()
  in
    if null shared_ids then ()
    else
      (List.app evict_if_orphaned (store_families false (share_store (HolbuildCache.cache_root ())))
       handle e => Base.warn ("could not evict unlinked store heap: " ^ General.exnMessage e))
  end

fun remove_deps_checkpoint_family base deps_key deps_loaded =
  with_unlinked_store_eviction [deps_loaded] (fn () =>
    (remove_deps_checkpoint_descendants base deps_key;
     Base.remove_checkpoint deps_loaded))

fun remove_checkpoint_family base =
  with_unlinked_store_eviction (base_deps_loaded_paths base) (fn () =>
    Base.remove_trees [base ^ ".theorems", base ^ ".decls", base ^ ".deps"])

fun contains_failed_prefix_ok path =
  if not (path_exists path) then false
  else if FS.isDir path handle OS.SysErr _ => false then
    List.exists contains_failed_prefix_ok (children path)
  else Base.has_suffix "_failed_prefix.save.ok" path andalso path_exists (Base.drop_suffix ".ok" path)

fun node_has_failed_prefix_checkpoint project node =
  contains_failed_prefix_ok (theorem_checkpoint_root (checkpoint_base project node))

fun retention_cutoff days =
  if days < 0 then raise Base.Error "retention days must be non-negative"
  else Time.-(Time.now(), Time.fromSeconds (IntInf.fromInt (days * 86400)))

fun remove_stale_children cutoff dir =
  List.foldl
    (fn (path, removed) =>
        if (Time.<(FS.modTime path, cutoff) handle OS.SysErr _ => false)
        then (Base.remove_tree path; removed + 1)
        else removed)
    0
    (children dir)

fun env_bool name default =
  case OS.Process.getEnv name of
      SOME "1" => true
    | SOME "true" => true
    | SOME "yes" => true
    | SOME "0" => false
    | SOME "false" => false
    | SOME "no" => false
    | _ => default

fun with_project_lock project command f =
  HolbuildProjectLock.with_lock project command f
  handle HolbuildProjectLock.Error msg => raise Base.Error msg

fun project_state_dir (project : HolbuildProject.t) name =
  Path.concat(Path.concat(Base.project_artifact_root project, ".holbuild"), name)

fun remove_empty_dirs dir =
  if not (path_exists dir) orelse not (FS.isDir dir handle OS.SysErr _ => false) then ()
  else
    (List.app remove_empty_dirs (children dir);
     (FS.rmDir dir handle OS.SysErr _ => ()))

(* A base names a file in its directory, never the directory or its parent. *)
fun family_name name = name <> "" andalso name <> "." andalso name <> ".."

val checkpoint_save_suffixes = HolbuildCheckpointStore.checkpoint_file_paths ""

fun checkpoint_save_artifact_base path =
  let
    val suffix =
      case List.find (fn suffix => Base.has_suffix (".save" ^ suffix) path) checkpoint_save_suffixes of
          SOME suffix => SOME suffix
        | NONE => List.find (fn suffix => Base.has_suffix suffix path) [".meta", ".prefix", ".steps"]
    fun base_for suffix =
      let val base = Base.drop_suffix suffix path
      in if family_name (Path.file base) then SOME base else NONE end
  in
    Option.mapPartial base_for suffix
  end

fun checkpoint_clean_artifact path = Option.isSome (checkpoint_save_artifact_base path)

val checkpoint_family_dir_suffixes = [".theorems", ".decls", ".deps"]

fun checkpoint_marker_base path =
  let val name = Path.file path
  in
    case List.find (fn suffix => Base.has_suffix suffix name andalso family_name (Base.drop_suffix suffix name))
                   checkpoint_family_dir_suffixes of
        SOME suffix => SOME (Path.concat(Path.dir path, Base.drop_suffix suffix name))
      | NONE => NONE
  end

fun tool_cache_checkpoint_families base =
  let
    val prefix = base ^ tool_cache_family_suffix
    fun matches family =
      String.isPrefix prefix family andalso
      HolbuildHash.valid_sha256 (String.extract (family, size prefix, NONE))
    val families = List.filter matches (List.mapPartial checkpoint_marker_base (children (Path.dir base)))
  in
    Binaryset.listItems (Binaryset.addList (Binaryset.empty String.compare, families))
  end

fun checkpoint_family_base root path =
  let
    fun marker_base current =
      if canonical_path current = root then NONE
      else
        case checkpoint_marker_base current of
            SOME base => SOME base
          | NONE =>
              let val parent = Path.dir current
              in if parent = current then NONE else marker_base parent end
  in
    case marker_base path of
        SOME base => SOME base
      | NONE => checkpoint_save_artifact_base path
  end

fun checkpoint_family_dirs base = map (fn suffix => base ^ suffix) checkpoint_family_dir_suffixes

fun checkpoint_family_artifact_roots base =
  checkpoint_family_dirs base @ HolbuildCheckpointStore.checkpoint_file_paths base

fun remove_checkpoint_family_base_without_store_eviction strict base =
  let
    val remove_tree = if strict then HolbuildRemoveTree.remove_strict else Base.remove_tree
    val remove_file = if strict then HolbuildRemoveTree.strict Base.remove_file else Base.remove_file
  in
    List.app remove_tree (checkpoint_family_dirs base);
    HolbuildCheckpointStore.remove_checkpoint_with remove_file base
  end

fun remove_checkpoint_family_base base =
  with_unlinked_store_eviction (base_deps_loaded_paths base)
    (fn () => remove_checkpoint_family_base_without_store_eviction false base)

type checkpoint_family = {base : string, mtime : Time.time, bytes : Position.int}

fun note_checkpoint_full_scan () =
  case OS.Process.getEnv "HOLBUILD_CHECKPOINT_SCAN_COUNTER" of
      NONE => ()
    | SOME path =>
        let
          val _ = Base.ensure_parent path
          val out = TextIO.openAppend path
        in
          TextIO.output(out, "scan\n");
          TextIO.closeOut out
        end
        handle _ => ()

fun collect_checkpoint_families_from strict dir paths =
  let
    val root = canonical_path dir
    fun add_artifact base st (families, order) =
      let
        val mtime = Posix.FileSys.ST.mtime st
        val bytes = Posix.FileSys.ST.size st
        val (family, order) =
          case Redblackmap.peek (families, base) of
              NONE => ({base = base, mtime = mtime, bytes = bytes}, base :: order)
            | SOME (previous : checkpoint_family) =>
                ({base = base, mtime = if Time.<(#mtime previous, mtime) then mtime else #mtime previous,
                  bytes = #bytes previous + bytes}, order)
      in
        (Redblackmap.insert (families, base, family), order)
      end
    fun collect path families =
      (let val st = Posix.FileSys.lstat path
       in
         if Posix.FileSys.ST.isLink st then families
         else if Posix.FileSys.ST.isDir st then
           List.foldl (fn (child, acc) => collect child acc) families (list_children path)
         else if checkpoint_clean_artifact path then
           (case checkpoint_family_base root path of
                SOME base => add_artifact base st families
              | NONE => families)
         else families
       end
       handle e as OS.SysErr _ => if not strict orelse File.missing_entry e then families else raise e)
    val (families, order) = List.foldl (fn (path, acc) => collect path acc)
      (Redblackmap.mkDict String.compare, []) paths
  in
    List.foldl (fn (base, acc) => Redblackmap.find (families, base) :: acc) [] order
  end

fun collect_checkpoint_family base =
  List.find (fn ({base = family_base, ...} : checkpoint_family) => family_base = base)
            (collect_checkpoint_families_from false (Path.dir base) (checkpoint_family_artifact_roots base))

fun collect_checkpoint_families_for_sweep strict dir =
  (note_checkpoint_full_scan ();
   collect_checkpoint_families_from strict dir
     (list_children dir handle e as OS.SysErr _ => if not strict orelse File.missing_entry e then [] else raise e))

val collect_checkpoint_families = collect_checkpoint_families_for_sweep false

fun total_checkpoint_bytes families =
  List.foldl (fn ({bytes, ...} : checkpoint_family, total) => total + bytes) (0 : Position.int) families

type checkpoint_index =
  {dir : string,
   families : checkpoint_family list,
   total_bytes : Position.int}

(* Version two invalidates indexes written by builds predating the dirty-marker
   persistence fixes.  Such an index can look syntactically valid while naming
   families that were already evicted and omitting all of the current families. *)
val checkpoint_index_header = "holbuild-checkpoint-index-v2"

fun checkpoint_index_path dir = Path.concat(dir, ".index-v2")

fun checkpoint_index_dirty_path dir = Path.concat(dir, ".index-dirty")

fun checkpoint_index_with_families dir families =
  {dir = dir, families = families, total_bytes = total_checkpoint_bytes families}

fun sorted_families_by_base families =
  let
    fun insert x [] = [x]
      | insert (x as {base = x_base, ...} : checkpoint_family)
               ((y as {base = y_base, ...} : checkpoint_family) :: rest) =
          if x_base <= y_base then x :: y :: rest else y :: insert x rest
  in
    List.foldl (fn (family, sorted) => insert family sorted) [] families
  end

fun remove_index_family ({dir, families, ...} : checkpoint_index) base =
  checkpoint_index_with_families
    dir
    (List.filter (fn ({base = family_base, ...} : checkpoint_family) => family_base <> base) families)

fun insert_index_family ({dir, families, ...} : checkpoint_index)
                        (family as {base, ...} : checkpoint_family) =
  checkpoint_index_with_families
    dir
    (family :: List.filter (fn ({base = family_base, ...} : checkpoint_family) => family_base <> base) families)

fun checkpoint_family_root_exists base =
  List.exists path_exists (checkpoint_family_artifact_roots base)

(* Discover checkpoint family topology without measuring artifact sizes.  Marker
   directories can contain thousands of heap segments, so stop as soon as one
   checkpoint artifact proves that the family is non-empty.  Loose save
   files also count towards retention budgets. *)
fun checkpoint_tree_has_artifact path =
  let val st = Posix.FileSys.lstat path
  in
    if Posix.FileSys.ST.isLink st then false
    else if Posix.FileSys.ST.isDir st then List.exists checkpoint_tree_has_artifact (list_children path)
    else checkpoint_clean_artifact path
  end
  handle OS.SysErr _ => false

fun checkpoint_family_bases_on_disk root =
  let
    fun walk path bases =
      (let val st = Posix.FileSys.lstat path
       in
         if Posix.FileSys.ST.isLink st then bases
         else if Posix.FileSys.ST.isDir st then
           (case checkpoint_marker_base path of
                SOME base => if checkpoint_tree_has_artifact path then Binaryset.add (bases, base) else bases
              | NONE => List.foldl (fn (child, acc) => walk child acc) bases (list_children path))
         else
           (case checkpoint_save_artifact_base path of
                SOME base => Binaryset.add (bases, base)
              | NONE => bases)
       end
       handle OS.SysErr _ => bases)
  in
    Binaryset.listItems (List.foldl (fn (child, bases) => walk child bases)
      (Binaryset.empty String.compare) (children root))
  end

fun merge_checkpoint_family_measurements index measurements =
  List.foldl
    (fn ((base, family_opt), acc) =>
        case family_opt of
            NONE => remove_index_family acc base
          | SOME family =>
              if checkpoint_family_root_exists base then insert_index_family acc family
              else remove_index_family acc base)
    index
    measurements

fun parse_index_family_line line =
  case String.fields (fn c => c = #"\t") line of
      ["family", base_text, mtime_text, bytes_text] =>
        (case (String.fromString base_text,
               IntInf.fromString mtime_text,
               IntInf.fromString bytes_text) of
             (SOME base, SOME mtime_nanos, SOME bytes) =>
               if bytes < 0 then NONE
               else SOME ({base = base, mtime = Time.fromNanoseconds mtime_nanos, bytes = bytes} : checkpoint_family)
           | _ => NONE)
    | _ => NONE

fun read_checkpoint_index dir =
  let
    val lines = KV.lines (Base.read_text (checkpoint_index_path dir))
    fun parse_families rows families =
      case rows of
          [] => SOME (rev families)
        | line :: rest =>
            (case parse_index_family_line line of
                 SOME (family as {base, ...} : checkpoint_family) =>
                   if path_under_dir base dir andalso not (List.exists (fn f => #base f = base) families) then
                     parse_families rest (family :: families)
                   else NONE
               | NONE => NONE)
  in
    case lines of
        header :: root_line :: rest =>
          if header <> checkpoint_index_header then NONE
          else
            (case Option.mapPartial String.fromString (KV.value "root" root_line) of
                 SOME root =>
                   if root <> dir then NONE
                   else
                     let
                       val rows =
                         case rest of
                             created_by :: family_rows =>
                               if String.isPrefix "created_by=" created_by then family_rows else rest
                           | [] => []
                     in
                       Option.map (checkpoint_index_with_families dir) (parse_families rows [])
                     end
               | NONE => NONE)
      | _ => NONE
  end
  handle _ => NONE

fun checkpoint_index_text ({dir, families, ...} : checkpoint_index) =
  let
    fun family_line ({base, mtime, bytes} : checkpoint_family) =
      String.concat
        ["family\t", String.toString base, "\t",
         IntInf.toString (Time.toNanoseconds mtime), "\t",
         IntInf.toString bytes]
  in
    KV.render
      ([checkpoint_index_header,
        "root=" ^ String.toString dir,
        "created_by=holbuild"] @ map family_line (sorted_families_by_base families))
  end

fun write_checkpoint_index_atomically (index as {dir, ...} : checkpoint_index) =
  let
    val path = checkpoint_index_path dir
    val tmp = Path.concat(dir, ".index-v2.tmp")
    val _ = Base.ensure_parent path
    val output = TextIO.openOut tmp
      handle e => raise Base.Error ("could not write " ^ path ^ ": " ^ General.exnMessage e)
    fun close_output () = TextIO.closeOut output handle _ => ()
  in
    (HolbuildBoundedOutput.text (output, checkpoint_index_text index);
     TextIO.closeOut output;
     Base.rename_replace {old = tmp, new = path})
    handle e => (close_output (); Base.remove_file tmp; raise e)
  end

fun rebuild_checkpoint_index dir =
  checkpoint_index_with_families dir (collect_checkpoint_families dir)

fun checkpoint_index_covers_disk
      ({dir, families, ...} : checkpoint_index) =
  let
    val indexed =
      List.foldl
        (fn ({base, ...} : checkpoint_family, bases) => Binaryset.add (bases, base))
        (Binaryset.empty String.compare)
        families
  in
    List.all (fn base => Binaryset.member (indexed, base))
             (checkpoint_family_bases_on_disk dir)
  end

fun load_or_rebuild_checkpoint_index dir =
  case read_checkpoint_index dir of
      SOME index => if List.all (checkpoint_family_root_exists o #base) (#families index) andalso
                       checkpoint_index_covers_disk index then index
                    else rebuild_checkpoint_index dir
    | NONE => rebuild_checkpoint_index dir

fun gb_decimal_text bytes =
  let
    val tenths = (bytes * 10 + 536870912) div 1073741824
    val whole = tenths div 10
    val frac = tenths mod 10
  in
    IntInf.toString whole ^ "." ^ IntInf.toString frac
  end

fun sort_by_mtime_ascending (mtime_of : 'a -> Time.time) families =
  let
    fun split xs =
      let
        fun loop left right rest =
          case rest of
              [] => (left, right)
            | [x] => (x :: left, right)
            | x :: y :: more => loop (x :: left) (y :: right) more
      in
        loop [] [] xs
      end
    fun merge left right =
      case (left, right) of
          ([], _) => right
        | (_, []) => left
        | (x :: xs, y :: ys) =>
            if Time.<=(mtime_of x, mtime_of y) then x :: merge xs right
            else y :: merge left ys
    fun sort xs =
      case xs of
          [] => []
        | [_] => xs
        | _ =>
            let val (left, right) = split xs
            in merge (sort left) (sort right) end
  in
    sort families
  end

fun remove_stale_checkpoint_families cutoff dir =
  if not (path_exists dir) then 0
  else
    let
      fun remove_if_stale ({base, mtime, ...} : checkpoint_family, removed) =
        if Time.<(mtime, cutoff) then
          (remove_checkpoint_family_base base; removed + 1)
        else removed
      val removed = List.foldl remove_if_stale 0 (collect_checkpoint_families dir)
      val _ = remove_empty_dirs dir
    in
      removed
    end

val default_max_checkpoints_gb = 5

fun gb_to_bytes gb = IntInf.fromInt gb * 1073741824

fun string_member x xs = List.exists (fn y => x = y) xs

type checkpoint_eviction =
  {before_bytes : IntInf.int, after_bytes : IntInf.int,
   max_bytes : IntInf.int, evicted : int}

fun evict_from_index_excluding (index as {dir, families, total_bytes} : checkpoint_index)
                               max_bytes protected_bases =
  let
    val before_bytes = total_bytes
    val evictable = List.filter (fn ({base, ...} : checkpoint_family) =>
                                    not (string_member base protected_bases)) families
    val sorted = sort_by_mtime_ascending #mtime evictable
    fun evict remaining freed removed removed_bases =
      case remaining of
          [] => (freed, removed, removed_bases)
        | ({base, bytes, ...} : checkpoint_family) :: rest =>
            let
              val _ = remove_checkpoint_family_base base
            in
              if checkpoint_family_root_exists base then
                (Base.warn ("could not completely evict checkpoint family: " ^ base);
                 evict rest freed removed removed_bases)
              else
                let
                  val freed' = freed + bytes
                  val removed' = removed + 1
                  val removed_bases' = base :: removed_bases
                in
                  if before_bytes - freed' <= max_bytes then
                    (freed', removed', removed_bases')
                  else evict rest freed' removed' removed_bases'
                end
            end
    val over_budget = not (max_bytes <= 0 orelse before_bytes <= max_bytes)
    val (freed, evicted, removed_bases) =
      if over_budget then evict sorted 0 0 [] else (0 : Position.int, 0, [])
    val families' =
      List.filter (fn ({base, ...} : checkpoint_family) => not (string_member base removed_bases)) families
    val after_bytes = before_bytes - freed
    val index' = {dir = dir, families = families', total_bytes = after_bytes}
  in
    (index', {before_bytes = before_bytes, after_bytes = after_bytes,
              max_bytes = max_bytes, evicted = evicted})
  end

fun checkpoint_eviction_text ({before_bytes, after_bytes, max_bytes, evicted} : checkpoint_eviction) =
  "checkpoint_gb_before=" ^ gb_decimal_text before_bytes ^
  " checkpoint_gb_after=" ^ gb_decimal_text after_bytes ^
  " checkpoint_max_gb=" ^ gb_decimal_text max_bytes ^
  " checkpoint_bytes_before=" ^ IntInf.toString before_bytes ^
  " checkpoint_bytes_after=" ^ IntInf.toString after_bytes ^
  " checkpoint_max_bytes=" ^ IntInf.toString max_bytes ^
  " evicted=" ^ Int.toString evicted

fun gc_state_path project = project_state_dir project "gc.state"

type project_gc_counts =
  {stage : int, logs : int, action_specs : int, run_specs : int, checkpoints : int,
   checkpoint_bytes_initial : Position.int, eviction : checkpoint_eviction}

(* One full project collection; the caller holds the project lock. Work done
   while it runs counts towards the next automatic GC. *)
fun collect_project project days max_checkpoints_gb : project_gc_counts =
  let
    val _ = Base.write_text (gc_state_path project) "0\n"
    val cutoff = retention_cutoff days
    val checkpoint_dir = project_state_dir project "checkpoints"
    val checkpoint_bytes_initial = total_checkpoint_bytes (collect_checkpoint_families checkpoint_dir)
    val stage = remove_stale_children cutoff (project_state_dir project "stage")
    val logs = remove_stale_children cutoff (project_state_dir project "logs")
    (* Specs left by action-spec, run-action --export-only, an interrupted
       remote build, or a holbuild that kept every spec it uploaded. *)
    val action_specs =
      remove_stale_children cutoff (project_state_dir project "action-specs") +
      remove_stale_children cutoff (project_state_dir project "action-deps")
    val run_specs = remove_stale_children cutoff (project_state_dir project "run-specs")
    val checkpoints = remove_stale_checkpoint_families cutoff checkpoint_dir
    val (_, eviction) =
      evict_from_index_excluding (rebuild_checkpoint_index checkpoint_dir) (gb_to_bytes max_checkpoints_gb) []
    val _ = write_checkpoint_index_atomically (rebuild_checkpoint_index checkpoint_dir)
    val _ = Base.remove_file (checkpoint_index_dirty_path checkpoint_dir)
  in
    {stage = stage, logs = logs, action_specs = action_specs, run_specs = run_specs, checkpoints = checkpoints,
     checkpoint_bytes_initial = checkpoint_bytes_initial, eviction = eviction}
  end

fun project_gc_text ({stage, logs, action_specs, run_specs, checkpoints, checkpoint_bytes_initial, eviction}
                     : project_gc_counts) =
  "removed stage=" ^ Int.toString stage ^
  " logs=" ^ Int.toString logs ^
  " action_specs=" ^ Int.toString action_specs ^
  " run_specs=" ^ Int.toString run_specs ^
  " checkpoints=" ^ Int.toString checkpoints ^
  " checkpoint_gb_initial=" ^ gb_decimal_text checkpoint_bytes_initial ^
  " checkpoint_bytes_initial=" ^ IntInf.toString checkpoint_bytes_initial ^
  " " ^ checkpoint_eviction_text eviction

fun clean_project project days max_checkpoints_gb =
  print ("project clean: " ^ project_gc_text (collect_project project days max_checkpoints_gb) ^ "\n")

fun file_exists path = FS.access(path, [FS.A_READ]) handle OS.SysErr _ => false

fun checkpoint_exists path = file_exists path andalso file_exists (Base.checkpoint_ok_path path)

fun hol_file_sha1 path =
  if HolbuildHash.large_file path then
    case HolbuildHash.external_hash "sha1sum" (HolbuildHash.valid_hex 40) path of
        SOME hash => hash
      | NONE => SHA1_ML.sha1_file {filename = path}
  else SHA1_ML.sha1_file {filename = path}

fun installed_parent_matches holdir (parent, hash) =
  Path.file parent = parent andalso
  (let
     val stem = Path.concat (holdir, "sigobj/" ^ parent ^ "Theory")
     val direct = stem ^ ".dat"
     val data = if file_exists direct then direct
                else Path.base (FS.realPath (stem ^ ".uo")) ^ ".dat"
   (* Installed HOL records the SHA-1 of the data file itself. *)
   in hol_file_sha1 data = hash end
   handle IO.Io _ => false | OS.SysErr _ => false)

(* The hash literal of a generated Theory.sml: `hash =` and a quoted
   SHA-1, the only such literal in the file. *)
fun theory_sml_hash_literal text =
  let
    val (_, rest) = Substring.position "hash =" (Substring.full text)
    val quoted = Substring.dropl Char.isSpace (Substring.triml (size "hash =") rest)
  in
    if Substring.isEmpty rest then NONE
    else if Substring.size quoted > 41 andalso Substring.sub (quoted, 0) = #"\"" andalso
            Substring.sub (quoted, 41) = #"\"" andalso
            HolbuildTheoryCacheManifest.valid_sha1_text
              (Substring.string (Substring.slice (quoted, 1, SOME 40)))
    then SOME (Substring.string (Substring.slice (quoted, 1, SOME 40)))
    else NONE
  end

fun read_theory_sml_hash_literal path =
  theory_sml_hash_literal (Base.read_prefix (Option.isSome o theory_sml_hash_literal) path)

(* A theory's .dat is known by the hash its Theory.sml carries, which is
   what its children record for it and what HOL's link_parents compares:
   the digest of the data without its proof-dependent parts (the runtime's
   normalize_theory_export), or the file's SHA-1 for a theory exported
   without it.  Any other file hashes as it is. *)
fun hol_dat_hash path =
  let
    val literal =
      if Base.has_suffix ".dat" path then
        read_theory_sml_hash_literal (Base.drop_suffix ".dat" path ^ ".sml")
        handle IO.Io _ => NONE
      else NONE
  in
    case literal of SOME hash => hash | NONE => hol_file_sha1 path
  end

fun written_dat_hash path sml_text =
  case theory_sml_hash_literal sml_text of SOME hash => hash | NONE => hol_file_sha1 path

type file_hash_cache = {entries : (string, string) Binarymap.dict ref, mutex : Mutex.mutex}

fun new_file_hash_cache () =
  {entries = ref (Binarymap.mkDict String.compare), mutex = Mutex.mutex ()}

fun with_file_hash_cache_lock (cache : file_hash_cache) f =
  (Mutex.lock (#mutex cache); f () before Mutex.unlock (#mutex cache))
  handle e => (Mutex.unlock (#mutex cache); raise e)

(* Only successful hashes are memoized.  A failed hash (missing/unreadable file)
   returns NONE but is not stored, so a transient failure is retried on the next
   lookup rather than poisoning every later up-to-date check of the same path. *)
fun cached_file_hash (cache : file_hash_cache) path =
  case with_file_hash_cache_lock cache
         (fn () => Binarymap.peek (!(#entries cache), path)) of
      SOME hash => SOME hash
    | NONE =>
        (case (SOME (hol_dat_hash path) handle _ => NONE) of
             NONE => NONE
           | SOME hash =>
               with_file_hash_cache_lock cache
                 (fn () =>
                     case Binarymap.peek (!(#entries cache), path) of
                         SOME existing => SOME existing
                       | NONE =>
                           (#entries cache := Binarymap.insert (!(#entries cache), path, hash);
                            SOME hash)))

fun invalidate_cached_file_hash (cache : file_hash_cache) path =
  with_file_hash_cache_lock cache
    (fn () =>
        case Binarymap.peek (!(#entries cache), path) of
            NONE => ()
          | SOME _ => #entries cache := #1 (Binarymap.remove (!(#entries cache), path)))

fun sort_strings xs =
  let
    fun insert x [] = [x]
      | insert x (y :: ys) =
          if String.compare(x, y) = LESS then x :: y :: ys else y :: insert x ys
  in
    List.foldl (fn (x, acc) => insert x acc) [] xs
  end

fun expand_input plan node decl =
  #files (HolbuildBuildPlan.expand_input plan node decl)
  handle HolbuildBuildPlan.Error msg => raise Base.Error msg

fun extra_dep_lines plan node (decl as (label, _, name)) =
  let val expanded = sort_strings (map (fn (rel, abs) => rel ^ "@" ^ HolbuildHash.file_sha256 abs) (expand_input plan node decl))
  in (label ^ "_decl=" ^ name) :: map (fn s => label ^ "=" ^ s) expanded end

fun current_metadata path = SOME (Base.read_text path) handle IO.Io _ => NONE

end
end

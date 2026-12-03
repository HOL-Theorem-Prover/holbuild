structure HolbuildBuildExecCheckpointStorage =
struct
local
  open HolbuildBuildExecBase
in
fun stage_root_at root input_key = Path.concat(Path.concat(root, ".holbuild/stage"), input_key)

fun stage_dir (project : HolbuildProject.t) input_key = stage_root_at (project_artifact_root project) input_key

(* A theory's latest child logs, under its action root. *)
fun current_log_dir root package logical =
  Path.concat(Path.concat(Path.concat(Path.concat(root, ".holbuild/logs"), "current"), package), logical)

fun current_build_log dir = Path.concat(dir, "build.log")
fun current_checkpoint_failure_log dir = Path.concat(dir, "instrumented-failure.log")
fun current_proof_trace_log dir = Path.concat(dir, "proof-trace.log")

fun staged_theory_file stage logical ext = Path.concat(Path.concat(stage, ".hol/objs"), logical ^ ext)
fun staged_dat_reference stage logical = Path.concat(stage, logical ^ ".dat")

fun canonical_path path = Path.mkCanonical path handle Path.InvalidArc => path

fun absolute_path path =
  if Path.isAbsolute path then canonical_path path
  else Path.concat(FS.fullPath (Path.dir path), Path.file path) handle _ => path

fun drop_trailing_newline text =
  if size text > 0 andalso String.sub(text, size text - 1) = #"\n" then
    String.substring(text, 0, size text - 1)
  else text

fun has_space text =
  let
    fun loop i = i < size text andalso (Char.isSpace (String.sub(text, i)) orelse loop (i + 1))
  in
    loop 0
  end

fun read_holpath_name dir =
  let
    val path = Path.concat(dir, ".holpath")
    val text = read_text path
    val trimmed = drop_trailing_newline text
  in
    if trimmed = "" orelse has_space trimmed then NONE else SOME trimmed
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

fun stage_dat_references stage logical =
  let val path = staged_dat_reference stage logical
  in unique_strings (path :: holpath_stage_references path) end

fun stage_dat_replacements stage logical final_dat =
  map (fn path_ref => (path_ref, final_dat)) (stage_dat_references stage logical)

(* A theory's checkpoints live under one base path in a checkpoint root, by
   default the one in its action root; the functions below take that base. *)
fun default_checkpoint_root root = Path.concat(root, ".holbuild/checkpoints")

fun checkpoint_base_in checkpoint_root package relative_path =
  Path.concat(Path.concat(checkpoint_root, package), relative_path)

fun checkpoint_base_at root package relative_path =
  checkpoint_base_in (default_checkpoint_root root) package relative_path

fun checkpoint_base (project : HolbuildProject.t) node =
  checkpoint_base_at (project_artifact_root project) (HolbuildBuildPlan.package node)
    (HolbuildBuildPlan.relative_path node)

fun deps_checkpoint_root base = base ^ ".deps"

fun deps_loaded_path base deps_key =
  Path.concat(Path.concat(deps_checkpoint_root base, deps_key), "deps_loaded.save")

fun theorem_checkpoint_root base = base ^ ".theorems"

fun theorem_checkpoints_for_deps_root base deps_key =
  Path.concat(theorem_checkpoint_root base, deps_key)

fun theorem_checkpoint_dir base deps_key proof_engine prefix_hash =
  Path.concat(Path.concat(theorem_checkpoints_for_deps_root base deps_key, proof_engine), prefix_hash)

fun declaration_checkpoint_root base = base ^ ".decls"

fun declaration_checkpoints_for_deps_root base deps_key =
  Path.concat(declaration_checkpoint_root base, deps_key)

fun declaration_checkpoint_dir base deps_key proof_engine prefix_hash =
  Path.concat(Path.concat(declaration_checkpoints_for_deps_root base deps_key, proof_engine), prefix_hash)

fun remove_legacy_checkpoint_family base =
  let
    val dir = Path.dir base
    val prefix = Path.file base ^ "."
    fun checkpoint_entry name =
      String.isPrefix prefix name andalso
      (has_suffix ".save" name orelse has_suffix ".save.ok" name)
    fun remove_entry name =
      if checkpoint_entry name then remove_file (Path.concat(dir, name)) else ()
    val stream = FS.openDir dir
      handle OS.SysErr _ => raise Fail "holbuild checkpoint directory missing"
    fun close () = FS.closeDir stream handle _ => ()
    fun loop () =
      case FS.readDir stream of
          NONE => ()
        | SOME name => (remove_entry name; loop ())
  in
    (loop (); close ())
    handle e => (close (); raise e)
  end
  handle Fail "holbuild checkpoint directory missing" => ()

fun remove_theorem_checkpoints_for_deps base deps_key =
  remove_tree (theorem_checkpoints_for_deps_root base deps_key)

fun remove_declaration_checkpoints_for_deps base deps_key =
  remove_tree (declaration_checkpoints_for_deps_root base deps_key)

(* Delete these before deleting or replacing the deps parent.  A deps heap path
   is stable for a deps_key, so surviving descendants must never outlive
   deletion of that parent path. *)
fun remove_deps_checkpoint_descendants base deps_key =
  (remove_theorem_checkpoints_for_deps base deps_key;
   remove_declaration_checkpoints_for_deps base deps_key)

val path_exists = HolbuildFileUtil.path_exists

fun children dir =
  if not (path_exists dir) then []
  else
    let
      val stream = FS.openDir dir
      fun loop acc =
        case FS.readDir stream of
            NONE => rev acc
          | SOME name =>
              if name = "." orelse name = ".." then loop acc
              else loop (Path.concat(dir, name) :: acc)
      val result = loop [] handle e => (FS.closeDir stream; raise e)
    in
      FS.closeDir stream;
      result
    end

fun file_size path = FS.fileSize path handle OS.SysErr _ => 0

fun tree_bytes path =
  let val st = Posix.FileSys.lstat path
  in
    if Posix.FileSys.ST.isLink st then 0
    else if Posix.FileSys.ST.isDir st then
      List.foldl (fn (child, total) => total + tree_bytes child) (0 : Position.int) (children path)
    else Posix.FileSys.ST.size st
  end
  handle OS.SysErr _ => 0

fun modified_time path = FS.modTime path handle OS.SysErr _ => Time.zeroTime

fun file_id path =
  let val st = Posix.FileSys.stat path
  in SOME (Posix.FileSys.ST.dev st, Posix.FileSys.ST.ino st) end
  handle OS.SysErr _ => NONE

(* The shared heap and checkpoint store: one family per heap directory,
   used when an action restores from it or adds to it. *)
fun share_store cache = Path.concat(cache, "checkpoint-store")

(* An action holds a shared lease on each store family it uses until it
   exits, so no other container's cap sweep evicts the family meanwhile; a
   build holds one only while it places or adds a heap.  fcntl locks are
   dropped when the process closes any descriptor for the file, so a family
   is leased at most once per process, as toolchains are, with a count of its
   holders. *)
fun store_lease_path dir = dir ^ ".lease"

val store_leases = ref ([] : (string * HolbuildFileLock.t * int ref) list)
(* A build's theory workers lease families from several threads. *)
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
  ignore (lease_store_family_using (SOME o HolbuildFileLock.acquire_shared_path_wait) store heap)

val try_lease_store_family = lease_store_family_using HolbuildFileLock.try_acquire_shared_path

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

(* Removes a store family no process leases when ELIGIBLE () holds under the
   exclusive lease lock; the bytes freed, or NONE if kept. *)
fun evict_store_family_if eligible dir =
  let val lease = store_lease_path dir
  in
    with_store_leases (fn () =>
      if Option.isSome (find_store_lease lease) then NONE
      else
        case HolbuildFileLock.try_acquire_path {path = lease, obsolete_kind = NONE}
             handle HolbuildFileLock.Error _ => NONE of
            NONE => NONE
          | SOME lock =>
              if not (eligible () handle e => (HolbuildFileLock.release lock; raise e)) then
                (HolbuildFileLock.release lock; NONE)
              else
                let val bytes = tree_bytes dir
                in
                  (remove_tree dir handle e => (HolbuildFileLock.release lock; raise e));
                  HolbuildFileLock.release lock;
                  if path_exists dir then NONE else SOME bytes
                end)
  end

fun evict_store_family dir = evict_store_family_if (fn () => true) dir

(* A family that can't be removed stays; the others are still swept. *)
fun try_evict_store_family_if eligible dir =
  evict_store_family_if eligible dir
  handle e => (warn ("could not remove store family " ^ dir ^ ": " ^ General.exnMessage e); NONE)

fun store_families store =
  List.filter (fn path => FS.isDir path handle OS.SysErr _ => false) (HolbuildCache.children store)

(* How many links a host deps heap family's heap has: the store's own, and
   one per tree that holds it.  0 for other families. *)
fun store_heap_links dir =
  Posix.FileSys.ST.nlink (Posix.FileSys.stat (Path.concat(dir, "deps_loaded.save")))
  handle OS.SysErr _ => 0

fun try_evict_unlinked_store_family dir =
  try_evict_store_family_if (fn () => store_heap_links dir = 1) dir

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
    val shared_ids = List.mapPartial shared_file_id deps_paths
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
      (List.app evict_if_orphaned (store_families (share_store (HolbuildCache.cache_root ())))
       handle e => warn ("could not evict unlinked store heap: " ^ General.exnMessage e))
  end

fun remove_deps_checkpoint_family base deps_key deps_loaded =
  with_unlinked_store_eviction [deps_loaded] (fn () =>
    (remove_deps_checkpoint_descendants base deps_key;
     remove_checkpoint deps_loaded))

fun remove_checkpoint_family base =
  with_unlinked_store_eviction (base_deps_loaded_paths base) (fn () =>
    (remove_legacy_checkpoint_family base;
     remove_trees [base ^ ".theorems", base ^ ".decls", base ^ ".deps"]))

fun failed_prefix_ok_artifact path =
  has_suffix "_failed_prefix.save.ok" path andalso path_exists (drop_suffix ".ok" path)

fun contains_failed_prefix_ok path =
  if not (path_exists path) then false
  else if FS.isDir path handle OS.SysErr _ => false then
    List.exists contains_failed_prefix_ok (children path)
  else failed_prefix_ok_artifact path

fun node_has_failed_prefix_checkpoint project node =
  contains_failed_prefix_ok (theorem_checkpoint_root (checkpoint_base project node))

fun stale cutoff path = Time.<(FS.modTime path, cutoff) handle OS.SysErr _ => false

fun retention_cutoff days =
  if days < 0 then raise Error "retention days must be non-negative"
  else Time.-(Time.now(), Time.fromSeconds (IntInf.fromInt (days * 86400)))

fun remove_stale_children cutoff dir =
  List.foldl
    (fn (path, removed) =>
        if stale cutoff path then (remove_tree path; removed + 1) else removed)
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
  handle HolbuildProjectLock.Error msg => raise Error msg

fun project_state_dir (project : HolbuildProject.t) name =
  Path.concat(Path.concat(project_artifact_root project, ".holbuild"), name)

fun checkpoint_clean_artifact path =
  has_suffix ".save" path orelse has_suffix ".save.ok" path orelse
  has_suffix ".save.tmp" path orelse has_suffix ".save.ok.tmp" path orelse
  has_suffix ".save.bak" path orelse has_suffix ".save.ok.bak" path orelse
  has_suffix ".meta" path orelse has_suffix ".prefix" path orelse
  has_suffix ".steps" path

fun remove_empty_dir path = FS.rmDir path handle OS.SysErr _ => ()

fun remove_empty_dirs dir =
  if not (path_exists dir) orelse not (FS.isDir dir handle OS.SysErr _ => false) then ()
  else
    (List.app remove_empty_dirs (children dir);
     remove_empty_dir dir)

fun checkpoint_save_artifact_base path =
  if has_suffix ".save.ok.tmp" path then SOME (drop_suffix ".ok.tmp" path)
  else if has_suffix ".save.ok.bak" path then SOME (drop_suffix ".ok.bak" path)
  else if has_suffix ".save.ok" path then SOME (drop_suffix ".ok" path)
  else if has_suffix ".save.tmp" path then SOME (drop_suffix ".tmp" path)
  else if has_suffix ".save.bak" path then SOME (drop_suffix ".bak" path)
  else if has_suffix ".meta" path then SOME (drop_suffix ".meta" path)
  else if has_suffix ".prefix" path then SOME (drop_suffix ".prefix" path)
  else if has_suffix ".steps" path then SOME (drop_suffix ".steps" path)
  else if has_suffix ".save" path then SOME path
  else NONE

fun checkpoint_marker_base path =
  let val name = Path.file path
  in
    if has_suffix ".deps" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".deps" name))
    else if has_suffix ".theorems" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".theorems" name))
    else if has_suffix ".decls" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".decls" name))
    (* Older holbuild versions saved a .final_context.save beside each theory
       checkpoint; it still belongs to that family, so cleaning removes it. *)
    else if has_suffix ".final_context.save.ok.tmp" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.ok.tmp" name))
    else if has_suffix ".final_context.save.ok.bak" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.ok.bak" name))
    else if has_suffix ".final_context.save.ok" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.ok" name))
    else if has_suffix ".final_context.save.tmp" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.tmp" name))
    else if has_suffix ".final_context.save.bak" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.bak" name))
    else if has_suffix ".final_context.save.meta" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.meta" name))
    else if has_suffix ".final_context.save.prefix" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.prefix" name))
    else if has_suffix ".final_context.save.steps" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.steps" name))
    else if has_suffix ".final_context.save" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save" name))
    else NONE
  end

fun checkpoint_family_base path =
  let
    fun marker_base current =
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

fun remove_checkpoint_family_base base =
  with_unlinked_store_eviction (base_deps_loaded_paths base) (fn () =>
    (remove_trees [base ^ ".theorems", base ^ ".decls", base ^ ".deps"];
     remove_checkpoint (base ^ ".final_context.save");
     remove_checkpoint base))

type checkpoint_family = {base : string, mtime : Time.time, bytes : Position.int}

fun max_time (a, b) = if Time.<(a, b) then b else a

fun note_checkpoint_full_scan () =
  case OS.Process.getEnv "HOLBUILD_CHECKPOINT_SCAN_COUNTER" of
      NONE => ()
    | SOME path =>
        let
          val _ = ensure_parent path
          val out = TextIO.openAppend path
        in
          TextIO.output(out, "scan\n");
          TextIO.closeOut out
        end
        handle _ => ()

fun add_checkpoint_family_artifact (base, mtime, size) families =
  case families of
      [] => [{base = base, mtime = mtime, bytes = size}]
    | ({base = family_base, mtime = family_mtime, bytes = family_bytes} : checkpoint_family) :: rest =>
        if family_base = base then
          {base = family_base, mtime = max_time (family_mtime, mtime), bytes = family_bytes + size} :: rest
        else
          {base = family_base, mtime = family_mtime, bytes = family_bytes} ::
          add_checkpoint_family_artifact (base, mtime, size) rest

fun collect_checkpoint_families_from paths =
  let
    fun collect path families =
      if not (path_exists path) then families
      else if FS.isDir path handle OS.SysErr _ => false then
        List.foldl (fn (child, acc) => collect child acc) families (children path)
      else if checkpoint_clean_artifact path then
        case checkpoint_family_base path of
            SOME base => add_checkpoint_family_artifact
                           (base, FS.modTime path handle OS.SysErr _ => Time.zeroTime, file_size path)
                           families
          | NONE => families
      else families
  in
    List.foldl (fn (path, families) => collect path families) [] paths
  end

fun checkpoint_family_artifact_roots base =
  let val final_context = base ^ ".final_context.save"
  in
    [base,
     base ^ ".ok",
     base ^ ".tmp",
     base ^ ".ok.tmp",
     base ^ ".bak",
     base ^ ".ok.bak",
     base ^ ".meta",
     base ^ ".prefix",
     base ^ ".steps",
     base ^ ".theorems",
     base ^ ".decls",
     base ^ ".deps",
     final_context,
     final_context ^ ".ok",
     final_context ^ ".tmp",
     final_context ^ ".ok.tmp",
     final_context ^ ".bak",
     final_context ^ ".ok.bak",
     final_context ^ ".meta",
     final_context ^ ".prefix",
     final_context ^ ".steps"]
  end

fun collect_checkpoint_family base =
  List.find (fn ({base = family_base, ...} : checkpoint_family) => family_base = base)
            (collect_checkpoint_families_from (checkpoint_family_artifact_roots base))

fun collect_checkpoint_families dir =
  (note_checkpoint_full_scan ();
   if not (path_exists dir) then [] else collect_checkpoint_families_from [dir])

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

fun checkpoint_index_tmp_path dir = Path.concat(dir, ".index-v2.tmp")

fun legacy_checkpoint_index_path dir = Path.concat(dir, ".index-v1")

fun legacy_checkpoint_index_tmp_path dir = Path.concat(dir, ".index-v1.tmp")

fun checkpoint_index_dirty_path dir = Path.concat(dir, ".index-dirty")

fun checkpoint_index_with_families dir families =
  {dir = dir, families = families, total_bytes = total_checkpoint_bytes families}

fun family_base_exists base families =
  List.exists (fn ({base = family_base, ...} : checkpoint_family) => family_base = base) families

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
   checkpoint artifact proves that the family is non-empty.  Ordinary save
   files and sidecars outside marker directories must also be included: older
   holbuild versions can leave either layout behind. *)
fun checkpoint_tree_has_artifact path =
  if not (path_exists path) then false
  else if FS.isDir path handle OS.SysErr _ => false then
    List.exists checkpoint_tree_has_artifact (children path)
  else checkpoint_clean_artifact path

fun checkpoint_family_bases_on_disk root =
  let
    fun add_base base bases = Binaryset.add (bases, base)
    fun walk path bases =
      if not (path_exists path) then bases
      else
        case checkpoint_marker_base path of
            SOME base =>
              if checkpoint_tree_has_artifact path then add_base base bases else bases
          | NONE =>
              if FS.isDir path handle OS.SysErr _ => false then
                List.foldl (fn (child, acc) => walk child acc) bases (children path)
              else
                (case checkpoint_save_artifact_base path of
                     SOME base => add_base base bases
                   | NONE => bases)
  in
    Binaryset.listItems (walk root (Binaryset.empty String.compare))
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

fun parse_index_root line = Option.mapPartial String.fromString (KV.value "root" line)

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
    val lines = KV.lines (read_text (checkpoint_index_path dir))
    fun parse_families rows families =
      case rows of
          [] => SOME (rev families)
        | line :: rest =>
            (case parse_index_family_line line of
                 SOME (family as {base, ...} : checkpoint_family) =>
                   if path_under_dir base dir andalso not (family_base_exists base families) then
                     parse_families rest (family :: families)
                   else NONE
               | NONE => NONE)
  in
    case lines of
        header :: root_line :: rest =>
          if header <> checkpoint_index_header then NONE
          else
            (case parse_index_root root_line of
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
    val tmp = checkpoint_index_tmp_path dir
    val _ = ensure_parent path
    val output = TextIO.openOut tmp
      handle e => raise Error ("could not write " ^ path ^ ": " ^ General.exnMessage e)
    fun close_output () = TextIO.closeOut output handle _ => ()
  in
    (HolbuildBoundedOutput.text (output, checkpoint_index_text index);
     TextIO.closeOut output;
     rename_replace {old = tmp, new = path};
     remove_file (legacy_checkpoint_index_tmp_path dir);
     remove_file (legacy_checkpoint_index_path dir))
    handle e => (close_output (); remove_file tmp; raise e)
  end

fun rebuild_checkpoint_index dir =
  checkpoint_index_with_families dir (collect_checkpoint_families dir)

fun checkpoint_index_roots_exist ({families, ...} : checkpoint_index) =
  List.all (fn ({base, ...} : checkpoint_family) => checkpoint_family_root_exists base)
           families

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
      SOME index => if checkpoint_index_roots_exist index andalso
                       checkpoint_index_covers_disk index then index
                    else rebuild_checkpoint_index dir
    | NONE => rebuild_checkpoint_index dir

fun checkpoint_bytes dir = total_checkpoint_bytes (collect_checkpoint_families dir)

fun bytes_text bytes = IntInf.toString bytes

fun gb_decimal_text bytes =
  let
    val tenths = (bytes * 10 + 536870912) div 1073741824
    val whole = tenths div 10
    val frac = tenths mod 10
  in
    IntInf.toString whole ^ "." ^ IntInf.toString frac
  end

(* Oldest first. *)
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

fun sort_families_by_mtime_ascending families =
  sort_by_mtime_ascending (fn ({mtime, ...} : checkpoint_family) => mtime) families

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
    val sorted = sort_families_by_mtime_ascending evictable
    fun evict remaining freed removed removed_bases =
      case remaining of
          [] => (freed, removed, removed_bases)
        | ({base, bytes, ...} : checkpoint_family) :: rest =>
            let
              val _ = remove_checkpoint_family_base base
            in
              if checkpoint_family_root_exists base then
                (warn ("could not completely evict checkpoint family: " ^ base);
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

fun evict_oldest_checkpoints_with_stats_excluding dir max_bytes protected_bases =
  let
    val (_, eviction) =
      evict_from_index_excluding (rebuild_checkpoint_index dir) max_bytes protected_bases
  in
    eviction
  end

fun evict_oldest_checkpoints_with_stats dir max_bytes =
  evict_oldest_checkpoints_with_stats_excluding dir max_bytes []

fun checkpoint_eviction_text ({before_bytes, after_bytes, max_bytes, evicted} : checkpoint_eviction) =
  "checkpoint_gb_before=" ^ gb_decimal_text before_bytes ^
  " checkpoint_gb_after=" ^ gb_decimal_text after_bytes ^
  " checkpoint_max_gb=" ^ gb_decimal_text max_bytes ^
  " checkpoint_bytes_before=" ^ bytes_text before_bytes ^
  " checkpoint_bytes_after=" ^ bytes_text after_bytes ^
  " checkpoint_max_bytes=" ^ bytes_text max_bytes ^
  " evicted=" ^ Int.toString evicted

fun gc_state_path project = project_state_dir project "gc.state"

type project_gc_counts =
  {stage : int, logs : int, action_specs : int, run_specs : int, checkpoints : int,
   checkpoint_bytes_initial : Position.int, eviction : checkpoint_eviction}

(* One full project collection; the caller holds the project lock. Work done
   while it runs counts towards the next automatic GC. *)
fun collect_project project days max_checkpoints_gb : project_gc_counts =
  let
    val _ = write_text (gc_state_path project) "0\n"
    val cutoff = retention_cutoff days
    val checkpoint_dir = project_state_dir project "checkpoints"
    val checkpoint_bytes_initial = checkpoint_bytes checkpoint_dir
    val stage = remove_stale_children cutoff (project_state_dir project "stage")
    val logs = remove_stale_children cutoff (project_state_dir project "logs")
    (* Specs left by action-spec, run-action --export-only, an interrupted
       remote build, or a holbuild that kept every spec it uploaded. *)
    val action_specs = remove_stale_children cutoff (project_state_dir project "action-specs")
    val run_specs = remove_stale_children cutoff (project_state_dir project "run-specs")
    val checkpoints = remove_stale_checkpoint_families cutoff checkpoint_dir
    val eviction = evict_oldest_checkpoints_with_stats checkpoint_dir (gb_to_bytes max_checkpoints_gb)
    val _ = write_checkpoint_index_atomically (rebuild_checkpoint_index checkpoint_dir)
    val _ = remove_file (checkpoint_index_dirty_path checkpoint_dir)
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
  " checkpoint_bytes_initial=" ^ bytes_text checkpoint_bytes_initial ^
  " " ^ checkpoint_eviction_text eviction

fun clean_project project days max_checkpoints_gb =
  print ("project clean: " ^ project_gc_text (collect_project project days max_checkpoints_gb) ^ "\n")

fun file_exists path = FS.access(path, [FS.A_READ]) handle OS.SysErr _ => false

fun checkpoint_exists path = file_exists path andalso file_exists (checkpoint_ok_path path)

fun file_hash path = HolbuildStatCache.file_sha256 (HolbuildStatCache.current_instance ()) path

fun hol_file_sha1 path =
  if HolbuildHash.large_file path then
    case HolbuildHash.external_hash "sha1sum" (HolbuildHash.valid_hex 40) path of
        SOME hash => hash
      | NONE => SHA1_ML.sha1_file {filename = path}
  else SHA1_ML.sha1_file {filename = path}

fun hol_files_sha1 paths =
  HolbuildHash.files_hash {command = "sha1sum", digits = 40, fallback = hol_file_sha1} paths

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

(* A theory's .dat is known by the hash its Theory.sml carries, which is
   what its children record for it and what HOL's link_parents compares:
   the digest of the data without its proof-dependent parts (the runtime's
   normalize_theory_export), or the file's SHA-1 for a theory exported
   without it.  Any other file hashes as it is. *)
fun hol_dat_hash path =
  let
    val literal =
      if has_suffix ".dat" path then
        theory_sml_hash_literal
          (read_prefix (Option.isSome o theory_sml_hash_literal) (drop_suffix ".dat" path ^ ".sml"))
        handle IO.Io _ => NONE
      else NONE
  in
    case literal of SOME hash => hash | NONE => hol_file_sha1 path
  end

(* hol_dat_hash of the .dat at PATH, given its Theory.sml's text. *)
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

fun expand_extra_dep base decl =
  HolbuildBuildPlan.expand_extra_dep base decl
  handle HolbuildBuildPlan.Error msg => raise Error msg

fun expand_input plan node decl =
  #files (HolbuildBuildPlan.expand_input plan node decl)
  handle HolbuildBuildPlan.Error msg => raise Error msg

fun extra_dep_lines plan node (decl as (label, _, name)) =
  let val expanded = sort_strings (map (fn (rel, abs) => rel ^ "@" ^ file_hash abs) (expand_input plan node decl))
  in (label ^ "_decl=" ^ name) :: map (fn s => label ^ "=" ^ s) expanded end

fun current_metadata path = SOME (read_text path) handle IO.Io _ => NONE

end
end

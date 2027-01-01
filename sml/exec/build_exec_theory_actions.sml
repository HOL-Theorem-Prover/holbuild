structure HolbuildBuildExecTheoryActions =
struct

local
  structure KV = HolbuildKVCodec
  structure FS = OS.FileSys
  structure Path = OS.Path
  structure Base = HolbuildBuildExecBase
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure ProofSetup = HolbuildBuildExecProofSetup
  structure TheoryCache = HolbuildBuildExecTheoryCache
  structure FailureScan = HolbuildTheoryFailureScan
  structure RunLog = HolbuildTheoryRunLog
in

local
fun theory_inputs_with expand plan node =
  let
    val package_root = #package_root (HolbuildBuildPlan.source_of node)
    (* Where the script is in its package: a script a dependency generates is
       read from the extra-output root, but runs where the package has it. *)
    val relative = HolbuildBuildPlan.relative_path node
    val script_dir =
      if String.isPrefix (Base.normalize_path package_root ^ "/") (Base.normalize_path (Base.source_file node)) orelse
         Path.isAbsolute relative orelse String.isPrefix ".." relative
      then Path.dir (Base.source_file node)
      else Path.dir (Path.concat(package_root, relative))
    val script_rel_dir =
      Path.mkRelative {path = Base.normalize_path script_dir, relativeTo = Base.normalize_path package_root}
    (* The stage mirrors the package layout, and the script runs from its own
       directory in it, so inputs it reaches through ../ stay in the stage. *)
    val stage_script_dir = if String.isPrefix ".." script_rel_dir then "" else script_rel_dir
    fun staged base (rel, abs) =
      {path = if Path.isAbsolute rel then rel
              else Base.normalize_path (if base = "" then rel else Path.concat(base, rel)),
       from = abs}
    (* Manifest inputs are relative to the package root, source ones to the
       script's directory. *)
    fun stage_inputs (decl as (label, _, _)) =
      map (staged (if label = "extra_dep" then "" else stage_script_dir)) (expand decl)
    val decls = HolbuildBuildPlan.extra_input_decls plan node
    val manifest_inputs = List.concat (map stage_inputs (List.filter (fn (label, _, _) => label = "extra_dep") decls))
    val source_inputs = List.concat (map stage_inputs (List.filter (fn (label, _, _) => label <> "extra_dep") decls))
  in
    {script_dir = stage_script_dir, inputs = source_inputs @ manifest_inputs}
  end

fun theory_action_with_inputs inputs_key {script_dir, inputs} root plan keys toolchain_key deps_key node : Base.theory_action =
  let
    val {sig_path, sml_path, data_path, ...} = Base.theory_outputs node
  in
    {input_key = HolbuildBuildPlan.input_key_for keys node,
     deps_key = deps_key,
     inputs_key = inputs_key,
     package = Base.package node,
     logical = Base.logical_name node,
     relative_path = HolbuildBuildPlan.relative_path node,
     source_file = Base.source_file node,
     source_name = HolbuildBuildPlan.source_name plan node,
     script_dir = script_dir,
     inputs = inputs,
     loads = Base.preload_loads root plan node,
     outputs = {sig_path = Base.root_relative root sig_path,
                sml_path = Base.root_relative root sml_path,
                data_path = Base.root_relative root data_path},
     extra_outputs = Base.source_extra_output_declarations plan node}
  end
in

fun theory_inputs plan node = theory_inputs_with (Storage.expand_input plan node) plan node

fun planned_theory_inputs plan node =
  theory_inputs_with (HolbuildBuildPlan.snapshot_input_files plan node) plan node

fun theory_action root plan keys toolchain_key deps_key node =
  theory_action_with_inputs (HolbuildBuildPlan.extra_inputs_key plan node) (theory_inputs plan node)
    root plan keys toolchain_key deps_key node

(* For a run on other inputs than the key's: no other run finds what it saves. *)
fun unkeyed_theory_action root plan keys toolchain_key deps_key node =
  theory_action_with_inputs (SOME (HolbuildTempPath.new_token ())) (theory_inputs plan node)
    root plan keys toolchain_key deps_key node

fun theory_action_from_planned_inputs root plan keys toolchain_key deps_key node =
  theory_action_with_inputs (HolbuildBuildPlan.extra_inputs_key plan node) (planned_theory_inputs plan node)
    root plan keys toolchain_key deps_key node

end

fun action_stage root (action : Base.theory_action) =
  let val stage_root = Storage.stage_root_at root (#input_key action)
  in
    if #script_dir action = "" then stage_root
    else Base.normalize_path (Path.concat(stage_root, #script_dir action))
  end

fun action_checkpoint_base checkpoint_root (action : Base.theory_action) =
  Storage.checkpoint_base_in checkpoint_root (#package action) (#relative_path action)

fun probe_points_path checkpoint_base = checkpoint_base ^ ".points"

fun action_outputs root ({outputs = {sig_path, sml_path, data_path}, ...} : Base.theory_action) =
  {sig_path = Base.in_root root sig_path, sml_path = Base.in_root root sml_path,
   data_path = Base.in_root root data_path}

fun store_path store heap sha = Path.concat(Path.concat(store, heap), sha)

fun store_temp path =
  HolbuildTempPath.near path ("." ^ LargeInt.toString (Time.toNanoseconds (Time.now ())) ^ ".tmp")

fun touch_dir dir = Posix.FileSys.utime (dir, NONE) handle OS.SysErr _ => ()

(* Only Poly/ML states are linked: the run writes a failed prefix's .meta and
   .prefix in place. *)
fun write_store_blob_using exists install existing store heap sha write =
  let
    val dst = store_path store heap sha
  in
    if exists dst then existing
    else
      let val tmp = store_temp dst
      in
        (Base.ensure_parent tmp;
         write tmp;
         install {old = tmp, new = dst})
        handle e => (Base.remove_file tmp; raise e)
      end
  end

val write_store_blob = write_store_blob_using Storage.file_exists FS.rename ()

fun checked_state_exists path =
  let val stat = Posix.FileSys.lstat path
  in
    if Posix.FileSys.ST.isReg stat andalso FS.access (path, [FS.A_READ]) then true
    else raise Base.Error ("checked state is not a readable regular file: " ^ path)
  end
  handle e as OS.SysErr _ => if HolbuildFileUtil.missing_entry e then false else raise e

local
  val publish_mutex = Mutex.mutex ()
in
fun install_checked_state_using budget (paths as {old, new}) =
  let
    val wait as {check, deadline} = getOpt (budget, HolbuildFileLock.unbounded_wait)
    fun install () =
      HolbuildFileLock.with_exclusive_path_wait_using wait {path = new ^ ".lock"} (fn () =>
        (check ();
         if checked_state_exists new then (Base.remove_file old; false) else (FS.rename paths; true)))
    fun lock () =
      if Mutex.trylock publish_mutex then ()
      else (check (); HolbuildFileLock.sleep_before deadline (Time.fromMilliseconds 20); lock ())
  in
    (case budget of NONE => Mutex.lock publish_mutex | SOME _ => lock ());
    (install () handle e => (Mutex.unlock publish_mutex; raise e))
    before Mutex.unlock publish_mutex
  end
end

fun write_checked_state_using budget =
  write_store_blob_using checked_state_exists (install_checked_state_using budget) false
val write_checked_state = write_checked_state_using NONE

fun store_put store heap {sha, src, save} =
  write_store_blob store heap sha (if save then Base.link_or_copy_file src else Base.copy_binary src)

fun copy_immutable_state src dst =
  Posix.FileSys.link {old = src, new = dst} handle OS.SysErr _ => Base.copy_binary src dst

fun carry_checked_blob store previous family sha =
  ignore (write_checked_state store family sha (copy_immutable_state (store_path store previous sha)))

fun store_add store heap entry = (Storage.lease_store_family store heap; store_put store heap entry)

val noted_store_mount = ref false

(* A Poly/ML state from the store, hard-linked; across file systems, where a
   store on its own mount puts it, symbolically linked, which is safe while
   this process leases the state's family. *)
fun place_state stored dst =
  (Base.remove_file dst;
   Posix.FileSys.link {old = stored, new = dst}
   handle OS.SysErr (_, err) =>
     if err <> SOME Posix.Error.xdev then Base.copy_binary stored dst
     else
       (if !noted_store_mount then ()
        else (noted_store_mount := true;
              HolbuildStatus.message_stderr
                "holbuild: the checkpoint store is on another file system; linking its states symbolically\n");
        Posix.FileSys.symlink {old = Path.mkAbsolute {path = stored, relativeTo = FS.getDir ()}, new = dst}))

fun saved_parent path = PolyML.SaveState.showParent path handle _ => NONE

(* A module file a shared heap may list: not one of a store's control
   files (module_store_unsupported, module_store_base_theories). *)
fun heap_module_name file = TheoryCache.plain_file_name file andalso String.isSuffix ".pmo" file

fun store_module_file store path =
  Path.dir path = store andalso heap_module_name (Path.file path) andalso
  (Posix.FileSys.ST.isReg (Posix.FileSys.lstat path) handle OS.SysErr _ => false)

fun saved_module_ids path =
  case Base.show_module_dependencies of
      NONE => []
    | SOME show => show path

fun saved_modules path = map #2 (saved_module_ids path)

fun module_file_id path =
  HolbuildModuleVerification.read_id path handle IO.Io _ => NONE

fun module_file_has_id (id, path) =
  case module_file_id path of
      SOME found => found = id
    | NONE => Storage.file_exists path

(* The id and SHA-256 of a module file in one of the module stores, through its stamp. *)
fun stored_module_using hash path =
  let val {dir, file} = Path.splitDirFile path
  in
    if Path.dir dir = Base.module_stores () andalso heap_module_name file then
      Option.map #2 (HolbuildModuleVerification.inspect_with_stamp
        {store = dir, read_id = HolbuildModuleVerification.read_id, read_sha256 = hash} file)
    else NONE
  end

val stored_module = stored_module_using HolbuildHash.file_sha256

fun module_sha256_using hash path =
  case stored_module_using hash path of
      SOME {sha256, ...} => sha256
    | NONE => hash path

val module_sha256 = module_sha256_using HolbuildHash.file_sha256

fun checked_digest check source =
  HolbuildFileUtil.checked_regular_sha256 check {source = source, copy_to = NONE}

fun module_id_hex id =
  String.concat (map (fn c => StringCvt.padLeft #"0" 2 (Int.fmt StringCvt.HEX (ord c))) (explode id))

(* Probe points (probe_points_runtime.sml).  A marked build's points of one
   source and its deps heap share a store family, which the store evicts as
   a whole.  A point's state goes there as its own file and its whole parent
   chain, named by content with stable parent paths. A
   generation is the file POINT.GENERATION.gen naming the states that chain from
   its first and the theory modules (id, digest, name) they load, from which a
   loader can restore a module the worker's store evicted; a point visited again in the same generation adds no state. *)
fun probe_family_for_runtime runtime deps_key file_hash =
  Storage.probe_family_prefix ^
  HolbuildHash.string_sha256
    (HolbuildKVCodec.render ["holbuild-probe-points-v1", "deps=" ^ deps_key, "file=" ^ file_hash,
                             "runtime=" ^ runtime])

fun probe_family deps_key file_hash =
  probe_family_for_runtime (ProofSetup.runtime_identity ()) deps_key file_hash

(* The state of a point and every state it chains from, down to the
   toolchain's base state. *)
fun saved_chain restored point =
  let
    val pinned = map (fn path => (FS.fullPath path, path)) restored
    fun ancestry real [] = NONE
      | ancestry real ((path, _) :: parents) =
          if real = path then SOME (map #2 parents) else ancestry real parents
    fun descend path =
      let val real = FS.fullPath path
      in
        path :: (case ancestry real pinned of
                     SOME parents => parents
                   | NONE => case PolyML.SaveState.showParent real of
                                 SOME parent => descend parent
                               | NONE => [])
      end
  in descend point end

fun is_deps_heap_name path = Path.file path = "deps_loaded.save"

fun identifies_deps_heap deps_heap path =
  case deps_heap of
      SOME real => FS.fullPath path = real
    | NONE => is_deps_heap_name path

fun deps_heap_from_chain [] = NONE
  | deps_heap_from_chain (path :: parents) =
      let
        fun parent _ [] = NONE
          | parent child (next :: rest) =
              if Option.getOpt (Option.map is_deps_heap_name (Storage.state_parent child), false)
              then SOME next else parent next rest
      in
        case List.find is_deps_heap_name (path :: parents) of
            SOME heap => SOME heap
          | NONE => parent path parents
      end

fun checked_context_ancestry path files =
  {restored = List.mapPartial (fn (name, sha) =>
     if String.isSuffix ".ok" name then NONE else SOME (path sha)) files,
   deps_heap = Option.map (path o #2) (List.find (is_deps_heap_name o #1) files)}

fun load_hierarchy_code failure chain =
  let val prefix = HolbuildToolchain.sml_string (failure ^ ": ")
  in
    "val _ = (PolyML.SaveState.loadHierarchy " ^ HolbuildToolchain.sml_list (rev chain) ^
    " handle e as Fail _ => raise Fail (" ^ prefix ^ " ^ General.exnMessage e)" ^
    " | e as OS.SysErr _ => raise Fail (" ^ prefix ^ " ^ General.exnMessage e));\n"
  end

(* A state saved in a session serves only runs with the same inputs and environment. *)
fun session_state_check failure probe_inputs plumbing =
  if isSome (Base.session_checkpoints ()) then
    "val _ = HolbuildProbePoints.require_generation_inputs " ^
    HolbuildToolchain.sml_string probe_inputs ^ " " ^ HolbuildToolchain.sml_list plumbing ^ " " ^
    HolbuildToolchain.sml_string (failure ^ ": inputs or environment changed") ^ ";\n"
  else ""

fun native_checkpoint_load_rejected leaf message =
  String.isSubstring ("Couldn't load HOL base-state " ^ leaf ^ ":") message

fun checkpoint_publisher_using budget store family base =
  let
    val {check, ...} = getOpt (budget, HolbuildFileLock.unbounded_wait)
    val hash = case budget of NONE => HolbuildHash.file_sha256 | SOME _ => checked_digest check
    fun copy source destination =
      case budget of
          NONE => Base.copy_binary source destination
        | SOME _ => ignore (HolbuildFileUtil.checked_regular_sha256 check
            {source = source, copy_to = SOME destination})
    fun link_or_copy source destination =
      Posix.FileSys.link {old = source, new = destination}
      handle OS.SysErr _ => copy source destination
    fun copy_new source destination =
      case budget of
          NONE => Base.link_or_copy_file source destination
        | SOME _ => if HolbuildActionSandbox.active () then copy source destination
                    else link_or_copy source destination
    val write_checked_state = write_checked_state_using budget
    val saved = ref (Binarymap.mkDict String.compare)
    fun retain paths store path installed parent =
      let
        val _ = check ()
        val directory = #family paths
        val real = FS.fullPath path
        val retained = Path.dir (Path.dir real) = store andalso HolbuildHash.valid_sha256 (Path.file real)
        fun install content write =
          let val sha = hash content
          in ignore (write_checked_state store family sha write); Path.concat (directory, sha) end
        val immutable = case budget of NONE => copy_immutable_state real | SOME _ => link_or_copy real
        fun link () =
          if retained then
            let val sha = Path.file real
            in ignore (write_checked_state store family sha immutable); Path.concat (directory, sha) end
          else install path (copy_new real)
        fun keep_installed pin =
          let
            val scanned = Time.toNanoseconds (Time.now ())
            val stamp = Storage.state_ident pin
            val settled = Option.mapPartial (Option.filter (not o HolbuildStatCache.racy_at scanned)) stamp
            val from_install = Storage.same_state (pin, real)
            val from_store = retained andalso not from_install
            val sha = if from_store then Path.file real else hash real
            val target = Path.concat (directory, sha)
            fun matches file ident = Storage.matches_toolchain_binding scanned file pin ident
            val inherited = from_store andalso getOpt (Option.map (matches real) settled, false)
            fun verify invalid file =
              if isSome (Storage.state_ident file) andalso hash file = sha then ()
              else raise invalid ("invalid installed checkpoint copy: " ^ sha)
            fun copy_state dst =
              (if from_store then immutable dst else copy real dst;
               if from_install andalso not (getOpt (Option.map (Storage.same_state_ident pin) stamp, false))
               then raise Base.Error "the installed HOL state changed while saving the checkpoint" else ();
               if from_install andalso isSome settled then ()
               else verify (if from_store then Storage.UnusableState else Base.Error) dst)
            val _ = if write_checked_state store family sha copy_state then () else verify Base.Error target
            fun bind ident =
              if not (matches target ident) andalso
                 (from_install orelse inherited orelse hash pin = sha) andalso
                 Storage.same_state_ident pin ident
              then Storage.bind_toolchain_state target pin ident else ()
            val _ = Option.app bind settled
          in target end
        fun reparent parent =
          let
            val tmp = store_temp (Path.concat (directory, "state"))
            fun copy_and_install () =
              (copy path tmp;
               check ();
               PolyML.SaveState.renameParent {child = tmp, newParent = parent};
               install tmp (fn dst => FS.rename {old = tmp, new = dst}))
          in
            (copy_and_install () before Base.remove_file tmp) handle e => (Base.remove_file tmp; raise e)
          end
        val stored =
          case (installed, parent) of
              (SOME pin, _) => keep_installed pin
            | (NONE, SOME parent) =>
                if (Storage.owned_parent paths path parent handle OS.SysErr _ => false)
                then link () else reparent parent
            | (NONE, NONE) => link ()
      in saved := Binarymap.insert (!saved, path, stored); stored end
    fun publish [] = []
      | publish chain =
          let
            val directory = Path.concat (store, family)
            val _ = Base.ensure_dir directory
            val paths = {family = FS.fullPath directory, holdir = Storage.state_toolchain base}
            val store = FS.fullPath store
            val toolchain = map FS.fullPath (rev (saved_chain [] (FS.fullPath base)))
            (* Keep the installed states byte-identical for toolchain checks
               and for explicit hierarchy loading from a relocated store. *)
            fun keep _ [] acc = acc
              | keep installed (path :: rest) acc =
                  let
                    val current = Option.map #1 (List.getItem installed)
                    val stored =
                      case Binarymap.peek (!saved, path) of
                          SOME stored => stored
                        | NONE => retain paths store path current (Option.map #1 (List.getItem acc))
                  in keep (if null installed then [] else tl installed) rest (stored :: acc) end
          in keep toolchain (rev chain) [] end
  in publish end

val checkpoint_publisher = checkpoint_publisher_using NONE

type module_reference = {id : string, digest : string, file : string}

fun chain_module_ids chain =
  Redblackset.listItems
    (Redblackset.addList (Redblackset.empty (fn ((a, b), (c, d)) =>
      case String.compare (a, c) of EQUAL => String.compare (b, d) | order => order),
      List.concat (map saved_module_ids chain)))

fun referenced_modules digest chain =
  map (fn (id, path) => {id = module_id_hex id, digest = digest path, file = Path.file path} : module_reference)
    (chain_module_ids chain)

type context_reference =
  {start : int, boundary : int, prefix : string, state : string, files : (string * string) list, modules : module_reference list}

fun store_checked_contexts store family publish source {restored, deps_heap}
                           (contexts : {start : int, boundary : int, path : string} list) =
  let
    val paths = ref (Binarymap.mkDict String.compare)
    val module_hashes = ref (Binarymap.mkDict String.compare)
    fun remember cache digest path =
      case Binarymap.peek (!cache, path) of
          SOME sha => sha
        | NONE =>
            let
              val sha = digest path
              val _ = cache := Binarymap.insert (!cache, path, sha)
            in sha end
    val module_digest = remember module_hashes module_sha256
    val keep = remember paths (fn path =>
      let val sha = HolbuildHash.file_sha256 path
      in store_put store family {sha = sha, src = path, save = false}; sha end)
    val contexts = List.filter (fn {path, ...} => Storage.checkpoint_exists path) contexts
    val deps_heap = if null contexts then NONE else Option.map FS.fullPath deps_heap
    fun chain_files name ((path, stored) :: rest) =
          let
            val name = if identifies_deps_heap deps_heap path then "deps_loaded.save" else name
            val ok_path = Base.checkpoint_ok_path path
            val ok = if Storage.file_exists ok_path then [(Base.checkpoint_ok_path name, keep ok_path)] else []
            val parents = if null rest then [] else chain_files (valOf (PolyML.SaveState.showParent path)) rest
          in (name, Path.file stored) :: (ok @ parents) end
      | chain_files _ [] = []
    val prefixes = HolbuildHash.prefix_sha256s source (map #boundary contexts)
    fun context ({start, boundary, path}, prefix) =
      let
        val chain = saved_chain restored path
        val stored = publish chain
      in {start = start, boundary = boundary, prefix = prefix, state = Path.file (hd stored),
          files = chain_files path (ListPair.zipEq (chain, stored)),
          modules = referenced_modules module_digest chain} : context_reference end
  in
    ListPair.map context (contexts, prefixes)
  end

fun point_source_name_key (action : Base.theory_action) = HolbuildHash.string_sha256 (#source_name action)

fun parse_probe_metadata path lines =
  let
    fun invalid () = raise Base.Error ("invalid probe point metadata: " ^ Path.file path)
    fun parent line =
      case String.tokens (fn c => c = #" ") line of
          ["parent", name, hash] => if HolbuildHash.valid_hex 40 hash then (name, hash) else invalid ()
        | _ => invalid ()
  in
    case lines of
        continuation :: timeout :: source_name :: bindings =>
          let
            val continuable = case continuation of "continuation=true" => true
                                                 | "continuation=false" => false
                                                 | _ => invalid ()
            val proof_timeout =
              case Option.mapPartial TheoryCache.parse_timeout_text (KV.value "proof_timeout" timeout) of
                  SOME value => value
                | NONE => invalid ()
            val source_name_key =
              case KV.value "source_name_key" source_name of
                  SOME key => if HolbuildHash.valid_sha256 key then key else invalid ()
                | NONE => invalid ()
            fun optional_binding key parse (lines as line :: rest) =
                  (case KV.value key line of
                       SOME text => (parse text, rest)
                     | NONE => (NONE, lines))
              | optional_binding _ _ [] = (NONE, [])
            fun heavy_timeout text =
              case TheoryCache.parse_timeout_text text of
                  SOME timeout => timeout
                | NONE => invalid ()
            fun continuation_text text =
              case String.fromString text of
                  SOME ok => if continuable then SOME ok else invalid ()
                | NONE => invalid ()
            val (heavy, bindings) = optional_binding "heavy_tactic_timeout" heavy_timeout bindings
            val (continuation_ok, parents) = optional_binding "continuation_ok" continuation_text bindings
          in {continuation_ok = continuation_ok, timeouts = {normal = proof_timeout, heavy = heavy} : ProofSetup.proof_timeouts,
              source_name_key = source_name_key, parents = map parent parents} end
      | _ => invalid ()
  end

fun probe_generation_path store family reference = store_path store family (reference ^ ".gen")

val scan_family_prefix = "probe-scan-"

fun scan_family checkout {package, relative_path} =
  scan_family_prefix ^ HolbuildHash.string_sha256 (KV.render [checkout, package, relative_path])

fun scan_verdict_store () = Storage.share_store (HolbuildCache.cache_root ())

fun latest_scan_verdict family =
  Option.mapPartial LargeInt.fromString
    (Base.read_probe_sidecar_if_present (store_path (scan_verdict_store ()) family "verdict") 32 "invalid scan verdict")

fun record_scan_verdict family started =
  let val store = scan_verdict_store ()
      val path = store_path store family "verdict"
  in
    if not (FS.access (Path.dir path, [])) then ()
    else
      Storage.with_store_family_lease store family (fn () =>
        if not (FS.access (Path.dir path, [])) then ()
        else
          let
            val lock = HolbuildFileLock.acquire_exclusive_path_wait {path = path ^ ".lock"}
            fun release () = HolbuildFileLock.release lock
            fun update () =
              if started > getOpt (latest_scan_verdict family, 0)
              then HolbuildFileUtil.write_text_atomic path (LargeInt.toString started ^ "\n")
              else ()
          in (update () handle e => (release (); raise e)) before release () end)
  end

fun record_local_scan_verdict (project : HolbuildProject.t) node started =
  let val family = scan_family (#root project)
        {package = Base.package node, relative_path = HolbuildBuildPlan.relative_path node}
  in record_scan_verdict family started end

type scan_provenance = {assumed : string list, skipped : string list}
type scan_record = {attempt : string, action : string, file : string, deps : string, runtime : string,
                    started : LargeInt.int, provenance : scan_provenance}

fun scan_binding line =
  List.exists (fn field => String.isPrefix field line) ["scan=", "assumed=", "skipped="]

fun scan_record lines : scan_record option =
  let
    fun names key =
      map (valOf o String.fromString) (List.mapPartial (KV.value key) lines)
  in
    case KV.find "scan" lines of
        NONE => NONE
      | SOME row =>
          (case String.tokens Char.isSpace row of
               [attempt, action, file, deps, runtime, started] => SOME
                 {attempt = attempt, action = action, file = file, deps = deps, runtime = runtime,
                  started = valOf (LargeInt.fromString started),
                  provenance = {assumed = names "assumed", skipped = names "skipped"}}
             | _ => raise Base.Error "invalid scan point binding")
  end

fun probe_deps_path generation = generation ^ ".deps-heap"

fun probe_deps_heap generation states =
  let
    val text = Base.read_probe_sidecar (probe_deps_path generation) 65 "invalid probe dependency heap"
  in
    case KV.lines text of
        [sha] => if List.exists (fn state => state = sha) states then SOME sha else NONE
      | _ => NONE
  end
  handle Base.Error _ => NONE | OS.SysErr _ => NONE | IO.Io _ => NONE

fun restored_probe_deps_heap generation path states =
  case probe_deps_heap generation states of
      SOME sha => SOME (path sha)
    | NONE => deps_heap_from_chain (map path states)

fun write_probe_deps_heap generation deps_heap =
  let val path = probe_deps_path generation
  in
    case deps_heap of
        SOME sha => HolbuildFileUtil.write_text_atomic path (sha ^ "\n")
      | NONE => Base.remove_file path
  end

fun probe_pending_path generation = generation ^ ".pending"

fun probe_generation_reference fields =
  case (KV.find "point" fields, KV.find "gen" fields) of
      (SOME point, SOME gen) =>
        if HolbuildHash.valid_sha256 point andalso HolbuildHash.valid_sha256 gen
        then point ^ "." ^ gen
        else raise Base.Error "invalid probe generation reference"
    | _ => raise Base.Error "missing point or gen in probe handle"

fun publish_probe_generation wait generation before_install contents =
  if FS.access (generation, []) then false
  else
    let
      val path = generation ^ ".lock"
      val _ = Base.ensure_parent path
      fun publish () =
        if FS.access (generation, []) then false
        else
          let
            val (rows, deps_heap) = contents ()
            fun commit paths =
              (before_install (); HolbuildFileUtil.rename_replace paths;
               before_install () handle e => (Base.remove_file generation; raise e))
          in
            (write_probe_deps_heap generation deps_heap;
             HolbuildFileUtil.write_text_atomic_using commit generation (KV.render rows);
             true)
            handle e => (Base.remove_file (probe_deps_path generation); raise e)
          end
    in
      HolbuildFileLock.with_exclusive_path_wait_using wait {path = path} publish
    end

fun publish_probe_point store family publish_chain {budget, before_install} {restored, deps_heap} sidecar metadata =
  let
    val wait as {check, ...} = getOpt (budget, HolbuildFileLock.unbounded_wait)
    val base = Base.drop_suffix ".point" sidecar
    val generation = probe_generation_path store family (Path.file base)
    fun contents () =
      let
        val _ = check ()
        val chain = saved_chain restored (base ^ ".save")
        val shas = map Path.file (publish_chain chain)
        val deps_heap = Option.map FS.fullPath (case deps_heap of
            SOME heap => SOME heap | NONE => deps_heap_from_chain chain)
        val role = Option.map #2
          (List.find (identifies_deps_heap deps_heap o #1) (ListPair.zipEq (chain, shas)))
        val module_digest = case budget of NONE => module_sha256
                          | SOME _ => module_sha256_using (checked_digest check)
        val modules =
          Redblackset.listItems
            (Redblackset.addList (Redblackset.empty String.compare,
               map (fn {id, digest, file} => String.concatWith " " ["module", id, digest, file])
                   (referenced_modules module_digest chain)))
      in (map (fn sha => "state " ^ sha) shas @ modules @ metadata, role) end
  in
    (* A generation, once recorded, names its states for good: a handle already
       printed for it must keep resolving to them.  Of two builds that record
       it at once, one holds its lock and stores the states, and the other
       finds it recorded. *)
    ignore (publish_probe_generation wait generation before_install contents);
    Base.remove_checkpoint (base ^ ".save");
    Base.remove_file sidecar
  end handle Storage.UnusableState msg => raise Base.Error msg

fun publish_probe_reference_using budget store family publish_chain ancestry points_dir name {announce, before_install} =
  let
    val sidecar = Path.concat (points_dir, name ^ ".point")
    val wait as {check, ...} = getOpt (budget, HolbuildFileLock.unbounded_wait)
    val _ = check ()
  in
    case Base.read_probe_sidecar_if_present sidecar Base.probe_metadata_limit
           "probe point metadata exceeds 16 MiB" of
        NONE => announce ()
      | SOME text =>
          let
            val metadata =
              if String.isSuffix "\ncomplete\n" text then
                KV.lines (Base.drop_suffix "complete\n" text)
              else raise Base.Error ("incomplete probe point metadata: " ^ Path.file sidecar)
            val _ = ignore (parse_probe_metadata sidecar (List.filter (not o scan_binding) metadata))
            val lock = HolbuildFileLock.acquire_shared_path_wait_using wait
              {path = probe_pending_path (probe_generation_path store family name)}
            fun release () = HolbuildFileLock.release lock
          in
            ((announce (); publish_probe_point store family publish_chain
                {budget = budget, before_install = before_install} ancestry sidecar metadata)
             handle e => (release (); raise e))
            before release ()
          end
  end

val publish_probe_reference = publish_probe_reference_using NONE

fun publish_probe_handle store family publish_chain ancestry points_dir line =
  let
    val fields = String.fields (fn c => c = #"\t") line
    fun announce () = HolbuildStatus.message_stdout (line ^ "\n")
  in
    if KV.find "state" fields <> SOME "saved" then announce ()
    else publish_probe_reference store family publish_chain ancestry points_dir (probe_generation_reference fields)
      {announce = announce, before_install = fn () => ()}
  end

fun publish_continuations store family publish_chain ancestry points_dir =
  let
    val rows = Base.read_probe_sidecar (Path.concat (points_dir, "continuations"))
                 Base.probe_metadata_limit "checked continuation evidence exceeds 16 MiB"
    fun publish line =
      case String.tokens Char.isSpace line of
          [start, name] =>
            (case (Int.fromString start, String.fields (fn c => c = #".") name) of
                 (SOME offset, [point, gen]) =>
                   if offset >= 0 andalso HolbuildHash.valid_sha256 point andalso HolbuildHash.valid_sha256 gen
                   then (publish_probe_reference store family publish_chain ancestry points_dir name
                     {announce = fn () => (), before_install = fn () => ()}; (offset, name))
                   else raise Base.Error "invalid checked continuation reference"
               | _ => raise Base.Error "invalid checked continuation reference")
        | _ => raise Base.Error "invalid checked continuation row"
  in map publish (KV.lines rows) end

fun call_generation store family reference =
  let
    val path = probe_generation_path store family reference
    val lines = KV.lines (HolbuildFileUtil.read_regular_text path)
    fun stored_blob line = String.isPrefix "state " line orelse String.isPrefix "module " line
    fun module_row line =
      case KV.strip_prefix "module " line of
          NONE => NONE
        | SOME row =>
            (case String.tokens (fn c => c = #" ") row of
                 [id, digest, file] => SOME ({id = id, digest = digest, file = file} : module_reference)
               | _ => raise Base.Error ("invalid probe point module row: " ^ Path.file path))
    val {continuation_ok, timeouts, source_name_key, parents} =
      parse_probe_metadata path (List.filter (fn line => not (stored_blob line orelse scan_binding line)) lines)
  in
    ({continuation_ok = continuation_ok, timeouts = timeouts, source_name_key = source_name_key,
      parents = parents, states = List.mapPartial (KV.strip_prefix "state ") lines,
      modules = List.mapPartial module_row lines}, scan_record lines)
  end

fun probe_generation store family reference =
  case call_generation store family reference of
      (generation, NONE) => generation
    | (_, SOME _) => raise Base.Error "scan states are only for solver calls"

fun carry_probe_generation store previous family publish_chain reference =
  let
    val generation = probe_generation_path store family reference
    fun contents () =
      let
        val old = probe_generation_path store previous reference
        val lines = KV.lines (HolbuildFileUtil.read_regular_text old)
        val states = List.mapPartial (KV.strip_prefix "state ") lines
        val paths = map (store_path store previous) states
        val shas = map Path.file (publish_chain paths)
        val metadata = List.filter (not o String.isPrefix "state ") lines
        val deps_heap = Option.map Path.file (restored_probe_deps_heap old (store_path store previous) states)
        val role = Option.map #2 (List.find (fn (sha, _) => SOME sha = deps_heap) (ListPair.zipEq (states, shas)))
      in (map (fn sha => "state " ^ sha) shas @ metadata, role) end
    val published = publish_probe_generation HolbuildFileLock.unbounded_wait generation (fn () => ()) contents
    val {states, ...} = probe_generation store family reference
    val _ = if published then () else List.app (ignore o Storage.state_parent o store_path store family) states
  in states end

(* The files under DIR with their contents' hashes, in name order; a link is
   named with its target text and followed to the contents it resolves to
   (a directory once, so a loop ends), and a special file is only named. *)
fun tree_digest dir =
  let
    fun files seen rel =
      List.concat
        (map (fn path =>
                 let
                   val name = if rel = "" then Path.file path else Path.concat (rel, Path.file path)
                   val label = HolbuildSha256.string_hex name
                   val link = Posix.FileSys.ST.isLink (Posix.FileSys.lstat path)
                   val target = if link then " -> " ^ HolbuildSha256.string_hex (Posix.FileSys.readlink path) else ""
                   val kind = Posix.FileSys.stat path handle OS.SysErr _ => Posix.FileSys.lstat path
                   val real = OS.FileSys.fullPath path handle OS.SysErr _ => path
                 in
                   if Posix.FileSys.ST.isDir kind then
                     (label ^ target ^ "/") ::
                     (if List.exists (fn p => p = real) seen then [] else files (real :: seen) name)
                   else if Posix.FileSys.ST.isReg kind then [label ^ target ^ " " ^ HolbuildHash.file_sha256 path]
                   else [label ^ target ^ " other"]
                 end)
             (Storage.children (if rel = "" then dir else Path.concat (dir, rel))))
  in
    Redblackset.listItems (Redblackset.addList (Redblackset.empty String.compare, files [OS.FileSys.fullPath dir] ""))
  end

(* What the script can read of its run, besides its environment: the
   action's declared extra inputs, the contents of its scratch inputs and of
   the tool cache it sees, and that cache's name and local directory.
   The child digests its own environment except for plumbing variables
   that name a path of this run or are read only to run a build.  Poly stamps every save, so
   equal runs never give equal bytes; a point is one generation for as long
   as this is the same. *)
fun probe_inputs ({tool_cache, scratch} : TheoryCache.script_inputs) tc (action : Base.theory_action) =
  let
    val local_cache =
      case Storage.local_tool_cache_key (Option.map #dir tool_cache) of
          SOME key => ["tool-cache-dir=" ^ key]
        | NONE => []
  in
    String.concatWith ","
      ("holbuild-probe-inputs-v1" :: Base.exact_toolchain_key tc :: FS.fullPath (#holdir tc) ::
       Option.getOpt (#inputs_key action, "") ::
       Option.getOpt (Option.map #name tool_cache, "") ::
       String.concatWith ";" (case tool_cache of SOME {dir, ...} => tree_digest dir | NONE => []) ::
       map HolbuildHash.file_sha256 scratch @ local_cache)
  end

fun probe_run_inputs script_inputs tc (action : Base.theory_action) =
  let val inputs = probe_inputs script_inputs tc action
  in
    if isSome (Base.session_checkpoints ()) then
      inputs ^ "," ^ HolbuildHash.string_sha256 (HolbuildKVCodec.render
        (["holbuild-session-probe-v1", #package action, #relative_path action,
          #deps_key action, Base.module_store tc] @ map Base.theory_load_key_line (#loads action)))
    else inputs
  end

val probe_lease_env = "HOLBUILD_PROBE_LEASE"

(* HOME is the host's own only where the action runs in a private home. *)
fun probe_plumbing () =
  ["TMPDIR=", "TMP=", "TEMP=", "PWD=", "OLDPWD=", "_=", "HOLBUILD_ACTION_ROOT=",
   TheoryCache.tool_cache_env ^ "=", TheoryCache.scratch_input_env ^ "=", "HOLBUILD_EARLY_FAILURE=",
   "HOLBUILD_EDIT_FAILURE=", "HOLBUILD_SOURCE_LOAD_CONTEXT=", Base.report_missing_loads_env ^ "=", probe_lease_env ^ "="] @
  (if HolbuildActionSandbox.active () then ["HOME="] else []) @
  HolbuildPlanRecord.execution_env_prefixes

(* The local heap store checks for missing modules and module ids. The
   shared store also has a digest for each module in its heap manifest. *)
fun missing_saved_modules path =
  map #2 (List.filter (not o module_file_has_id) (saved_module_ids path))
  handle e => (Base.warn ("could not list the theory modules of " ^ path ^ ": " ^ General.exnMessage e); [])

(* Whether a run may start from a context or failed-prefix checkpoint.  Saved
   ML state does not include files written by the script, so a theory with
   declared outputs replays the whole script to recreate them in the fresh
   stage; a traced run replays it too, as does a marked one, which reports
   every point of the proofs it runs. *)
fun checkpoint_source_reusable policy (action : Base.theory_action) =
  null (#extra_outputs action) andalso not (ProofSetup.trace_steps policy)

fun resumes_from_checkpoints policy action =
  checkpoint_source_reusable policy action andalso not (ProofSetup.probe_points_enabled policy)

(* What the last theory script written resumes from, as result phases: a
   count of 1 for its kind (failed prefix, theorem or definition context,
   deps heap; none for a fresh preload), the failed prefix's step count,
   the resume point's source offset and, for a failed prefix, a bound on
   the first source byte the edit changed. *)
val resume_steps = ref ([] : (string * LargeInt.int) list)

(* resbyten: the source offset of the first byte where the theorem's tactic
   differs from the prefix the failed-prefix checkpoint at PATH ran (its
   .prefix), or of the prefix's end when the tactic still starts with it,
   so no byte before it changed.  Nothing without a readable .prefix. *)
fun first_changed_byte path (checkpoint : HolbuildTheoryCheckpoints.checkpoint) =
  let
    val ran = Base.read_text (path ^ ".prefix")
    val now = #tactic_text checkpoint
    fun same i = i < size ran andalso i < size now andalso String.sub (ran, i) = String.sub (now, i)
    fun differ i = if same i then differ (i + 1) else i
  in
    [("resbyten", LargeInt.fromInt (#tactic_start checkpoint + differ 0))]
  end
  handle IO.Io _ => []

(* Counts checkpoints dropped after a child failed to load or resume them. *)
val dropped_checkpoints = ref 0

(* A failed action publishes before reporting its result, which includes this count. *)
val published_checkpoints = ref 0

(* What this exec-action's publish did with the host's failed-prefix record
   (record_prefix), reported for a failed action as pubrecwhy: 1 recorded
   the prefix the cache took, 2 recorded the prefix restored unchanged, 3
   removed it as the run passed, 4 removed it as the newest checkpoint is
   no failed prefix, 5 removed it as the cache took no prefix and none was
   restored unchanged, 6 could not write it, 7 recorded the prefix staged
   for an upload after the result, 8 left the record of a run that started
   after this one.  0: no record was considered. *)
val published_record = ref 0

(* Host records carry this start time. A run preserves records from later starts. *)
val run_started = ref Time.zeroTime
fun run_stamp t = StringCvt.padLeft #"0" 24 (LargeInt.toString (Time.toNanoseconds t))
fun later_run text =
  List.exists
    (fn line => case KV.value "run" line of
         SOME run => run > run_stamp (!run_started)
       | NONE => false)
    (KV.lines text)

(* The blobs a restore took from this host's record (try_record): another
   action's upload of them may have failed, so they count as in the remote
   cache only once a read or a put there says so. *)
val record_blobs = ref ([] : string list)

(* The attempt that record named, if any (a check that answered before its
   upload), whose upload may have been skipped or cut short: the files it
   restored are then published again unless the cache's entry holds them,
   and a record rewritten for them without an upload still names it. *)
val record_attempt = ref (NONE : string option)

val pending_checkpoint_published = ref false

(* Entries this exec-action's publish of shared checkpoints read from the
   remote cache, since the build started: a failed action's pubgetn, as it
   publishes before its result.  A passing action publishes after it, off
   the client's path, so its record has none. *)
val publish_remote_reads = ref 0
val publish_remote_reads_mutex = Mutex.mutex ()

(* Counts heap loads rejected by the child for a missing or mismatched module. *)
val rejected_heap_modules = ref 0

(* A retry must bypass a deps heap the child gave up loading. *)
val discarded_deps_heap = ref false

fun ensure_theorem_checkpoint_parents (checkpoints : HolbuildTheoryCheckpoints.checkpoint list) =
  List.app (fn {in_local, context_path, failed_prefix_path, ...} =>
    if in_local then () else
      (if context_path = "" then () else Base.ensure_parent context_path;
       Base.ensure_parent failed_prefix_path))
    checkpoints

type failed_point_resume = {start : int, chain : string list, deps_heap : string option,
                            timeouts : ProofSetup.proof_timeouts,
                            source_name_key : string, continuation_ok : string}

datatype edit_resume =
  CheckedContext of {boundary : int, chain : string list, deps_heap : string option}
| CheckedFailedPoint of failed_point_resume
| ReplayEdit
| ResumeAtOrBefore of int

fun resume_chain (CheckedContext {chain, ...}) = chain
  | resume_chain (CheckedFailedPoint {chain, ...}) = chain
  | resume_chain _ = []

fun resume_deps_heap (CheckedContext {deps_heap, ...}) = deps_heap
  | resume_deps_heap (CheckedFailedPoint {deps_heap, ...}) = deps_heap
  | resume_deps_heap _ = NONE

fun resume_ancestry resume =
  {restored = getOpt (Option.map resume_chain resume, []),
   deps_heap = Option.mapPartial resume_deps_heap resume}

fun failed_point_matches action (checkpoints : HolbuildTheoryCheckpoints.checkpoint list) requested_timeouts
                         {start, timeouts, source_name_key, continuation_ok} =
  source_name_key = point_source_name_key action andalso
  ProofSetup.proof_timeouts_satisfy requested_timeouts timeouts andalso
  List.exists (fn c => #theorem_start c = start andalso
    ProofSetup.without_proof_timeout (#failed_prefix_ok c) = ProofSetup.without_proof_timeout continuation_ok)
    checkpoints

fun completed_proofs_path checkout (action : Base.theory_action) =
  Path.concat (Storage.completed_proofs_store (Storage.share_store (Base.checkpoint_cache_root ())),
    Storage.checked_index_identity checkout {package = #package action, relative_path = #relative_path action})

fun write_theory_script tc capture defer_proofs policy completion_checkout root checkpoint_root base_context (action : Base.theory_action) source_text checkpoints declaration_checkpoints terminations declarations time_declarations script_start preload timeout_marker resume =
  let
    val _ = resume_steps := []
    val source_name = #source_name action
    val logical = #logical action
    val generated_script = Path.concat (Path.dir script_start, Base.generated_script_file)
    val load_lines = map (Base.theory_load_line root) (#loads action)
    fun proof_record _ =
      let
        val directory = Path.mkAbsolute {path = completed_proofs_path completion_checkout action, relativeTo = FS.getDir ()}
        val _ = Base.ensure_dir directory
        val {entry, groups} = ProofSetup.scan_proof_entries action source_text checkpoints terminations
      in
        {directory = directory, entry = entry, groups = groups}
      end
    val scan = if isSome defer_proofs then NONE else Option.map proof_record (ProofSetup.scan_failures policy)
  in
  if not (ProofSetup.checkpoint_enabled policy) then
    ((if ProofSetup.promotes_preload policy then Base.write_promoting_preload else Base.write_plain_preload) load_lines preload;
     Base.write_text generated_script (ProofSetup.instrumented_source tc defer_proofs policy scan {share_failed_prefix = false, restored = false} (SOME timeout_marker) source_name source_text 0 checkpoints [] terminations declarations time_declarations);
     {context = base_context, files = [preload, script_start], failure_checkpoints = [],
      failed_prefix_context = NONE, resume_before = 0, prefix_complete = true})
  else
    let
      val base = action_checkpoint_base checkpoint_root action
      val deps_key = #deps_key action
      val deps_loaded = Storage.deps_loaded_path base deps_key
      val deps_ok = ProofSetup.deps_checkpoint_ok_text deps_key
      fun ensure_source_checkpoint_parents () =
        if not (ProofSetup.theorem_saves_enabled policy) then ()
        else
          (ensure_theorem_checkpoint_parents checkpoints;
           List.app (fn {context_path, ...} => Base.ensure_parent context_path) declaration_checkpoints)
      fun run_from_deps_checkpoint () =
        (ensure_source_checkpoint_parents ();
         Base.write_text generated_script (ProofSetup.instrumented_source tc NONE policy scan {share_failed_prefix = false, restored = true} (SOME timeout_marker) source_name source_text 0 checkpoints declaration_checkpoints terminations declarations time_declarations);
         ProofSetup.checkpoint_resume_message logical ["from: deps-loaded checkpoint"];
         resume_steps := [("resdepsn", 1)];
         {context = TheoryCache.HolState deps_loaded, files = [script_start], failure_checkpoints = [deps_loaded],
          failed_prefix_context = NONE, resume_before = 0, prefix_complete = true})
      (* A theory that isn't a target saves no deps heap: its failed
         prefix, if any, is then a child of the base state. *)
      fun run_from_fresh_preload () =
        ((if ProofSetup.checkpoint_saves_enabled policy then Storage.remove_deps_checkpoint_descendants base deps_key else ());
         ensure_source_checkpoint_parents ();
         if ProofSetup.saves_progress policy then Base.write_preload capture load_lines deps_loaded deps_ok preload
         else Base.write_plain_preload load_lines preload;
         Base.write_text generated_script (ProofSetup.instrumented_source tc NONE policy scan {share_failed_prefix = not (ProofSetup.saves_progress policy), restored = false} (SOME timeout_marker) source_name source_text 0 checkpoints declaration_checkpoints terminations declarations time_declarations);
         {context = base_context, files = [preload, script_start], failure_checkpoints = [],
          failed_prefix_context = NONE, resume_before = 0, prefix_complete = true})
      fun write_prefix_script origin contexts checkpoint =
        (ensure_source_checkpoint_parents ();
         Base.write_text generated_script (ProofSetup.failed_prefix_resume_source origin policy scan contexts timeout_marker source_name source_text checkpoints declaration_checkpoints terminations declarations time_declarations checkpoint))
      fun run_from_failed_prefix {checkpoint, step_count} =
        let
          val path = #failed_prefix_path checkpoint
          val _ = write_prefix_script ProofSetup.PrefixFile (ProofSetup.deps_checkpoint_exists deps_loaded deps_key) checkpoint
          val _ = ProofSetup.checkpoint_resume_message logical
            ["from: failed-prefix checkpoint in " ^ #safe_name checkpoint,
             "restoring proof-ir prefix with " ^ Int.toString step_count ^ " successful leaf steps"]
          val _ = resume_steps := [("resfpn", 1), ("resstepn", LargeInt.fromInt step_count),
                                   ("resboundary", LargeInt.fromInt (#boundary checkpoint))] @
                                  first_changed_byte path checkpoint
        in
          {context = TheoryCache.HolState path, files = [script_start], failure_checkpoints = [path, deps_loaded], failed_prefix_context = SOME (path, step_count),
           resume_before = #theorem_start checkpoint, prefix_complete = false}
        end
      fun run_from_replay {boundary, path, safe_name, kind, failure_checkpoints} =
        let
          val _ = ensure_source_checkpoint_parents ()
          val _ = Base.write_text generated_script (ProofSetup.instrumented_source tc NONE policy scan {share_failed_prefix = false, restored = true} (SOME timeout_marker) source_name source_text boundary checkpoints declaration_checkpoints terminations declarations time_declarations)
          val _ = ProofSetup.checkpoint_resume_message logical
            ["from: " ^ kind ^ " checkpoint after " ^ safe_name,
             "continuing at: " ^ ProofSetup.source_location_text (#source_file action) source_text boundary]
          val _ = resume_steps := [("resctxn", 1), ("resboundary", LargeInt.fromInt boundary)]
        in
          {context = TheoryCache.HolState path, files = [script_start], failure_checkpoints = failure_checkpoints @ [deps_loaded],
           failed_prefix_context = NONE, resume_before = boundary, prefix_complete = true}
        end
      fun failed_prefix_at_least_as_late failed NONE = true
        | failed_prefix_at_least_as_late failed (SOME replay) =
            #boundary (#checkpoint failed) >= #boundary replay
      val (local_resume, limit) =
        case resume of
            NONE => (true, NONE)
          | SOME (ResumeAtOrBefore offset) => (true, SOME offset)
          | _ => (false, NONE)
      val resumes = local_resume andalso resumes_from_checkpoints policy action
      fun bounded boundary items =
        case limit of NONE => items | SOME offset => List.filter (fn item => boundary item <= offset) items
      val failed_prefix =
        if resumes andalso ProofSetup.proof_steps_enabled policy then
          ProofSetup.best_resumable_failed_prefix_checkpoint (ProofSetup.tactic_timeout policy)
            (ProofSetup.heavy_tactic_timeout policy) limit checkpoints
        else NONE
      val replay =
        if resumes then ProofSetup.best_replay_candidate (ProofSetup.tactic_timeout policy) base
          (bounded #boundary checkpoints) (bounded #boundary declaration_checkpoints)
        else NONE
    in
      case resume of
          SOME (CheckedContext {boundary, ...}) =>
            let
              val run = run_from_replay {boundary = boundary, path = TheoryCache.hol_context_path base_context,
                                         safe_name = "checked declaration", kind = "context", failure_checkpoints = []}
            in {context = base_context, files = #files run, failure_checkpoints = [],
                failed_prefix_context = NONE, resume_before = boundary, prefix_complete = true} end
        | SOME (CheckedFailedPoint {start, ...}) =>
            let
              val checkpoint = valOf (List.find (fn c => #theorem_start c = start) checkpoints)
              val _ = write_prefix_script ProofSetup.ProbePoint true checkpoint
              val _ = resume_steps := [("resfpn", 1), ("resboundary", LargeInt.fromInt (#boundary checkpoint))]
            in {context = base_context, files = [script_start], failure_checkpoints = [],
                failed_prefix_context = NONE, resume_before = start, prefix_complete = false} end
        | _ => case failed_prefix of
          SOME failed =>
            if failed_prefix_at_least_as_late failed replay then run_from_failed_prefix failed
            else (case replay of SOME replay' => run_from_replay replay' | NONE => run_from_failed_prefix failed)
        | NONE =>
            case replay of
                SOME replay' => run_from_replay replay'
              | NONE =>
                  if ProofSetup.deps_checkpoint_exists deps_loaded deps_key then run_from_deps_checkpoint ()
                  else run_from_fresh_preload ()
    end
  end

fun failure_detail policy (action : Base.theory_action) source_text boundaries termination_diagnostics failure_output
                   {message = msg, statement_source_matches, primary_log, proof_reported} =
  let
    val source_file = #source_file action
    val failure_output_path =
      case primary_log of SOME _ => primary_log | NONE => TheoryCache.captured_output_path_option failure_output
    val goal_state =
      Option.mapPartial
        (HolbuildTheoryDiagnostics.summarize_goal_state_with_log_reference
           (TheoryCache.captured_output_has_retained_log failure_output))
        failure_output_path
    val plan_position = Option.mapPartial HolbuildTheoryDiagnostics.plan_position_summary failure_output_path
    val trace_context = if ProofSetup.trace_steps policy then Option.mapPartial HolbuildTheoryDiagnostics.summarize_trace_steps failure_output_path else NONE
    val static_error =
      if proof_reported then NONE
      else Option.mapPartial (fn path => HolbuildTheoryDiagnostics.static_error_summary source_file source_text
        (String.fields (fn c => c = #"\n") (Base.read_text path))) failure_output_path
    val source_context = Option.mapPartial
      (HolbuildTheoryDiagnostics.summarize_failed_fragment_source
         source_file source_text boundaries termination_diagnostics)
      failure_output_path
    val termination_context =
      Option.mapPartial
        (HolbuildTheoryDiagnostics.summarize_termination_goal_source
           source_file source_text termination_diagnostics)
        failure_output_path
    val signal_exit = TheoryCache.hol_exit_line TheoryCache.hol_signal_marker msg
    val statement_boundaries =
      if Option.isSome source_context orelse Option.isSome termination_context orelse Option.isSome signal_exit
      then [] else boundaries
    val child_failure =
      if Option.isSome static_error then NONE
      else Option.mapPartial
        (HolbuildTheoryDiagnostics.child_failure_summary source_file source_text statement_boundaries
           {source_name = #source_name action, statement_source_matches = statement_source_matches})
        failure_output_path
    val summaries = List.mapPartial (fn summary => summary)
      [trace_context, static_error, source_context, termination_context,
       plan_position, goal_state, child_failure]
    val detail =
      if null summaries then msg ^ "\n"
      else
        let
          val fallback =
            if Option.isSome child_failure then ""
            else
              case String.fields (fn c => c = #"\n") msg of
                  [] => "hol run failed while building theory script\n"
                | first :: _ =>
                    first ^ "\n" ^
                    (case TheoryCache.hol_silent_exit_line msg of SOME line => line ^ "\n" | NONE => "")
        in
          String.concat summaries ^ fallback ^
          (case signal_exit of NONE => "" | SOME line => line ^ "\n")
        end
  in
    detail ^ TheoryCache.retained_log_reference failure_output
  end

exception DatParentHeaderError of string

fun read_dat_parents path =
  let
    fun bad msg = raise DatParentHeaderError ("invalid theory parent header in " ^ path ^ ": " ^ msg)
  in
    case DatHeader.read_parents path of
        DatHeader.Success parents =>
          if List.exists (fn {thy, hash} => thy = "min" andalso hash <> "") parents
          then bad "nonempty bootstrap parent hash" else parents
      | DatHeader.Failure msg => bad msg
  end

fun read_dat_parent_hashes path =
  let
    fun insert ({thy = "min", ...}, parents) = parents
      | insert ({thy, hash}, parents) = Binarymap.insert (parents, thy, hash)
  in
    List.foldl insert (Binarymap.mkDict String.compare) (read_dat_parents path)
  end

fun install_theory_stage check_cancelled cache_allowed policy {stage, logical, source_file, input_key, outputs,
                                                              staged_extra_outputs, generated_metadata, log_dir} =
  let
    val {sig_path, sml_path, data_path} = outputs
    val staged_sig = Storage.staged_theory_file stage logical ".sig"
    val staged_sml = Storage.staged_theory_file stage logical ".sml"
    val staged_dat = Storage.staged_theory_file stage logical ".dat"
    val dat_parents = read_dat_parents staged_dat
    val staged_trace = Storage.staged_theory_file stage logical ".tr.gz"
    val trace_path = Base.drop_suffix ".dat" data_path ^ ".tr.gz"
    val _ =
      if ProofSetup.trknl_enabled policy then
        if Storage.file_exists staged_trace then
          (Base.copy_binary staged_trace trace_path;
           Base.link_or_copy_file trace_path (Base.hfs_remapped_path trace_path))
        else raise Base.Error ("tracing kernel did not produce expected proof trace: " ^ staged_trace)
      else ()
    val _ = Base.copy_binary staged_dat data_path
    val _ = Base.link_or_copy_file data_path (Base.hfs_remapped_path data_path)
    val _ = Base.copy_binary staged_sig sig_path
    val _ = Base.link_or_copy_file sig_path (Base.hfs_remapped_path sig_path)
    val dat_replacements = Storage.stage_dat_replacements stage logical data_path
    val sml_text = Base.rewrite_all dat_replacements (Base.read_text staged_sml)
    val _ = Base.write_text sml_path sml_text
    val _ = Base.link_or_copy_file sml_path (Base.hfs_remapped_path sml_path)
    val _ = check_cancelled ()
    val _ =
      if cache_allowed then
        Base.detail_time_phase "build.exec.publish_cache"
          (fn () => ignore (TheoryCache.publish_theory_cache (TheoryCache.cache_warning_subject logical source_file)
                                      input_key
                                      (ProofSetup.tactic_timeout policy)
                                      staged_sig {path = sml_path, text = sml_text}
                                      {path = staged_dat, parents = dat_parents}
                                      (if ProofSetup.trknl_enabled policy then SOME staged_trace else NONE)
                                      staged_extra_outputs generated_metadata))
      else ()
  in
    Base.remove_file (Storage.current_checkpoint_failure_log log_dir)
  end

fun theory_name_from_logical logical =
  if Base.has_suffix "Theory" logical then Base.drop_suffix "Theory" logical else logical

type stage_files = {stage : string,
  staged_source : string, child_policy : string, preload : string, theory_exporter : string,
  script_start : string, parents_report : string, mldeps_report : string, timeout_marker : string,
  script_active : string, script_finished : string, build_log : string, probe_config : string}

fun stage_files stage source_file : stage_files =
  let fun path name = Path.concat (stage, name)
  in
    {stage = stage, staged_source = path (Path.file source_file),
     child_policy = Base.child_policy_path stage false, preload = path "holbuild-preload.sml",
     theory_exporter = path "holbuild-export-theory.sml", script_start = path Base.script_start_file,
     parents_report = path "holbuild-theory-parents.txt", mldeps_report = path "holbuild-theory-mldeps.txt",
     timeout_marker = path "holbuild-tactic-timeout.txt", script_active = path Base.script_active_file,
     script_finished = path Base.script_finished_file, build_log = path Base.script_build_log_file,
     probe_config = path Base.probe_config_file}
  end

(* Callers prepare the stage before choosing the final dependency context,
   so staged files here must not depend on parent outputs. *)
fun prepare_theory_stage_with_verdict verdict_ready edit_parents scan record_script_error speculative check_only
                                      time_declarations tc root (action : Base.theory_action) =
  let
    val stage_root = Storage.stage_root_at root (#input_key action)
    val {stage, child_policy, script_start, theory_exporter, parents_report, mldeps_report, ...} =
      stage_files (action_stage root action) (#source_file action)
    fun stage_input {path, from} =
      let val dst = Base.normalize_path (Base.in_root stage_root path)
      in Base.ensure_parent dst; Base.copy_binary from dst end
  in
    Base.remove_tree stage_root;
    Base.ensure_dir stage;
    (* HOL exports the theory into .hol/objs and reports any failure to
       create that directory, a full disk included, as a path that "already
       exists but is not a directory"; created here, a full disk fails the
       export's own writes, which name it.  Unlike ensure_dir, mkDir raises
       what stops it, and the stage was just emptied. *)
    FS.mkDir (Path.concat(stage, ".hol"));
    FS.mkDir (Path.concat(stage, ".hol/objs"));
    (* Extra inputs go in first, so holbuild's own files overwrite any
       input staged at the same path. *)
    List.app stage_input (#inputs action);
    Base.write_child_policy_with
      {module_cache = not speculative orelse Base.reads_module_store ()} tc child_policy;
    Base.write_theory_script_start speculative scan edit_parents time_declarations record_script_error
      script_start (#source_file action);
    Base.write_theory_exporter
      {sig_path = Storage.staged_theory_file stage (#logical action) ".sig",
       path = theory_exporter,
       parents_report = SOME parents_report,
       mldeps_report = SOME mldeps_report,
       pipelined = speculative, check_only = check_only, verdict_ready = verdict_ready, edit_parents = edit_parents, scan = scan}
  end

val prepare_theory_stage = prepare_theory_stage_with_verdict NONE NONE false false

(* Set for the next run_theory_action on the same thread: the theory child
   exec-action or a local pipelined build started ahead of the action's
   parents, which the run joins instead of starting one, once it has written
   the preload and the script the child evaluates next.  Per thread, as a
   local build runs several. *)
val attached_child_tag : (unit -> unit) option Universal.tag = Universal.tag ()

fun set_attached_child join = Thread.setLocal (attached_child_tag, join)

fun take_attached_child () =
  Option.join (Thread.getLocal attached_child_tag) before set_attached_child NONE

type preloaded_child =
  {context : unit -> string option, ready : string option, release : unit -> unit,
   active : unit -> bool, released : unit -> bool, stop : unit -> unit,
   observation : TheoryCache.child_observation ref,
   child : {wait : unit -> unit * Time.time, done : unit -> bool, stop : unit -> unit},
   admission : (int * LargeInt.int) * (int * LargeInt.int)}

val preloaded_child_tag : preloaded_child option Universal.tag = Universal.tag ()
fun set_preloaded_child child = Thread.setLocal (preloaded_child_tag, child)
fun take_preloaded_child () =
  Option.join (Thread.getLocal preloaded_child_tag) before set_preloaded_child NONE

(* Set by a local build (build_theory) for its theory's runs on the same
   thread: what to do before a child that preloads the theory's
   dependencies afresh, its first run's or a retry's. *)
val fresh_preload_fill_tag : (unit -> unit) option Universal.tag = Universal.tag ()

(* The preload offers its heap before running the script. Only the captured
   heap can be published as this action's own. *)
datatype heap_capture = NoCapture | CaptureHeap | CaptureHeapAndModules
val capture_deps_heap = ref NoCapture
val captured_deps_heap = ref (NONE : string option)

(* Set when a preload requests capture, even if capture fails. *)
val preloaded_deps_heap = ref false

(* The theory modules the captured heap loads, linked from the host's store
   into a private directory when the preload saved it, with the ids it
   requires: the publication uploads these, as a restore may later replace
   a module in the store (fetch_heap_modules). *)
val captured_heap_modules = ref (NONE : {dir : string, modules : (string * string) list} option)

fun drop_heap_snapshot () =
  case !captured_heap_modules of
      SOME {dir, ...} => (captured_heap_modules := NONE; HolbuildRemoveTree.remove_untrusted dir)
    | NONE => ()

(* Links the modules of HEAP, all in STORE, into a new directory there; NONE
   if the heap names a file outside the store, which isn't published, or
   one the store no longer has with the id the heap requires. *)
fun snapshot_heap_modules store heap =
  let val modules = saved_module_ids heap
  in
    case List.find (fn (_, path) => not (store_module_file store path)) modules of
        SOME (_, path) =>
          (Base.warn ("not sharing the deps-loaded heap: " ^
                 (if Path.dir path = store andalso heap_module_name (Path.file path)
                  then "its theory module " ^ Path.file path ^ " is gone"
                  else "it loads " ^ path ^ ", outside the theory module store"));
           NONE)
      | NONE =>
      let
        val dir = store_temp (Path.concat (store, ".heap-snapshot"))
        val linked =
          (Base.ensure_dir dir;
           map (fn (id, path) =>
                  let val copy = Path.concat (dir, Path.file path)
                  in Posix.FileSys.link {old = path, new = copy}; (id, copy) end)
               modules)
          handle e => (HolbuildRemoveTree.remove_untrusted dir; raise e)
      in
        case List.find (not o module_file_has_id) linked of
            NONE => SOME {dir = dir, modules = linked}
          | SOME (_, copy) =>
              (Base.warn ("not sharing the deps-loaded heap: its theory module " ^ Path.file copy ^
                     " was replaced by one of another id");
               HolbuildRemoveTree.remove_untrusted dir;
               NONE)
      end
  end

fun test_pause var =
  case OS.Process.getEnv var of
      NONE => ()
    | SOME dir =>
        let
          val release = Path.concat (dir, "release")
          fun wait () =
            if Storage.file_exists release then () else (OS.Process.sleep (Time.fromMilliseconds 10); wait ())
        in
          Base.write_text (Path.concat (dir, "reached")) ""; wait ()
        end

(* Runs F, the theory child's run, taking the deps heap when the preload
   asks (write_preload): its SHA-256, if it is a plain file, goes in
   captured_deps_heap, its modules in LINK_MODULES's store, if any, in
   captured_heap_modules, and removing the request lets the child go on.  Only the first request
   counts: script code could write the next. *)
fun with_deps_heap_capture link_modules deps_loaded f =
  let
    val request = Base.deps_heap_capture_request deps_loaded
    val mutex = Mutex.mutex ()
    val finished = ref false
    fun locked g = (Mutex.lock mutex; g () before Mutex.unlock mutex)
    fun requested () = FS.access (request, []) handle OS.SysErr _ => false
    fun plain_file path = Posix.FileSys.ST.isReg (Posix.FileSys.lstat path) handle OS.SysErr _ => false
    fun heap_sha () =
      if plain_file deps_loaded then SOME (HolbuildHash.file_sha256 deps_loaded) else NONE
      handle e => (Base.warn ("could not hash the deps-loaded heap: " ^ General.exnMessage e); NONE)
    fun snapshot store =
      snapshot_heap_modules store deps_loaded
      handle e => (Base.warn ("could not link the deps-loaded heap's theory modules: " ^ General.exnMessage e); NONE)
    val refused = Base.deps_heap_refused_modules deps_loaded
    (* A heap that requires a module HOL refused isn't shared: its
       theory's module in the store is another, or will be. *)
    fun requires_refused () =
      Storage.file_exists refused andalso
      let val ids = String.tokens Char.isSpace (Base.read_text refused)
      in List.exists (fn (id, _) => List.exists (fn r => r = module_id_hex id) ids) (saved_module_ids deps_loaded)
      end
    (* Whatever fails, the request goes, so the child goes on.  Tests hold
       it (HOLBUILD_TEST_CAPTURE_PAUSE) to change the heap's modules after
       the preload saved it. *)
    fun take () =
      ((preloaded_deps_heap := true;
        test_pause "HOLBUILD_TEST_CAPTURE_PAUSE";
        if requires_refused () then
          Base.warn "not sharing the deps-loaded heap: it requires a theory module HOL refused"
        else
          (captured_deps_heap := heap_sha ();
           case (!captured_deps_heap, link_modules) of
               (SOME _, SOME store) =>
                 (captured_heap_modules := snapshot store;
                  if Option.isSome (!captured_heap_modules) then ()
                  else captured_deps_heap := NONE)
             | _ => ()))
       handle e =>
         (Base.warn ("not sharing the deps-loaded heap: " ^ General.exnMessage e);
          captured_deps_heap := NONE;
          drop_heap_snapshot () handle _ => ());
      Base.remove_file refused handle _ => ();
      Base.remove_file request handle _ => ())
    fun watch () =
      if locked (fn () => !finished) then ()
      else if requested () then take ()
      else (OS.Process.sleep (Time.fromMilliseconds 10); watch ())
    val _ = captured_deps_heap := NONE
    val _ = drop_heap_snapshot ()
    val watcher = Thread.fork (watch, [])
    (* A child that stops between writing its refused list and its request
       leaves them for nobody to take. *)
    fun stop () =
      (locked (fn () => finished := true);
       while Thread.isActive watcher do OS.Process.sleep (Time.fromMilliseconds 10);
       Base.remove_file refused handle _ => ();
       Base.remove_file request handle _ => ())
  in
    (f () handle e => (stop (); raise e)) before stop ()
  end

fun start_in_background f =
  let
    val mutex = Mutex.mutex ()
    val finished = ConditionVar.conditionVar ()
    val outcome = ref NONE
    val stopped = ref false
    fun locked g = (Mutex.lock mutex; g () before Mutex.unlock mutex)
    fun run () =
      let
        val t0 = Time.now ()
        val value =
          (if locked (fn () => !stopped) then raise Thread.Interrupt else HolbuildDependencies.Done (f ()))
          handle e => HolbuildDependencies.Failed e
      in
        locked (fn () => (outcome := SOME (value, Time.- (Time.now (), t0)); ConditionVar.broadcast finished))
      end
    val thread = Thread.fork (run, [])
    fun wait () =
      let
        fun loop () =
          case !outcome of
              SOME result => result
            | NONE => (ConditionVar.wait (finished, mutex); loop ())
        val _ = Mutex.lock mutex
        val (value, took) = loop ()
        val _ = Mutex.unlock mutex
      in
        (HolbuildDependencies.outcome_value value, took)
      end
    (* Children may register after stop, so keep killing them until the work exits. *)
    fun stop () =
      let
        fun until_returned () =
          if isSome (locked (fn () => !outcome)) then ()
          else (HolbuildProcessGroup.kill_thread_children thread;
                OS.Process.sleep (Time.fromMilliseconds 50);
                until_returned ())
      in
        locked (fn () => stopped := true);
        HolbuildProcessGroup.kill_thread_children thread;
        ignore (Thread.fork (until_returned, []))
      end
  in
    {wait = wait, stop = stop, done = fn () => isSome (locked (fn () => !outcome))}
  end

(* The caller owns the stage and its declared extra outputs after success.
   A speculative run (an outline or a proof on outlined parents) logs to
   speculative_log and leaves all outputs staged for the caller. It produces
   no theory module. *)
val script_failure = ref (fn (_ : string * string * string) => ())

fun observing_script_failure observe run =
  let val previous = !script_failure
  in
    script_failure := observe;
    (run () before script_failure := previous) handle e => (script_failure := previous; raise e)
  end

fun write_probe_config policy time_steps (action : Base.theory_action)
      {input_key, probe_config, probe_store, probe_points_dir, family, scan_family, scan_started, source_hash, probe_inputs, plumbing,
       depth, replay_until, boundaries, termination_diagnostics, probe_attempt, lease} =
  let
    val deps_key = #deps_key action
    fun tactic_span decl first last = String.concatWith ":" (map Int.toString [decl, first, last])
  in
    Base.write_text probe_config
           (KV.render ["points_dir=" ^ probe_points_dir,
                       "generations_dir=" ^ Path.concat (probe_store, family),
                       "family=" ^ family,
                       "scan_family=" ^ scan_family, "scan_started=" ^ scan_started,
                       "capture_probes=" ^ Bool.toString (ProofSetup.probe_points_enabled policy),
                       "declaration_cpu=" ^ Bool.toString (ProofSetup.probe_points_enabled policy),
                       "file=" ^ source_hash, "deps=" ^ deps_key, "source_name_key=" ^ point_source_name_key action,
                       "runtime=" ^ ProofSetup.runtime_identity (), "inputs=" ^ probe_inputs,
                       "plumbing=" ^ String.concatWith "," plumbing,
                       "action=" ^ input_key,
                       "proof_timeout=" ^ TheoryCache.timeout_text (ProofSetup.tactic_timeout policy),
                       "heavy_tactic_timeout=" ^ TheoryCache.timeout_text (ProofSetup.heavy_tactic_timeout policy),
                       "declaration_limit=" ^ Int.toString Base.probe_metadata_limit,
                       "replay_until=" ^ getOpt (Option.map Int.toString replay_until, ""),
                       "standalone_failed_prefix_depth=" ^
                         depth,
                       "tactic_spans=" ^
                         (if time_steps orelse ProofSetup.probe_points_enabled policy then String.concatWith ","
                           (map (fn ({theorem_start, tactic_start, tactic_end, ...} : HolbuildTheoryCheckpoints.boundary) =>
                                   tactic_span theorem_start tactic_start tactic_end) boundaries @
                            map (fn ({definition_start, tactic_start, tactic_end, ...} : HolbuildTheoryCheckpoints.termination) =>
                                   tactic_span definition_start tactic_start tactic_end) termination_diagnostics)
                          else ""),
                       "attempt=" ^ probe_attempt,
                       "lease=" ^ lease])
  end

(* A file that makes HOL write LOADED and then wait for RELEASE. *)
fun write_gate resumed base =
  let
    val file = base ^ ".sml"
    val release = base ^ ".release"
    val loaded = base ^ ".loaded"
    val quote = HolbuildToolchain.sml_string
  in
    Base.write_text file
      (if resumed then "val _ = HolbuildRuntime.wait_for_release " ^ quote loaded ^ " " ^ quote release ^ ";\n"
       else "val _ = let fun wait () = if OS.FileSys.access (" ^ quote release ^
       ", []) then () else (OS.Process.sleep (Time.fromMilliseconds 1); wait ()) in " ^
       "TextIO.closeOut (TextIO.openOut " ^ quote loaded ^ "); wait () end;\n");
    {file = file, loaded = loaded, release = release}
  end

exception ScriptFailure of string
exception RetryMissingLoad

type verdict_event =
  {log : string, handles : string list, run_id : string, executions : string, parents : (string * string) list,
   declaration_rows : string option, declaration_cpu_rows : string option,
   failure : string option, scan : HolbuildStatus.scan_summary option,
   replay_timing_path : string, resumed_declaration : int option}
(* With CONFIRM, HOL loads its saved state and waits before the script until
   CONFIRM returns the input key that the run then answers for. *)
type verdict_observer =
  {confirm : (unit -> string) option,
   edit : bool, report_parents : bool, time_steps : bool, report : ((unit -> unit) -> verdict_event -> unit) option, scan_report : (string list -> unit) option,
   proof_failure : (HolbuildStatus.proof_failure option -> unit) option,
   point_ready : (string list -> unit) option, replay_until : int option,
   scan_log : FailureScan.log_observer option,
   (* Whether the parents are confirmed. If not, the run's saved places aren't offered. *)
   validate : ({log : string, declaration_path : string, parents : (string * string) list option,
                passed : bool} -> bool) option}

exception RetryCheckedHierarchy
(* A declared input was replaced while the theory's child ran. *)
exception InputsReplaced

type action_checkpoints =
  {boundaries : HolbuildTheoryCheckpoints.boundary list,
   theorem_checkpoints : HolbuildTheoryCheckpoints.checkpoint list,
   declaration_checkpoints : HolbuildTheoryCheckpoints.declaration_checkpoint list,
   termination_diagnostics : HolbuildTheoryCheckpoints.termination list,
   declarations : HolbuildTheoryCheckpoints.declaration_scan,
   deps : HolbuildDependencies.t option}

type theory_run =
  {action : Base.theory_action, tc : HolbuildToolchain.t, root : string, checkout : string,
   checkpoint_root : string, base_context : TheoryCache.hol_context, cache_allowed : bool,
   speculative_log : {log_dir : string, time_steps : bool, caller_cleans_stage : bool} option,
   sources : {original_source : string, script_source : string, completion_checkout : string option},
   checkpoints : action_checkpoints}

type early_failure_report =
  {ready : string, log : string, resume : unit -> unit, detail : string, timed_out : bool,
   admission : int * LargeInt.int} -> unit

type checked_evidence =
  {publishable : bool, context_paths : {start : int, boundary : int, path : string} list,
   resumed : edit_resume option, handles : string list, continuations : (int * string) list,
   resume_before : int, prefix_complete : bool, source_hash : string, declaration_path : string,
   saves_before_contexts : int, timed_out : bool,
   (* Remembers the states the run has stored already. *)
   publish_chain : string list -> string list}

type run_hooks =
  {check_cancelled : unit -> unit, inputs_stand : unit -> bool, retrying : unit -> unit,
   observe_child : TheoryCache.child_observation ref -> unit,
   observe_checked : (checked_evidence -> unit) option, on_verdict : verdict_observer option}

val no_hooks : run_hooks =
  {check_cancelled = fn () => (), inputs_stand = fn () => true, retrying = fn () => (), observe_child = fn _ => (),
   observe_checked = NONE, on_verdict = NONE}

type attempt = {resume : edit_resume option, policy : ProofSetup.checkpoint_policy,
                early_failure : early_failure_report option}

local

fun require_inputs inputs_stand = if inputs_stand () then () else raise InputsReplaced

val failure_message = "hol run failed while building theory script"
val point_load_failure = "could not load checked state"
val missing_module = "Required module missing or changed"

type run_script =
  {context : TheoryCache.hol_context, files : string list, failure_checkpoints : string list,
   failed_prefix_context : (string * int) option, resume_before : int, prefix_complete : bool}

type checkpoint_attempt =
  {base : string, deps_loaded : string, direct_leaf : string option, script : run_script,
   termination_repl : string option}

type run_stage =
  {files : stage_files, stage_root : string, log_dir : string,
   staged_extra_outputs : (string * string) list}

datatype child_start = Attached of (unit -> unit) | Preloaded of preloaded_child
  | Launch of TheoryCache.child_observation ref

type gate = {file : string, pass : TheoryCache.child_observation ref -> unit}

type child_plan =
  {start : child_start, gate : gate option, fresh_preload : bool, run_context : TheoryCache.hol_context, resumes : bool,
   restore_files : string list, early_failure : early_failure_report option,
   capture : bool, link_modules : string option}

datatype answer = Unanswered | Passed | FailureReported
type verdict_state = {answer : answer, validated : bool}
type verdict =
  {state : verdict_state ref, observer : verdict_observer option,
   ready : string option, edit_parents : string option, run_id : string, log : string,
   declaration_path : string, replay_timing_path : string, resumed_declaration : int option,
   record : unit -> unit}

type run_reports = {verdict : verdict, scan : FailureScan.t option, run_log : RunLog.t,
                    failure_source : FailureScan.source, record_script_error : bool,
                    probe_failure : string}

type run_leases =
  {probe_store : string, family : string option, scan_family : string option}

type prepared_run =
  {stage : run_stage, checkpoint : checkpoint_attempt, child : child_plan,
   reports : run_reports, leases : run_leases}

type generated_metadata = {parents : string list, mldeps : string list}

fun child_outcome ({start, ...} : child_plan) =
  case start of
      Attached _ => NONE
    | Preloaded {released, observation, ...} => if released () then #outcome (!observation) else NONE
    | Launch observation => #outcome (!observation)

fun child_exited_with_error child =
  case child_outcome child of
      SOME {status, ...} =>
        (case Posix.Process.fromStatus status of Posix.Process.W_EXITSTATUS code => code <> 0w0 | _ => false)
    | NONE => false

fun refresh_current_log build_log log_dir () =
  ignore (TheoryCache.finalize_current_log build_log (SOME (Storage.current_build_log log_dir)))

fun current_parents path =
  let
    fun parent line =
      case String.tokens Char.isSpace line of [name, hash] => (name, hash)
        | _ => raise Base.Error "invalid parent in edit-check verdict"
  in map parent (HolbuildKVCodec.lines (Base.read_text path)) end

fun create_verdict {observer, ready, edit_parents, run_id, log, declaration_path,
                    replay_timing_path, resumed_declaration, record} : verdict =
  {state = ref {answer = Unanswered, validated = false}, observer = observer, ready = ready,
   edit_parents = edit_parents, run_id = run_id, log = log, declaration_path = declaration_path,
   replay_timing_path = replay_timing_path, resumed_declaration = resumed_declaration, record = record}

fun answer ({state, ...} : verdict) = #answer (!state)
fun validated ({state, ...} : verdict) = #validated (!state)
fun set_answer ({state, ...} : verdict) answer =
  state := {answer = answer, validated = #validated (!state)}

fun validate_attempt ({state, observer, log, declaration_path, ...} : verdict) passed parents_path =
  Option.app (fn accept =>
    let
      val parents = Option.mapPartial (fn path =>
        if Storage.file_exists path then SOME (current_parents path) else NONE) parents_path
        handle IO.Io _ => NONE | OS.SysErr _ => NONE | Base.Error _ => NONE
      val validated = accept {log = log, declaration_path = declaration_path, parents = parents, passed = passed}
    in state := {answer = #answer (!state), validated = validated} end)
    (Option.mapPartial #validate observer)

fun report_verdict ({record, log, run_id, replay_timing_path, resumed_declaration, ...} : verdict)
                   report ({handles, executions, declaration_rows, declaration_cpu_rows} : RunLog.receipt)
                   {parents, failure, scan} =
  report record
    {log = log, handles = handles, run_id = run_id, executions = executions,
     declaration_rows = declaration_rows, declaration_cpu_rows = declaration_cpu_rows,
     replay_timing_path = replay_timing_path, resumed_declaration = resumed_declaration,
     parents = parents, failure = failure, scan = scan}

fun primary_failure ({scan, failure_source, ...} : run_reports) timeout_marker =
  case Option.mapPartial FailureScan.primary scan of
      SOME row => SOME row
    | NONE =>
        let val path = timeout_marker ^ ".proof-failure"
        in
          if not (Storage.file_exists path) then NONE
          else
            let val (row, _) = FailureScan.read_proof_failure failure_source path
            in
              if HolbuildStatus.collect_failure_notes () then SOME (FailureScan.with_notes
                (HolbuildMismatchNotes.read (path ^ "-hints")) 0 row)
              else SOME row
            end
        end

fun report_primary_failure (reports as {verdict = {observer, ...}, ...} : run_reports) timeout_marker =
  Option.app (fn observe => observe (primary_failure reports timeout_marker))
    (Option.mapPartial #proof_failure observer)

fun build_failure_with_notes reports timeout_marker error =
  if not (HolbuildStatus.build_failure_notes ()) then error
  else
    let
      val primary = primary_failure reports timeout_marker
        handle IO.Io _ => NONE | OS.SysErr _ => NONE | Base.Error _ => NONE
    in
      case primary of
          SOME (row as {notes = _ :: _, ...}) =>
            let
              fun attach ({message, artifacts = {log, scan, ...}, confirmed} : HolbuildStatus.failure) =
                Base.BuildFailure {message = message, confirmed = confirmed,
                                   artifacts = {log = log, scan = scan, primary_failure = SOME row}}
            in
              case error of
                  Base.BuildFailure failure => attach failure
                | Base.Error msg => attach (HolbuildStatus.inferred_failure msg HolbuildStatus.no_debug_artifacts)
                | _ => error
            end
        | _ => error
    end

fun emit_scan event observer fields =
  case observer of
      SOME report => report fields
    | NONE => if HolbuildStatus.json_mode () then HolbuildStatus.emit_json event fields else ()

datatype rejection = LoadedState | DirectLeaf | ResumedPoint | FailedPrefix of string
datatype classification_point = BeforeAnswer | AfterExit

fun classify_checkpoint point ({base_context, ...} : theory_run) ({resume, ...} : attempt)
                        ({script, direct_leaf, ...} : checkpoint_attempt) ({files = {stage, ...}, log_dir, ...} : run_stage) msg =
  let
    fun resume_mismatch msg =
      let
        val failure_output = TheoryCache.checkpoint_failure_output log_dir stage
        val output_text =
          case TheoryCache.captured_output_path_option failure_output of
              NONE => ""
            | SOME output_path => Base.read_text output_path handle _ => ""
        val failure_text = msg ^ "\n" ^ output_text
      in
        Option.isSome (TheoryCache.hol_silent_exit_line msg) orelse
        List.exists (fn marker => String.isSubstring marker failure_text)
          (["failed-prefix checkpoint cannot rewind",
           "failed-prefix checkpoint history does not match metadata",
           "failed-prefix proof path is not present in current proof-ir plan",
           "invalid proof-ir failed-prefix metadata",
           "termination checkpoint cannot complete in native scope",
           "proof-ir dynamic replay mismatch"] @
           (if isSome resume then ["no proof continuation in the failed point", point_load_failure] else []))
      end

    val loaded = TheoryCache.invalid_checkpoint_retryable base_context (#context script) msg
    val native_failure = isSome resume andalso
      (case direct_leaf of SOME leaf => native_checkpoint_load_rejected leaf msg | NONE => false)
    (* The final check can retain the failing log even when the loaded state wins. *)
    val resumed = (not loaded orelse point = AfterExit) andalso isSome resume andalso
      (native_failure orelse String.isSubstring point_load_failure msg orelse
       (case resume of SOME (CheckedFailedPoint _) => resume_mismatch msg | _ => false))
  in
    if loaded then SOME LoadedState
    else if native_failure then SOME DirectLeaf
    else if resumed then SOME ResumedPoint
    else case #failed_prefix_context script of
             SOME (path, _) => if resume_mismatch msg then SOME (FailedPrefix path) else NONE
           | NONE => NONE
  end

(* With saves disabled, an invalid checkpoint stays on disk and the retry restores none. *)
fun reject_checkpoint ({action, checkpoints = {theorem_checkpoints, declaration_checkpoints, ...}, ...} : theory_run)
                      policy ({base, deps_loaded, script, ...} : checkpoint_attempt) msg rejected =
  let
    val discards = ProofSetup.checkpoint_saves_enabled policy
    val discarding = if discards then "discarding" else "not resuming from"
    val module_error = String.isSubstring missing_module msg
    val deps_key = #deps_key action
    val loaded = TheoryCache.hol_context_path (#context script)
    fun note_rejection () = dropped_checkpoints := !dropped_checkpoints + 1
    fun reject_module () = rejected_heap_modules := !rejected_heap_modules + 1
  in
    case rejected of
        LoadedState =>
          let
            val _ =
              if module_error then
                (reject_module ();
                 discarded_deps_heap := true;
                 if discards then Storage.remove_deps_checkpoint_family base deps_key deps_loaded else ())
              else
                (if loaded = deps_loaded then discarded_deps_heap := true else ();
                 if discards then
                   TheoryCache.remove_loaded_checkpoint_descendants base deps_key deps_loaded theorem_checkpoints
                     declaration_checkpoints loaded
                 else ())
            val _ = note_rejection ()
            val line = List.find (String.isSubstring missing_module) (String.tokens (fn c => c = #"\n") msg)
            val _ = Base.warn (discarding ^ " invalid checkpoint after HOL state load failure: " ^ loaded ^
                          (case line of SOME text => " (" ^ text ^ ")" | NONE => ""))
          in Base.RetryInvalidCheckpoint end
      | DirectLeaf => RetryCheckedHierarchy
      | ResumedPoint =>
          (note_rejection ();
           if module_error then reject_module () else ();
           Base.warn "retrying without the checked state after a failed resume";
           Base.RetryInvalidCheckpoint)
      | FailedPrefix path =>
          (if discards then Base.remove_checkpoint path else ();
           note_rejection ();
           Base.warn (discarding ^ " failed-prefix checkpoint after failed resume: " ^ path);
           Base.RetryInvalidCheckpoint)
  end

fun tactic_timeout_error
      ({action, sources = {script_source = source_text, ...},
        checkpoints = {boundaries, termination_diagnostics, ...}, ...} : theory_run)
      ({files = {stage, timeout_marker, ...}, log_dir, ...} : run_stage) =
  let
    val {source_file, logical, ...} = action
    val words = String.tokens Char.isSpace (Base.read_text timeout_marker)
    val failure_output = TheoryCache.checkpoint_failure_output log_dir stage
    val failure_output_path = TheoryCache.captured_output_path_option failure_output
    val source_context =
      Option.mapPartial
        (HolbuildTheoryDiagnostics.summarize_failed_fragment_source
           source_file source_text boundaries termination_diagnostics)
        failure_output_path
    val goal_state =
      Option.mapPartial
        (HolbuildTheoryDiagnostics.summarize_goal_state_with_log_reference
           (TheoryCache.captured_output_has_retained_log failure_output))
        failure_output_path
    val plan_position = Option.mapPartial HolbuildTheoryDiagnostics.plan_position_summary failure_output_path
    val child_failure = Option.mapPartial
      (HolbuildTheoryDiagnostics.child_failure_summary source_file source_text []
         {source_name = #source_name action, statement_source_matches = fn () => true})
      failure_output_path
    val detail =
      String.concat
        [case source_context of NONE => "" | SOME text => text,
         case plan_position of NONE => "" | SOME text => text,
         case goal_state of NONE => "" | SOME text => text,
         case child_failure of NONE => "" | SOME text => text,
         TheoryCache.retained_log_reference failure_output]
    fun with_detail heading = heading ^ (if detail = "" then "" else "\n" ^ detail)
  in
    case rev words of
        seconds :: rev_label_words =>
          TheoryCache.error_with_captured_output
            (with_detail ("tactic timed out after " ^ seconds ^ "s while building " ^
                          logical ^ ": " ^ String.concatWith " " (rev rev_label_words)))
            failure_output
      | [] =>
          TheoryCache.error_with_captured_output
            (with_detail ("tactic timed out while building " ^ logical))
            failure_output
  end

fun checkpoint_failure_error
      ({action, sources = {script_source = source_text, ...},
        checkpoints = {boundaries, termination_diagnostics, ...}, ...} : theory_run)
      policy ({files = {stage, ...}, log_dir, ...} : run_stage) scan msg =
  let
    val failure_output = TheoryCache.checkpoint_failure_output log_dir stage
    val first_log = Option.mapPartial FailureScan.primary_log scan
    val summary = Option.mapPartial FailureScan.summary scan
    val continued = isSome summary
    val detail = failure_detail policy action source_text boundaries termination_diagnostics failure_output
                   {message = if continued then failure_message else msg,
                    statement_source_matches = fn () => true,
                    primary_log = if continued then first_log else NONE,
                    proof_reported = isSome first_log}
  in
    if continued then
      Base.BuildFailure (HolbuildStatus.inferred_failure detail
        {log = #log (TheoryCache.captured_output_debug_artifacts failure_output), scan = summary, primary_failure = NONE})
    else TheoryCache.error_with_captured_output detail failure_output
  end

fun describe_failure
      (request as {action, checkpoints = {boundaries, termination_diagnostics, ...}, ...} : theory_run)
      policy (run_stage as {files = {stage, timeout_marker, ...}, log_dir, ...} : run_stage)
      scan script_error msg =
  if Storage.file_exists timeout_marker then tactic_timeout_error request run_stage
  else
    case script_error of
        SOME excerpt =>
          Base.BuildFailure
            {message = "child failure:\n" ^ excerpt ^ "\n",
             confirmed = SOME {kind = "child_failure", source_file = SOME (#relative_path action)},
             artifacts = TheoryCache.captured_output_debug_artifacts
                           (TheoryCache.checkpoint_failure_output log_dir stage)}
      | NONE =>
          if not (null boundaries) orelse not (null termination_diagnostics) orelse
             HolbuildTheoryDiagnostics.has_child_parse_error (#source_file action) msg
          then checkpoint_failure_error request policy run_stage scan msg
          else Base.Error msg

fun failure_message_text (Base.Error msg) = msg
  | failure_message_text (Base.BuildFailure {message, ...}) = message
  | failure_message_text e = General.exnMessage e

(* Counts HOL's loading from later by the time it has waited since LOADED. *)
fun exclude_wait observation loaded =
  case !observation : TheoryCache.child_observation of
      {started = SOME started, launched_at, outcome} =>
        if loaded = Time.zeroTime then ()
        else observation := {started = SOME (started + Time.toMilliseconds (Time.- (Time.now (), loaded))),
                             launched_at = launched_at, outcome = outcome}
    | _ => ()

fun prepare direct_resume
      ({action, tc, root, checkout, checkpoint_root, base_context, speculative_log,
        sources = {original_source, script_source = source_text, completion_checkout},
        checkpoints = {boundaries, theorem_checkpoints, declaration_checkpoints, termination_diagnostics,
                       declarations, ...}, ...} : theory_run)
      ({check_cancelled, inputs_stand, observe_checked, on_verdict, ...} : run_hooks)
      ({resume, policy, early_failure} : attempt) : prepared_run =
  let
    val _ = check_cancelled ()
    val retained_scan = Option.mapPartial #scan_log on_verdict
    val _ = Option.app (fn {ready, ...} => ready NONE) retained_scan
    val observe_failure = Option.mapPartial #proof_failure on_verdict
    val _ = Option.app (fn observe => observe NONE) observe_failure
    val speculative = isSome speculative_log
    val {input_key, logical, source_file, deps_key, ...} = action
    val stage_root = Storage.stage_root_at root input_key
    val files as {stage, staged_source, preload, script_start, timeout_marker, script_active,
                  script_finished, probe_config, build_log, ...} = stage_files (action_stage root action) source_file
    val verdict_ready = Option.map (fn _ => Path.concat (stage, "holbuild-verdict-ready"))
                          (Option.mapPartial #report on_verdict)
    val edit_parents =
      if Option.map #report_parents on_verdict = SOME true
      then SOME (Path.concat (stage, "holbuild-edit-parents")) else NONE
    val marked = ProofSetup.probe_points_enabled policy
    val checked_evidence = ProofSetup.checked_evidence_enabled policy
    val time_steps = Option.map #time_steps on_verdict = SOME true orelse
                     Option.map #time_steps speculative_log = SOME true
    val preparation_timing = not checked_evidence andalso (ProofSetup.preparation_recheck () orelse time_steps)
    val recording = checked_evidence orelse preparation_timing

    val scan_seconds = if speculative then NONE else ProofSetup.scan_failures policy
    val scan_enabled = isSome scan_seconds
    val log_dir = getOpt (Option.map #log_dir speculative_log, Storage.current_log_dir root (#package action) logical)
    val checkpoint_base = action_checkpoint_base checkpoint_root action
    val deps_loaded = Storage.deps_loaded_path checkpoint_base deps_key
    val staged_extra_outputs =
      map (fn declaration => (declaration, Base.staged_extra_output_path stage declaration))
          (#extra_outputs action)
    val attached = take_attached_child ()
    val preloaded = take_preloaded_child ()
    val record_script_error =
      not scan_enabled andalso HolbuildStatus.json_mode () andalso not (HolbuildActionSandbox.active ()) andalso
      null boundaries andalso null termination_diagnostics
    val _ =
      if isSome attached orelse isSome preloaded then
        (* An ahead child is still waiting for the parent to release it. *)
        if record_script_error then Base.write_theory_script_start speculative scan_enabled edit_parents recording true script_start source_file
        else ()
      else prepare_theory_stage_with_verdict verdict_ready edit_parents scan_enabled record_script_error speculative
             (ProofSetup.checks_only policy) recording tc root action
    (* A script can read its own source even when the child runs only a suffix. *)
    val _ = Base.write_text staged_source original_source
    val _ = if ProofSetup.checkpoint_enabled policy andalso ProofSetup.checkpoint_saves_enabled policy then Base.ensure_parent deps_loaded else ()
    val _ =
      if ProofSetup.theorem_saves_enabled policy then
        ensure_theorem_checkpoint_parents theorem_checkpoints
      else ()
    val _ = Base.remove_file timeout_marker
    val _ = Base.remove_file (timeout_marker ^ ".proof-failure")
    val _ = if HolbuildStatus.collect_failure_notes () then Base.remove_file (timeout_marker ^ ".proof-failure-hints") else ()
    val _ = if scan_enabled then FailureScan.reset stage else ()
    val _ = if recording then (Base.remove_file script_active; Base.remove_file script_finished) else ()
    val probe_store = Storage.share_store (Base.checkpoint_cache_root ())
    val scan_family = scan_family checkout {package = #package action, relative_path = #relative_path action}
    val scan_started = Time.toMicroseconds (Time.now ())
    fun record_verdict () =
      if speculative then () else record_scan_verdict scan_family scan_started
    val probe_points_dir = if preparation_timing then Path.concat (stage, "holbuild-declaration-timings")
                           else probe_points_path checkpoint_base
    val probe_failure = Path.concat (probe_points_dir, Base.probe_failed_file)
    val source_hash = HolbuildHash.string_sha256 original_source
    val family = probe_family deps_key source_hash
    val publish_chain = checkpoint_publisher probe_store family (HolbuildToolchain.base_state tc)

    val scan_points = if scan_enabled andalso marked then
      SOME (FailureScan.prepare_points stage,
            checkpoint_publisher probe_store scan_family (HolbuildToolchain.base_state tc))
      else NONE
    val probe_attempt =
      if marked then Base.probe_attempt_id ()
      else if time_steps then HolbuildTempPath.new_token ()
      else ""
    val probe_inputs = if checked_evidence then probe_run_inputs (TheoryCache.script_inputs ()) tc action else ""
    val plumbing = if probe_inputs = "" then [] else probe_plumbing ()
    val _ = Base.proof_source := NONE
    fun state_depth path depth =
      case saved_parent path of SOME parent => state_depth parent (depth + 1) | NONE => depth
    val _ =
      if recording then
        (Base.remove_tree probe_points_dir;
         Base.ensure_parent (Path.concat(probe_points_dir, "point"));
         Base.ensure_parent probe_config)
      else ()
    fun configure input_key =
      if recording then
         write_probe_config policy time_steps action
           {input_key = input_key, probe_config = probe_config, probe_store = probe_store, probe_points_dir = probe_points_dir,
            family = family, scan_family = scan_family, scan_started = LargeInt.toString scan_started,
            source_hash = source_hash, probe_inputs = probe_inputs, plumbing = plumbing,
            depth = if checked_evidence andalso ProofSetup.checks_only policy then
                      Int.toString (state_depth (TheoryCache.hol_context_path base_context) 1) else "",
            replay_until = Option.mapPartial #replay_until on_verdict,
            boundaries = boundaries, termination_diagnostics = termination_diagnostics,
            probe_attempt = probe_attempt, lease = getOpt (OS.Process.getEnv probe_lease_env, "")}
      else ()
    (* Before HOL starts even if the key changes later, so that an input staged
       at this path no longer has its declared digest. *)
    val _ = configure input_key
    val termination_repl = ProofSetup.termination_repl_output policy (SOME timeout_marker)
    val _ = Option.app Base.remove_checkpoint termination_repl
    val _ = List.app (Base.ensure_parent o #2) staged_extra_outputs
    val capture = !capture_deps_heap <> NoCapture andalso ProofSetup.saves_progress policy
    val run_spec = write_theory_script tc capture (if speculative andalso ProofSetup.proof_steps_enabled policy then SOME (ProofSetup.has_suspension_pruning tc) else NONE) policy completion_checkout root checkpoint_root base_context action source_text
                                    theorem_checkpoints declaration_checkpoints termination_diagnostics declarations
                                    (ProofSetup.timed_declarations policy orelse isSome observe_checked) script_start preload timeout_marker resume
    val ancestry as {restored = resumed_chain, ...} = resume_ancestry resume
    val direct_leaf = if direct_resume then Storage.direct_checkpoint_leaf (HolbuildToolchain.base_state tc) resumed_chain else NONE
    val run_context = getOpt (Option.map TheoryCache.HolState direct_leaf, #context run_spec)
    val _ = if isSome direct_leaf then resume_steps := ("resdirectn", 1) :: !resume_steps else ()
    val restore_files =
      case resumed_chain of
          [] => []
        | _ =>
            let
              val restore = Path.concat (stage, "holbuild-resume-point.sml")
              val load = if isSome direct_leaf then "" else
                load_hierarchy_code point_load_failure resumed_chain
              val resume_inputs =
                if ProofSetup.session_records_nothing policy
                then probe_run_inputs TheoryCache.no_script_inputs tc action else probe_inputs
              val validate = session_state_check point_load_failure resume_inputs plumbing
            in if load = "" andalso validate = "" then []
               else (Base.write_text restore (load ^ validate); [restore])
            end
    val fresh_preload = #files run_spec = [preload, script_start]
    val resumes = not fresh_preload orelse not (null resumed_chain)
    fun confirmed_gate confirm =
      let
        val {file, loaded, release} = write_gate resumes (Base.temp_near (Path.concat (stage, "holbuild-gate")))
        fun pass observation =
          (configure (confirm ());
           exclude_wait observation (Storage.modified_time loaded);
           Base.write_text release "")
      in {file = file, pass = pass} end
    val gate = Option.map confirmed_gate (Option.mapPartial #confirm on_verdict)
    val _ = if fresh_preload andalso null resumed_chain andalso
               TheoryCache.hol_context_path (#context run_spec) = HolbuildToolchain.base_state tc
            then Base.prepare_checked_preload preload else ()
    val preloaded =
      Option.mapPartial
        (fn preloaded =>
            if #active preloaded () andalso not fresh_preload andalso null resumed_chain andalso
               #context preloaded () = SOME (TheoryCache.hol_context_path (#context run_spec))
            then SOME preloaded
            else (#stop preloaded (); NONE))
        preloaded
    val _ =
      if not (Option.isSome attached) andalso fresh_preload then
        (!Base.before_fresh_preload ();
         Option.app (fn fill => fill ()) (Option.join (Thread.getLocal fresh_preload_fill_tag)))
      else ()
    (* A speculative child runs no checkpoints, so it starts from the
       preload, which then also loads the runtime its deferred proofs use. *)
    val _ =
      if speculative then
        Base.write_text preload
          (Base.read_text preload ^ HolbuildProofRuntimeModule.deferred_proofs_prelude tc)
      else ()

    val declaration_path = Path.concat (probe_points_dir, "declarations")
    val (resumed_declaration, replay_timing_path) =
      (if #prefix_complete run_spec then NONE else SOME (#resume_before run_spec),
       Path.concat (probe_points_dir, "edit-replay-timing"))
    val verdict = create_verdict
      {observer = on_verdict, ready = verdict_ready, edit_parents = edit_parents, run_id = probe_attempt,
       log = build_log, declaration_path = declaration_path, replay_timing_path = replay_timing_path,
       resumed_declaration = resumed_declaration, record = record_verdict}
    val failure_source : FailureScan.source =
      {source_file = source_file, source_text = source_text, boundaries = boundaries,
       termination_diagnostics = termination_diagnostics, detailed = isSome observe_failure}
    fun install_point (scan_points_dir, publish_scan_chain) {index, handle_line} =
      let
        val reference = probe_generation_reference (String.fields (fn c => c = #"\t") handle_line)
        val (store_family, publish, points_dir) =
          if index = 0 then (family, publish_chain, probe_points_dir)
          else (scan_family, publish_scan_chain, scan_points_dir)
      in
        fn budget =>
          (budget ();
           publish_probe_reference probe_store store_family publish ancestry points_dir reference
             {announce = fn () => (), before_install = fn () => (budget (); require_inputs inputs_stand)};
           Storage.file_exists (probe_generation_path probe_store store_family reference))
          handle InputsReplaced => false
      end
    val scan = Option.map (fn seconds => FailureScan.create
      {stage = stage, build_log = build_log, source = failure_source, seconds = seconds,
       report_failure = emit_scan "proof_failure" (Option.mapPartial #scan_report on_verdict),
       report_point = emit_scan "point_ready" (Option.mapPartial #point_ready on_verdict),
       install_point = Option.map install_point scan_points, retained_log = retained_scan}) scan_seconds
    fun checkpoint_file_id path =
      if Storage.checkpoint_exists path then SOME (FS.fileId path, FS.modTime path) else NONE
    fun wrote_checkpoint path previous =
      case checkpoint_file_id path of
          SOME (id, time) =>
            (case previous of NONE => true | SOME (old, saved) => FS.compare (id, old) <> EQUAL orelse time <> saved)
        | NONE => false
    fun context_paths () =
      List.mapPartial
        (fn {theorem_start, boundary, context_path, ...} : HolbuildTheoryCheckpoints.checkpoint =>
          if context_path = "" then NONE else SOME {start = theorem_start, boundary = boundary, path = context_path})
        theorem_checkpoints @
      map (fn {definition_start, boundary, context_path, ...} : HolbuildTheoryCheckpoints.declaration_checkpoint =>
        {start = definition_start, boundary = boundary, path = context_path}) declaration_checkpoints
    val previous_prefixes =
      if isSome observe_checked then
        map (fn path => (path, checkpoint_file_id path))
          (Redblackset.listItems (Redblackset.addList (Redblackset.empty String.compare,
             map #failed_prefix_path theorem_checkpoints)))
      else []
    val previous_contexts =
      if (isSome observe_checked orelse preparation_timing) andalso ProofSetup.context_checkpoints_enabled policy then
        map (fn entry => (entry, checkpoint_file_id (#path entry))) (context_paths ())
      else []
    fun point_saves () =
      if isSome observe_checked then
        length (List.filter (fn path => Base.has_suffix ".save" path andalso Storage.checkpoint_exists path)
                  (Storage.children probe_points_dir))
      else 0
    fun written_contexts () = List.mapPartial (fn (entry, previous) =>
        if wrote_checkpoint (#path entry) previous then SOME entry else NONE) previous_contexts
    fun observe publishable handles continuations point_saves =
      Option.app (fn record => record
        {publishable = publishable, context_paths = written_contexts (),
         resumed = resume, handles = handles, continuations = continuations,
         resume_before = #resume_before run_spec, prefix_complete = #prefix_complete run_spec, source_hash = source_hash,
         declaration_path = declaration_path, timed_out = Storage.file_exists timeout_marker,
         publish_chain = publish_chain,
         saves_before_contexts = point_saves +
           (if fresh_preload andalso Storage.checkpoint_exists deps_loaded then 1 else 0) +
           length (List.filter (fn (path, previous) => wrote_checkpoint path previous) previous_prefixes)})
        observe_checked
    fun report_declaration_timings () =
      Option.app (fn rows =>
        let
          val kept = Redblackset.addList (Redblackset.empty Int.compare, map #boundary (written_contexts ()))
          val timings = map (fn row => (row, Redblackset.member (kept, #boundary row))) rows
          val resumed = #resume_before run_spec
          val prefix_complete = #prefix_complete run_spec
          val timings =
            if resumed = 0 orelse not prefix_complete then timings
            else ({start = resumed, boundary = resumed, elapsed_us = 0, finished = true, cpu = NONE}, true) :: timings
        in
          HolbuildStatus.preparation_declarations
            {generation = run_stamp (Time.now ()), prefix_complete = prefix_complete} (fn row => row) timings
        end)
        (Base.read_declaration_timings declaration_path (fn _ => fn _ => ()))
      handle IO.Io _ => () | OS.SysErr _ => () | Base.Error _ => ()

    val run_log = RunLog.create
      {build_log = build_log, points_dir = probe_points_dir, refresh = refresh_current_log build_log log_dir,
       marked = marked, recording = recording, time_steps = time_steps, preparation_timing = preparation_timing,
       observes_checked = isSome observe_checked, needs_validation = isSome (Option.mapPartial #validate on_verdict),
       probe_attempt = probe_attempt, source_hash = source_hash, deps_key = deps_key,
       declarations = declarations, resume_before = #resume_before run_spec,
       probes = {point_saves = point_saves, observe = observe, report_declaration_timings = report_declaration_timings,
                 publish_handle = publish_probe_handle probe_store family publish_chain ancestry probe_points_dir,
                 publish_continuations = fn () =>
                   publish_continuations probe_store family publish_chain ancestry probe_points_dir}}
    val on_ready =
      if scan_enabled orelse fresh_preload orelse speculative orelse ProofSetup.repl_on_failure policy orelse
         not (ProofSetup.checkpoint_saves_enabled policy) orelse marked
      then NONE
      else early_failure
    val start =
      case (attached, preloaded) of
          (SOME join, _) => Attached join
        | (NONE, SOME child) => Preloaded child
        | (NONE, NONE) => Launch (ref TheoryCache.unstarted_child)
  in
    {stage = {stage_root = stage_root, files = files, log_dir = log_dir, staged_extra_outputs = staged_extra_outputs},
     checkpoint = {base = checkpoint_base, deps_loaded = deps_loaded, direct_leaf = direct_leaf,
                   script = run_spec, termination_repl = termination_repl},
     child = {start = start, gate = gate, fresh_preload = fresh_preload, run_context = run_context, resumes = resumes,
              restore_files = restore_files, early_failure = on_ready, capture = capture andalso fresh_preload,
              link_modules = if !capture_deps_heap = CaptureHeapAndModules then SOME (Base.module_store tc) else NONE},
     reports = {verdict = verdict, scan = scan, run_log = run_log, failure_source = failure_source,
                record_script_error = record_script_error, probe_failure = probe_failure},
     leases = {probe_store = probe_store, family = if marked orelse isSome observe_checked then SOME family else NONE,
               scan_family = Option.map (fn _ => scan_family) scan_points}}
  end


type child_wait = {wait : unit -> unit * Time.time, done : unit -> bool, stop : unit -> unit}

fun await_child pause step ({done, ...} : child_wait) =
  let
    fun loop () =
      case step (done ()) of
          SOME result => result
        | NONE => (pause (Time.fromMilliseconds 1); loop ())
  in loop () end

fun watch_child watch (child : child_wait) =
  watch () handle e => (#stop child (); ignore (#wait child () handle _ => ((), Time.zeroTime)); raise e)

fun poll_scan scan child_done =
  Option.app (fn scan => FailureScan.poll scan {child_done = child_done}) scan

fun scan_failed scan = Option.map FailureScan.failed scan = SOME true
fun scan_reported scan = Option.map FailureScan.reported scan = SOME true

fun await_scan scan check_cancelled (child : child_wait) =
  let
    fun step done =
      (poll_scan scan done;
       if done then SOME () else (check_cancelled (); NONE))
  in
    watch_child (fn () => await_child OS.Process.sleep step child) child;
    ignore (#wait child ())
  end

fun finish_footer ({verdict, run_log, ...} : run_reports) checked =
  RunLog.finish run_log {checked = checked, validated = validated verdict}

fun await_verdict request (attempt as {policy, ...} : attempt) checkpoint
      (stage as {files = {timeout_marker, ...}, ...} : run_stage)
      (reports as {verdict = verdict as {log, edit_parents, ...}, scan, run_log, ...} : run_reports)
      {ready, failure_ready, report} (child : child_wait) =
  let
    fun acknowledge marker f =
      (f (); Base.remove_file marker; SOME false)
      handle RetryMissingLoad => (OS.FileSys.remove marker; SOME true)
    fun pass () =
      let
        val _ = validate_attempt verdict true edit_parents
        val footer = RunLog.prepare run_log {validated = validated verdict}
      in
        report_verdict verdict report footer
          {parents = getOpt (Option.map current_parents edit_parents, []), failure = NONE, scan = NONE};
        set_answer verdict Passed
      end
    fun fail marker msg =
      if scan_reported scan orelse isSome (classify_checkpoint BeforeAnswer request attempt checkpoint stage msg) then ()
      else
        let
          val parents = marker ^ ".parents"
          val _ = validate_attempt verdict false (SOME parents)
          val detail = failure_message_text (describe_failure request policy stage scan NONE msg)
          val footer = RunLog.failure_footer run_log {validated = validated verdict, preview = SOME (marker ^ ".handles")}
          val _ = report_primary_failure reports timeout_marker
        in
          report_verdict verdict report footer
            {parents = current_parents parents, failure = SOME detail, scan = NONE};
          set_answer verdict FailureReported
        end
    fun step done =
      (poll_scan scan done;
       if done then SOME false
       else if Storage.file_exists ready then acknowledge ready pass
       else case failure_ready of
                SOME marker =>
                  if Storage.file_exists marker then
                    let val msg = failure_message ^ "\n" ^ TheoryCache.child_log_detail log
                    in acknowledge marker (fn () => fail marker msg) end
                  else NONE
              | NONE => NONE)
  in
    (* HOL still needs its stage to finish if hydration asks for a retry. *)
    if watch_child (fn () => await_child OS.Process.sleep step child) child then
      ((ignore (#wait child ()) handle Base.Error _ => ()); raise RetryMissingLoad)
    else ignore (#wait child ());
    if answer verdict = Passed orelse scan_reported scan orelse scan_failed scan then ()
    else (finish_footer reports false; raise ScriptFailure "HOL exited before reaching the end of the script")
  end

fun observed_admission () =
  (TheoryCache.admission_totals (), (!TheoryCache.hol_children_admitted, !TheoryCache.hol_children_admission_ms))

fun await_early_failure request (attempt as {policy, ...} : attempt) checkpoint
      (stage as {files = {build_log, timeout_marker, ...}, ...} : run_stage)
      ready report (before_run, (admitted_before, admitted_ms_before)) (child : child_wait) =
  let
    fun resume () = Base.remove_file ready
    fun report_if_final send =
      let val msg = failure_message ^ "\n" ^ TheoryCache.child_log_detail build_log
      in
        if isSome (classify_checkpoint BeforeAnswer request attempt checkpoint stage msg) then ()
        else
          case describe_failure request policy stage NONE NONE msg of
              Base.Error detail =>
                let val (count, ms) = TheoryCache.admission_since before_run
                in
                  send {ready = ready, log = build_log, resume = resume, detail = detail,
                        timed_out = Storage.file_exists timeout_marker,
                        admission = (admitted_before + count, admitted_ms_before + ms)}
                end
            | _ => ()
      end
    fun step done =
      if done then SOME ()
      else if Storage.file_exists ready then
        ((Option.app report_if_final report handle e =>
            Base.warn ("could not report the proof failure early: " ^ General.exnMessage e));
         resume ();
         SOME ())
      else NONE
  in
    await_child (ignore o Posix.Process.sleep) step child;
    ignore (#wait child ())
  end

fun run_child (request as {tc, ...} : theory_run) ({check_cancelled, inputs_stand, observe_child, ...} : run_hooks)
      (attempt as {policy, ...} : attempt)
      ({stage = run_stage as {files = {stage, preload, theory_exporter, timeout_marker, ...}, log_dir, ...},
        checkpoint = checkpoint as {deps_loaded, script, ...},
        child = {start, gate, fresh_preload, run_context, resumes, restore_files, early_failure, capture, link_modules},
        reports = reports as {verdict = {ready = verdict_ready, observer, ...}, scan, ...}, ...} : prepared_run) =
  let
    fun launch observation =
      let
        val _ = observe_child observation
        fun run ready =
          TheoryCache.run_hol_files_to_log_with_failure ready (Option.map FailureScan.expired scan) observation tc
            (TheoryCache.source_load_context (ProofSetup.checkpoint_target_enabled policy)
              (if List.exists (fn file => file = preload) (#files script) then "cold"
               else if TheoryCache.hol_context_path (#context script) = deps_loaded then "deps"
               else "prefix"))
            TheoryCache.theory_child_oom_score stage stage run_context
            (restore_files @ (case gate of SOME {file, ...} => [file] | NONE => []) @
             [Base.child_policy_path stage resumes] @ #files script @ [theory_exporter])
            Base.script_build_log_file (SOME (Storage.current_build_log log_dir)) failure_message
        (* Without a token of its own, a stopped thread would go on waiting for machine memory.
           A cancel from before the token is only seen by asking. *)
        fun start_run ready =
          start_in_background (fn () =>
            HolbuildProcessGroup.with_cancellation_token (fn _ => (check_cancelled (); run ready)))
      in
        case (verdict_ready, Option.mapPartial #report observer) of
            (SOME ready, SOME report) =>
              let
                val failure_ready =
                  if Option.map #edit observer = SOME true
                  then SOME (Path.concat (stage, "holbuild-edit-failure-ready")) else NONE
                val _ = if ProofSetup.probe_points_enabled policy
                        then Option.app (fn path => Base.remove_file (path ^ ".handles")) failure_ready else ()
                val child = start_run (Option.map TheoryCache.EditFailure failure_ready)
              in
                Option.app (fn {pass, ...} => watch_child (fn () => pass observation) child) gate;
                await_verdict request attempt checkpoint run_stage reports
                  {ready = ready, failure_ready = failure_ready, report = report} child
                handle e as ScriptFailure _ =>
                  (if HolbuildMismatchReport.enabled () then report_primary_failure reports timeout_marker else ();
                   raise e)
              end
          | _ =>
              case early_failure of
                  SOME report =>
                    let
                      val ready = Base.temp_near (Path.concat (stage, "holbuild-failure-ready"))
                      val admission = observed_admission ()
                      val child = start_run (SOME (TheoryCache.PrefixFailure ready))
                    in await_early_failure request attempt checkpoint run_stage ready (SOME report) admission child end
                | NONE =>
                    case scan of
                        SOME _ => await_scan scan check_cancelled (start_run NONE)
                      | NONE => run NONE
      end
    fun run () =
      case start of
          Attached join =>
            if fresh_preload then join ()
            else raise Base.Error "a child loading ahead needs a fresh preload"
        | Preloaded {ready, release, admission, child, observation, ...} =>
            (release ();
             observe_child observation;
             case ready of
                 SOME ready => await_early_failure request attempt checkpoint run_stage ready early_failure admission child
               | NONE => ignore (#wait child ()))
        | Launch observation => launch observation
    (* A promoting child removes its transient heap itself unless it ends while saving it. *)
    fun remove_scratch () =
      if ProofSetup.promotes_preload policy then Base.remove_file (Base.promote_scratch_path preload) else ()
  in
    check_cancelled ();
    TheoryCache.validate_hol_context (#context script);
    Base.detail_time_phase "build.exec.node.child_run"
      (fn () =>
        (((if capture then with_deps_heap_capture link_modules deps_loaded run else run ());
          if scan_failed scan then raise Base.Error failure_message else ())
          before (remove_scratch (); require_inputs inputs_stand))
         handle e => (remove_scratch ();
                      (case e of Base.Error _ => require_inputs inputs_stand | _ => ());
                      raise e))
  end

fun settle_failure
      (request as {tc, action, speculative_log, checkpoints = {theorem_checkpoints, ...}, ...} : theory_run)
      ({check_cancelled, ...} : run_hooks) (attempt as {policy, ...} : attempt)
      ({stage = run_stage as {stage_root, files = {stage, build_log, script_active, script_finished, timeout_marker, ...},
                             log_dir, ...},
        checkpoint = checkpoint as {script, deps_loaded, termination_repl, ...}, child,
        reports = reports as {verdict = verdict as {observer, edit_parents, record, ...}, scan, run_log,
                             record_script_error, probe_failure, ...}, ...} : prepared_run) msg =
  let
    val _ = Option.app FailureScan.clear_points scan
    val _ = Option.app (fn scan => FailureScan.finish_log scan
      {interrupted = fn () => isSome (Option.mapPartial (TheoryCache.death_signal o #status) (child_outcome child)),
       reserved_bytes = RunLog.reserved_bytes run_log, refresh = refresh_current_log build_log log_dir,
       after_trailer = fn () => test_pause "HOLBUILD_TEST_SCAN_TRAILER_PAUSE"}) scan
    val answered = answer verdict <> Unanswered
    val rejected =
      if answered orelse scan_failed scan then NONE
      else classify_checkpoint AfterExit request attempt checkpoint run_stage msg
    fun script_failed () =
      scan_failed scan orelse
      (Storage.file_exists script_active andalso not (Storage.file_exists probe_failure) andalso child_exited_with_error child)
    val checked = not (isSome rejected) andalso
      (script_failed () orelse (Storage.file_exists script_finished andalso child_exited_with_error child))
    (* Appending the footer changes the log past the recorded range. *)
    val script_error =
      if record_script_error andalso not (isSome (TheoryCache.hol_exit_line TheoryCache.hol_signal_marker msg))
      then TheoryCache.script_error_excerpt stage
      else NONE
    fun failure () = describe_failure request policy run_stage scan script_error msg
    fun report_failure report path =
      let
        val detail = failure_message_text (failure ())
        val footer = RunLog.failure_footer run_log {validated = validated verdict, preview = NONE}
        val _ = report_primary_failure reports timeout_marker
      in
        report_verdict verdict report footer
          {parents = current_parents path, failure = SOME detail, scan = Option.mapPartial FailureScan.summary scan}
      end
    val _ =
      if answered orelse isSome rejected then ()
      else
        (validate_attempt verdict false edit_parents;
         case (Option.mapPartial #report observer, edit_parents) of
             (SOME report, SOME path) =>
               if (checked orelse Option.map #edit observer <> SOME true) andalso Storage.file_exists path
               then report_failure report path else ()
           | _ => if scan_failed scan orelse child_exited_with_error child then record () else ())
    val _ = (if Storage.file_exists build_log then finish_footer reports checked else ())
      handle Base.Error reason => raise Base.Error (msg ^ "\n" ^ reason)
    val _ = check_cancelled ()
  in
    case rejected of
        SOME rejection => raise reject_checkpoint request policy checkpoint msg rejection
      | NONE =>
          let
            val error = build_failure_with_notes reports timeout_marker (failure ())
            val _ = report_primary_failure reports timeout_marker
            val _ = if ProofSetup.probe_points_enabled policy andalso
                       (script_failed () orelse Storage.file_exists timeout_marker)
                    then !script_failure (#package action, #relative_path action, #logical action) else ()
            fun clear_termination_repl () = Option.app Base.remove_checkpoint termination_repl
            val _ =
              (ProofSetup.run_failure_repl tc policy theorem_checkpoints (#failure_checkpoints script) deps_loaded stage
                 (TheoryCache.checkpoint_failure_output log_dir stage)
               before clear_termination_repl ())
              handle e => (clear_termination_repl (); raise e)
            val _ =
              if HolbuildStatus.json_mode () andalso Option.map #caller_cleans_stage speculative_log <> SOME true
              then Base.remove_tree stage_root else ()
          in
            raise error
          end
  end

fun settle_success check_cancelled (reports as {verdict = verdict as {log, edit_parents, record, ...}, ...} : run_reports) =
  (check_cancelled () handle e => (finish_footer reports false; raise e);
   if answer verdict = Passed then (finish_footer reports true; !Base.after_child_passed log)
   else (!Base.after_child_passed log; validate_attempt verdict true edit_parents; record (); finish_footer reports true))

fun with_run_leases ({probe_store, family, scan_family} : run_leases) run =
  let
    fun with_scan () =
      case scan_family of
          NONE => run ()
        | SOME name => Storage.with_store_family_lease probe_store name
            (fn () => (Base.ensure_dir (Path.concat (probe_store, name)); run ()))
  in
    case family of
        NONE => with_scan ()
      | SOME name => Storage.with_store_family_lease probe_store name
          (fn () =>
            let val dir = Path.concat (probe_store, name)
            in
              (if FS.access (dir, []) then FS.setTime (dir, NONE) else ());
              with_scan ()
            end)
  end

fun install_outputs ({action, root, cache_allowed, speculative_log, ...} : theory_run)
      policy check_cancelled
      ({stage = {files = {stage, build_log, parents_report, mldeps_report, ...}, log_dir, staged_extra_outputs, ...},
        reports = {verdict, ...}, ...} : prepared_run) : generated_metadata =
  let
    val {logical, source_file, input_key, ...} = action
    fun check_extra_outputs () =
      List.app
        (fn (declaration, staged) =>
            if not (Storage.file_exists staged) then
              raise Base.Error ("theory " ^ logical ^
                           " did not produce declared extra output: " ^ declaration)
            else if OS.FileSys.isDir staged then
              raise Base.Error ("declared extra output is not a file: " ^ declaration)
            else ())
        staged_extra_outputs

    val _ =
      if ProofSetup.trace_steps policy then
        if HolbuildStatus.json_mode () then
          HolbuildStatus.message_stdout (Base.echoed_log (Base.read_text build_log handle _ => ""))
        else
          (case TheoryCache.retained_or_ephemeral_output (HolbuildStatus.retain_debug_artifacts ())
                  (TheoryCache.stage_build_output stage) (Storage.current_proof_trace_log log_dir) of
               NONE => ()
             | SOME output => HolbuildStatus.message_stdout ("proof step trace log: " ^ TheoryCache.captured_output_path output ^ "\n"))
      else ()
  in
    if ProofSetup.checks_only policy then
      (Base.remove_file (Storage.current_checkpoint_failure_log log_dir); {parents = [], mldeps = []})
    else
      let
        val _ = check_extra_outputs ()
        val generated_metadata = TheoryCache.read_generated_load_metadata
                                  {parents_report = parents_report, mldeps_report = mldeps_report}
        val _ =
          if isSome speculative_log then ()
          else
            (if answer verdict = Passed andalso cache_allowed then
               HolbuildCache.remove_action (TheoryCache.cache_root ()) HolbuildCacheBackend.Rerun input_key
             else ();
             install_theory_stage check_cancelled cache_allowed policy
              {stage = stage, logical = logical, source_file = source_file, input_key = input_key,
               outputs = action_outputs root action, staged_extra_outputs = staged_extra_outputs,
               generated_metadata = generated_metadata, log_dir = log_dir})
      in
        generated_metadata
      end
  end

fun run_theory_action_once direct_resume request (hooks as {check_cancelled, ...} : run_hooks)
                           (attempt as {policy, ...} : attempt) =
  let
    val prepared as {reports, leases, ...} = prepare direct_resume request hooks attempt
    val _ = with_run_leases leases (fn () =>
      ((run_child request hooks attempt prepared
        handle Base.Error msg => settle_failure request hooks attempt prepared msg);
       settle_success check_cancelled reports))
  in
    install_outputs request policy check_cancelled prepared
  end

in

fun run_theory_action (request as {action, checkpoints = {theorem_checkpoints, ...}, ...} : theory_run)
                      (hooks as {retrying, ...} : run_hooks) ({resume, policy, early_failure} : attempt) =
  let
    fun run_using direct point =
      run_theory_action_once direct request hooks {resume = point, policy = policy, early_failure = early_failure}
    fun run point =
      run_using true point handle RetryCheckedHierarchy => run_using false point
    fun usable ({start, chain, timeouts, source_name_key, continuation_ok, ...} : failed_point_resume) =
      not (null chain) andalso
      checkpoint_source_reusable policy action andalso
      ProofSetup.checkpoint_enabled policy andalso ProofSetup.proof_steps_enabled policy andalso
      failed_point_matches action theorem_checkpoints (ProofSetup.proof_timeouts policy)
        {start = start, timeouts = timeouts, source_name_key = source_name_key, continuation_ok = continuation_ok}
  in
    case resume of
        SOME (CheckedFailedPoint saved) =>
          if usable saved then
            (run resume handle Base.RetryInvalidCheckpoint => (retrying (); run (SOME ReplayEdit)))
          else (retrying (); run (SOME ReplayEdit))
      | _ => run resume
  end

end

fun same_package_logical a b =
  HolbuildBuildPlan.package a = HolbuildBuildPlan.package b andalso
  HolbuildBuildPlan.logical_name a = HolbuildBuildPlan.logical_name b

fun has_signature_companion plan node =
  List.exists
    (fn candidate => same_package_logical candidate node andalso
                     #kind (HolbuildBuildPlan.source_of candidate) = HolbuildSourceIndex.Sig)
    (HolbuildBuildPlan.lookup plan (HolbuildBuildPlan.logical_name node))

fun write_empty_ui_if_needed plan node =
  if has_signature_companion plan node then ()
  else Base.write_object_manifest (Base.one_with_suffix ".ui" (#objects (Base.source_artifacts node))) []

fun write_sml_like_manifest plan node output_suffix place stem =
  Base.write_object_manifest (place (Base.one_with_suffix output_suffix (#objects (Base.source_artifacts node))))
    (Base.sml_like_manifest_lines plan node stem)

(* Whether ML node NODE's installed load manifests are what build_sml_like
   would write now.  They name absolute paths (the source, which for HOL's own
   libraries lies in the toolchain's directory, and project objects) that the
   input key doesn't cover, so a toolchain or project that moved leaves them
   naming the old paths under a matching key. *)
fun sml_like_manifests_current plan node =
  let
    fun current output_suffix =
      let
        val path = Base.one_with_suffix output_suffix (#objects (Base.source_artifacts node))
        val text = KV.render (Base.sml_like_manifest_lines plan node (fn stem => stem))
      in
        List.all (fn path => Base.read_text path = text handle IO.Io _ => false)
                 [path, Base.hfs_remapped_path path]
      end
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.Sml => current ".uo"
      | HolbuildSourceIndex.Sig => current ".ui"
      | HolbuildSourceIndex.TheoryScript => true
  end

fun build_sml_like plan node output_suffix =
  (write_sml_like_manifest plan node output_suffix (fn path => path) (fn stem => stem);
   if output_suffix = ".uo" then write_empty_ui_if_needed plan node else ())

fun trace_paths checkpoint_policy data_paths =
  if ProofSetup.trknl_enabled checkpoint_policy then
    map (fn path => Base.drop_suffix ".dat" path ^ ".tr.gz") data_paths
  else []

fun output_paths checkpoint_policy _ node =
  let
    val artifacts = Base.source_artifacts node
    val generated_paths = #generated artifacts
    val object_paths = #objects artifacts
    val data_paths = #theory_data artifacts
    val trace_paths = trace_paths checkpoint_policy data_paths
  in
    generated_paths @ map Base.hfs_remapped_path generated_paths @
    object_paths @ map Base.hfs_remapped_path object_paths @
    data_paths @ map Base.hfs_remapped_path data_paths @
    trace_paths @ map Base.hfs_remapped_path trace_paths
  end

fun output_hash_line path hash = "output-sha256=" ^ path ^ " " ^ hash

fun output_hash_lines_for_paths paths =
  (* Remapped artifacts can be replaced independently of their canonical
     counterparts. Hash each emitted path rather than trusting their link. *)
  map (fn path => output_hash_line path (HolbuildHash.file_sha256 path))
      (paths @ map Base.hfs_remapped_path paths)

fun output_hash_lines checkpoint_policy plan node =
  let
    val artifacts = Base.source_artifacts node
    val data_paths = #theory_data artifacts
  in
    output_hash_lines_for_paths (#generated artifacts) @
    output_hash_lines_for_paths (#objects artifacts) @
    output_hash_lines_for_paths data_paths @
    output_hash_lines_for_paths (trace_paths checkpoint_policy data_paths) @
    map (fn path => output_hash_line path (HolbuildHash.file_sha256 path))
        (Base.source_extra_output_paths plan node)
  end

(* The whole closure, since a theory parent can be reached through an ML
   library.  Callers keep only the deps the child's .dat records as parents,
   which drops ordering-only deps. *)
fun project_theory_deps plan node =
  List.filter
    (fn dep => #kind (HolbuildBuildPlan.source_of dep) = HolbuildSourceIndex.TheoryScript)
    (HolbuildBuildPlan.transitive_project_deps plan node)

fun insert_first_string_dict (dict, key, value) =
  case Binarymap.peek (dict, key) of
      SOME _ => dict
    | NONE => Binarymap.insert (dict, key, value)

fun parent_hash_metadata_lines plan node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        let
          val {data_path, ...} = Base.theory_outputs node
          val parent_hashes = read_dat_parent_hashes data_path
          fun parent_line dep =
            let val parent_name = theory_name_from_logical (Base.logical_name dep)
            in
              case Binarymap.peek (parent_hashes, parent_name) of
                  NONE => NONE
                | SOME hash => SOME ("parent_dat=" ^ parent_name ^ " " ^ hash)
            end
        in
          ("theory_dat=" ^ Storage.hol_dat_hash data_path) ::
          "parent_hashes=v1" :: List.mapPartial parent_line (project_theory_deps plan node)
        end
    | _ => []

fun node_self_input_key checkpoint_policy plan toolchain_key node =
  HolbuildBuildPlan.self_input_key plan (fn _ => ProofSetup.policy_config_lines checkpoint_policy)
    toolchain_key node

(* On a later key miss, early cutoff compares the theory's own inputs and what
   its dependencies produced when it was built. *)
fun dependency_key_lines checkpoint_policy project plan keys toolchain_key node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        let val outputs_key = ProofSetup.deps_output_key project toolchain_key plan node
        in
          ["dependency_context_key=" ^
             ProofSetup.dependency_context_key_for_outputs toolchain_key plan keys node outputs_key,
           "self_input_key=" ^ node_self_input_key checkpoint_policy plan toolchain_key node] @
          (case outputs_key of SOME key => ["deps_output_key=" ^ key] | NONE => [])
        end
    | _ => []

fun action_policy_lines plan node =
  let
    val policy = Base.source_policy node
    val declared_dep_lines =
      map (fn dep => "declared_dep=" ^ dep) (HolbuildProject.action_deps policy)
    val declared_load_lines =
      map (fn dep => "declared_load=" ^ dep) (HolbuildProject.action_loads policy)
    val source_extra_output_lines =
      map (fn output => "source_extra_output=" ^ output)
          (Base.source_extra_output_declarations plan node)
  in
    ["cache=" ^ ProofSetup.bool_text (HolbuildProject.action_cache_enabled policy),
     "always_reexecute=" ^ ProofSetup.bool_text (HolbuildProject.action_always_reexecute policy)] @
    declared_dep_lines @
    declared_load_lines @
    HolbuildBuildPlan.action_extra_input_lines plan node @
    source_extra_output_lines
  end

fun proof_timeout_lines proof_timeout node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => ["proof_timeout=" ^ TheoryCache.timeout_text proof_timeout]
    | _ => []

fun metadata_core_lines checkpoint_policy proof_timeout project plan keys input_key toolchain_key node =
  let
    val source = HolbuildBuildPlan.source_of node
  in
    ["holbuild-action-metadata-v1",
     "input_key=" ^ input_key,
     "toolchain_key=" ^ toolchain_key,
     "kind=" ^ HolbuildSourceIndex.kind_string (#kind source),
     "package=" ^ #package source,
     "logical=" ^ #logical_name source,
     "source=" ^ #relative_path source] @
    dependency_key_lines checkpoint_policy project plan keys toolchain_key node @
    parent_hash_metadata_lines plan node @
    proof_timeout_lines proof_timeout node @
    action_policy_lines plan node
  end

fun metadata_serves text = KV.find "proofs" (KV.lines text) <> SOME "cached"

fun metadata_input_key_matches input_key text =
  case KV.find "input_key" (KV.lines text) of
      SOME old_key => old_key = input_key andalso metadata_serves text
    | NONE => false

fun metadata_proof_timeout text =
  case TheoryCache.parse_proof_timeout_field (KV.lines text) "proof_timeout" of
      TheoryCache.ProofTimeoutAbsent => TheoryCache.legacy_default_proof_timeout
    | TheoryCache.ProofTimeoutPresent timeout => timeout
    | TheoryCache.ProofTimeoutInvalid => raise Base.Error "metadata invalid proof_timeout"

fun metadata_timeout_satisfies allow_discrepancy policy node text =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        TheoryCache.proof_timeout_field_satisfies allow_discrepancy (ProofSetup.tactic_timeout policy)
          (TheoryCache.parse_proof_timeout_field (KV.lines text) "proof_timeout")
    | _ => true

(* Up-to-date is intentionally a cheap semantic check. The input_key already
   commits to source hash, dependency keys, toolchain key, and declared action
   policy, so do not rebuild full diagnostic metadata here; doing so recomputes
   dependency-context closures for every unchanged node. *)
fun output_exists_for_node node path =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => Storage.file_exists path andalso FS.fileSize path > 0
    | _ => Storage.file_exists path

fun write_metadata emit_output_hashes checkpoint_policy proof_timeout project plan keys input_key toolchain_key node =
  Base.write_manifest (TheoryCache.metadata_path project node)
    (metadata_core_lines checkpoint_policy proof_timeout project plan keys input_key toolchain_key node @
     (if emit_output_hashes then output_hash_lines checkpoint_policy plan node else []))

fun metadata_has_parent_hashes lines =
  KV.find "parent_hashes" lines = SOME "v1"

fun installed_output_matches dat_hash_cache node text =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        let val {data_path, script_uo, ...} = Base.theory_outputs node
        in
          case KV.find "theory_dat" (KV.lines text) of
              SOME digest => Storage.cached_file_hash dat_hash_cache data_path = SOME digest
            | NONE =>
                (* Legacy metadata has no digest, but the script manifest still
                   records the source that owns the installed output slot. *)
                let
                  val source_line = KV.render [Base.source_file node]
                  fun from_source path =
                    let val manifest = Base.read_text path
                    in manifest = source_line orelse Base.has_suffix ("\n" ^ source_line) manifest end
                    handle IO.Io _ => false
                in
                  from_source script_uo andalso from_source (Base.hfs_remapped_path script_uo)
                end
        end
    | _ => true

fun parse_parent_dat_metadata_line line =
  let val prefix = "parent_dat="
  in
    if String.isPrefix prefix line then
      case String.tokens (fn c => c = #" ") (String.extract(line, size prefix, NONE)) of
          [parent_name, hash] =>
            if TheoryCache.valid_sha1_text hash then SOME (parent_name, hash) else NONE
        | _ => NONE
    else NONE
  end

fun metadata_parent_hashes lines =
  List.foldl
    (fn (line, dict) =>
        case parse_parent_dat_metadata_line line of
            NONE => dict
          | SOME (parent_name, hash) => insert_first_string_dict (dict, parent_name, hash))
    (Binarymap.mkDict String.compare)
    lines

(* Action dependencies also express build ordering.  A theory dependency is a
   parent only when the exported .dat records it, so do not make an ordering-only
   edge invalidate an otherwise valid artifact. *)
fun project_theory_parent_deps parent_hashes theory_deps =
  List.filter
    (fn dep => Binarymap.peek (parent_hashes, theory_name_from_logical (Base.logical_name dep)) <> NONE)
    theory_deps

fun same_theory_parent_deps left right =
  let
    fun contains node nodes =
      List.exists (fn candidate => Base.logical_name candidate = Base.logical_name node)
                  nodes
  in
    List.all (fn node => contains node right) left andalso
    List.all (fn node => contains node left) right
  end

fun theory_parent_hash_matches_at dat_hash_cache parent_hashes path_of dep =
  let
    val parent_name = theory_name_from_logical (Base.logical_name dep)
  in
    (* Every selected exported theory parent must be represented by a valid hash.
       Treating a missing entry as a match lets truncated metadata or a
       malformed child .dat suppress a necessary rebuild. *)
    case Storage.cached_file_hash dat_hash_cache (path_of dep) of
        NONE => false
      | SOME parent_hash =>
          (case Binarymap.peek (parent_hashes, parent_name) of
               NONE => false
             | SOME recorded_hash => recorded_hash = parent_hash)
  end

fun theory_parent_hash_matches dat_hash_cache parent_hashes dep =
  theory_parent_hash_matches_at dat_hash_cache parent_hashes (#data_path o Base.theory_outputs) dep

fun dat_parent_hashes_match_at dat_hash_cache plan node dat_path path_of =
  let val parent_hashes = read_dat_parent_hashes dat_path
  in List.all (theory_parent_hash_matches_at dat_hash_cache parent_hashes path_of)
              (project_theory_parent_deps parent_hashes (project_theory_deps plan node))
  end

fun dat_parent_hashes_match dat_hash_cache plan node dat_path =
  dat_parent_hashes_match_at dat_hash_cache plan node dat_path (#data_path o Base.theory_outputs)

fun metadata_parent_hashes_match dat_hash_cache plan node text =
  let
    val lines = KV.lines text
    val child_parent_hashes = read_dat_parent_hashes (#data_path (Base.theory_outputs node))
    val theory_deps = project_theory_deps plan node
    val child_parent_deps = project_theory_parent_deps child_parent_hashes theory_deps
  in
    if metadata_has_parent_hashes lines then
      let
        val recorded_parent_hashes = metadata_parent_hashes lines
        val recorded_parent_deps = project_theory_parent_deps recorded_parent_hashes theory_deps
      in
        (* Metadata is a cache for this check, not an authority on the current
           child artifact.  The two parent tables must name the same project
           theories: otherwise either metadata or the child .dat was truncated.
           Filtering through each table still admits ordering-only action deps,
           which appear in neither table. *)
        same_theory_parent_deps child_parent_deps recorded_parent_deps andalso
        List.all (theory_parent_hash_matches dat_hash_cache recorded_parent_hashes)
                 child_parent_deps andalso
        List.all (theory_parent_hash_matches dat_hash_cache child_parent_hashes)
                 child_parent_deps
      end
    else
      List.all (theory_parent_hash_matches dat_hash_cache child_parent_hashes)
               child_parent_deps
  end

fun theory_parent_hashes_match dat_hash_cache plan node metadata_text =
  Base.detail_time_phase "build.exec.node.parent_hash_check"
    (fn () =>
        (case #kind (HolbuildBuildPlan.source_of node) of
             HolbuildSourceIndex.TheoryScript => metadata_parent_hashes_match dat_hash_cache plan node metadata_text
           | _ => true)
        handle _ => false)

fun up_to_date_metadata dat_hash_cache allow_timeout_discrepancy checkpoint_policy project plan input_key node =
  if List.all (output_exists_for_node node) (output_paths checkpoint_policy plan node) andalso
     Base.extra_outputs_stand plan input_key node andalso
     sml_like_manifests_current plan node then
    case Storage.current_metadata (TheoryCache.metadata_path project node) of
        SOME text =>
          if metadata_input_key_matches input_key text andalso
             metadata_timeout_satisfies allow_timeout_discrepancy checkpoint_policy node text andalso
             installed_output_matches dat_hash_cache node text andalso
             theory_parent_hashes_match dat_hash_cache plan node text
          then SOME text
          else NONE
      | NONE => NONE
  else NONE

fun metadata_needs_rewrite emit_output_hashes node text =
  let val lines = KV.lines text
  in
    (#kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript andalso
     (not (metadata_has_parent_hashes lines) orelse not (Option.isSome (KV.find "theory_dat" lines)))) orelse
    emit_output_hashes orelse
    List.exists (String.isPrefix "output-sha256=") lines
  end

fun up_to_date dat_hash_cache emit_output_hashes allow_timeout_discrepancy checkpoint_policy project plan keys input_key toolchain_key node =
  Base.detail_time_phase "build.exec.node.up_to_date"
    (fn () =>
        case up_to_date_metadata dat_hash_cache allow_timeout_discrepancy checkpoint_policy project plan input_key node of
            SOME text =>
              (if metadata_needs_rewrite emit_output_hashes node text then
                 write_metadata emit_output_hashes checkpoint_policy
                   (if allow_timeout_discrepancy then metadata_proof_timeout text
                    else ProofSetup.tactic_timeout checkpoint_policy)
                   project plan keys input_key toolchain_key node
               else ();
               true)
          | NONE => false)

fun root_package_node project node =
  HolbuildBuildPlan.package node = HolbuildProject.root_package_name project

fun force_target_node targets node =
  List.exists (fn target => target = HolbuildBuildPlan.logical_name node) targets

fun force_node ({force, force_targets, ...} : ProofSetup.build_options) project node =
  case force of
      ProofSetup.ForceNone => false
    | ProofSetup.ForceTargets => force_target_node force_targets node
    | ProofSetup.ForceProject => root_package_node project node
    | ProofSetup.ForceAll => true

fun effective_tactic_timeout proof_steps node_timeout =
  if proof_steps then node_timeout else NONE

(* The budget of heavy steps (heavy_tactic_timeout) given the effective tactic
   timeout and --heavy-tactic-timeout (NONE when not given): twice the tactic
   timeout by default (untimed if that overflows), the option's value when
   given, and untimed wherever steps are untimed. *)
fun heavy_budget explicit tactic_timeout =
  case (tactic_timeout, explicit) of
      (NONE, _) => NONE
    | (SOME seconds, NONE) =>
        let val doubled = 2.0 * seconds
        in if Real.isFinite doubled then SOME doubled else NONE end
    | (SOME _, SOME heavy) => heavy

(* Check-only candidates are named targets that no other target depends on. *)
fun check_only_node ({check_only_targets, ...} : ProofSetup.build_options) node =
  #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript andalso
  force_target_node check_only_targets node

(* Whether NODE saves checkpoints as it runs (checkpoint_policy): it is one
   of the build's checkpoint targets (its targets, or every root-package
   theory when it has none), or every theory is under --all-checkpoints, or
   under --repl-on-failure, whose REPL starts from wherever a build fails.
   A check-only theory saves only a failed proof's prefix, as a passing
   dependency does: nothing builds on it. *)
fun checkpoint_target_node (options as {all_checkpoints, repl_on_failure, checkpoint_targets, ...} : ProofSetup.build_options) node =
  (all_checkpoints orelse repl_on_failure orelse force_target_node checkpoint_targets node) andalso
  not (check_only_node options node)

(* Probes may follow only the build's targets and the check-only ones.  A
   state saved for an action that reads a clock would stand for later runs,
   so an impure target, or one outside the proof scope, can't be marked. *)
fun probe_target (options : ProofSetup.build_options) node =
  #probes_may_follow options andalso
  (force_target_node (#checkpoint_targets options) node orelse check_only_node options node)

fun probe_points_node options node =
  probe_target options node andalso
  (not (Base.impure node) orelse
   raise Base.Error ("--probes-may-follow cannot mark the impure action " ^ Base.logical_name node))

fun reject_unmarked_target options node =
  if probe_target options node
  then raise Base.Error ("--probes-may-follow cannot mark " ^ Base.logical_name node ^ ", outside the proof scope")
  else ()

(* An impure action never replays checkpoints: its script may compute
   different values on each run (a timestamp, a version string), and
   resuming past that code would restore the values of an earlier run. *)
fun checkpoint_policy_for_node (options as {skip_checkpoints, no_checkpoint_saves, checkpoint_seconds, proof_steps, proof_scope, node_tactic_timeouts, heavy_tactic_timeout, trace_steps, repl_on_failure, trknl, promote_preload, goal_differences, ...} : ProofSetup.build_options) project node =
  if HolbuildTacticTimeoutPolicy.includes_node proof_scope project node then
    let val timeout = effective_tactic_timeout proof_steps
                        (HolbuildTacticTimeoutPolicy.timeout_of node_tactic_timeouts (HolbuildBuildPlan.key node))
    in
    ProofSetup.CheckpointPolicy {checkpoint = not skip_checkpoints andalso not (Base.impure node),
                      theorem_checkpoints = not skip_checkpoints andalso not (Base.impure node),
                      checkpoint_saves = not no_checkpoint_saves,
                      checkpoint_target = checkpoint_target_node options node,
                      checkpoint_seconds = checkpoint_seconds,
                      proof_steps = proof_steps,
                      tactic_timeout = timeout,
                      heavy_tactic_timeout = heavy_budget heavy_tactic_timeout timeout,
                      scan_failures = #scan_failures options,
                      trace_steps = proof_steps andalso trace_steps,
                      repl_on_failure = repl_on_failure,
                      trknl = trknl,
                      promote_preload = promote_preload,
                      check_only = check_only_node options node,
                      probe_points = probe_points_node options node,
                      goal_differences = proof_steps andalso goal_differences}
    end
  else
    ProofSetup.CheckpointPolicy {checkpoint = false,
                      theorem_checkpoints = false,
                      checkpoint_saves = not no_checkpoint_saves,
                      checkpoint_target = checkpoint_target_node options node,
                      checkpoint_seconds = ProofSetup.default_checkpoint_seconds,
                      proof_steps = false,
                      tactic_timeout = NONE,
                      heavy_tactic_timeout = NONE,
                      scan_failures = NONE,
                      trace_steps = false,
                      repl_on_failure = false,
                      trknl = trknl,
                      promote_preload = promote_preload,
                      check_only = check_only_node options node,
                      probe_points = (reject_unmarked_target options node; false),
                      goal_differences = false}

fun node_cache_usable (options : ProofSetup.build_options) project node =
  TheoryCache.manifest_timeout_satisfies (#allow_cache_timeout_discrepancy options)
    (ProofSetup.tactic_timeout (checkpoint_policy_for_node options project node))

fun proof_engine (ProofSetup.CheckpointPolicy {proof_steps = false, ...}) = "plain_v1"
  | proof_engine _ = "proof_ir_v3"

(* The same for every node: action keys carry no proof policy. *)
fun build_config_lines_for_node _ _ _ = ProofSetup.policy_config_lines ProofSetup.no_checkpoint_policy

end
end

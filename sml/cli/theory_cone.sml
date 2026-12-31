structure HolbuildTheoryCone : sig
  type t
  type snapshot = {deps_output_key : string, parents : (string * string) list, exact_timeouts : bool}
  type resolver =
    {load_stem : string -> (string * HolbuildBuildPlan.load_order) option,
     owner_declares : HolbuildBuildExecBase.extra_output_owner -> string -> bool,
     extra_output_dir : HolbuildBuildExecBase.extra_output_owner -> string}
  val write_snapshot : string -> {deps_key : string, timeout_key : string, snapshot : snapshot} ->
    {path : string, deps_output_key : string}
  (* The resolver of the load index with this KEY, kept in DIRECTORY or given in SEED. *)
  val resolver_at : string -> string -> {key : string, seed : string option} -> resolver
  val snapshot_parents_match : HolbuildToolchain.t -> snapshot -> (string * string) list -> bool
  (* Whether neither the snapshot nor HOL has a theory of this name. *)
  val unknown_parent : HolbuildToolchain.t -> snapshot -> string -> bool
  exception Invalid of string
  val write : string ->
    {project : HolbuildProject.t, plan : HolbuildBuildPlan.t, node : HolbuildBuildPlan.node,
     tc : HolbuildToolchain.t, toolchain_key : string, keys : (string, string) Binarymap.dict,
     load_index : HolbuildTheoryDescriptor.load_index,
     policy : HolbuildBuildPlan.node -> HolbuildBuildExecProofSetup.checkpoint_policy} ->
    {path : string, deps_output_key : string}
  val read : string -> string -> t
  val read_at : string -> {deps_key : string, deps_output_key : string} -> t
  val seed_load_index : string -> {key : string, seed : string} -> unit
  val check_timeouts : t -> string -> unit
  val deps_output_key : t -> string
  val parents_match : HolbuildToolchain.t -> t -> (string * string) list -> bool
  val resolver : t -> string -> string -> resolver
end =
struct
  structure Descriptor = HolbuildTheoryDescriptor
  structure Base = HolbuildBuildExecBase
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure Actions = HolbuildBuildExecTheoryActions
  structure Cache = HolbuildBuildExecTheoryCache
  structure Proof = HolbuildBuildExecProofSetup
  structure Plan = HolbuildBuildPlan
  structure Record = HolbuildPlanRecord
  structure Stat = HolbuildStatCache
  structure Path = OS.Path
  structure FS = OS.FileSys

  exception Invalid of string
  val format = "holbuild-theory-cone-v1"
  type t = {path : string, deps_key : string, deps_output_key : string}
  type snapshot = {deps_output_key : string, parents : (string * string) list, exact_timeouts : bool}
  type resolver =
    {load_stem : string -> (string * Plan.load_order) option,
     owner_declares : Base.extra_output_owner -> string -> bool,
     extra_output_dir : Base.extra_output_owner -> string}

  fun invalid_name key = key = "" orelse key = "." orelse key = ".." orelse Path.file key <> key

  fun name key =
    if invalid_name key
    then raise Invalid "invalid cone member name"
    else key

  fun member path table key = Path.concat (Path.concat(path, table), name key)
  fun digest value = size value = 40 andalso CharVector.all Char.isHexDigit value
  fun meta path = Path.concat (path, "keys")
  fun cone_path directory deps_key deps_output_key =
    Path.concat (directory, deps_key ^ "-" ^ deps_output_key)

  fun read path expected : t =
    (case HolbuildKVCodec.lines (Base.read_text (meta path)) of
         [version, deps_key, deps_output_key] =>
           if version = format andalso deps_key = expected andalso HolbuildHash.valid_sha256 deps_output_key
           then {path = path, deps_key = deps_key, deps_output_key = deps_output_key}
           else raise Invalid "dependency cone does not match the plan"
       | _ => raise Invalid "invalid dependency cone record")
    handle IO.Io _ => raise Invalid "dependency cone is unavailable"
         | OS.SysErr _ => raise Invalid "dependency cone is unavailable"

  fun deps_output_key (cone : t) = #deps_output_key cone

  fun read_at directory {deps_key, deps_output_key = expected} =
    let val cone = read (cone_path directory deps_key expected) deps_key
    in
      if deps_output_key cone = expected then cone
      else raise Invalid "dependency cone output key does not match --deps-output-key"
    end

  fun check_timeouts ({path, ...} : t) key =
    if Storage.file_exists (member path "timeouts" key) then ()
    else raise Invalid "dependency cone was not verified with the requested proof timeouts"

  fun optional_read path =
    SOME (Base.read_text path)
    handle exn as IO.Io {cause = OS.SysErr (_, SOME code), ...} =>
      if code = Posix.Error.noent then NONE else raise exn

  fun parent_matches (tc : HolbuildToolchain.t) path (parent, expected) =
    case optional_read (member path "parents" parent) of
        SOME actual => digest actual andalso actual = expected
      | NONE => Storage.installed_parent_matches (#holdir tc) (parent, expected)

  fun parents_match tc ({path, deps_key, deps_output_key} : t) parents =
    (#deps_output_key (read path deps_key) = deps_output_key andalso List.all (parent_matches tc path) parents)
    handle IO.Io _ => false | OS.SysErr _ => false | Invalid _ => false

  fun snapshot_parents_match (tc : HolbuildToolchain.t) ({parents, ...} : snapshot) =
    let val by_name = List.foldl (fn ((name, hash), acc) => Binarymap.insert (acc, name, hash))
                    (Binarymap.mkDict String.compare) parents
        fun matches (name, hash) =
          case Binarymap.peek (by_name, name) of
              SOME actual => hash = actual
            | NONE => Storage.installed_parent_matches (#holdir tc) (name, hash)
    in List.all matches end

  fun unknown_parent (tc : HolbuildToolchain.t) ({parents, ...} : snapshot) parent =
    not (invalid_name parent orelse List.exists (fn (name, _) => name = parent) parents orelse
         Storage.installs_theory (#holdir tc) parent)

  fun load_table_path directory key = member directory "load-tables" key

  fun with_load_table_lock path f =
    (Base.ensure_parent path; HolbuildFileLock.with_exclusive_path_wait {path = path ^ ".lock"} f)

  (* Removes a damaged file, so that the next run is given the index again. *)
  fun stored_load_table directory key =
    let
      val path = load_table_path directory key
      fun read () = Descriptor.read_load_table key path
    in
      read ()
      handle Descriptor.Invalid _ => with_load_table_lock path (fn () =>
        read () handle Descriptor.Invalid detail => (Base.remove_file path; raise Invalid detail))
    end

  fun store_load_table directory key table =
    let val path = load_table_path directory key
    in
      with_load_table_lock path (fn () =>
        ignore (Descriptor.read_load_table key path)
        handle Descriptor.Invalid _ => Descriptor.write_load_table path table)
    end

  fun seeded_load_table directory {key, seed} =
    let val table = Descriptor.read_load_table key seed handle Descriptor.Invalid detail => raise Invalid detail
    in store_load_table directory key table; table end

  fun seed_load_index directory index = ignore (seeded_load_table directory index)

  fun table_resolver holdir table : resolver =
    let
      val root = FS.getDir ()
      fun load_stem key =
        Option.map (fn (stem, order) => (Base.in_root root stem, order)) (Descriptor.module_load (table ()) key)
        handle Descriptor.Invalid detail => raise Invalid detail
      val resolve = Descriptor.resolve_path {root = root, holdir = SOME holdir}
      fun owner_paths owner =
        Option.map (fn {script, dir} => (resolve script, resolve dir))
          (Descriptor.owner_paths (table ()) (Base.extra_output_owner_key owner))
        handle Descriptor.Invalid detail => raise Invalid detail
      fun owner_declares owner output =
        case owner_paths owner of
            NONE => false
          | SOME (script, dir) =>
              if Storage.file_exists script then
                List.exists (fn declaration => Path.mkCanonical (Path.concat (dir, declaration)) = output)
                  (HolbuildSourceIndex.extra_output_declarations script)
              else raise Invalid "previous extra-output owner's source is unavailable"
        handle IO.Io _ => raise Invalid "previous extra-output owner cannot be read"
             | OS.SysErr _ => raise Invalid "previous extra-output owner cannot be read"
      fun extra_output_dir owner =
        case owner_paths owner of
            SOME (_, dir) => Path.mkCanonical dir
          | NONE => raise Invalid "extra-output directory is missing from the theory load index"
    in {load_stem = load_stem, owner_declares = owner_declares, extra_output_dir = extra_output_dir} end

  fun resolver_at directory holdir {key, seed} =
    let
      val table =
        case seed of
            SOME seed => seeded_load_table directory {key = key, seed = seed}
          | NONE => stored_load_table directory key
    in table_resolver holdir (fn () => table) end

  (* Most saved runs never look anything up, so the index is read when one does. *)
  fun resolver ({path, ...} : t) holdir key =
    let
      val directory = Path.dir path
      val _ = if Storage.file_exists (load_table_path directory key) then ()
              else raise Invalid "theory load index is unavailable"
      val table = ref NONE
      fun read () =
        case !table of
            SOME table => table
          | NONE => let val text = stored_load_table directory key in table := SOME text; text end
    in table_resolver holdir read end

  fun publish_directory path populate =
    let
      val tmp = Base.temp_near path
      val _ = FS.mkDir tmp
    in (populate tmp; FS.rename {old = tmp, new = path}) handle e => (Base.remove_tree tmp; raise e) end

  fun write_snapshot directory {deps_key, timeout_key, snapshot = {deps_output_key, parents, exact_timeouts} : snapshot} =
    let
      val path = cone_path directory deps_key deps_output_key
      fun certify dir =
        let val certificate = member dir "timeouts" timeout_key
        in
          if exact_timeouts andalso not (Storage.file_exists certificate)
          then (Base.ensure_parent certificate; HolbuildFileUtil.write_text_atomic certificate "")
          else ()
        end
      fun populate tmp =
        (FS.mkDir (Path.concat (tmp, "parents"));
         List.app (fn (name, hash) => Base.write_text (member tmp "parents" name) hash) parents;
         Base.write_text (meta tmp) (HolbuildKVCodec.render [format, deps_key, deps_output_key]);
         certify tmp)
      val _ = Base.ensure_parent path
      val _ = HolbuildFileLock.with_exclusive_path_wait {path = path ^ ".lock"} (fn () =>
        if Storage.file_exists (meta path) then
          let val _ = read_at directory {deps_key = deps_key, deps_output_key = deps_output_key}
          in certify path end
        else publish_directory path populate)
    in {path = path, deps_output_key = deps_output_key} end

  fun write directory {project, plan, node, tc, toolchain_key, keys, load_index, policy} =
    let
      val deps_key = Proof.dependency_input_context_key toolchain_key plan keys node
      val deps = Plan.transitive_project_deps plan node
      val theories = List.filter (HolbuildNames.is_theory_source o Plan.source_of) deps
      fun output_paths dep =
        map #2 (#2 (Proof.output_digest_parts (fn _ => true) toolchain_key plan dep))
      val paths = map (Cache.metadata_path project) theories @ List.concat (map output_paths deps)
      val snapshot = map (fn path => (path, Stat.regular_ident path)) paths
      fun unchanged (path, before_read) =
        case (before_read, Stat.regular_ident path) of
            (SOME a, SOME b) => Stat.same_ident (a, b)
          | (NONE, NONE) => true
          | _ => false
      fun confirm_snapshot () =
        if List.all unchanged snapshot then ()
        else raise Invalid "dependency outputs changed while indexing their cone"
      fun satisfies dep =
        let val text = Base.read_text (Cache.metadata_path project dep)
        in Actions.metadata_input_key_matches (Plan.input_key_for keys dep) text andalso
           Actions.metadata_timeout_satisfies false (policy dep) dep text end
        handle IO.Io _ => false | OS.SysErr _ => false
      val verified_timeouts = List.all satisfies theories
      val digests = Proof.output_digests project toolchain_key plan deps
      val by_key = List.foldl (fn ((dep, hash), acc) => Binarymap.insert (acc, Plan.key dep, hash))
        (Binarymap.mkDict String.compare) digests
      val deps_output_key =
        case Proof.render_deps_output_key deps (fn dep => Binarymap.peek (by_key, Plan.key dep)) of
            SOME key => key
          | NONE => raise Invalid "cannot index unverified dependency outputs"
      val path = cone_path directory deps_key deps_output_key
      fun certify_timeouts dir =
        let
          val key = Descriptor.dependency_timeout_key
            (map (fn dep => Descriptor.dependency_timeout_line (policy dep) dep) theories)
          val certificate = member dir "timeouts" key
        in
          if Storage.file_exists certificate orelse not verified_timeouts then ()
          else (Base.ensure_parent certificate; Base.write_text certificate "")
        end
      fun verify () =
        if #deps_output_key (read path deps_key) = deps_output_key then ()
        else raise Invalid "dependency cone output key changed"
      fun populate tmp =
        let
          val _ = FS.mkDir (Path.concat (tmp, "parents"))
          fun add dep =
            let val {data_path, sml_path, ...} = Base.theory_outputs dep
                val dat = Storage.written_dat_hash data_path (Base.read_text sml_path)
            in
              if digest dat then Base.write_text (member tmp "parents"
                (Actions.theory_name_from_logical (Base.logical_name dep))) dat
              else raise Invalid "invalid normalized dependency digest"
            end
          val _ = List.app add theories
          val _ = Base.write_text (meta tmp) (HolbuildKVCodec.render [format, deps_key, deps_output_key])
          fun confirm dep =
            if List.all (parent_matches tc tmp) (map (fn {thy, hash} => (thy, hash))
                (Actions.read_dat_parents (#data_path (Base.theory_outputs dep)))) then ()
            else raise Invalid "dependency outputs have inconsistent parents"
          val _ = List.app confirm theories
          val _ = confirm_snapshot ()
        in certify_timeouts tmp end
    in
      store_load_table directory (#key load_index) (Descriptor.load_table load_index);
      HolbuildFileLock.with_exclusive_path_wait {path = path ^ ".lock"} (fn () =>
        if Storage.file_exists (meta path) then (verify (); confirm_snapshot (); certify_timeouts path)
        else publish_directory path populate);
      List.app (fn (dep, hash) => Plan.remember_output_digest plan dep hash) digests;
      {path = path, deps_output_key = deps_output_key}
    end
end

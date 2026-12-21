structure HolbuildTheoryCone : sig
  type t
  exception Invalid of string
  val write : string ->
    {project : HolbuildProject.t, plan : HolbuildBuildPlan.t, node : HolbuildBuildPlan.node,
     tc : HolbuildToolchain.t, toolchain_key : string, keys : (string, string) Binarymap.dict,
     load_index : HolbuildTheoryDescriptor.load_index,
     policy : HolbuildBuildPlan.node -> HolbuildBuildExecProofSetup.checkpoint_policy,
     confirm_libraries : unit -> unit} ->
    {path : string, deps_output_key : string}
  val publish : string -> {deps_key : string, deps_output_key : string, parents : (string * string) list,
                           timeouts : string option, confirm : unit -> unit} -> string
  val path : string -> string -> string -> string
  val read : string -> string -> t
  val write_load_index : string -> HolbuildTheoryDescriptor.load_index -> unit
  val check_timeouts : t -> string -> unit
  val deps_output_key : t -> string
  val parents_match : HolbuildToolchain.t -> t -> (string * string) list -> bool
  type resolver =
    {load_stem : string -> (string * HolbuildBuildPlan.load_order) option,
     owner_declares : HolbuildBuildExecBase.extra_output_owner -> string -> bool,
     extra_output_dir : HolbuildBuildExecBase.extra_output_owner -> string}
  val resolver : HolbuildTheorySources.roots -> string -> string -> resolver
  val extra_scope : string -> (HolbuildBuildExecBase.extra_output_owner -> string) ->
    HolbuildBuildExecBase.extra_output_owner -> string -> unit -> string option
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

  fun invalid_name key = key = "" orelse key = "." orelse key = ".." orelse Path.file key <> key

  fun name key =
    if invalid_name key
    then raise Invalid "invalid cone member name"
    else key

  fun member path table key = Path.concat (Path.concat(path, table), name key)
  fun digest value = size value = 40 andalso CharVector.all Char.isHexDigit value
  fun meta path = Path.concat (path, "keys")
  fun path directory deps_key output_key = Path.concat (directory, name deps_key ^ "-" ^ name output_key)

  fun read path expected : t =
    case HolbuildKVCodec.lines (Base.read_text (meta path)) of
        [version, deps_key, deps_output_key] =>
          if version = format andalso deps_key = expected andalso HolbuildHash.valid_sha256 deps_output_key
          then {path = path, deps_key = deps_key, deps_output_key = deps_output_key}
          else raise Invalid "dependency cone does not match the plan"
      | _ => raise Invalid "invalid dependency cone record"
    handle IO.Io _ => raise Invalid "dependency cone is unavailable"
         | OS.SysErr _ => raise Invalid "dependency cone is unavailable"

  fun deps_output_key (cone : t) = #deps_output_key cone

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

  type resolver =
    {load_stem : string -> (string * Plan.load_order) option,
     owner_declares : Base.extra_output_owner -> string -> bool,
     extra_output_dir : Base.extra_output_owner -> string}

  fun extra_scope root extra_output_dir (owner as Base.ExtraOutputOwner {package, ...}) output () =
    if String.isPrefix ".holbuild/obj/" output then SOME root
    else
      let
        val dir = extra_output_dir owner
        val overlay = Path.concat (root, Path.concat (".holbuild/packages", Path.concat (package, "extra-outputs")))
      in
        if dir = overlay orelse String.isPrefix (overlay ^ "/") dir then SOME dir
        else raise Invalid "dependency extra-output directory is outside its package overlay"
      end

  fun resolver (roots as {root, ...} : HolbuildTheorySources.roots) directory index_key =
    let
      val index = member directory "loads" index_key
      val modules = Path.concat (index, "modules")
      val owners = Path.concat (index, "owners")
      val _ = if List.all (fn dir => Storage.file_exists dir andalso FS.isDir dir) [modules, owners]
              then () else raise Invalid "theory load index is unavailable"
      fun load_stem key =
        if invalid_name key then NONE
        else case optional_read (Path.concat (modules, key)) of
            NONE => NONE
          | SOME text =>
              (case Record.lines_fields text of
                   [["L", stem, tier, package, dir, file], [""]] =>
                     SOME (Base.in_root root stem, {tier = Record.parse_int tier, package = package, dir = dir, file = file})
                 | _ => raise Invalid "invalid dependency cone load")
      fun owner_paths owner =
        case optional_read (Path.concat (owners, Base.extra_output_owner_key owner)) of
            NONE => NONE
          | SOME row =>
              (case Record.lines_fields row of
                   [["O", script, dir], [""]] => SOME (HolbuildTheorySources.resolve roots script, HolbuildTheorySources.resolve roots dir)
                 | _ => raise Invalid "extra-output owner is outside the run root")
        handle HolbuildTheorySources.Invalid detail => raise Invalid detail
             | IO.Io _ => raise Invalid "extra-output owner record cannot be read"
             | OS.SysErr _ => raise Invalid "extra-output owner record cannot be read"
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

  fun publish_directory path populate =
    let
      val tmp = Base.temp_near path
      val _ = FS.mkDir tmp
    in (populate tmp; FS.rename {old = tmp, new = path}) handle e => (Base.remove_tree tmp; raise e) end

  fun write_load_index directory ({key, modules, owners} : Descriptor.load_index) =
    let
      val path = member directory "loads" key
      val _ = Base.ensure_parent path
      fun table parent kind entries =
        let val dir = Path.concat (parent, kind)
        in
          FS.mkDir dir;
          List.app (fn (key, row) => Base.write_text (Path.concat (dir, name key)) row) entries
        end
    in
      HolbuildFileLock.with_exclusive_path_wait {path = path ^ ".lock"} (fn () =>
        if not (Storage.file_exists path) then
          publish_directory path (fn tmp => (table tmp "modules" modules; table tmp "owners" owners))
        else ())
    end

  fun publish directory {deps_key, deps_output_key, parents, timeouts, confirm} =
    let
      val path = path directory deps_key deps_output_key
      fun certify dir =
        Option.app (fn key =>
          let val entry = member dir "timeouts" key
          in if Storage.file_exists entry then () else (Base.ensure_parent entry; Base.write_text entry "") end) timeouts
      fun verify () =
        if #deps_output_key (read path deps_key) = deps_output_key then ()
        else raise Invalid "dependency cone output key changed"
      fun populate tmp =
        let
          val _ = FS.mkDir (Path.concat (tmp, "parents"))
          fun add (parent, hash) =
            if digest hash then Base.write_text (member tmp "parents" parent) hash
            else raise Invalid "invalid normalized dependency digest"
          val _ = List.app add parents
          val _ = Base.write_text (meta tmp) (HolbuildKVCodec.render [format, deps_key, deps_output_key])
          val _ = confirm ()
        in certify tmp end
      val _ = Base.ensure_parent path
      val _ = HolbuildFileLock.with_exclusive_path_wait {path = path ^ ".lock"} (fn () =>
        if Storage.file_exists (meta path) then (verify (); confirm (); certify path)
        else publish_directory path populate)
    in path end

  fun write directory {project, plan, node, tc, toolchain_key, keys, load_index, policy, confirm_libraries} =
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
      fun parent dep =
        let val {data_path, sml_path, ...} = Base.theory_outputs dep
        in (Actions.theory_name_from_logical (Base.logical_name dep),
            Storage.written_dat_hash data_path (Base.read_text sml_path)) end
      val parents = map parent theories
      val parent_index = List.foldl (fn ((name, hash), dict) => Binarymap.insert (dict, name, hash))
        (Binarymap.mkDict String.compare) parents
      fun matches {thy, hash} =
        case Binarymap.peek (parent_index, thy) of
            SOME actual => actual = hash
          | NONE => Storage.installed_parent_matches (#holdir tc) (thy, hash)
      fun confirm () =
        (List.app (fn dep =>
          if List.all matches (Actions.read_dat_parents (#data_path (Base.theory_outputs dep))) then ()
          else raise Invalid "dependency outputs have inconsistent parents") theories;
         confirm_snapshot ();
         confirm_libraries ())
      val timeouts =
        if verified_timeouts then SOME (Descriptor.dependency_timeout_key
          (map (fn dep => Descriptor.dependency_timeout_line (policy dep) dep) theories)) else NONE
      val _ = write_load_index directory load_index
      val path = publish directory {deps_key = deps_key, deps_output_key = deps_output_key,
                                    parents = parents, timeouts = timeouts, confirm = confirm}
    in
      List.app (fn (dep, hash) => Plan.remember_output_digest plan dep hash) digests;
      {path = path, deps_output_key = deps_output_key}
    end
end

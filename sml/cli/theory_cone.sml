structure HolbuildTheoryCone : sig
  type t
  exception Invalid of string
  val write : string ->
    {project : HolbuildProject.t, plan : HolbuildBuildPlan.t, node : HolbuildBuildPlan.node,
     tc : HolbuildToolchain.t, toolchain_key : string, keys : (string, string) Binarymap.dict,
     policy : HolbuildBuildPlan.node -> HolbuildBuildExecProofSetup.checkpoint_policy} ->
    {path : string, deps_output_key : string}
  val read : string -> string -> t
  val check_timeouts : t -> string -> unit
  val deps_output_key : t -> string
  val parents_match : HolbuildToolchain.t -> t -> (string * string) list -> bool
  val load_stem : t -> string -> (string * HolbuildBuildPlan.load_order) option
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

  fun load_stem ({path, ...} : t) key =
    if invalid_name key then NONE
    else case optional_read (member path "loads" key) of
        NONE => NONE
      | SOME text =>
          (case Record.lines_fields text of
               [["L", stem, tier, package, dir, file], [""]] =>
                 SOME (Base.in_root (FS.getDir ()) stem, {tier = Record.parse_int tier, package = package, dir = dir, file = file})
             | _ => raise Invalid "invalid dependency cone load")

  fun write directory {project, plan, node, tc, toolchain_key, keys, policy} =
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
      val path = Path.concat (directory, deps_key ^ "-" ^ deps_output_key)
      val root = Base.project_artifact_root project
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
      fun publish () =
        let
          val tmp = Base.temp_near path
          fun install () =
            let
              val _ = FS.mkDir (Path.concat (tmp, "parents"))
              val _ = FS.mkDir (Path.concat (tmp, "loads"))
              fun add dep =
                let val {data_path, sml_path, ...} = Base.theory_outputs dep
                    val dat = Storage.written_dat_hash data_path (Base.read_text sml_path)
                in
                  if digest dat then Base.write_text (member tmp "parents"
                    (Actions.theory_name_from_logical (Base.logical_name dep))) dat
                  else raise Invalid "invalid normalized dependency digest"
                end
              fun load key =
                case Cache.plan_load_stem plan key of
                    NONE => ()
                  | SOME (stem, {tier, package, dir, file}) =>
                      Base.write_text (member tmp "loads" key)
                        (Record.line "L" ("" :: map Record.check_text
                          [Base.root_relative root stem, Int.toString tier, package, dir, file]))
              val _ = List.app add theories
              val _ = List.app load (Base.unique_strings (map Base.logical_name deps))
              val _ = Base.write_text (meta tmp) (HolbuildKVCodec.render [format, deps_key, deps_output_key])
              fun confirm dep =
                if List.all (parent_matches tc tmp) (map (fn {thy, hash} => (thy, hash))
                    (Actions.read_dat_parents (#data_path (Base.theory_outputs dep)))) then ()
                else raise Invalid "dependency outputs have inconsistent parents"
              val _ = List.app confirm theories
              val _ = confirm_snapshot ()
              val _ = certify_timeouts tmp
            in FS.rename {old = tmp, new = path} end
        in
          FS.mkDir tmp;
          install () handle e => (Base.remove_tree tmp; raise e)
        end
    in
      Base.ensure_dir directory;
      HolbuildFileLock.with_exclusive_path_wait {path = path ^ ".lock"} (fn () =>
        if Storage.file_exists (meta path) then (verify (); confirm_snapshot (); certify_timeouts path)
        else publish ());
      List.app (fn (dep, hash) => Plan.remember_output_digest plan dep hash) digests;
      {path = path, deps_output_key = deps_output_key}
    end
end

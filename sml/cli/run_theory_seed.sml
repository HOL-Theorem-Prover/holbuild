structure HolbuildRunTheorySeed : sig
  type t
  type cone
  exception Invalid of string
  val write : string -> {project : HolbuildProject.t, plan : HolbuildBuildPlan.t,
    node : HolbuildBuildPlan.node, keys : (string, string) Binarymap.dict,
    toolchain_key : string, tc : HolbuildToolchain.t,
    options : HolbuildBuildExecProofSetup.build_options,
    policy : HolbuildBuildExecProofSetup.checkpoint_policy, flags : string list,
    checkpoint_target : bool} -> unit
  val read : string -> t
  val read_cone : string -> t -> cone
  val validate : t -> {target : string, flags : string list, checkpoint_target : bool,
    tc : HolbuildToolchain.t, deps : HolbuildDependencies.t option} -> unit
  val source_path : t -> string
  val base_sha : t -> string
  val deps_output_key : t -> string
  val policy : t -> HolbuildBuildExecProofSetup.checkpoint_policy
  val action : t -> string -> HolbuildBuildExecBase.theory_action
  val keys : t -> string -> {input_key : string, self_key : string, run_contract : string}
  val parents_match : HolbuildToolchain.t -> cone -> (string * string) list -> bool
  val validate_inputs : t -> unit
  val tool_key : t -> string -> string
  val install_extras : t -> string -> unit
end =
struct
  structure Plan = HolbuildBuildPlan
  structure Base = HolbuildBuildExecBase
  structure Actions = HolbuildBuildExecTheoryActions
  structure Proof = HolbuildBuildExecProofSetup
  structure Hash = HolbuildHash
  structure Machine = HolbuildCliMachinePlan
  structure Wire = HolbuildMachineOutput
  structure Path = OS.Path

  exception Invalid of string

  type parts = {head : string list, tail : string list}
  type t =
    {action : Base.theory_action, exact_toolchain : string, heap_runtime : string,
     deps : HolbuildDependencies.t, deps_output_key : string, flags : string list,
     requires_files : bool, checkpoint_target : bool, base_sha : string,
     input : parts, self : parts, libraries : string list, policy : Proof.checkpoint_policy,
     project_theories : string Binaryset.set, input_digests : (string * string) list,
     toolchain_key : string, dependency_input_key : string,
     destinations : (string * string) list}
  type cone = {project : string Binaryset.set, digests : (string, string) Binarymap.dict}

  fun str name = Wire.field name o Wire.string
  fun strs name = Wire.field name o Wire.array o map Wire.string
  fun bool name value = HolbuildStatus.json_bool_field name value
  fun obj name = Wire.field name o Wire.object
  fun parts name {head, tail} = obj name [strs "head" head, strs "tail" tail]

  fun write path {project, plan, node, keys, toolchain_key, tc, options, policy, flags, checkpoint_target} =
    case Proof.deps_output_key project toolchain_key plan node of
        NONE => ()
      | SOME outputs_key =>
          let
            val root = Base.project_artifact_root project
            val relative = Base.root_relative root
            val context = Proof.dependency_context_key_for_outputs toolchain_key plan keys node (SOME outputs_key)
            val action = Actions.theory_action root plan keys toolchain_key context node
            val config = Actions.build_config_lines_for_node options project
            val {parts = input, ...} = Plan.action_parts_with plan config toolchain_key keys node
            val self = Plan.self_action_parts_with plan config toolchain_key node
            val deps = Plan.transitive_project_deps plan node
            val libraries = List.mapPartial (fn lib =>
              if HolbuildNames.is_theory_source (Plan.source_of lib) then NONE
              else SOME ("lib " ^ Plan.self_input_key plan config toolchain_key lib))
                deps
            val project_theories = map (Actions.theory_name_from_logical o Base.logical_name)
              (List.filter (HolbuildNames.is_theory_source o Plan.source_of) deps)
            val packages = Plan.analysis_packages (Plan.analysis_state plan)
            val requires_files =
              case List.find (fn pkg => HolbuildProject.package_name pkg = Base.package node) packages of
                  NONE => true
                | SOME pkg => HolbuildProject.package_install_dependencies_first pkg
            val {loads, uses, extra_deps, extra_outputs, holdep_mentions} = Plan.dependencies plan node
            val {sig_path, sml_path, data_path} = #outputs action
            val destinations = map (relative o Plan.extra_output_path node) (#extra_outputs action)
            val record = Wire.object
              [str "format" "holbuild-run-theory-seed-v1",
               str "exact_toolchain" (Base.exact_toolchain_key tc),
               str "heap_runtime" (Proof.heap_runtime_identity ()),
               str "toolchain_key" toolchain_key,
               str "dependency_input_key" (Proof.dependency_input_context_key toolchain_key plan keys node),
               strs "extra_destinations" destinations,
               strs "flags" flags, bool "checkpoint_target" checkpoint_target,
               bool "install_dependencies_first" requires_files,
               str "base_sha" (Plan.source_hash plan node),
               str "deps_output_key" outputs_key, str "dependency_context_key" context,
               strs "project_theories" project_theories,
               parts "action_text" input, parts "self_action_text" self, strs "library_self_lines" libraries,
               strs "run_contract" (Machine.run_contract_lines policy),
               obj "deps" [strs "loads" loads, strs "uses" uses, strs "extra_deps" extra_deps,
                           strs "extra_outputs" extra_outputs, strs "holdep_mentions" holdep_mentions],
               obj "action"
                 [str "package" (#package action), str "logical" (#logical action),
                  str "relative_path" (#relative_path action), str "source_file" (relative (#source_file action)),
                  str "source_name" (#source_name action), str "script_dir" (#script_dir action),
                  strs "loads" (map Base.theory_load_key_line (#loads action)),
                  Wire.field "inputs_key" (Wire.nullable Wire.string (#inputs_key action)),
                  Wire.field "inputs" (Wire.array (map (fn {path, from} =>
                    Wire.object [str "path" path, str "from" (relative from), str "sha256" (Plan.input_hash plan from)])
                    (#inputs action))),
                  obj "outputs" [str "sig" sig_path, str "sml" sml_path, str "dat" data_path],
                  strs "extra_outputs" (#extra_outputs action)]]
          in HolbuildFileUtil.write_text_atomic path (record ^ "\n") end

  fun bad field = raise Invalid ("invalid " ^ field)
  fun read_json path =
    let
      val text = Base.read_text path
        handle IO.Io _ => raise Invalid ("cannot read " ^ path)
             | OS.SysErr _ => raise Invalid ("cannot read " ^ path)
      val input = JSONParser.openString text
      fun complete () =
        let
          val value = JSONParser.parse input
          val (tail, _) = valOf (!input)
        in
          if CharVector.all Char.isSpace (#1 (TextIO.StreamIO.inputAll tail)) then value
          else bad path
        end
    in
      (complete () before JSONParser.close input)
      handle Fail _ => (JSONParser.close input; bad path)
           | e => (JSONParser.close input; raise e)
    end

  fun fields name (JSON.OBJECT fields) = fields
    | fields name _ = bad name
  fun get object name =
    case List.filter (fn (key, _) => key = name) object of
        [(_, value)] => value
      | _ => bad name
  fun string name (JSON.STRING text) = text
    | string name _ = bad name
  fun strings name (JSON.ARRAY values) = map (string name) values
    | strings name _ = bad name
  fun boolean name (JSON.BOOL value) = value
    | boolean name _ = bad name
  fun read_string fs name = string name (get fs name)
  fun read_strings fs name = strings name (get fs name)
  fun read_bool fs name = boolean name (get fs name)
  fun read_object fs name = fields name (get fs name)
  fun sha256 fs name =
    let val value = read_string fs name
    in if Hash.valid_sha256 value then value else bad name end

  fun read_parts fs name =
    let val fields = read_object fs name
    in {head = read_strings fields "head", tail = read_strings fields "tail"} end

  fun read_policy lines =
    let
      fun b "true" = true
        | b "false" = false
        | b _ = bad "run_contract boolean"
      fun time value =
        case Real.fromString value of
            SOME n => if Real.isFinite n andalso n >= 0.0 then n else bad "run_contract time"
          | NONE => bad "run_contract time"
      fun timeout "none" = NONE
        | timeout value = SOME (time value)
      val policy =
        case lines of
            ["holbuild-run-contract-v1", checkpoint, theorems, saves, target, seconds, steps, normal, heavy,
             trace, repl, trknl, promote, check_only, probes] =>
              Proof.CheckpointPolicy
                {checkpoint = b checkpoint, theorem_checkpoints = b theorems,
                 checkpoint_saves = b saves, checkpoint_target = b target, checkpoint_seconds = time seconds,
                 proof_steps = b steps, tactic_timeout = timeout normal, heavy_tactic_timeout = timeout heavy,
                 trace_steps = b trace, repl_on_failure = b repl, trknl = b trknl,
                 promote_preload = b promote, check_only = b check_only, probe_points = b probes}
          | _ => bad "run_contract"
    in if Machine.run_contract_lines policy = lines then policy else bad "run_contract" end

  fun read path : t =
    let
      val record = fields "seed" (read_json path)
      val _ = if read_string record "format" = "holbuild-run-theory-seed-v1" then () else bad "seed format"
      val action = read_object record "action"
      val output = read_object action "outputs"
      val deps = read_object record "deps"
      val root = OS.FileSys.getDir ()
      fun relative allow_empty value =
        if (allow_empty andalso value = "") orelse
           (value <> "" andalso Path.mkCanonical value = value andalso
            not (Path.isAbsolute value) andalso value <> "." andalso
            not (List.exists (fn arc => arc = "..") (#arcs (Path.fromString value))))
        then value else bad "seed path"
      fun path fs name = relative false (read_string fs name)
      fun load line =
        let
          val (kind, suffix) = Substring.position " " (Substring.full line)
          val value = Substring.string (Substring.triml 1 suffix)
        in
          case Substring.string kind of
              "theory" => Base.LoadTheory value
            | "library" => Base.LoadLibrary value
            | "object" => Base.LoadObject (relative false value)
            | _ => bad "seed load"
        end
      val inputs =
        case get action "inputs" of
            JSON.ARRAY rows => map (fn row =>
              let val fs = fields "input" row
              in ({path = path fs "path", from = Base.in_root root (path fs "from")}, sha256 fs "sha256") end) rows
          | _ => bad "seed inputs"
      val extras = read_strings action "extra_outputs"
      val destinations = map (relative false) (read_strings record "extra_destinations")
      val _ = if length destinations = length extras then () else bad "extra_destinations"
      val script_dir = relative true (read_string action "script_dir")
      val _ = List.app (fn name => ignore (relative false (Path.mkCanonical (Base.in_root script_dir name)))) extras
      val package = read_string action "package"
      val logical = read_string action "logical"
      val _ = if Path.file package = package andalso Path.file logical = logical andalso
                 package <> "." andalso package <> ".." andalso package <> "" andalso
                 logical <> "." andalso logical <> ".." andalso logical <> "" then () else bad "theory identity"
      val base_sha = sha256 record "base_sha"
      val input = read_parts record "action_text"
    in
      {action = {input_key = Hash.string_sha256 (Plan.action_text_of input base_sha),
                 deps_key = sha256 record "dependency_context_key",
                 inputs_key = (case get action "inputs_key" of JSON.NULL => NONE | _ => SOME (sha256 action "inputs_key")),
                 package = package, logical = logical,
                 relative_path = path action "relative_path", source_file = Base.in_root root (path action "source_file"),
                 source_name = read_string action "source_name", script_dir = script_dir,
                 inputs = map #1 inputs, loads = map load (read_strings action "loads"),
                 outputs = {sig_path = path output "sig", sml_path = path output "sml", data_path = path output "dat"},
                 extra_outputs = extras},
       exact_toolchain = sha256 record "exact_toolchain", heap_runtime = sha256 record "heap_runtime",
       deps = {loads = read_strings deps "loads", uses = read_strings deps "uses",
               extra_deps = read_strings deps "extra_deps", extra_outputs = read_strings deps "extra_outputs",
               holdep_mentions = read_strings deps "holdep_mentions"},
       deps_output_key = sha256 record "deps_output_key", flags = read_strings record "flags",
       checkpoint_target = read_bool record "checkpoint_target",
       requires_files = read_bool record "install_dependencies_first", base_sha = base_sha,
       input = input, self = read_parts record "self_action_text",
       libraries = read_strings record "library_self_lines",
       policy = read_policy (read_strings record "run_contract"),
       project_theories = Binaryset.addList (Binaryset.empty String.compare, read_strings record "project_theories"),
       input_digests = map (fn ({from, ...}, digest) => (from, digest)) inputs,
       toolchain_key = sha256 record "toolchain_key", dependency_input_key = sha256 record "dependency_input_key",
       destinations = ListPair.zip (extras, map (Base.in_root root) destinations)}
    end

  fun read_cone path (seed : t) =
    let
      val record = fields "cone table" (read_json path)
      val _ =
        if sha256 record "deps_output_key" = #deps_output_key seed then ()
        else raise Invalid "dependency output key changed"
      val project = #project_theories seed
      fun insert ((parent, value), table) =
        let val digest = string parent value
        in
          if size digest = 40 andalso CharVector.all Char.isHexDigit digest andalso
             Binaryset.member (project, parent) andalso not (isSome (Binarymap.peek (table, parent)))
          then Binarymap.insert (table, parent, digest)
          else bad ("parent digest for " ^ parent)
        end
    in
      {project = project, digests = List.foldl insert (Binarymap.mkDict String.compare) (read_object record "parents")}
    end

  fun validate (seed : t) {target, flags, checkpoint_target, tc, deps} =
    if target <> #logical (#action seed) orelse flags <> #flags seed orelse
       checkpoint_target <> #checkpoint_target seed orelse
       Base.exact_toolchain_key tc <> #exact_toolchain seed orelse
       Proof.heap_runtime_identity () <> #heap_runtime seed
    then raise Invalid "seed does not match the run contract or toolchain"
    else if #requires_files seed then raise Invalid "install_dependencies_first is set"
    else if deps <> SOME (#deps seed) then raise Invalid "script dependency facts changed"
    else ()

  fun source_path (seed : t) = #source_file (#action seed)
  fun base_sha (seed : t) = #base_sha seed
  fun deps_output_key (seed : t) = #deps_output_key seed
  fun policy (seed : t) = #policy seed

  fun keys (seed : t) source_hash =
    {input_key = Hash.string_sha256 (Plan.action_text_of (#input seed) source_hash),
     self_key = Machine.self_key (Plan.self_input_key_of (#self seed) source_hash) (#libraries seed),
     run_contract = Machine.run_contract (#policy seed)}

  fun action (seed : t) input_key : Base.theory_action =
    let val {deps_key, inputs_key, package, logical, relative_path, source_file, source_name, script_dir,
             inputs, loads, outputs, extra_outputs, ...} = #action seed
    in
      {input_key = input_key, deps_key = deps_key, inputs_key = inputs_key,
       package = package, logical = logical, relative_path = relative_path, source_file = source_file,
       source_name = source_name, script_dir = script_dir, inputs = inputs, loads = loads,
       outputs = outputs, extra_outputs = extra_outputs}
    end

  fun parents_match (tc : HolbuildToolchain.t) ({project, digests} : cone) =
    List.all (fn (name, digest) =>
      if Binaryset.member (project, name) then Binarymap.peek (digests, name) = SOME digest
      else HolbuildBuildExecCheckpointStorage.installed_parent_matches (#holdir tc) (name, digest))

  fun tool_key (seed : t) name =
    HolbuildActionAuxKeys.tool_cache_key (#toolchain_key seed) (#dependency_input_key seed) name

  fun install_extras (seed : t) stage =
    List.app (fn (name, dst) =>
      (Base.ensure_parent dst; Base.copy_binary (Base.staged_extra_output_path stage name) dst)) (#destinations seed)

  fun validate_inputs (seed : t) =
    List.app (fn (path, expected) =>
      let val actual = Hash.file_sha256 path
            handle IO.Io _ => raise Invalid "declared extra input is unavailable"
                 | OS.SysErr _ => raise Invalid "declared extra input is unavailable"
      in if actual = expected then () else raise Invalid "declared extra input changed" end) (#input_digests seed)
end

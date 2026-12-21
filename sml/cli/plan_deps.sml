structure HolbuildPlanDeps : sig
  exception Invalid of string
  type t
  type keys = {node_key : string, input_key : string, self_input_key : string, source_sha256 : string option}
  datatype kind =
      Theory of {timeout : real option, require_trace : bool, cache_only : bool}
    | Library of {signature_only : bool, sig_ui : string option}
  type node = {keys : keys, package : string, relative_path : string, logical : string,
               source_file : string, stem : string, extra_outputs : (string * string) list,
               library_inputs : (string * string) list, kind : kind,
               order : HolbuildBuildPlan.load_order, external_loads : HolbuildBuildExecBase.theory_load list}
  val write_plan : string option ->
    {project : HolbuildProject.t, plan : HolbuildBuildPlan.t, tc : HolbuildToolchain.t,
     policy : HolbuildBuildPlan.node -> HolbuildBuildExecProofSetup.checkpoint_policy,
     keys : HolbuildBuildPlan.node -> keys} -> string
  val write_delta : string ->
    {base_key : string, previous : string option, changed : keys list} -> unit
  val load : {directory : string, key : string, file : string option, delta : string option} -> t
  val load_git_deps : {directory : string, key : string, file : string option} -> HolbuildTheorySources.git_dep list
  val verified_closure : t -> string -> HolbuildTheoryDescriptor.t ->
    {nodes : node list, git_deps : HolbuildTheorySources.git_dep list, ordered_loads : node -> HolbuildBuildExecBase.theory_load list}
end =
struct
  structure Sources = HolbuildTheorySources
  structure Record = HolbuildPlanRecord
  structure Hash = HolbuildHash
  structure File = HolbuildFileUtil
  structure Plan = HolbuildBuildPlan
  structure Base = HolbuildBuildExecBase
  structure Actions = HolbuildBuildExecTheoryActions
  structure Cache = HolbuildBuildExecTheoryCache
  structure Proof = HolbuildBuildExecProofSetup
  structure Path = OS.Path

  exception Invalid of string
  val plan_format = "holbuild-plan-deps-v1"
  val delta_format = "holbuild-plan-deps-delta-v1"
  val git_format = "holbuild-plan-deps-git-v1"

  type keys = {node_key : string, input_key : string, self_input_key : string, source_sha256 : string option}
  datatype kind =
      Theory of {timeout : real option, require_trace : bool, cache_only : bool}
    | Library of {signature_only : bool, sig_ui : string option}
  type node = {keys : keys, package : string, relative_path : string, logical : string,
               source_file : string, stem : string, extra_outputs : (string * string) list,
               library_inputs : (string * string) list, kind : kind,
               order : HolbuildBuildPlan.load_order, external_loads : HolbuildBuildExecBase.theory_load list}
  type t = {nodes : {node : node, edges : int list, preload_edges : int list} vector,
            positions : (string, int) Binarymap.dict, git : (string, Sources.git_dep) Binarymap.dict}

  fun invalid detail = raise Invalid ("plan dependency table: " ^ detail)

  fun digest key = if Hash.valid_sha256 key then key else invalid "invalid digest"

  fun checked path = if Sources.portable path then path else invalid "invalid portable path"
  fun artifact_path path =
    if String.isPrefix ".holbuild/" path then checked path else invalid "artifact lies outside .holbuild"
  fun basename value =
    if value <> "." andalso Path.file value = value then checked value else invalid "invalid name"

  fun row tag fields = Record.line tag ("" :: fields)

  fun encode_table format body =
    let val key = Hash.string_sha256 (format ^ "\n" ^ body)
    in (key, format ^ "\n" ^ key ^ "\n" ^ body) end

  fun off_root ({root, holdir} : Sources.roots) path =
    let
      val absolute = Path.mkCanonical (Path.mkAbsolute {path = path, relativeTo = root})
      val relative = Path.mkRelative {path = absolute, relativeTo = root}
    in
      if String.isPrefix (Path.mkCanonical holdir ^ "/") absolute then
        Sources.encode {root = root, holdir = holdir} absolute
      else relative
    end

  fun write_plan destination {project, plan, tc : HolbuildToolchain.t, policy, keys} =
    let
      val root = Base.project_artifact_root project
      val roots = {root = root, holdir = #holdir tc}
      val path = Record.check_text o off_root roots
      val packages = Plan.analysis_packages (Plan.analysis_state plan)
      fun git (pkg, found) =
        case Sources.package roots pkg of
            Sources.Git (dep as {name, ...}) => Binarymap.insert (found, name, dep)
          | _ => found
      val git_deps = List.foldl git (Binarymap.mkDict String.compare) packages
      val nodes = Plan.selected_nodes plan
      fun edge_ids deps = map (Plan.plan_node_id plan) deps
      fun edge_text ids = String.concatWith "," (map Int.toString ids)
      fun external node =
        Record.items (map (fn name => "T" ^ name) (Plan.direct_external_theories plan node) @
                      map (fn name => "L" ^ name) (Plan.direct_external_libs plan node))
      fun load_order n =
        let
          val {tier, dir, ...} = Plan.load_order plan n
          val default = if tier = 0 then "sigobj" else HolbuildSourceIndex.dirname (Plan.relative_path n)
        in Record.parts (Int.toString tier :: (if dir = default then [] else [dir])) end
      fun node n =
        let
          val {node_key, input_key, self_input_key, source_sha256} = keys n
          val edges = edge_ids (Plan.direct_project_deps plan n)
          val preload_edges = edge_ids (Base.project_preload_deps plan n)
          val extras = ListPair.map (fn (name, target) => Record.parts [name, path target])
            (Base.source_extra_output_declarations plan n, Base.source_extra_output_paths plan n)
          val stem = path (Base.load_stem n)
          val source = path (Base.source_file n)
          val relative = Plan.relative_path n
          val source_ref =
            if source = relative then ""
            else if String.isSuffix ("/" ^ relative) source then
              ":" ^ String.substring (source, 0, size source - size relative)
            else source
          val common = [Record.check_text node_key, input_key, edge_text edges,
                        if preload_edges = edges then "=" else edge_text preload_edges,
                        stem, source_ref, Record.items extras, load_order n, external n]
          fun library_fields () =
            let
              val {inputs, ...} = Actions.planned_theory_inputs plan n
              fun input {from, ...} = Record.parts [path from, Plan.snapshot_input_hash plan from]
              val source_hash = case source_sha256 of SOME hash => hash | NONE => invalid "library source digest is unavailable"
            in common @ [self_input_key, source_hash, Record.items (map input inputs)] end
        in
          case #kind (Plan.source_of n) of
              HolbuildSourceIndex.TheoryScript =>
                let val p = policy n
                in row "T" (common @ [Cache.timeout_text (Proof.tactic_timeout p),
                     Record.bool_text (Proof.trknl_enabled p), Record.bool_text (isSome (Base.cache_only_restriction n))]) end
            | HolbuildSourceIndex.Sig => row "S" (library_fields ())
            | HolbuildSourceIndex.Sml =>
                row "M" (library_fields () @ [Record.bool_text (Actions.has_signature_companion plan n)])
        end
      val body = String.concat (map (row "G" o Sources.git_fields o #2) (Binarymap.listItems git_deps) @ map node nodes)
      val (key, text) = encode_table plan_format body
    in
      Option.app (fn dest => File.write_text_atomic dest text) destination;
      key
    end
    handle Record.Unencodable _ => invalid "record contains a reserved separator"

  fun read_table path format expected =
    let
      val prefix = format ^ "\n"
      val text = File.read_regular_text path
      val (head, rest) = Substring.splitAt (Substring.full text, size prefix + 65)
        handle Subscript => invalid "truncated header"
      val head = Substring.string head
      val _ = if String.isPrefix prefix head then () else invalid "unsupported format"
      val key = digest (String.substring (head, size prefix, 64))
      val body = Substring.string rest
      val _ = if head = prefix ^ key ^ "\n" andalso
                 key = Hash.string_sha256 (prefix ^ body) andalso
                 getOpt (expected, key) = key then () else invalid "content key mismatch"
    in (text, body) end
    handle IO.Io _ => invalid "file is unavailable"

  fun delta_rows path key =
    let
      fun insert [node_key, input, self, source] map =
            Binarymap.insert (map, node_key,
              {node_key = node_key, input_key = digest input, self_input_key = digest self,
               source_sha256 = if source = "" then NONE else SOME (digest source)})
        | insert _ _ = invalid "invalid delta record"
      fun parse (["B", base] :: rest) =
            if base = key then fold rest (Binarymap.mkDict String.compare) else invalid "delta belongs to another base table"
        | parse _ = invalid "missing delta base key"
      and fold [[""]] map = map
        | fold (entry :: rest) map = fold rest (insert entry map)
        | fold [] _ = invalid "unterminated delta"
    in parse (Record.lines_fields (#2 (read_table path delta_format NONE))) end

  fun write_delta path {base_key, previous, changed} =
    let
      val base = case previous of NONE => Binarymap.mkDict String.compare | SOME old => delta_rows old base_key
      val rows = List.foldl (fn (entry as {node_key, ...} : keys, map) => Binarymap.insert (map, node_key, entry)) base changed
      fun render (_, {node_key, input_key, self_input_key, source_sha256} : keys) =
        Record.line "" [Record.check_text node_key, input_key, self_input_key, getOpt (source_sha256, "")]
      val body = Record.line "" ["B", base_key] ^ String.concat (map render (Binarymap.listItems rows))
    in File.write_text_atomic path (#2 (encode_table delta_format body)) end

  fun parse rows updates : t =
    let
      fun edges id text =
        map (fn value => let val n = Record.parse_int value
                         in if n >= 0 andalso n < id then n else invalid "dependency edge is not in postorder" end)
          (String.tokens (fn c => c = #",") text)
      fun extra text =
        case Record.split_parts text of
            [name, path] => (name, path)
          | _ => invalid "invalid extra output"
      fun library_input text =
        case Record.split_parts text of
            [path, sha256] => (path, digest sha256)
          | _ => invalid "invalid library input"
      fun library_inputs text = map library_input (Record.split_items text)
      fun metadata stem "T" [timeout, trace, restricted] =
            ("", NONE, [], Theory {timeout = (case HolbuildTheoryCacheManifest.parse_timeout_text timeout of
                                       SOME value => value | NONE => invalid "invalid dependency timeout"),
                         require_trace = Record.parse_bool trace, cache_only = Record.parse_bool restricted})
        | metadata _ "S" [self, source, inputs] =
            (digest self, SOME (digest source), library_inputs inputs, Library {signature_only = true, sig_ui = NONE})
        | metadata stem "M" [self, source, inputs, sig_companion] =
            (digest self, SOME (digest source), library_inputs inputs, Library {signature_only = false,
               sig_ui = if Record.parse_bool sig_companion then SOME (stem ^ ".ui") else NONE})
        | metadata _ _ _ = invalid "invalid node metadata"
      fun load_order pkg relative logical text =
        let
          val (tier, dir) =
            case Record.split_parts text of
                [tier] => (Record.parse_int tier, NONE)
              | [tier, dir] => (Record.parse_int tier, SOME dir)
              | _ => invalid "invalid load order"
          val default = if tier = 0 then "sigobj" else HolbuildSourceIndex.dirname relative
        in {tier = tier, package = if tier = 0 then "" else pkg, dir = getOpt (dir, default), file = logical} end
      fun external_load text =
        case Substring.getc (Substring.full text) of
            SOME (#"T", name) => Base.LoadTheory (basename (Substring.string name))
          | SOME (#"L", name) => Base.LoadLibrary (basename (Substring.string name))
          | _ => invalid "invalid external load"
      fun parse_rows [[""]] _ nodes positions git = {nodes = Vector.fromList (rev nodes), positions = positions, git = git}
        | parse_rows (("G" :: fields) :: rest) id nodes positions git =
            let val dep = Sources.git_dep fields
            in parse_rows rest id nodes positions (Binarymap.insert (git, #name dep, dep)) end
        | parse_rows ((tag :: key :: input :: deps :: preload :: stem :: source :: extras :: order :: external :: fields) :: rest)
                     id nodes positions git =
            let
              val (pkg, relative, logical) =
                case Record.fields_on #"\000" key of
                    [pkg, rel, name] => (basename pkg, checked rel, basename name)
                  | _ => invalid "invalid node identity"
              val stem = artifact_path stem
              val (self, source_sha256, library_inputs, kind) = metadata stem tag fields
              val keys =
                case Binarymap.peek (updates, key) of
                    SOME updated => updated
                  | NONE => {node_key = key, input_key = digest input, self_input_key = self, source_sha256 = source_sha256}
              val ds = edges id deps
              val node = {keys = keys, package = pkg, relative_path = relative, logical = logical,
                          source_file = if source = "" then relative
                                        else if String.isPrefix ":" source then String.extract (source, 1, NONE) ^ relative
                                        else source,
                          stem = stem, extra_outputs = map extra (Record.split_items extras),
                          library_inputs = library_inputs, kind = kind,
                          order = load_order pkg relative logical order,
                          external_loads = map external_load (Record.split_items external)}
              val _ = if isSome (Binarymap.peek (positions, key)) then invalid "duplicate node" else ()
            in
              parse_rows rest (id + 1) ({node = node, edges = ds,
                preload_edges = if preload = "=" then ds else edges id preload} :: nodes)
                (Binarymap.insert (positions, key, id)) git
            end
        | parse_rows _ _ _ _ _ = invalid "invalid node record"
      val table = parse_rows rows 0 [] (Binarymap.mkDict String.compare) (Binarymap.mkDict String.compare)
      val _ = List.app (fn (key, _) => if isSome (Binarymap.peek (#positions table, key)) then ()
                                      else invalid "delta contains an unknown node") (Binarymap.listItems updates)
    in table end

  fun table_path directory key = Path.concat (Path.concat (directory, "plan-deps"), digest key)

  fun git_prefix body =
    let
      fun remainder text =
        if Substring.isPrefix "G\001" text then
          remainder (Substring.triml 1 (#2 (Substring.position "\n" text)))
        else text
      val rest = remainder (Substring.full body)
    in String.substring (body, 0, size body - Substring.size rest) end

  fun load_using decode {directory, key, file} =
    let
      val path = table_path directory key
      val git_path = path ^ ".git"
      val (text, body) = read_table (getOpt (file, path)) plan_format (SOME key)
      val result = decode body
      val needs_git = String.isPrefix "G\001" body andalso not (HolbuildCache.is_regular_entry git_path)
      val _ =
        if isSome file orelse needs_git then
          (Base.ensure_parent path;
           HolbuildFileLock.with_exclusive_path_wait {path = path ^ ".lock"} (fn () =>
             (if HolbuildCache.is_regular_entry path then () else File.write_text_atomic path text;
              if needs_git andalso not (HolbuildCache.is_regular_entry git_path) then
                File.write_text_atomic git_path (#2 (encode_table git_format (key ^ "\n" ^ git_prefix body)))
              else ())))
        else ()
    in result end
    handle Record.Error detail => invalid detail
         | Sources.Invalid detail => invalid detail

  fun load {directory, key, file, delta} =
    let
      val updates = case delta of NONE => Binarymap.mkDict String.compare | SOME path => delta_rows path key
    in load_using (fn body => parse (Record.lines_fields body) updates)
         {directory = directory, key = key, file = file} end
    handle Record.Error detail => invalid detail

  fun load_git_deps {directory, key, file} =
    let
      val path = table_path directory key
      val git_path = path ^ ".git"
      val _ =
        if HolbuildCache.is_regular_entry git_path then ()
        else load_using (fn _ => ()) {directory = directory, key = key,
          file = if HolbuildCache.is_regular_entry path then NONE else file}
      val (_, body) = read_table git_path git_format NONE
      fun rows [[""]] = []
        | rows (("G" :: fields) :: rest) = Sources.git_dep fields :: rows rest
        | rows _ = invalid "invalid Git dependency record"
    in
      case Record.lines_fields body of
          [base] :: rest => if base = key then rows rest else invalid "Git dependencies belong to another table"
        | _ => invalid "missing Git dependency table key"
    end
    handle Record.Error detail => invalid detail
         | Sources.Invalid detail => invalid detail

  fun verified_closure ({nodes, positions, git} : t) root descriptor =
    let
      val {package, logical, relative_path, input_key, inputs, ...} = HolbuildTheoryDescriptor.action descriptor
      val key = package ^ "\000" ^ relative_path ^ "\000" ^ logical
      val target =
        case Binarymap.peek (positions, key) of SOME id => Vector.sub (nodes, id)
          | NONE => invalid "theory is missing from the dependency table"
      val _ = if #input_key (#keys (#node target)) = input_key then () else invalid "theory input key changed"
      fun at id = Vector.sub (nodes, id)
      fun collect (id, (deps, lines, timeouts)) =
        let
          val node = #node (at id)
          val {node_key, input_key, ...} = #keys node
          val timeouts =
            case #kind node of Theory {timeout, ...} => (node_key ^ " " ^ Cache.timeout_text timeout) :: timeouts
                              | Library _ => timeouts
        in (node :: deps, Proof.project_input_line node_key input_key :: lines, timeouts) end
      val (deps, lines, timeouts) = Plan.closure_fold (Vector.length nodes) (#edges o at) collect (#edges target) ([], [], [])
      fun check_outputs (node : node) = List.app (ignore o checked o #2) (#extra_outputs node)
      val _ = List.app check_outputs (#node target :: deps)
      fun source_paths (node : node) = #source_file node :: map #1 (#library_inputs node)
      val sources = List.concat (map source_paths (#node target :: deps))
      val target_inputs = map (fn {from, ...} => Path.mkRelative {path = from, relativeTo = root}) inputs
      val git_deps = Sources.required (target_inputs @ sources) (map #2 (Binarymap.listItems git))
      fun ordered encode (node : node) edges =
        let
          fun project id =
            let val dep = #node (at id)
            in case #kind dep of
                   Library {signature_only = true, ...} => NONE
                 | _ => SOME (#order dep, Base.LoadObject (encode dep))
            end
          val external = map (fn load => (Plan.external_load_order (Base.load_name load), load)) (#external_loads node)
        in map #2 (Plan.sort_by_load_order #1 (external @ List.mapPartial project edges)) end
      fun ordered_loads (node : node) =
        let val row = at (Binarymap.find (positions, #node_key (#keys node)))
        in ordered #stem node (#edges row) end
      val preloads =
        map (fn Base.LoadTheory name => "external_theory " ^ name
              | Base.LoadLibrary name => "external_lib " ^ name
              | Base.LoadObject name => "project_load " ^ name)
          (ordered (fn dep => #package dep ^ ":" ^ #relative_path dep) (#node target) (#preload_edges target))
      val _ = HolbuildTheoryDescriptor.verify_dependencies descriptor (rev lines) preloads (rev timeouts)
    in {nodes = rev deps, git_deps = git_deps, ordered_loads = ordered_loads} end
end

structure HolbuildPlanDeps : sig
  exception Invalid of string
  datatype destination = File of string | Store of string
  type checkout = {name : string, git : string, rev : string}
  type library =
    {stem : string, relative_path : string, source_file : string, ordered_loads : string list,
     has_sig_companion : bool, sig_ui : string, preload_edges : string list}
  type theory =
    {stem : string, script_loads : string list, extra_outputs : (string * string) list,
     require_trace : bool, preload_edges : string list, cache_only : bool}
  type change =
    {key : string, input_key : string, self_input_key : string, source_hash : string option,
     literal_ml_dependencies : string list option}
  type entry =
    {keys : change, edges : string list, source_file : string, paths : string list,
     timeout : string option, library : library option, theory : theory option, checkouts : string list}
  type row
  datatype update = Keys of change | Whole of row | Dropped of string
  type t
  val public_git : string -> string
  val portable_git : string -> bool
  val literal_ml_dependencies : string -> string list
  val decode_load : string -> HolbuildBuildExecBase.theory_load
  val empty : unit -> t
  val entry : row -> entry
  val portable : row -> bool
  (* The rows of NODES, and every checkout recipe of the plan. *)
  val source_rows : {jobs : int, root : string, holdir : string, plan : HolbuildBuildPlan.t,
                     source_hash : HolbuildBuildPlan.node -> string,
                     source : HolbuildBuildPlan.node -> HolbuildMachinePlanRecords.source,
                     timeout : HolbuildBuildPlan.node -> string, trace : HolbuildBuildPlan.node -> bool} ->
    HolbuildBuildPlan.node list -> row list * checkout list
  val table : row list * checkout list -> t
  val rows : t -> row list
  (* For each row that can run from a descriptor, whether its own reads need a
     checkout.  ROWS come after their dependencies. *)
  val portability : row list -> (string, bool) Binarymap.dict
  val key : t -> string
  val write : destination -> t -> unit
  val write_delta : {key : string, base : string option, output : string} -> update list -> unit
  val load : {path : string, key : string, delta : string option} -> t
  val read : {dir : string, key : string, seed : string option, delta : string option} -> t
  val warm_checkouts : {dir : string, key : string, seed : string option} ->
    HolbuildTheoryDescriptor.t -> checkout list
  val verified_closure : {root : string, holdir : string, descriptor : HolbuildTheoryDescriptor.t,
                          validate : entry list -> 'a, materialize : checkout list -> unit,
                          hash_input : string -> string,
                          expand_input : (unit -> (string * string) list) -> (string * string) list} -> t ->
    {target : entry, dependencies : entry list, git_deps : checkout list, validation : 'a}
end =
struct
  structure Base = HolbuildBuildExecBase
  structure Plan = HolbuildBuildPlan
  structure Local = HolbuildBuildExecLocalBuild
  structure Actions = HolbuildBuildExecTheoryActions
  structure Proof = HolbuildBuildExecProofSetup
  structure Project = HolbuildProject
  structure Provenance = HolbuildPackageProvenance
  structure Descriptor = HolbuildTheoryDescriptor
  structure Record = HolbuildPlanRecord
  structure Hash = HolbuildHash
  structure FileUtil = HolbuildFileUtil
  structure Path = OS.Path

  exception Invalid of string
  datatype destination = File of string | Store of string
  type checkout = {name : string, git : string, rev : string}
  type library =
    {stem : string, relative_path : string, source_file : string, ordered_loads : string list,
     has_sig_companion : bool, sig_ui : string, preload_edges : string list}
  type theory =
    {stem : string, script_loads : string list, extra_outputs : (string * string) list,
     require_trace : bool, preload_edges : string list, cache_only : bool}
  type change =
    {key : string, input_key : string, self_input_key : string, source_hash : string option,
     literal_ml_dependencies : string list option}
  type entry =
    {keys : change, edges : string list, source_file : string, paths : string list,
     timeout : string option, library : library option, theory : theory option, checkouts : string list}
  type library_inputs =
    {template : Plan.action_template, input_lines : string list, input_decls : (string * string * string) list}
  type row = {entry : entry, portable : bool, library_inputs : library_inputs option}
  datatype update = Keys of change | Whole of row | Dropped of string
  type t = {key : string, text : string, rows : row list, git_deps : checkout list}

  val format = "holbuild-plan-deps-v3"
  val delta_format = "holbuild-plan-deps-delta-v2"
  fun bad reason = raise Invalid ("invalid plan dependency table: " ^ reason)
  fun digest value = if Hash.valid_sha256 value then value else bad "expected SHA-256 digest"
  fun dict () = Binarymap.mkDict String.compare
  fun add key value table =
    if isSome (Binarymap.peek (table, key)) then bad "duplicate key"
    else Binarymap.insert (table, key, value)
  fun lookup table key =
    case Binarymap.peek (table, key) of SOME value => value | NONE => bad "missing dependency"

  fun decode_load line =
    let val (kind, suffix) = Substring.position " " (Substring.full line)
        val value = Substring.string (Substring.triml 1 suffix)
    in
      if value = "" then bad "dependency load"
      else case Substring.string kind of
          "theory" => Base.LoadTheory value
        | "library" => Base.LoadLibrary value
        | "object" => Base.LoadObject value
        | _ => bad "dependency load"
    end

  val items = Record.items o map Record.check_text
  val split = Record.split_items
  val parts = Record.parts
  fun line tag fields = Record.line tag ("" :: fields)
  fun optional "" = NONE | optional value = SOME value
  fun bool "true" = true | bool "false" = false | bool _ = bad "expected boolean"

  fun public_git git =
    let val url = HolbuildRemoteCacheConfig.node_identity git
    in
      if String.isSubstring "://" url then
        Substring.string (Substring.takel (fn c => c <> #"?" andalso c <> #"#") (Substring.full url))
      else url
    end

  fun portable_git git = public_git git = git

  fun checkout_row ({name, git, rev} : checkout) = line "G" (map Record.check_text [name, git, rev])

  fun literal_ml_dependencies text =
    Plan.unique_strings (List.mapPartial String.fromString (Local.literal_ml_dependencies text))

  fun literal_field name = "\"" ^ String.toString name ^ "\""

  fun read_literal field =
    let val text = Substring.trimr 1 (Substring.triml 1 (Substring.full field))
    in
      case String.fromString (Substring.string text) of
          SOME name => if literal_field name = field then name else bad "literal ML dependency"
        | NONE => bad "literal ML dependency"
    end

  fun change_fields ({key, input_key, self_input_key, source_hash, literal_ml_dependencies} : change) =
    [Record.check_text key, input_key, self_input_key, getOpt (source_hash, ""),
     Bool.toString (isSome literal_ml_dependencies), items (map literal_field (getOpt (literal_ml_dependencies, [])))]

  fun template_deps deps =
    Record.items (map (fn Plan.ExternalAction name => parts [name]
                        | Plan.ProjectAction {key, name} => parts [key, name]) deps)

  fun row_text ({entry = {keys, edges, source_file, paths, timeout, library, theory, checkouts},
                 portable, library_inputs} : row) =
    let
      val node = line "N" (change_fields keys @
        [items edges, Record.check_text source_file, items paths, getOpt (timeout, ""),
         Bool.toString portable, items checkouts])
    in
      case (library, library_inputs, theory) of
          (SOME {stem, relative_path, ordered_loads, has_sig_companion, sig_ui, preload_edges, ...},
           SOME {template = {head, before_inputs, after_inputs, deps}, input_lines, input_decls}, NONE) =>
            node ^ line "L" (map Record.check_text [stem, relative_path, sig_ui] @
              [Bool.toString has_sig_companion, items ordered_loads, items preload_edges,
               items head, items before_inputs, items after_inputs, template_deps deps, items input_lines,
               Record.items (map (fn (label, base, decl) => parts [label, base, decl]) input_decls)])
        | (NONE, NONE, SOME {stem, script_loads, extra_outputs, require_trace, preload_edges, cache_only}) =>
            let
              val more = case (preload_edges = edges, cache_only) of
                  (true, false) => []
                | (false, false) => [items preload_edges]
                | (true, true) => ["=", "cache-only"]
                | (false, true) => [items preload_edges, "cache-only"]
            in node ^ line "T" ([Record.check_text stem, items script_loads,
                 Record.items (map (fn (name, path) => parts [name, path]) extra_outputs),
                 Bool.toString require_trace] @ more) end
        | _ => node
    end

  fun table (rows, git_deps) : t =
    let val text = String.concat (format :: "\n" :: map checkout_row git_deps @ map row_text rows)
    in {key = Hash.string_sha256 text, text = text, rows = rows, git_deps = git_deps} end
  fun empty () = table ([], [])
  fun key (table : t) = #key table
  fun rows (table : t) = #rows table
  fun entry (row : row) = #entry row
  fun portable (row : row) = #portable row

  fun portability rows =
    List.foldl (fn ({entry = {keys = {key, ...}, edges, checkouts, ...}, portable, ...} : row, table) =>
      if portable andalso List.all (fn dep => isSome (Binarymap.peek (table, dep))) edges
      then Binarymap.insert (table, key, not (null checkouts)) else table) (dict ()) rows

  fun source_rows {jobs, root, holdir, plan, source_hash, source, timeout, trace} =
    let
      val paths = {root = root, holdir = holdir}
      val full_path = HolbuildFileUtil.full_paths ()
      val encode = Descriptor.encode_path paths
      val encode_output = Descriptor.encode_output_path paths
      val packages = Plan.analysis_packages (Plan.analysis_state plan)
      fun generator_outputs package =
        let val absolute = Project.abs_under (Project.package_root package)
        in List.concat (map (map (Path.mkCanonical o absolute) o Project.generator_outputs)
                           (Project.package_generators package)) end
      fun physical path = OS.FileSys.fullPath path handle OS.SysErr _ => path
      val generated_paths = List.concat (map generator_outputs packages)
      val generated = Binaryset.addList (Binaryset.empty String.compare, generated_paths @ map physical generated_paths)
      fun generated_input path = Binaryset.member (generated, Path.mkCanonical path)
      fun provenance package =
        let
          val info = Project.package_provenance package
          val source_root = Path.mkCanonical (Provenance.source_root info)
          fun git_source rev git =
            if portable_git git then (true, SOME {name = Path.file source_root, git = git, rev = rev})
            else (false, NONE)
          val (usable, checkout) =
            case (Provenance.snapshot info, Provenance.retrieval info) of
                (Provenance.GitSnapshot {git, rev}, retrieval) =>
                  if portable_git git then
                    (case retrieval of
                         Provenance.DeclaredGitRetrieval {git} => git_source rev git
                       | Provenance.AlternateGitRetrieval {retrieval_git, ...} => git_source rev retrieval_git
                       | Provenance.TrustedPathRetrieval {path} => (isSome (encode (OS.FileSys.fullPath path)), NONE)
                       | _ => (false, NONE))
                  else (false, NONE)
              | (Provenance.ToolchainSnapshot {git, ...}, _) => (portable_git git, NONE)
              | _ => (true, NONE)
        in
          {name = Project.package_name package, source_root = source_root,
           package_root = Path.mkCanonical (Provenance.package_root info),
           extra_output_root = Option.map Path.mkCanonical (Project.package_extra_output_root package),
           generates = not (null (Project.package_generators package)), usable = usable, checkout = checkout}
        end
      val packages = map provenance packages
      val by_package = List.foldl (fn (pkg, acc) => Binarymap.insert (acc, #name pkg, pkg)) (dict ()) packages
      val git_deps = Binarymap.listItems (List.foldl (fn ({checkout, ...}, acc) =>
          case checkout of NONE => acc | SOME recipe => Binarymap.insert (acc, #name recipe, recipe))
        (dict ()) packages)
      val package_paths = List.concat (map (fn pkg =>
        (#package_root pkg, pkg) :: (case #extra_output_root pkg of NONE => [] | SOME dir => [(dir, pkg)])) packages)
      val checkout_paths = map (fn pkg => (#source_root pkg, pkg)) packages
      val physical_checkout_paths = map (fn (dir, pkg) => (physical dir, pkg)) checkout_paths
      fun within dir path = dir = path orelse String.isPrefix (if dir = "/" then dir else dir ^ "/") path
      fun owners candidates path =
        let
          val path = Path.mkCanonical path
          fun closest ((dir, pkg), (best, depth)) =
            if size dir >= depth andalso within dir path
            then (pkg :: (if size dir = depth then best else []), size dir) else (best, depth)
        in #1 (List.foldl closest ([], 0) candidates) end
      fun input_owner preferred path =
        let val matches = rev (owners package_paths path)
        in
          case List.find (fn pkg => preferred = #name pkg) matches of
              SOME pkg => SOME pkg
            | NONE => Option.map #1 (List.getItem matches)
        end
      fun materialization_owners path = owners checkout_paths path @ owners physical_checkout_paths path
      val checkout_mounts = Binaryset.addList (Binaryset.empty String.compare,
        List.mapPartial (fn (dir, pkg) => if isSome (#checkout pkg) then SOME dir else NONE) checkout_paths)
      val shared_checkout_dirs = map (fn (_, {git, rev, ...}) =>
        physical (HolbuildGitCache.checkout_path {git = git, rev = rev})) git_deps
      val shared_checkouts = Binaryset.addList (Binaryset.empty String.compare, shared_checkout_dirs)
      val links = ref (dict ())
      fun read_link path =
        case Binarymap.peek (!links, path) of
            SOME target => target
          | NONE =>
              let
                val target = SOME (Posix.FileSys.readlink path)
                  handle e as OS.SysErr (_, err) => if err = SOME Posix.Error.inval then NONE else raise e
                val _ = links := Binarymap.insert (!links, path, target)
              in target end
      exception LinkCycle
      fun read_trail (path, encoded) =
        let
          val resolved = full_path path
          val toolchain = Option.getOpt (Option.map Descriptor.is_toolchain_path encoded, false)
          fun record hidden path paths = if hidden then paths else path :: paths
          (* Resolve each link's target before its remaining path, preserving
             where '..' actually traverses after links. A managed checkout
             mount's target prefix is supplied by checkout materialization. *)
          fun exposed_checkout hidden path = not hidden andalso Binaryset.member (shared_checkouts, path)
          fun walk _ _ dir [] state = (dir, state)
            | walk seen hidden dir (arc :: rest) (hops, nonportable) =
                if arc = "" orelse arc = "." then walk seen hidden dir rest (hops, nonportable)
                else if arc = ".." then walk seen hidden (Path.dir dir) rest
                  (record hidden dir hops, nonportable orelse exposed_checkout hidden dir)
                else
                  let val here = Path.concat (dir, arc)
                  in
                    case read_link here of
                        NONE => walk seen hidden here rest (hops, nonportable orelse exposed_checkout hidden here)
                      | SOME target =>
                          if Binaryset.member (seen, here) then raise LinkCycle
                          else
                            let
                              val {isAbs, arcs, ...} = Path.fromString target
                              val mount = Binaryset.member (checkout_mounts, here)
                              val host = within here root orelse (toolchain andalso within here holdir)
                              val nonportable = nonportable orelse (isAbs andalso not (hidden orelse mount orelse host))
                              val (next, (visited, nonportable)) =
                                walk (Binaryset.add (seen, here)) (hidden orelse mount orelse host)
                                  (if isAbs then "/" else dir) arcs (record hidden here hops, nonportable)
                            in walk seen hidden next rest (record (hidden orelse host) next visited, nonportable) end
                  end
          fun known hop =
            within hop root orelse within hop holdir orelse
            not (null (materialization_owners hop)) orelse isSome (encode hop)
        in
          if path = resolved then
            ([path], toolchain orelse not (List.exists (fn dir => within dir path) shared_checkout_dirs))
          else
            let
              val (final, (hops, nonportable)) =
                walk (Binaryset.empty String.compare) false "/" (#arcs (Path.fromString path)) ([], false)
              val route = path :: final :: hops
            in (route, final = resolved andalso (toolchain orelse (not nonportable andalso List.all known route))) end
        end handle OS.SysErr _ => ([], false) | LinkCycle => ([], false)
      fun literals node =
        let
          val src = Base.source_file node
          val text = FileUtil.read_regular_text src
        in
          if Hash.string_sha256 text = source_hash node then literal_ml_dependencies text
          else bad ("source changed while reading " ^ Hash.quote src)
        end
      fun theory_literals node =
        if #kind (Plan.source_of node) = HolbuildSourceIndex.TheoryScript then SOME (literals node) else NONE
      fun row (node, literals) =
        let
          val {key, edges, input_key, self_input_key, kind, template, input_lines, ...} = source node
          val src = Base.source_file node
          val {inputs, ...} = Actions.planned_theory_inputs plan node
          val outputs = Base.source_extra_output_declarations plan node
          val pkg = lookup by_package (Plan.package node)
          val input_paths = map #from inputs
          val reads = src :: input_paths
          val encoded_reads = map encode reads
          val trails = ListPair.map read_trail (reads, encoded_reads)
          val read_paths = List.concat (map #1 trails)
          val theory = kind = "theory"
          val encoded_source = if theory then hd encoded_reads else encode_output src
          val encoded = encoded_source :: tl encoded_reads @ map (encode_output o Plan.extra_output_path node) outputs
          val source_file = getOpt (encoded_source, "")
          val used_packages = pkg :: List.mapPartial (input_owner (#name pkg)) input_paths
          val used_checkouts = List.concat (map materialization_owners read_paths)
          val checkout_names = Plan.unique_strings (List.mapPartial (Option.map #name o #checkout) used_checkouts)
          val relative_path = Plan.relative_path node
          val cache_only = isSome (Base.cache_only_restriction node)
          val allowed = List.all isSome encoded andalso List.all #2 trails andalso
            #usable pkg andalso List.all #usable used_checkouts andalso
            not (List.exists #generates used_packages) andalso
            not (List.exists generated_input read_paths) andalso
            not cache_only
          val dependencies = Plan.direct_project_deps plan node
          val keys = {key = key, input_key = input_key, self_input_key = self_input_key,
            source_hash = if theory then NONE else SOME (source_hash node),
            literal_ml_dependencies = literals}
          fun stem node = getOpt (encode_output (Base.load_stem node), "")
          val theory_recipe =
            if theory then SOME
              {stem = stem node,
               script_loads = map Base.theory_load_key_line (Base.ordered_loads plan node stem dependencies),
               extra_outputs = map (fn name => (name, getOpt (encode_output (Plan.extra_output_path node name), ""))) outputs,
               require_trace = trace node, cache_only = cache_only,
               preload_edges = map Plan.key (Base.project_preload_deps plan node)}
            else NONE
          fun library_input (entry as (label, base, decl)) =
            let
              val literal = not (HolbuildManifestUtil.glob_like decl) andalso
                (case Plan.snapshot_input_files plan node entry of [(rel, _)] => rel = decl | _ => false)
              val direct = Path.isAbsolute decl orelse not (isSome (#extra_output_root pkg)) orelse literal
            in (label, if direct then getOpt (encode_output base, "") else "", decl) end
          val library =
            if theory then NONE
            else
              let
                val companion = List.find (Base.is_signature_companion node) dependencies
              in SOME
                {stem = stem node, relative_path = relative_path, source_file = source_file,
                 ordered_loads = map Base.theory_load_key_line (Base.ordered_loads plan node stem dependencies),
                 has_sig_companion = isSome companion, sig_ui = stem (getOpt (companion, node)) ^ ".ui",
                 preload_edges = map Plan.key (Base.library_preload_deps node dependencies)}
              end
        in
          {entry = {keys = keys, edges = edges, source_file = source_file,
                    paths = map (fn path => getOpt (path, "")) (tl encoded),
                    timeout = if theory then SOME (timeout node) else NONE,
                    library = library, theory = theory_recipe, checkouts = checkout_names},
           portable = allowed, library_inputs = if theory then NONE else SOME
             {template = template, input_lines = input_lines,
              input_decls = map library_input (Plan.extra_input_decls plan node)}}
        end
    in
      fn nodes =>
        (map row (ListPair.zipEq (nodes, Proof.parallel_map jobs (fn () => theory_literals) nodes)), map #2 git_deps)
        handle IO.Io _ => bad "source unavailable"
    end

  fun member dir key = Path.concat (Path.concat (dir, "plan-deps"), digest key)

  fun write destination ({key, text, ...} : t) =
    let val path = case destination of File path => path | Store dir => member dir key
    in FileUtil.ensure_parent path; FileUtil.write_text_atomic path text end

  fun read_text path =
    FileUtil.read_regular_text path
    handle IO.Io _ => bad "file unavailable" | OS.SysErr _ => bad "file unavailable"

  fun parse_change [key, input, self, source, has_literals, literals] : change =
        {key = key, input_key = digest input, self_input_key = digest self,
         source_hash = Option.map digest (optional source),
         literal_ml_dependencies = if bool has_literals then SOME (map read_literal (split literals)) else NONE}
    | parse_change _ = bad "key row"

  fun parse_dep encoded =
    case Record.split_parts encoded of
        [name] => Plan.ExternalAction name
      | [key, name] => Plan.ProjectAction {key = key, name = name}
      | _ => bad "library action dependency"

  fun parse_library source_file
      ["L", stem, rel, sig_ui, companion, loads, preload, head, before_inputs, after_inputs, deps, inputs, input_decls] =
        let fun input row =
              case Record.split_parts row of [label, base, decl] => (label, base, decl) | _ => bad "library extra input"
        in ({stem = stem, relative_path = rel, source_file = source_file, sig_ui = sig_ui,
             has_sig_companion = bool companion, ordered_loads = split loads, preload_edges = split preload},
            {template = {head = split head, before_inputs = split before_inputs, after_inputs = split after_inputs,
                         deps = map parse_dep (split deps)}, input_lines = split inputs,
             input_decls = map input (split input_decls)}) end
    | parse_library _ _ = bad "library row"

  fun parse_theory edges ("T" :: stem :: loads :: extras :: trace :: more) =
        let
          fun extra row =
            case Record.split_parts row of [name, path] => (name, path) | _ => bad "extra output"
          val (preload_edges, cache_only) =
            case more of
                [] => (edges, false)
              | [preloads] => (split preloads, false)
              | ["=", "cache-only"] => (edges, true)
              | [preloads, "cache-only"] => (split preloads, true)
              | _ => bad "theory preload fields"
          val _ = if preload_edges = edges orelse List.all
            (fn key => List.exists (fn edge => key = edge) edges) preload_edges then ()
            else bad "theory preload dependency is not an edge"
        in {stem = stem, script_loads = split loads, extra_outputs = map extra (split extras),
            require_trace = bool trace, preload_edges = preload_edges, cache_only = cache_only} end
    | parse_theory _ _ = bad "theory row"

  (* The row at the head of LINES, and the lines after it. *)
  fun parse_row (("N" :: key :: input :: self :: source :: has_literals :: literals ::
                  [edges, source_file, paths, timeout, portable, checkouts]) :: recipe :: rest) : row * string list list =
        let
          val edges = split edges
          val (library, library_inputs, theory) =
            if timeout = "" then
              let val (library, inputs) = parse_library source_file recipe in (SOME library, SOME inputs, NONE) end
            else (NONE, NONE, SOME (parse_theory edges recipe))
        in
          ({entry = {keys = parse_change [key, input, self, source, has_literals, literals], edges = edges,
                     source_file = source_file, paths = split paths, timeout = optional timeout,
                     library = library, theory = theory, checkouts = split checkouts},
            portable = bool portable, library_inputs = library_inputs}, rest)
        end
    | parse_row _ = bad "node row"

  fun body_lines format text =
    case Record.lines_fields text of
        [header] :: rest =>
          (case rev rest of
               [""] :: body => if header = format then rev body else bad ("unsupported format (expected " ^ format ^ ")")
             | _ => bad "unterminated table")
      | _ => bad "table format"

  fun row_key (row : row) = #key (#keys (entry row))

  fun with_keys ({entry = {edges, source_file, paths, timeout, library, theory, checkouts, ...},
                  portable, library_inputs} : row) keys : row =
    {entry = {keys = keys, edges = edges, source_file = source_file, paths = paths, timeout = timeout,
              library = library, theory = theory, checkouts = checkouts},
     portable = portable, library_inputs = library_inputs}

  (* A change says only what differs: a missing source hash or literals keep the old ones. *)
  fun rekey ({key, input_key, self_input_key, source_hash, literal_ml_dependencies} : change) (old : change) : change =
    {key = key, input_key = input_key, self_input_key = self_input_key,
     source_hash = if isSome source_hash then source_hash else #source_hash old,
     literal_ml_dependencies = if isSome literal_ml_dependencies then literal_ml_dependencies
                               else #literal_ml_dependencies old}

  fun rekey_row (row : row) change = with_keys row (rekey change (#keys (entry row)))

  fun update_key (Keys {key, ...}) = key
    | update_key (Whole row) = row_key row
    | update_key (Dropped key) = key

  fun update_text (Keys change) = line "D" (change_fields change)
    | update_text (Whole row) = line "R" [] ^ row_text row
    | update_text (Dropped key) = line "X" [Record.check_text key]

  fun read_delta expected path =
    let
      fun parse [] table = table
        | parse (("D" :: fields) :: rest) table = insert (Keys (parse_change fields)) rest table
        | parse (["R"] :: rest) table = let val (row, rest) = parse_row rest in insert (Whole row) rest table end
        | parse (["X", key] :: rest) table = insert (Dropped key) rest table
        | parse _ _ = bad "delta row"
      and insert update rest table = parse rest (add (update_key update) update table)
    in
      case body_lines delta_format (read_text path) of
          ["B", key] :: updates => if key = expected then parse updates (dict ()) else bad "delta base key"
        | _ => bad "delta header"
    end

  fun write_delta {key, base, output} updates =
    let
      val previous = case base of NONE => dict () | SOME path => read_delta key path
      fun merge (update, table) =
        let
          val update =
            case (update, Binarymap.peek (table, update_key update)) of
                (Keys change, SOME (Keys old)) => Keys (rekey change old)
              | (Keys change, SOME (Whole row)) => Whole (rekey_row row change)
              | (Keys _, SOME (Dropped _)) => bad "delta changes a dropped row"
              | _ => update
        in Binarymap.insert (table, update_key update, update) end
      val delta = Binarymap.listItems (List.foldl merge previous updates)
      val text = String.concat (delta_format :: "\n" :: line "B" [digest key] :: map (update_text o #2) delta)
    in FileUtil.ensure_parent output; FileUtil.write_text_atomic output text end

  (* DELTA's rows replace the table's in place, and rows new to it come last. *)
  fun load {path, key, delta} : t =
    let
      val text = read_text path
      val _ = if Hash.string_sha256 text = key then () else bad "base digest mismatch"
      val updates = case delta of NONE => dict () | SOME path => read_delta key path
      fun apply (row, (seen, rows)) =
        let val key = row_key row
        in
          case Binarymap.peek (updates, key) of
              NONE => (seen, row :: rows)
            | SOME update =>
                (Binaryset.add (seen, key),
                 case update of
                     Keys change => rekey_row row change :: rows
                   | Whole row => row :: rows
                   | Dropped _ => rows)
        end
      fun parse [] checkouts state = (rev checkouts, state)
        | parse (["G", name, git, rev] :: rest) checkouts state =
            if portable_git git andalso HolbuildGitCache.is_safe_name name andalso name <> "." andalso name <> ".."
            then (HolbuildGitCache.validate_rev rev; parse rest ({name = name, git = git, rev = rev} :: checkouts) state)
            else bad "checkout recipe"
        | parse lines checkouts state =
            let val (row, rest) = parse_row lines in parse rest checkouts (apply (row, state)) end
      val (git_deps, (seen, rows)) = parse (body_lines format text) [] (Binaryset.empty String.compare, [])
      fun append (key, update, rows) =
        if Binaryset.member (seen, key) then rows
        else case update of
                 Whole row => row :: rows
               | Dropped _ => rows
               | Keys _ => bad "delta changes a missing row"
    in {key = key, text = text, rows = rev (Binarymap.foldl append rows updates), git_deps = git_deps} end
    handle HolbuildGitCache.Error _ => bad "checkout revision"

  fun read {dir, key, seed, delta} =
    let
      val path = member dir key
      val needs_seed = not (FileUtil.path_exists path)
      val table = load {path = if needs_seed then getOpt (seed, path) else path, key = key, delta = delta}
      val _ = if needs_seed then write (Store dir) table else ()
    in table end
    handle IO.Io _ => bad "cannot publish dependency table"
         | OS.SysErr _ => bad "cannot publish dependency table"

  fun action_key (action : Base.theory_action) =
    String.concatWith "\000" [#package action, #relative_path action, #logical action]

  fun checkout_recipes git_deps =
    List.foldl (fn (recipe : checkout, acc) => add (#name recipe) recipe acc) (dict ()) git_deps

  fun warm_checkouts {dir, key, seed} descriptor =
    let
      val path = member dir key
      val needs_seed = not (FileUtil.path_exists path)
      val table = load {path = if needs_seed then getOpt (seed, path) else path, key = key, delta = NONE}
      val target_key = action_key (Descriptor.action descriptor)
      val target = case List.find (fn {entry = {keys, ...}, ...} => #key keys = target_key) (#rows table) of
          SOME {entry, portable = true, ...} => entry
        | _ => bad "missing Git target"
      val names = #checkouts target
      val _ = if null names then bad "missing target checkout recipes" else ()
      val recipes = map (lookup (checkout_recipes (#git_deps table))) names
      val _ = if needs_seed then write (Store dir) table else ()
    in recipes end
    handle IO.Io _ => bad "cannot publish Git checkout recipes"
         | OS.SysErr _ => bad "cannot publish Git checkout recipes"

  fun verified_closure {root, holdir, descriptor, materialize, validate, hash_input, expand_input} ({key, rows, git_deps, ...} : t) =
    let
      val nodes = Vector.fromList rows
      val ids = Vector.foldli (fn (id, {entry = {keys, ...}, ...}, acc) => add (#key keys) id acc) (dict ()) nodes
      fun entry id = #entry (Vector.sub (nodes, id))
      fun successors id = map (lookup ids) (#edges (entry id))
      val action = Descriptor.action descriptor
      val {toolchain_key, preloads, plan_deps_key} = Descriptor.dependency_context descriptor
      val target_id = lookup ids (action_key action)
      val target = entry target_id
      val resolve = Descriptor.resolve_path {root = root, holdir = SOME holdir}
      fun verify_path path = ignore (resolve path)
      fun verify_output path = ignore (Descriptor.resolve_path {root = root, holdir = NONE} path)
      val ordered_ids = rev (Plan.closure_fold (Vector.length nodes) successors (op ::) [target_id] [])
      val ordered = map entry ordered_ids
      val dependencies = List.take (ordered, length ordered - 1)
      val lines = map (fn ({keys, ...} : entry) => Proof.project_input_line (#key keys) (#input_key keys)) dependencies
      val timeouts = List.mapPartial (fn ({keys, timeout, ...} : entry) =>
        Option.map (Descriptor.timeout_line (#key keys)) timeout) dependencies
      val _ =
        if #input_key action = #input_key (#keys target) andalso isSome (#timeout target) andalso
           #deps_key action = Proof.dependency_input_digest_for_order toolchain_key lines preloads andalso
           Descriptor.dependency_timeouts descriptor = Descriptor.dependency_timeout_key timeouts andalso
           plan_deps_key = (if null (#checkouts target) then NONE else SOME key) andalso
           resolve (#source_file target) = #source_file action then ()
        else bad "descriptor does not match the closure"
      val validation = validate dependencies
      val needed = List.foldl (fn ({checkouts, ...} : entry, set) => Binaryset.addList (set, checkouts))
        (Binaryset.empty String.compare) ordered
      val recipes = checkout_recipes git_deps
      val git_deps = map (lookup recipes) (Binaryset.listItems needed)
      val _ = materialize git_deps
      val encode = Descriptor.encode_output_path {root = root, holdir = holdir}
      fun input_decl (label, base, decl) =
        if base = "" then bad "library extra input requires project discovery"
        else (label, resolve base, decl)
      fun expand (_, base, decl) =
        let val path = Path.mkCanonical (Base.in_root base decl)
            val glob = HolbuildManifestUtil.glob_like decl
        in
          if glob orelse isSome (encode path)
          then
            if glob orelse FileUtil.is_dir path
            then expand_input (fn () => Plan.expand_extra_dep base decl)
            else Plan.expand_extra_dep base decl
          else bad "library extra input is outside the run root"
        end
      fun verify id =
        let
          val {entry = {keys, paths, source_file, library, theory, ...}, portable, library_inputs} =
            Vector.sub (nodes, id)
          val {key, input_key, self_input_key, source_hash, ...} = keys
          val _ = if portable then List.app verify_path (source_file :: paths) else bad "nonportable closure"
          val _ = Option.app (fn {stem, sig_ui, ...} => List.app verify_output [stem, sig_ui]) library
          val _ = Option.app (fn {stem, extra_outputs, ...} =>
            List.app verify_output (stem :: map #2 extra_outputs)) theory
          val _ =
            case (library_inputs, source_hash) of
                (SOME {template, input_lines, input_decls}, SOME expected) =>
                  let
                    val actual = hash_input (resolve source_file)
                    val inputs = Plan.extra_input_lines_with expand hash_input (map input_decl input_decls)
                    val _ = if inputs = input_lines then () else bad "library extra inputs changed"
                    fun key_of key = #input_key (#keys (entry (lookup ids key)))
                    val computed = Plan.action_keys_from_template template
                      {inputs = inputs, source_hash = actual, input_key_of = key_of}
                  in
                    if actual = expected andalso #input_key computed = input_key andalso
                       #self_input_key computed = self_input_key then () else bad "library source changed"
                  end
              | (NONE, NONE) => ()
              | _ => bad "missing library source digest"
        in () end
      val _ = List.app verify ordered_ids
    in {target = target, dependencies = dependencies, git_deps = git_deps, validation = validation} end
    handle IO.Io _ => bad "library source or input unavailable"
         | OS.SysErr _ => bad "library source or input unavailable"
         | Plan.Error detail => bad detail
         | HolbuildProject.Error detail => bad detail
         | Descriptor.Invalid detail => bad detail
end

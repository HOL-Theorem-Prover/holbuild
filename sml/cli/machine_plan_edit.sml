(* Plans an edit that changes dependencies as a delta on the base plan.  The
   edited scripts and the sources they bring in are resolved and rendered as a
   full plan does, on a small plan where every other source is a leaf.  What
   they reach, and what they change, comes from the base's dependency table. *)
structure HolbuildMachinePlanEdit : sig
  exception NeedSources of string list
  type tables = {load_index : string, plan_deps : string, delta : string option}
  type edited = {sha256 : string, literals : string list option, dependencies : string list list}
  type options = HolbuildProject.t -> HolbuildBuildPlan.t -> {targets : string list, named : bool} ->
    HolbuildBuildExecProofSetup.build_options
  val plan :
    {tc : HolbuildToolchain.t, theory_key : string, jobs : int, slice : HolbuildMachinePlanRecords.slice,
     tables : tables, options : options, explicit_targets : bool, path : string} ->
    (string, edited) Binarymap.dict ->
    {records : HolbuildMachinePlanRecords.source list, nodes : HolbuildMachinePlanRecords.theory list,
     updates : HolbuildPlanDeps.update list}
end =
struct
  structure Records = HolbuildMachinePlanRecords
  structure Rows = HolbuildMachinePlanRows
  structure Descriptor = HolbuildTheoryDescriptor
  structure Plan = HolbuildBuildPlan
  structure Base = HolbuildBuildExecBase
  structure Proof = HolbuildBuildExecProofSetup
  structure PlanDeps = HolbuildPlanDeps
  structure Project = HolbuildProject
  structure Index = HolbuildSourceIndex
  structure Provider = HolbuildComponentProvider
  structure Deps = HolbuildDependencies
  structure Context = HolbuildCliProjectContext
  structure Path = OS.Path

  exception NeedSources of string list
  type tables = {load_index : string, plan_deps : string, delta : string option}
  type edited = {sha256 : string, literals : string list option, dependencies : string list list}
  type options = Project.t -> Plan.t -> {targets : string list, named : bool} -> Proof.build_options
  (* FACTS is NONE for a leaf, whose own dependencies stay as the base has them. *)
  type member = {source : Index.source, facts : {sha256 : string, analysis : Deps.analysis} option}

  fun dict () = Binarymap.mkDict String.compare
  fun peek table key = Binarymap.peek (table, key)
  fun find table key = Binarymap.find (table, key)
  fun set keys = Binaryset.addList (Binaryset.empty String.compare, keys)
  fun by key values = List.foldl (fn (value, table) => Binarymap.insert (table, key value, value)) (dict ()) values

  fun analysis_of [loads, uses, extra_deps, extra_outputs, holdep_mentions, headers] : Deps.analysis =
        {deps = {loads = loads, uses = uses, extra_deps = extra_deps, extra_outputs = extra_outputs,
                 holdep_mentions = holdep_mentions}, headers = headers}
    | analysis_of _ = raise Records.Invalid "expected six dependency lists"

  fun split_key key =
    case String.fields (fn c => c = #"\000") key of
        [package, relative_path, logical_name] =>
          {package = package, relative_path = relative_path, logical_name = logical_name}
      | _ => raise PlanDeps.Invalid ("invalid dependency key " ^ HolbuildHash.quote key)

  fun leaf ({node = {package_id, relative_path, logical_name, kind, origin, ...}, package, package_root,
             source_path, artifacts, ...} : Index.source) : Index.source =
    let val policy = Project.action_policy_for [] logical_name
    in
      {node = {package_id = package_id, relative_path = relative_path, logical_name = logical_name, kind = kind,
               origin = origin, policy = policy},
       package = package, package_root = package_root, kind = kind, logical_name = logical_name,
       source_path = source_path, relative_path = relative_path, artifacts = artifacts, policy = policy}
    end

  fun plan_locked {tc, theory_key, jobs, slice, tables, options, explicit_targets, path} edited project preparation =
    let
      fun full_plan () = Rows.fallback "dependency_facts_changed" path
      fun require condition = if condition then () else full_plan ()
      val root = Base.project_artifact_root project
      val paths as {display, file, ...} = Rows.paths {source_root = #root project, holdir = #holdir tc}
      val packages = HolbuildProjectGraph.packages (HolbuildPackagePrepare.graph preparation)
      val _ = require (not (List.exists (fn package =>
        not (null (Project.package_generators package)) orelse
        (case Project.package_extra_output_root package of
             NONE => false | SOME dir => Index.extra_output_root_current package dir)) packages))
      val packages_by_name = by (Project.package_name o #1)
        (map (fn package => (package, Index.source_graph_package_id package)) packages)

      val table = PlanDeps.load {path = #plan_deps tables, key = valOf (#plan_deps_key slice), delta = #delta tables}
      (* An edit could add a reader of a source that a theory writes. *)
      val scans_skipped = List.exists (List.exists (fn member =>
        List.exists (fn arc => arc <> "." andalso Index.skip_dir arc) (String.fields (fn c => c = #"/") member))
        o Project.package_members) packages
      fun is_source file =
        Plan.declares_source file orelse scans_skipped andalso isSome (Index.source_module (OS.Path.file file))
      fun writes_source row =
        case #theory (PlanDeps.entry row) of
            SOME {extra_outputs, ...} => List.exists (is_source o #1) extra_outputs
          | NONE => false
      val _ = require (not (List.exists writes_source (PlanDeps.rows table)))
      val base_rows = by (#key o #keys o PlanDeps.entry) (PlanDeps.rows table)
      fun base_entry key = Option.map PlanDeps.entry (peek base_rows key)
      val rows_by_name = List.foldl (fn (row, names) =>
          let val {keys = {key, ...}, ...} = PlanDeps.entry row
              val name = #logical_name (split_key key)
          in Binarymap.insert (names, name, key :: getOpt (peek names name, [])) end)
        (dict ()) (PlanDeps.rows table)
      val modules = List.foldl (fn ((name, row), index) => Binarymap.insert (index, name, row)) (dict ())
        (#modules (Descriptor.read_load_index (valOf (#load_index_key slice)) (#load_index tables)))
      val records = by #key (#records slice)
      val base_theories = by #key (#nodes slice)
      val split_libraries = set (#split_libraries slice)
      val slice_sources = set (#sources slice)

      fun base_source key =
        let
          val {package, relative_path, logical_name} = split_key key
          val kind =
            if isSome (#timeout (valOf (base_entry key))) then Index.TheoryScript
            else if String.isSuffix ".sig" relative_path then Index.Sig else Index.Sml
        in case peek packages_by_name package of
               SOME (package, id) =>
                 Index.restore_source package id
                   {kind = kind, logical_name = logical_name, relative_path = relative_path,
                    source_path = Index.join (Project.package_root package) relative_path}
             | NONE => full_plan ()
        end

      val encode = Descriptor.encode_output_path {root = root, holdir = #holdir tc}
      (* A source to edit or drop.  It must be where the base table has it, which
         a generated source is not, nor any source of a base from another root. *)
      fun placed_source key =
        let val source = base_source key
        in require (encode (#source_path source) = SOME (#source_file (valOf (base_entry key)))); source end

      (* Extra inputs and outputs need the checks of a full plan. *)
      fun member (source : Index.source) sha256 (analysis as {deps = {extra_deps, extra_outputs, ...}, ...} : Deps.analysis) =
        (require (null extra_deps andalso null extra_outputs andalso null (Project.action_extra_inputs (#policy source)));
         {source = source, facts = SOME {sha256 = sha256, analysis = analysis}} : member)
      val edited_members = List.mapPartial (fn ({key, facts, extra_inputs, input_lines, ...} : Records.source) =>
          case facts of
              NONE => NONE
            | SOME {file = {path, ...}, ...} =>
                Option.map (fn {sha256, dependencies, ...} : edited =>
                  (require (null extra_inputs andalso null input_lines);
                   member (placed_source key) sha256 (analysis_of dependencies))) (peek edited path))
        (#records slice)

      (* The files of a module that only the load index has.  Every package but
         the project's own and its path dependencies is complete on this machine. *)
      fun new_files name row =
        let
          val _ = require (not (Binaryset.member (split_libraries, name)))
          val stem = Descriptor.module_stem row
          fun within package =
            let val prefix = Base.root_relative root (Index.join (Project.package_artifact_root package) "obj") ^ "/"
            in if String.isPrefix prefix stem then SOME (String.extract (stem, size prefix, NONE)) else NONE end
          val (package, base) =
            case List.mapPartial (fn owner as (package, _) => Option.map (fn base => (owner, base)) (within package))
                   (map #2 (Binarymap.listItems packages_by_name)) of
                [found] => found
              | _ => full_plan ()
          (* The source of FooScript.sml is FooTheory, never the library FooScript. *)
          val files = List.filter (fn source => #logical_name source = name)
            (List.mapPartial (Index.source_at (#1 package) (#2 package))
              (if Base.has_suffix "Theory" name then [Index.drop_suffix "Theory" base ^ "Script.sml"]
               else [base ^ ".sig", base ^ ".sml"]))
          (* A scan that finds one file of a directory finds the other, unless
             the manifest names a file itself. *)
          val _ = require (length files = 1 orelse not (List.exists (Index.names_member (#1 package) o #relative_path) files))
          fun missing (source : Index.source) =
            let
              val shown = display (#source_path source)
              val staged = Path.isAbsolute shown orelse String.isPrefix ".holbuild/" shown orelse
                           Binaryset.member (slice_sources, shown)
            in if staged then NONE else SOME shown end
          val (found, absent) = List.partition (Index.discovers_file (#1 package) o #relative_path) files
        in
          case List.mapPartial missing absent of
              [] => (require (not (null found)); {missing = [], sources = found})
            | names => {missing = names, sources = []}
        end

      fun new_members sources =
        let
          fun request (source : Index.source) =
            let val path = #source_path source
            in {cache_path = SOME (Plan.dependency_cache_path source), source_path = path,
                source_hash = HolbuildHash.file_sha256 path} end
          (* A path that leads elsewhere gets the guards of a full plan. *)
          val _ = List.app (fn {source_path, ...} : Index.source =>
            require (not (isSome (file source_path "")) orelse OS.FileSys.fullPath source_path = source_path)) sources
          val requests = map request sources
        in
          ListPair.mapEq (fn (source, ({source_hash, ...}, analysis)) => member source source_hash analysis)
            (sources, ListPair.zipEq (requests, Deps.analyse_inputs requests))
        end

      fun names_of ({source = {policy, kind, logical_name, ...}, facts} : member) =
        case facts of
            NONE => []
          | SOME {analysis = {deps = {loads, holdep_mentions, ...}, ...}, ...} =>
              loads @ holdep_mentions @ Project.action_deps policy @ Project.action_loads policy @
              (if kind = Index.Sml then [logical_name] else [])
      fun source_key ({source, ...} : member) = Plan.source_key source
      fun add (member, members) =
        let val key = source_key member
        in if isSome (peek members key) then members else Binarymap.insert (members, key, member) end
      (* Names known to neither the table nor the index are left to the resolver. *)
      fun grow seen members frontier =
        let
          fun fresh (name, (seen, names)) =
            if Binaryset.member (seen, name) then (seen, names) else (Binaryset.add (seen, name), name :: names)
          val (seen, names) = List.foldl fresh (seen, []) (List.concat (map names_of frontier))
          val leaves = map (fn key => {source = leaf (base_source key), facts = NONE} : member)
            (List.concat (List.mapPartial (peek rows_by_name) names))
          val new = List.mapPartial (fn name =>
            if isSome (peek rows_by_name name) then NONE else Option.map (new_files name) (peek modules name)) names
          val _ = case List.concat (map #missing new) of
                      [] => ()
                    | files => if List.all (fn file => HolbuildStatus.replace_invalid_utf8 file = file) files
                               then raise NeedSources files else Rows.fallback "non_utf8_plan" ""
          val added = new_members (List.concat (map #sources new))
          val members = List.foldl add members (added @ leaves)
        in if null added then members else grow seen members added end
      val members = grow (set []) (by source_key edited_members) edited_members

      (* Package and path order, as discovery gives. *)
      val sources = map (#source o #2) (Binarymap.listItems members)
      fun facts_of key = Option.mapPartial #facts (peek members key)
      fun is_real node = isSome (facts_of (Plan.key node))
      val entries = map (fn {source, facts} : member =>
          case facts of SOME {sha256, analysis = {deps, ...}} => (source, sha256, deps)
                      | NONE => (source, "", Deps.empty_deps ()))
        (map #2 (Binarymap.listItems members))
      val analysis = Provider.restored_analysis_state preparation entries
      val components = Provider.load Provider.LiveProvider
        {preparation = preparation, discovery = Index.restored_discovery packages sources}
      val plan = Plan.plan_roots components analysis (#holdir tc) sources (fn _ => List.filter is_real)
      val real_nodes = by Plan.key (List.filter is_real (Plan.selected_nodes plan))

      (* The new graph: base rows with the edited and new ones in place. *)
      val new_keys = List.filter (fn key => not (isSome (peek base_rows key))) (map #1 (Binarymap.listItems real_nodes))
      val keys = Vector.fromList (map (#key o #keys o PlanDeps.entry) (PlanDeps.rows table) @ new_keys)
      val ids = Vector.foldli (fn (id, key, table) => Binarymap.insert (table, key, id)) (dict ()) keys
      fun edges_of key =
        case peek real_nodes key of
            SOME node => map Plan.key (Plan.direct_project_deps plan node)
          | NONE => #edges (valOf (base_entry key))
      val successors = Vector.map (map (find ids) o edges_of) keys
      val root_keys = valOf (#roots slice)
      val order = rev (Plan.closure_fold (Vector.length keys) (fn id => Vector.sub (successors, id)) (op ::)
        (map (find ids) root_keys) [])
      val positions = Array.array (Vector.length keys, ~1)
      val _ = List.foldl (fn (id, position) => (Array.update (positions, id, position); position + 1)) 0 order
      fun position id = Array.sub (positions, id)
      val _ = require (List.all (fn id =>
        List.all (fn dep => position dep < position id) (Vector.sub (successors, id))) order)
      val order = map (fn id => Vector.sub (keys, id)) order
      fun reached key = position (find ids key) >= 0

      val root_names = Plan.unique_strings (map (#logical_name o split_key) root_keys)
      val named = explicit_targets orelse List.exists Index.package_has_default_targets packages
      val options = options project plan {targets = root_names, named = named}
      val _ = require (null (#check_only_targets options) orelse length root_names = 1)
      fun source_facts node =
        let val {sha256, analysis} = valOf (facts_of (Plan.key node))
        in Option.map (fn file => {file = file, dependencies = Rows.dependency_facts analysis})
             (file (Base.source_file node) sha256) end
      fun source_hash node = #sha256 (valOf (facts_of (Plan.key node)))
      val context = {project = project, options = options, tc = tc, plan = plan, theory_key = theory_key,
                     paths = paths, source_hash = source_hash, facts = source_facts}

      (* Keys, parents first. *)
      fun refresh (key, updated) =
        let
          fun input_key_of dep =
            case peek updated dep of
                SOME ({input_key, ...} : Records.source) => input_key
              | NONE => #input_key (#keys (valOf (base_entry dep)))
          fun moved dep =
            case (peek updated dep, base_entry dep) of
                (SOME {input_key, ...}, SOME {keys, ...}) => input_key <> #input_key keys
              | (updated, _) => isSome updated
          fun store row = Binarymap.insert (updated, key, row)
        in
          case (peek real_nodes key, peek records key) of
              (SOME node, _) => store (Rows.source context input_key_of node)
            | (NONE, SOME old) =>
                if List.exists moved (#edges old) then store (Rows.rekey_source input_key_of (#facts old) old)
                else store old
            | _ => updated
        end
      val updated = List.foldl refresh (dict ()) order
      fun row key = find updated key

      val (rendered, _) = Rows.dependency_rows context {jobs = 1, source = row o Plan.key}
        (List.filter (reached o Plan.key) (map #2 (Binarymap.listItems real_nodes)))
      val whole = by (#key o #keys o PlanDeps.entry) rendered
      fun table_row key = case peek whole key of SOME row => row | NONE => find base_rows key
      val reached_rows = map table_row order
      fun closure_entry row : Rows.entry =
        let
          val {keys = {key, input_key, self_input_key, ...}, edges, timeout, ...} = PlanDeps.entry row
          val {input_key, self_input_key} =
            case peek updated key of
                SOME {input_key, self_input_key, ...} => {input_key = input_key, self_input_key = self_input_key}
              | NONE => {input_key = input_key, self_input_key = self_input_key}
        in {key = key, input_key = input_key, self_input_key = self_input_key, edges = edges, timeout = timeout} end
      val closures = Rows.closures (map closure_entry reached_rows)

      (* A warm run reads the base table without its overlay, so no theory may
         start or stop needing it. *)
      val portability = PlanDeps.portability reached_rows
      val git = #git (#toolchain slice)
      fun check_descriptor ({key, descriptor, ...} : Records.theory) =
        if not (reached key) then ()
        else (require (isSome descriptor = (PlanDeps.portable_git git andalso isSome (peek portability key)));
              require (#checkouts (PlanDeps.entry (table_row key)) = #checkouts (valOf (base_entry key))))
      val _ = List.app check_descriptor (#nodes slice)
      val _ = require (List.all (fn key => null (#checkouts (PlanDeps.entry (table_row key)))) (List.filter reached new_keys))
      fun plan_deps_key node =
        Option.map (fn needs_checkout => if needs_checkout then #plan_deps_key slice else NONE)
                   (peek portability (Plan.key node))

      val _ = Plan.input_keys (HolbuildBuildExecTheoryActions.build_config_lines_for_node options project) theory_key plan
      val input_keys = List.foldl (fn (node, table) =>
          let val key = Plan.key node
          in Binarymap.insert (table, key,
               case peek updated key of SOME row => #input_key row | NONE => #input_key (#keys (valOf (base_entry key)))) end)
        (dict ()) (Plan.selected_nodes plan)
      val render_theory = Rows.theory context
        {git = git, load_index_key = #load_index_key slice, plan_deps_key = plan_deps_key, keys = input_keys,
         targets = root_keys}
      fun batch_theory () =
        let
          val closure = closures ()
          val digest = Proof.dependency_input_digest_for_chunks theory_key
        in
          fn key =>
            let val found as {lines, timeouts, libraries, edges} = closure key
            in
              case (peek real_nodes key, peek base_theories key) of
                  (SOME node, _) => render_theory (row key, found) node
                | (NONE, SOME old) =>
                    Rows.rekey_theory
                      {source = row key, deps_key = digest lines (#preloads old),
                       dependency_timeouts = SOME (Descriptor.dependency_timeout_key timeouts),
                       libraries = libraries, edges = edges} old
                | _ => raise Records.Invalid ("missing record for " ^ HolbuildHash.quote key)
            end
        end
      val changed = List.filter (isSome o peek updated) order
      val theories = List.filter (fn key => #kind (row key) = "theory") changed
      (* A full plan refuses a library target that no planned theory loads. *)
      fun loaded_by_theories () =
        let fun is_theory key = isSome (#timeout (PlanDeps.entry (table_row key)))
        in set (Plan.closure_fold (Vector.length keys) (fn id => Vector.sub (successors, id))
             (fn (id, loaded) => Vector.sub (keys, id) :: loaded) (map (find ids) (List.filter is_theory order)) []) end
      val _ = if explicit_targets then
                let val loaded = loaded_by_theories ()
                in require (List.all (fn root => Binaryset.member (loaded, root)) root_keys) end
              else ()
      fun update key =
        case peek whole key of
            SOME row => SOME (PlanDeps.Whole row)
          | NONE =>
              let
                val {input_key, self_input_key, ...} = row key
                val old = #keys (valOf (base_entry key))
              in
                if input_key = #input_key old andalso self_input_key = #self_input_key old then NONE
                else SOME (PlanDeps.Keys {key = key, input_key = input_key, self_input_key = self_input_key,
                                          source_hash = NONE, literal_ml_dependencies = NONE})
              end
      val aliases = set (List.mapPartial (fn {path, reason} : Records.guard =>
        if reason = "source_alias_changed" then SOME path else NONE) (#guards slice))
      (* Only a full plan can drop the guards of a source's inputs and links. *)
      fun drop key =
        (require (null (#paths (valOf (base_entry key))) andalso
                  not (Binaryset.member (aliases, display (#source_path (placed_source key)))));
         PlanDeps.Dropped key)
      val dropped = map drop (List.filter (not o reached) (map #1 (Binarymap.listItems base_rows)))
    in
      {records = map row changed,
       nodes = Proof.parallel_map (if length theories >= 128 then jobs else 1) batch_theory theories,
       updates = List.mapPartial update changed @ dropped}
    end

  fun plan (request as {tc, path, slice, ...}) edited =
    let
      fun full_plan () = Rows.fallback "dependency_facts_changed" path
      val project = Context.load ()
      (* Whole rows hold paths from the artifact root, where the sources must be as in a full plan. *)
      val _ = if Path.mkCanonical (Base.project_artifact_root project) = Path.mkCanonical (#root project) andalso
                 null (#root_tactic_timeouts project) andalso null (Project.theory_tactic_timeouts project) andalso
                 null (#entry_sources slice) andalso isSome (#roots slice) andalso
                 isSome (#load_index_key slice) andalso isSome (#plan_deps_key slice)
              then () else full_plan ()
      fun prepare () =
        HolbuildPackagePrepare.prepare ignore
          (HolbuildProjectGraph.resolve {project = project, resolution = Context.resolution_for_toolchain tc})
    in
      HolbuildProjectLock.with_machine_plan project prepare (plan_locked request edited project)
      handle Project.Error _ => full_plan ()
           | HolbuildProjectGraph.Error _ => full_plan ()
           | HolbuildPackagePrepare.Error _ => full_plan ()
           | Index.Error _ => full_plan ()
           | Provider.Error _ => full_plan ()
           | Deps.Error _ => full_plan ()
           | Plan.Error _ => full_plan ()
           | Base.Error _ => full_plan ()
           | HolbuildCliOptions.Error _ => full_plan ()
           | PlanDeps.Invalid _ => full_plan ()
           | Descriptor.Invalid _ => full_plan ()
           | HolbuildPlanRecord.Unencodable _ => Rows.fallback "non_utf8_plan" ""
    end
end

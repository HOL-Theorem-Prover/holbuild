structure HolbuildCliMachinePlan : sig
  val build_flags : string list -> string list * string list
  val toolchain : (unit -> unit) option -> string option -> int option -> string list -> HolbuildToolchain.t
  type table_outputs = {load_index : string option, plan_deps : string option}
  type delta_output = {base : string option, output : string} option
  val incremental :
    {holdir : string option, flags : string list, request : string list, jobs : int option, slice : string,
     tables : HolbuildMachinePlanEdit.tables option, delta : delta_output, explicit_targets : bool,
     options : HolbuildToolchain.t -> HolbuildMachinePlanEdit.options} -> string
  (* The theories in the plan whose files planning reads.  An incomplete plan
     covers only the ones that can run while an extra input is missing. *)
  type generated = {complete : bool, generators : HolbuildGeneratedInputs.generator list}
  val render : int option -> table_outputs -> string list -> HolbuildToolchain.t -> string list -> HolbuildProject.t -> string ->
               {options : HolbuildBuildExecProofSetup.build_options, plan : HolbuildBuildPlan.t,
                keys : (string, string) Binarymap.dict, entry_plan : HolbuildBuildPlan.t option,
                generated : generated option} option -> string
end =
struct
local
  structure Options = HolbuildCliOptions
  structure Descriptor = HolbuildTheoryDescriptor
  structure Plan = HolbuildBuildPlan
  structure Base = HolbuildBuildExecBase
  structure Proof = HolbuildBuildExecProofSetup
  structure Actions = HolbuildBuildExecTheoryActions
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure Schema = HolbuildMachineOutput
  structure JSON = HolbuildStatus
  structure Cache = HolbuildBuildExecTheoryCache
  structure TC = HolbuildToolchain
  structure Records = HolbuildMachinePlanRecords
  structure PlanDeps = HolbuildPlanDeps
  structure Rows = HolbuildMachinePlanRows
  structure Edit = HolbuildMachinePlanEdit
  structure File = HolbuildFileUtil
  structure Deps = HolbuildDependencies
  structure Project = HolbuildProject
  structure Provenance = HolbuildPackageProvenance
  structure Path = OS.Path

  val switches = Options.theory_run_flags

  fun hol_pin resolution project =
    case HolbuildProject.resolved_hol_dependency_with resolution project of
        SOME (HolbuildProject.Dependency {source = HolbuildProject.GitSource source, ...}) => source
      | _ => raise Options.Error "machine commands require a git dependencies.hol"

in

type table_outputs = {load_index : string option, plan_deps : string option}
type delta_output = {base : string option, output : string} option
type generated = {complete : bool, generators : HolbuildGeneratedInputs.generator list}

fun build_flags args =
  let
    fun parse kept (name, value, _) =
      case (name, value) of
          ("--tactic-timeout", _) => Options.read_operand "--tactic-timeout requires SECONDS or none"
            (fn time => (if time = "none" then "0" else time) :: name :: kept)
        | ("--scan-failures", _) => Options.read_operand "--scan-failures requires SECONDS"
            (fn time => time :: name :: kept)
        | (_, NONE) => if List.exists (fn flag => flag = name) switches
                       then Options.Consume (name :: kept) else Options.Keep kept
        | _ => Options.Keep kept
    val (flags, rest) = Options.split_options parse [] args
  in (rev flags, rest) end

(* The toolchain the cache selects for the pin, kernel and Poly/ML must be ready. *)
fun acquire check holdir req =
  let
    fun real path =
      OS.FileSys.fullPath path
      handle OS.SysErr _ => Path.mkCanonical (Path.mkAbsolute {path = path, relativeTo = OS.FileSys.getDir ()})
    val _ = Option.app (fn path =>
      if real path = real (HolbuildHolSharedCache.holdir_for_with_kernel req) then ()
      else raise Options.Error "--holdir must match the toolchain this cache selects for the project pin, kernel and Poly/ML")
      holdir
  in
    case check of
        NONE => HolbuildHolSharedCache.require_ready_with_kernel req
      | SOME check => HolbuildHolSharedCache.require_ready_checking check req
  end

fun toolchain check holdir maxheap flags =
  HolbuildCliProjectContext.toolchain_using (acquire check holdir)
    (HolbuildCliProjectContext.command_kernel flags) maxheap

fun result kind fields =
  Schema.object (JSON.json_int_field "api_version" Records.version ::
    JSON.json_string_field "type" kind :: fields)

fun config_environment_key names =
  let
    fun binding name =
      case OS.Process.getEnv name of NONE => [name, "unset"] | SOME value => [name, "set", value]
  in HolbuildHash.string_sha256 (Plan.canonical_fields (List.concat (map binding names))) end

fun table_keys load_index_key plan_deps_key =
  [Schema.field "load_index_key" (Schema.nullable Schema.string load_index_key),
   Schema.field "plan_deps_key" (Schema.nullable Schema.string plan_deps_key)]

fun write_table (output, table) write =
  case (output, table) of
      (SOME path, SOME value) => write path value
    | (SOME _, NONE) => raise Options.Error "cannot encode planner table"
    | _ => ()

fun install_key (tc : TC.t) = Path.file (Path.dir (#holdir tc))

(* The modules whose files the load index doesn't lead to: libraries with .sml and
   .sig in different directories, and sources that are a theory's extra output. *)
fun split_libraries plan =
  let
    fun collect (node, (dirs, split)) =
      let
        val {logical_name, kind, source_path, package_root, relative_path, ...} = Plan.source_of node
        val dir = Path.dir source_path
        val in_package = HolbuildSourceIndex.join package_root relative_path
      in
        if HolbuildSourceIndex.normalize_path in_package <> HolbuildSourceIndex.normalize_path source_path
        then (dirs, Binaryset.add (split, logical_name))
        else if kind = HolbuildSourceIndex.TheoryScript then (dirs, split)
        else case Binarymap.peek (dirs, logical_name) of
                 NONE => (Binarymap.insert (dirs, logical_name, dir), split)
               | SOME other => (dirs, if dir = other then split else Binaryset.add (split, logical_name))
      end
  in Binaryset.listItems (#2 (List.foldl collect
       (Binarymap.mkDict String.compare, Binaryset.empty String.compare) (Plan.universe_nodes plan))) end

fun generated_fields {complete, generators} =
  [JSON.json_bool_field "complete" complete, Schema.field "generators" (Schema.array generators)]

fun within dir path = Path.isRelative (Rows.path_from dir path)

(* Whether the text of a project source outside the plan can't change it. Planning
   reads such text only for the extra outputs of a dependency's theories, so this
   holds if none of their scripts can be a file of the project. *)
fun unplanned_edits physical_root packages plan =
  let
    val dependencies =
      List.filter (fn package => Provenance.origin (Project.package_provenance package) <> Provenance.RootOrigin) packages
    fun pinned package =
      case Provenance.retrieval (Project.package_provenance package) of
          Provenance.TrustedPathRetrieval _ => false
        | _ => true
    val folders = List.foldl (fn (package, table) =>
      Binarymap.insert (table, Project.package_name package, OS.FileSys.fullPath (Project.package_root package)))
      (Binarymap.mkDict String.compare) dependencies
    fun own_script node =
      let val {kind, package, source_path, ...} = Plan.source_of node
      in
        kind <> HolbuildSourceIndex.TheoryScript orelse
        (case Binarymap.peek (folders, package) of
             NONE => true
           | SOME folder => within folder (OS.FileSys.fullPath source_path))
      end
  in
    List.all pinned dependencies andalso
    List.all (not o within physical_root o #2) (Binarymap.listItems folders) andalso
    List.all own_script (Plan.universe_nodes plan)
  end handle OS.SysErr _ => false

fun render_tables jobs (outputs : table_outputs) git (encoding as {text = encode, ...} : Records.encoding)
                  tc project theory_key {options, plan, keys, entry_plan, generated} =
  let
    fun reject_changed_input path =
      raise Options.Error ("plan read different versions of " ^ HolbuildHash.quote path)
    val root = Base.project_artifact_root project
    val source_root = #root project
    val paths as {absolute, display, file} = Rows.paths {source_root = source_root, holdir = #holdir tc}
    val load_index =
      SOME (Descriptor.plan_load_index jobs {root = root, holdir = #holdir tc} plan)
      handle HolbuildPlanRecord.Unencodable _ => NONE
    val all = Plan.selected_nodes plan
    fun is_theory node = #kind (Plan.source_of node) = HolbuildSourceIndex.TheoryScript
    val theories = List.filter is_theory all
    val selected = Binaryset.addList (Binaryset.empty String.compare, map Plan.key all)
    val entry_nodes =
      case entry_plan of NONE => []
        | SOME entry => map (fn node => (entry, node))
            (List.filter (fn node => not (Binaryset.member (selected, Plan.key node))) (Plan.selected_nodes entry))
    fun collect (p, node) =
      let
        val source_path = Base.source_file node
        val source_hash = Plan.source_hash p node
      in
        Option.map (fn source =>
          (Plan.key node, source,
           {cache_path = SOME (Plan.dependency_cache_path (Plan.source_of node)),
            source_path = source_path, source_hash = source_hash}))
          (file source_path source_hash)
      end
    val inputs = List.mapPartial collect (map (fn node => (plan, node)) all @ entry_nodes)
    fun generator_runs () = HolbuildComponentProvider.generator_runs (Plan.analysis_state plan)
    val runs_before_render = generator_runs ()
    val _ = if runs_before_render > 0 andalso Plan.source_inventory_changed plan then
              raise Options.Error "plan source inventory changed during generator execution"
            else ()
    val _ = Option.app reject_changed_input (Plan.changed_input plan)
    fun check_source (_, {path, sha256} : Records.file, _) =
      if (HolbuildFileUtil.hash_regular (absolute path) = sha256 handle IO.Io _ => false) then ()
      else reject_changed_input path
    val _ = if runs_before_render > 0 then List.app check_source inputs else ()
    val _ = Deps.configure_analyser_for_holdir (#holdir tc)
    val analyses = Deps.analyse_inputs (map #3 inputs)
    val facts = ListPair.foldlEq (fn ((key, source, _), analysis, table) =>
      Binarymap.insert (table, key, {file = source, dependencies = Rows.dependency_facts analysis}))
        (Binarymap.mkDict String.compare) (inputs, analyses)
    fun node_facts node = Binarymap.peek (facts, Plan.key node)
    (* A generator runs when a source is hashed, so workers get the hashes instead. *)
    val source_hashes = Vector.fromList (map (Plan.source_hash plan) all)
    fun source_hash node = Vector.sub (source_hashes, Plan.plan_node_id plan node)
    val context = {project = project, options = options, tc = tc, plan = plan, theory_key = theory_key, paths = paths,
                   source_hash = source_hash, facts = node_facts}
    val render_source = Rows.source context (fn key => Binarymap.find (keys, key))
    val records = Vector.fromList (Proof.parallel_map jobs (fn () => render_source) all)
    fun record node = Vector.sub (records, Plan.plan_node_id plan node)
    val plan_deps =
      SOME (PlanDeps.table (Rows.dependency_rows context {jobs = jobs, source = record} all))
      handle HolbuildPlanRecord.Unencodable _ => NONE
    val plan_deps_key =
      case plan_deps of
          NONE => (fn _ => NONE)
        | SOME table =>
            let val portability = PlanDeps.portability (PlanDeps.rows table)
            in fn node =>
              Option.map (fn needs_checkout => if needs_checkout then SOME (PlanDeps.key table) else NONE)
                         (Binarymap.peek (portability, Plan.key node))
            end
    val node_policy = Actions.checkpoint_policy_for_node options project
    fun closure_entry node : Rows.entry =
      let val {key, input_key, self_input_key, edges, ...} = record node
      in {key = key, input_key = input_key, self_input_key = self_input_key, edges = edges,
          timeout = if is_theory node then SOME (Cache.timeout_text (Proof.tactic_timeout (node_policy node))) else NONE}
      end
    val closures = Rows.closures (map closure_entry all)
    val render_theory = Rows.theory context
      {git = git, load_index_key = Option.map #key load_index, plan_deps_key = plan_deps_key, keys = keys,
       targets = map Plan.key (Plan.root_nodes plan)}
    fun batch_theory () =
      let val closure = closures ()
      in fn node => render_theory (record node, closure (Plan.key node)) node end
    val ids = map Plan.logical_name theories
    val _ =
      if length ids = length (Base.unique_strings ids) then ()
      else raise Options.Error "plan cannot represent theories with duplicate names"
    val extra_entries = List.mapPartial (node_facts o #2) entry_nodes
    fun package_guards package =
      let
        val dir = HolbuildProject.package_root package
        val manifest = HolbuildProject.package_manifest package
        fun paths gen = HolbuildProject.generator_inputs gen @ HolbuildProject.generator_outputs gen
        fun generator path = (display (absolute (Path.concat (dir, path))), "generator_changed")
        val generators = map generator (List.concat (map paths (HolbuildProject.package_generators package)))
      in
        if Path.isAbsolute manifest then (display manifest, "manifest_changed") :: generators
        else generators
      end
    val physical_root = OS.FileSys.fullPath source_root
    fun resolved_path path =
      SOME (Rows.path_from physical_root (OS.FileSys.fullPath (absolute path)))
      handle error as OS.SysErr (_, SOME err) =>
        if err = Posix.Error.noent orelse err = Posix.Error.notdir then NONE else raise error
    fun guard_target (path, reason, table) =
      case resolved_path path of
          SOME target => Binarymap.insert (table, target, reason)
        | NONE => table
    fun guard_alias ((_, {path, ...} : Records.file, _), table) =
      case resolved_path path of
          SOME target =>
            if target = path then table
            else
              let val reason = "source_alias_changed"
              in Binarymap.insert (Binarymap.insert (table, path, reason), target, reason) end
        | NONE => table
    fun guard_input ({path, ...} : Records.file, table) =
      let
        val reason = "extra_input_changed"
        val table = Binarymap.insert (table, path, reason)
      in
        guard_target (path, reason, table)
      end
    fun guard_package ((path, reason), table) =
      let val table = Binarymap.insert (table, path, reason)
      in guard_target (path, reason, table) handle OS.SysErr _ => table end
    val generators = getOpt (Option.map (fn {generators, ...} : generated => generators) generated, [])
    fun guard_generator ({node, outputs, ...} : HolbuildGeneratedInputs.generator, table) =
      List.foldl guard_package table
        ((display (Base.source_file node), "generator_changed") ::
         map (fn (_, path) => (display path, "generated_input_changed")) outputs)
    fun generator ({node, outputs, waits} : HolbuildGeneratedInputs.generator) =
      Schema.object
        [Schema.field "theory" (encode (Plan.logical_name node)),
         Schema.field "outputs" (Schema.array (map (fn (declaration, path) =>
           Schema.object [Schema.field "declaration" (encode declaration), Schema.field "path" (encode (display path))])
           outputs)),
         Schema.field "waits" (Schema.array (map (encode o Plan.logical_name) waits))]
    val packages = Plan.analysis_packages (Plan.analysis_state plan)
    val guards = List.foldl guard_alias (Binarymap.mkDict String.compare) inputs
    val guards = Vector.foldl (fn (node : Records.source, table) =>
      List.foldl guard_input table (#extra_inputs node)) guards records
    val guards = List.foldl guard_package guards
      ((".holconfig.toml", "config_changed") :: List.concat (map package_guards packages))
    val guards = List.foldl guard_generator guards generators
    fun load_table ({key, modules, owners} : Descriptor.load_index) =
      let fun rows entries = Schema.array (map (fn (name, row) => Schema.array (map encode [name, row])) entries)
      in Schema.object [Schema.field "key" (encode key), Schema.field "modules" (rows modules),
                        Schema.field "owners" (rows owners)] end
    val nodes = map (Records.theory encoding) (Proof.parallel_map jobs batch_theory theories)
    val root_keys = Base.unique_strings (map Plan.key (Plan.root_nodes plan))
    val _ = List.app (ignore o Plan.source_hash plan) all
    val _ = if generator_runs () = runs_before_render then ()
            else raise Options.Error "a generator ran while rendering the machine plan"
    val _ = Option.app reject_changed_input (Plan.changed_input plan)
    val _ = write_table (#load_index outputs, load_index) (fn path => fn index =>
      (File.ensure_parent path; File.write_text_atomic path (Descriptor.load_index_text index)))
    val _ = write_table (#plan_deps outputs, plan_deps) (PlanDeps.write o PlanDeps.File)
  in
    [Schema.field "records" (Schema.array (Vector.foldr (fn (row, acc) => Records.source encoding row :: acc) [] records)),
     Schema.field "nodes" (Schema.array nodes),
     Schema.field "entry_sources" (Schema.array (map (Records.facts encoding) extra_entries)),
     Schema.field "guards" (Schema.array (map (fn (path, reason) => Records.guard encode {path = path, reason = reason})
                                             (Binarymap.listItems guards))),
     Schema.field "load_index"
       (Schema.nullable load_table (if isSome (#load_index outputs) then NONE else load_index)),
     Schema.field "roots" (Schema.array (map encode root_keys)),
     Schema.field "split_libraries" (Schema.array (map encode (split_libraries plan))),
     JSON.json_bool_field "unplanned_edits" (unplanned_edits physical_root packages plan)] @
    table_keys (Option.map #key load_index) (Option.map PlanDeps.key plan_deps) @
    (case generated of
         NONE => []
       | SOME {complete, generators} => generated_fields {complete = complete, generators = map generator generators})
  end

fun render jobs (outputs : table_outputs) request tc theories project exact_key planned =
  let
    val resolution = HolbuildCliProjectContext.resolution_for_toolchain tc
    val {git, rev} = hol_pin resolution project
    val theory_key = HolbuildRemoteBuild.action_toolchain_key tc exact_key
    val analyser_key = HolbuildHolSharedCache.analyser_identity_for_holdir (#holdir tc)
    val env_names = HolbuildManifestUtil.observed_path_env_names ()
    val compatible = ref true
    fun encode value =
      (if !compatible andalso JSON.replace_invalid_utf8 value <> value then compatible := false else ();
       Schema.string value)
    fun strings values = Schema.array (map encode values)
    val (encoding, shared_tables) = Records.compact encode
    val tables =
      case planned of
          NONE =>
            let
              val blank = {key = "", modules = [], owners = []}
              val index_text = Descriptor.load_index_text blank
              val empty_deps = PlanDeps.empty ()
              val _ = Option.app (fn path => (File.ensure_parent path; File.write_text_atomic path index_text)) (#load_index outputs)
              val _ = Option.app (fn path => PlanDeps.write (PlanDeps.File path) empty_deps) (#plan_deps outputs)
            in
              [Schema.field "nodes" "[]", Schema.field "records" "[]", Schema.field "entry_sources" "[]",
               Schema.field "guards" "[]", Schema.field "load_index" "null", Schema.field "roots" "[]",
               Schema.field "split_libraries" "[]", JSON.json_bool_field "unplanned_edits" false] @
              table_keys (SOME (HolbuildHash.string_sha256 index_text)) (SOME (PlanDeps.key empty_deps)) @
              (if HolbuildSourceIndex.takes_generated_inputs () then generated_fields {complete = true, generators = []} else [])
            end
        | SOME planned =>
            render_tables (HolbuildCliProjectContext.effective_jobs project jobs) outputs git encoding tc project theory_key planned
    val complete = getOpt (Option.map #complete (Option.mapPartial #generated planned), true)
    val fields =
      [JSON.json_string_field "minimum_version" HolbuildVersion.version,
        Schema.field "request" (strings request),
        JSON.json_bool_field "pipeline_switch" (LocalBuild.pipeline_switched_on ()),
        JSON.json_object_field "config_environment"
          [Schema.field "names" (strings env_names),
           JSON.json_string_field "key" (config_environment_key env_names)],
        JSON.json_object_field "toolchain"
          [Schema.field "git" (encode (PlanDeps.public_git git)),
           JSON.json_string_field "install_key" (install_key tc),
           JSON.json_string_field "rev" rev,
           JSON.json_string_field "kernel" (TC.kernel_variant_name (#kernel_variant tc)),
           JSON.json_string_field "theory_key" theory_key,
           JSON.json_string_field "exact_key" exact_key,
           JSON.json_string_field "heap_runtime" (Proof.heap_runtime_identity ()),
           JSON.json_string_field "analysis_key" analyser_key,
           JSON.json_string_field "base_state" (TC.file_hash (TC.base_state tc)),
           Schema.field "theories" (strings theories)]] @ tables @ shared_tables ()
  in
    result "plan" (JSON.json_bool_field "slice_compatible" (!compatible andalso complete) :: fields)
  end handle PlanDeps.Invalid detail => raise Options.Error detail

val fallback = Rows.fallback

fun invalid reason = raise Options.Error ("invalid base slice: " ^ reason)

fun lookup table key =
  case Binarymap.peek (table, key) of
      SOME value => value
    | NONE => invalid ("missing record for " ^ HolbuildHash.quote key)

fun index key entries =
  List.foldl (fn (entry, table) =>
    let val id = key entry
    in
      if Option.isSome (Binarymap.peek (table, id)) then invalid ("duplicate record for " ^ HolbuildHash.quote id)
      else Binarymap.insert (table, id, entry)
    end) (Binarymap.mkDict String.compare) entries

fun source_file ({file, ...} : Records.facts) = file

fun modified_paths guards changes =
  let
    val table = index #path (guards : Records.guard list)
    fun path_of change =
      let
        val path =
          case change of Records.Modified {path, ...} => path | Records.Added path => path | Records.Deleted path => path
        val _ = if Path.mkCanonical path = path andalso path <> "." then ()
                else invalid ("noncanonical changed path " ^ HolbuildHash.quote path)
      in
        case Binarymap.peek (table, path) of
            SOME {reason, ...} => fallback reason path
          | NONE =>
              let val name = Path.file path
              in
                if name = ".holconfig.toml" then fallback "config_changed" path
                else if name = "Holmakefile" orelse
                        List.exists (fn manifest => manifest = name) HolbuildManifestUtil.manifest_filenames
                then fallback "manifest_changed" path
                else if Path.isAbsolute path orelse Rows.escapes path then fallback "external_path_changed" path
                else
                  case change of
                      Records.Modified modified => modified
                    | Records.Added _ => fallback "file_added" path
                    | Records.Deleted _ => fallback "file_deleted" path
              end
      end
  in map path_of changes end

fun refresh_sources tc paths records entry_sources =
  let
    val root = OS.FileSys.fullPath (HolbuildProject.source_dir ())
    fun collect (facts : Records.facts, table) =
      let val path = #path (source_file facts)
      in case Binarymap.peek (table, path) of
             NONE => Binarymap.insert (table, path, facts)
           | SOME old =>
               if old = facts then table else invalid ("inconsistent dependency facts for " ^ HolbuildHash.quote path)
      end
    val by_path = List.foldl collect (Binarymap.mkDict String.compare)
      (List.mapPartial #facts (records : Records.source list) @ entry_sources)
    val theories = List.foldl (fn ({kind, facts, ...} : Records.source, set) =>
        case (kind, facts) of
            ("theory", SOME facts) => Binaryset.add (set, #path (source_file facts))
          | _ => set)
      (Binaryset.empty String.compare) records
    (* A path that the caller says is outside the plan is skipped, except in these places. *)
    fun reserved path =
      List.exists (fn part => part = ".holbuild") (String.fields (fn c => c = #"/") path) orelse
      within (OS.FileSys.fullPath (#holdir (tc : TC.t))) (Path.concat (root, path))
    fun request {path, planned} =
      let
        val before_edit = Binarymap.peek (by_path, path)
        val _ = if isSome before_edit orelse not (planned orelse reserved path) then ()
                else fallback "unindexed_file_changed" path
        val source_path = Path.concat (root, path)
        val stat = Posix.FileSys.lstat source_path
          handle error as OS.SysErr (_, SOME err) =>
            if err = Posix.Error.noent orelse err = Posix.Error.notdir then fallback "file_deleted" path
            else raise error
        val _ = if Posix.FileSys.ST.isReg stat andalso HolbuildFileUtil.readable source_path andalso
                   OS.FileSys.fullPath source_path = source_path then ()
                else fallback "file_kind_changed" path
        fun read before_edit =
          let
            val source_text =
              if Binaryset.member (theories, path) then SOME (HolbuildFileUtil.read_regular_text source_path) else NONE
            val source_hash = case source_text of
                SOME text => HolbuildHash.string_sha256 text
              | NONE => HolbuildHash.file_sha256 source_path
          in ({source_path = source_path, source_hash = source_hash, source_text = source_text}, before_edit) end
      in Option.map read before_edit end
    val requested = List.mapPartial request paths
    val fresh = List.filter (fn ({source_hash, ...}, old) => source_hash <> #sha256 (source_file old)) requested
    val _ = if null fresh then () else Deps.configure_analyser_for_holdir (#holdir tc)
    val other = List.mapPartial (fn ({source_path, source_hash, source_text}, _) =>
      if isSome source_text then NONE
      else SOME {cache_path = NONE, source_path = source_path, source_hash = source_hash}) fresh
    fun record (({source_path, source_hash, source_text}, old : Records.facts), (acc, pending)) =
      let
        val (current, pending) = case source_text of
            SOME text => (Deps.analyse_edited_theory {source_path = source_path, source_hash = source_hash,
                                                     source_text = text}, pending)
          | NONE => (hd pending, tl pending)
        val path = #path (source_file old)
        val edited : Edit.edited =
          {sha256 = source_hash, literals = Option.map PlanDeps.literal_ml_dependencies source_text,
           dependencies = Rows.dependency_facts current}
      in (Binarymap.insert (acc, path, edited), pending) end
    val edited = #1 (List.foldl record (Binarymap.mkDict String.compare, Deps.analyse_inputs other) fresh)
    fun relinks (_, {file = {path, ...}, dependencies} : Records.facts) =
      #dependencies (Binarymap.find (edited, path)) <> dependencies
  in (edited, Option.map (#path o source_file o #2) (List.find relinks fresh)) end

fun refresh_facts edited (old as {file = {path, ...}, dependencies} : Records.facts) =
  case Binarymap.peek (edited, path) of
      NONE => old
    | SOME ({sha256, ...} : Edit.edited) => {file = {path = path, sha256 = sha256}, dependencies = dependencies}

fun refresh_records hashes boundary records =
  let
    val base = index #key (records : Records.source list)
    fun refresh (old : Records.source, (done, updated)) =
      let
        val {key, facts, edges, ...} = old
        fun parent id =
          case Binarymap.peek (base, id) of
              NONE => #input_key (lookup boundary id : Records.ancestor)
            | SOME _ => #input_key (lookup done id : Records.source)
        fun changed id =
          case Binarymap.peek (base, id) of
              NONE => false
            | SOME old => parent id <> #input_key old
        val deps_changed = List.exists changed edges
        val fresh = Option.map (refresh_facts hashes) facts
        val row = if deps_changed orelse facts <> fresh then Rows.rekey_source parent fresh old else old
      in (Binarymap.insert (done, key, row), (row, deps_changed) :: updated) end
    val (done, rows) = List.foldl refresh (Binarymap.mkDict String.compare, []) records
  in (done, rev rows) end

fun dependency_chunks (boundary : (string, Records.ancestor) Binarymap.dict)
                      (updated : (string, Records.source) Binarymap.dict) =
  let
    val entries = Vector.fromList
      (map (fn (key, {input_key, edges, ...}) => (key, input_key, edges))
        (Binarymap.listItems boundary) @
       map (fn (key, {input_key, edges, ...}) => (key, input_key, SOME edges))
        (Binarymap.listItems updated))
    val ids = Vector.foldli (fn (id, (key, _, _), table) => Binarymap.insert (table, key, id))
      (Binarymap.mkDict String.compare) entries
    val adjacency = Array.array (Vector.length entries, NONE)
    val lines = Vector.map (fn (key, input_key, _) => Proof.project_input_line key input_key ^ "\n") entries
    fun successors id =
      case Array.sub (adjacency, id) of
          SOME edges => edges
        | NONE =>
            let
              val (key, _, ordered) = Vector.sub (entries, id)
              val edges =
                case ordered of
                    SOME keys => map (lookup ids) keys
                  | NONE => invalid ("missing ordered edges for " ^ HolbuildHash.quote key)
            in Array.update (adjacency, id, SOME edges); edges end
    val chunks = Rows.closure_chunks (Vector.length entries) (Plan.closure_fold (Vector.length entries) successors)
      (fn ids => String.concat (map (fn id => Vector.sub (lines, id)) ids))
  in chunks o successors o lookup ids end

fun refresh_nodes jobs theory_key boundary base_libraries updated rows nodes =
  let
    val theories = index #key (nodes : Records.theory list)
    val libraries = index #1 base_libraries
    fun library key =
      (key, case Binarymap.peek (updated, key) of
                SOME row => #self_input_key row
              | NONE => #2 (lookup libraries key))
    val digest = Proof.dependency_input_digest_for_chunks theory_key
    fun refresh rows =
      let
        val chunks = ref NONE
        fun deps_key_for key preloads =
          case !chunks of
              SOME collect => digest (collect key) preloads
            | NONE =>
                let val collect = dependency_chunks boundary updated
                in chunks := SOME collect; digest (collect key) preloads end
        fun update (source as {key, kind, ...} : Records.source, deps_changed) =
          if kind <> "theory" then NONE
          else
            let
              val old as {deps_key, preloads, libraries, edges, ...} = lookup theories key
              val deps_key = if deps_changed then deps_key_for key preloads else deps_key
            in
              SOME (Rows.rekey_theory {source = source, deps_key = deps_key, dependency_timeouts = NONE,
                                       libraries = map library libraries, edges = edges} old)
            end
      in List.mapPartial update rows end

    fun parallel_refresh () =
      let
        val middle = length rows div 2
        val first = ref []
        val rest = ref []
        val () = Proof.parallel_all 2 (fn (batch, output) => output := refresh batch)
          [(List.take (rows, middle), first), (List.drop (rows, middle), rest)]
      in !first @ !rest end
    val dirty = List.foldl (fn ((row : Records.source, changed), n) =>
      if changed andalso #kind row = "theory" then n + 1 else n) 0 rows
  in if jobs > 1 andalso dirty >= 128 then parallel_refresh () else refresh rows end

(* What a content edit changes, as the rows of a delta. *)
fun refresh jobs theory_key ({records, nodes, boundary, libraries, ...} : Records.slice) edited =
  let
    val boundary = index #key boundary
    val (updated, rows) = Base.detail_time_phase "plan.slice.action-keys" (fn () =>
      refresh_records edited boundary records)
    val previous = index #key records
    fun update ({key, kind, input_key, self_input_key, facts, ...} : Records.source, _) =
      let
        val old = lookup previous key
        val {source_hash, literals} =
          case (facts <> #facts old, facts) of
              (true, SOME {file = {path, ...}, ...}) =>
                let val {sha256, literals, ...} : Edit.edited = lookup edited path
                in {source_hash = if kind = "theory" then NONE else SOME sha256, literals = literals} end
            | _ => {source_hash = NONE, literals = NONE}
      in
        if facts = #facts old andalso input_key = #input_key old andalso self_input_key = #self_input_key old then NONE
        else SOME (PlanDeps.Keys {key = key, input_key = input_key, self_input_key = self_input_key,
                                  source_hash = source_hash, literal_ml_dependencies = literals})
      end
  in
    {records = map #1 rows,
     nodes = Base.detail_time_phase "plan.slice.nodes" (fn () =>
       refresh_nodes jobs theory_key boundary libraries updated rows nodes),
     updates = List.mapPartial update rows}
  end

fun incremental {holdir, flags, request, jobs, slice = path, tables, delta, explicit_targets, options} =
  let
    val slice = Base.detail_time_phase "plan.slice.read" (fn () => Records.read_slice path)
    val {minimum_version, toolchain = base_tc, changes, guards, entry_sources, records, load_index_key, plan_deps_key, ...} =
      slice
    val _ = if minimum_version = HolbuildVersion.version then () else fallback "planner_changed" ""
    val _ = if #slice_compatible slice then () else fallback "non_utf8_plan" ""
    val _ = if #request slice = request then () else fallback "request_changed" ""
    val _ = if #pipeline_switch slice = LocalBuild.pipeline_switched_on () then () else fallback "pipeline_changed" ""
    val {names, key} = #config_environment slice
    val _ = if key = config_environment_key names then () else fallback "config_changed" ""
    val paths = modified_paths guards changes
    val kernel_variant = HolbuildCliProjectContext.command_kernel flags
    val chosen = Base.detail_time_phase "plan.slice.acquire" (fn () =>
      acquire NONE holdir {git = #git base_tc, rev = #rev base_tc, kernel_variant = kernel_variant})
    val tc : TC.t = {holdir = chosen, kernel_variant = kernel_variant, maxheap = NONE}
    val exact = Base.detail_time_phase "plan.slice.exact-key" (fn () => Base.exact_toolchain_key tc)
    val theory_key = HolbuildRemoteBuild.action_toolchain_key tc exact
    val _ =
      if getOpt (#install_key base_tc, install_key tc) = install_key tc andalso
         exact = #exact_key base_tc andalso theory_key = #theory_key base_tc andalso
         Proof.heap_runtime_identity () = #runtime base_tc andalso
         HolbuildHolSharedCache.analyser_identity_for_holdir chosen = #analysis_key base_tc then ()
      else fallback "toolchain_changed" ""
    (* The base plan was made before the list of these modules. *)
    val preloaded = Proof.preloads_module (List.concat (map #preloads (#nodes slice)))
    val _ = if List.exists preloaded (HolbuildBuildExecWorkerRun.known_base_loaded_modules tc)
            then fallback "toolchain_changed" "" else ()
    val jobs = getOpt (jobs, HolbuildCliProjectContext.default_jobs ())
    val _ = Deps.set_analyser_jobs jobs
    val (edited, relinked) = Base.detail_time_phase "plan.slice.analysis" (fn () =>
      refresh_sources tc paths records entry_sources)
    val has_generators =
      HolbuildSourceIndex.takes_generated_inputs () andalso
      (case #has_generators slice of SOME value => value | NONE => invalid "missing generators")
    (* An edited dependency can change which generators the others wait for. *)
    val tables = if has_generators then NONE else tables
    val {records, nodes, updates} =
      case (relinked, tables) of
          (NONE, _) => refresh jobs theory_key slice edited
        | (SOME path, NONE) => fallback "dependency_facts_changed" path
        | (SOME path, SOME tables) => Base.detail_time_phase "plan.slice.edit" (fn () =>
            Edit.plan {tc = tc, theory_key = theory_key, jobs = jobs, slice = slice, tables = tables,
                       options = options tc, explicit_targets = explicit_targets, path = path} edited)
    fun write_delta {base, output} =
      let val key = case plan_deps_key of SOME value => value | NONE => invalid "missing plan_deps_key"
      in PlanDeps.write_delta {key = key, base = base, output = output} updates end
    fun encode value =
      if JSON.replace_invalid_utf8 value = value then Schema.string value else fallback "non_utf8_plan" ""
    val output = Base.detail_time_phase "plan.slice.render" (fn () =>
      let val encoding = Records.inline encode
      in result "delta"
        ([Schema.field "records" (Schema.array (map (Records.source encoding) records)),
          Schema.field "nodes" (Schema.array (map (Records.theory encoding) nodes)),
          Schema.field "entry_sources" (Schema.array (map (Records.facts encoding o refresh_facts edited) entry_sources))] @
         table_keys load_index_key plan_deps_key)
      end)
  in Option.app write_delta delta; output end
  handle Rows.Fallback (reason, path) =>
    result "fallback"
      [JSON.json_string_field "reason" reason, Schema.field "path" (Schema.nullable Schema.string
         (if path = "" then NONE else SOME path))]
       | Edit.NeedSources paths => result "need_sources" [Schema.field "paths" (Schema.array (map Schema.string paths))]
       | Descriptor.Invalid detail => invalid detail
       | Records.Invalid detail => invalid detail
       | PlanDeps.Invalid detail => raise Options.Error detail

end
end

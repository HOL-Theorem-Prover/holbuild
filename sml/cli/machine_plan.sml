structure HolbuildCliMachinePlan : sig
  val build_flags : string list -> string list * string list
  val toolchain : (unit -> unit) option -> string option -> int option -> string list -> HolbuildToolchain.t
  type table_outputs = {load_index : string option, plan_deps : string option}
  type delta_output = {base : string option, output : string} option
  val incremental : string option -> string list -> string list -> int option -> string -> delta_output -> string
  (* What planning reads of the selected theories' extra outputs.  An
     incomplete plan covers only theories that can write a missing extra input. *)
  type generated = {complete : bool, generators : HolbuildBuildPlan.generator list}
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
  structure File = HolbuildFileUtil
  structure Deps = HolbuildDependencies
  structure Path = OS.Path

  fun dependency_facts ({deps = {loads, uses, extra_deps, extra_outputs, holdep_mentions}, headers} : Deps.analysis) =
    [loads, uses, extra_deps, extra_outputs, holdep_mentions, headers]

  val switches = Options.theory_run_flags

  fun escapes path = List.exists (fn arc => arc = "..") (#arcs (OS.Path.fromString path))

  fun relative path =
    let val normalized = OS.Path.mkCanonical path
    in
      if OS.Path.isAbsolute normalized orelse normalized = "." orelse
         escapes normalized then
        raise Options.Error ("plan cannot represent path " ^ HolbuildHash.quote path)
      else normalized
    end

  fun hol_pin resolution project =
    case HolbuildProject.resolved_hol_dependency_with resolution project of
        SOME (HolbuildProject.Dependency {source = HolbuildProject.GitSource source, ...}) => source
      | _ => raise Options.Error "machine commands require a git dependencies.hol"

in

type table_outputs = {load_index : string option, plan_deps : string option}
type delta_output = {base : string option, output : string} option
type generated = {complete : bool, generators : HolbuildBuildPlan.generator list}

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

(* RENDER applied to the IDs of each closure, a chunk at a time.  Split on IDs
   so overlapping traversals can reuse the same chunks even when their earlier
   dependencies differ. *)
fun closure_chunks size fold_with render =
  let
    val rendered = Array.array (size, NONE)
    fun chunk end_id ids =
      let
        fun fresh () =
          let val value = render (rev ids)
          in Array.update (rendered, end_id, SOME (ids, value)); value end
      in
        case Array.sub (rendered, end_id) of
            SOME (prior_ids, value) => if ids = prior_ids then value else fresh ()
          | NONE => fresh ()
      end
    val pending = ref []
    val count = ref 0
    val chunks = ref []
    fun flush id =
      (chunks := chunk id (!pending) :: !chunks; pending := []; count := 0)
    fun collect (id, ()) =
      (pending := id :: !pending;
       if id mod 64 = 0 orelse !count = 127 then flush id
       else count := !count + 1)
    val fold = fold_with collect
  in
    fn start =>
      let
        val () = fold start ()
        val () = case !pending of [] => () | id :: _ => flush id
      in rev (!chunks) before chunks := [] end
  end

fun generated_fields {complete, generators} =
  [JSON.json_bool_field "complete" complete, Schema.field "generators" (Schema.array generators)]

fun render_tables jobs (outputs : table_outputs) git (encoding as {text = encode, ...} : Records.encoding)
                  tc project theory_key {options, plan, keys, entry_plan, generated} =
  let
    fun reject_changed_input path =
      raise Options.Error ("plan read different versions of " ^ HolbuildHash.quote path)
    val root = Base.project_artifact_root project
    val source_root = #root project
    val hol_prefix = Path.mkCanonical (#holdir tc) ^ "/"
    val config = Actions.build_config_lines_for_node options project
    val load_index =
      SOME (Descriptor.plan_load_index jobs {root = root, holdir = #holdir tc} plan)
      handle HolbuildPlanRecord.Unencodable _ => NONE
    val pipeline = LocalBuild.pipeline_enabled options andalso LocalBuild.has_context_tactics tc
    val all = Plan.selected_nodes plan
    val targets = Binaryset.addList (Binaryset.empty String.compare, map Plan.key (Plan.root_nodes plan))
    fun is_theory node = #kind (Plan.source_of node) = HolbuildSourceIndex.TheoryScript
    val theories = List.filter is_theory all
    val ordinals = Array.array (length all, NONE)
    val _ = Vector.appi (fn (i, node) => Array.update (ordinals, Plan.plan_node_id plan node, SOME i))
              (Vector.fromList theories)
    val library_edges = Array.array (length all, [])
    fun direct node =
      let
        fun through dep =
          let val i = Plan.plan_node_id plan dep
          in case Array.sub (ordinals, i) of
                 SOME n => [n]
               | NONE => Array.sub (library_edges, i)
          end
        val edges = List.concat (map through (Plan.direct_project_deps plan node))
      in Binaryset.listItems (Binaryset.addList (Binaryset.empty Int.compare, edges)) end
    val _ = List.app (fn node => if is_theory node then () else
              Array.update (library_edges, Plan.plan_node_id plan node, direct node)) all
    fun absolute path = Path.mkCanonical (Path.mkAbsolute {path = path, relativeTo = source_root})
    fun path_from root path =
      let val rel = Path.mkRelative {path = path, relativeTo = root}
      in if escapes rel then path else rel end
    val display_path = path_from source_root
    fun file path sha256 =
      let val abs = absolute path
      in if String.isPrefix hol_prefix abs then NONE else SOME {path = display_path abs, sha256 = sha256}
      end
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
      Binarymap.insert (table, key, {file = source, dependencies = dependency_facts analysis}))
        (Binarymap.mkDict String.compare) (inputs, analyses)
    fun node_facts node = Binarymap.peek (facts, Plan.key node)
    fun kind node =
      case #kind (Plan.source_of node) of
          HolbuildSourceIndex.TheoryScript => "theory"
        | HolbuildSourceIndex.Sml => "sml"
        | HolbuildSourceIndex.Sig => "sig"
    (* A generator runs when a source is hashed, so workers get the hashes instead. *)
    val source_hashes = Vector.fromList (map (Plan.source_hash plan) all)
    fun source_hash node = Vector.sub (source_hashes, Plan.plan_node_id plan node)
    fun record node : Records.source =
      let
        val {inputs, ...} = Actions.planned_theory_inputs plan node
        val template = Plan.action_template plan config theory_key node
        val input_lines = Plan.action_extra_input_lines plan node
        val {input_key, self_input_key} = Plan.action_keys_from_template template
          {inputs = input_lines, source_hash = source_hash node, input_key_of = fn key => Binarymap.find (keys, key)}
      in
        {key = Plan.key node, kind = kind node, facts = node_facts node,
         extra_inputs = List.mapPartial (fn {from, ...} => file from (Plan.snapshot_input_hash plan from)) inputs,
         edges = map Plan.key (Plan.direct_project_deps plan node),
         template = template, input_lines = input_lines, input_key = input_key, self_input_key = self_input_key}
      end
    val records = Vector.fromList (Proof.parallel_map jobs (fn () => record) all)
    val node_policy = Actions.checkpoint_policy_for_node options project
    val plan_deps =
      SOME (PlanDeps.from_plan {jobs = jobs, root = root, holdir = #holdir tc, plan = plan, source_hash = source_hash,
        source = fn node => Vector.sub (records, Plan.plan_node_id plan node),
        timeout = Cache.timeout_text o Proof.tactic_timeout o node_policy,
        trace = Proof.trknl_enabled o node_policy})
      handle HolbuildPlanRecord.Unencodable _ => NONE
    val descriptor =
      case (load_index, plan_deps) of
          (SOME {key, ...}, SOME (_, checkout)) =>
            if PlanDeps.portable_git git then
              let val describe = Descriptor.from_plan
                    {project = project, plan = plan, tc = tc, toolchain_key = theory_key, load_index_key = key, keys = keys,
                     source_hash = source_hash}
              in fn (node, deps_key, preloads, timeouts, policy) =>
                case checkout node of
                    NONE => NONE
                  | SOME plan_deps_key =>
                      describe {node = node, deps_key = deps_key, preloads = preloads,
                                dependency_timeouts = timeouts, plan_deps_key = plan_deps_key, policy = policy}
              end
            else (fn _ => NONE)
        | _ => (fn _ => NONE)
    fun dependency node =
      (Proof.dependency_input_line keys node ^ "\n",
       if is_theory node then SOME (Descriptor.dependency_timeout_line (node_policy node) node) else NONE)
    val dependencies = Vector.fromList (map dependency all)
    fun dependency_chunk ids =
      let val entries = map (fn id => Vector.sub (dependencies, id)) ids
      in
        {lines = String.concat (map #1 entries),
         timeouts = String.concat (List.mapPartial #2 entries),
         libraries = List.mapPartial (fn id =>
           if isSome (#2 (Vector.sub (dependencies, id))) then NONE else SOME (Vector.sub (records, id))) ids}
      end
    fun theory dependency_chunks node : Records.theory =
      let
        val policy = node_policy node
        val chunks = dependency_chunks node
        val libraries = List.concat (map #libraries chunks)
        val preloads = Proof.preload_order_lines plan node
        val deps_key = Proof.dependency_input_digest_for_chunks theory_key (map #lines chunks) preloads
        val self = #self_input_key (Vector.sub (records, Plan.plan_node_id plan node))
      in
        {key = Plan.key node, id = Plan.logical_name node,
         stem = relative (Base.root_relative root (Base.load_stem node)),
         input_key = Plan.input_key_for keys node,
         self_key = Records.self_key self (map (Records.library_line o #self_input_key) libraries),
         deps_key = deps_key,
         descriptor = descriptor (node, deps_key, preloads, Descriptor.dependency_timeout_key (map #timeouts chunks), policy),
         preloads = preloads, libraries = map #key libraries,
         run_contract = Descriptor.run_contract policy, target = Binaryset.member (targets, Plan.key node),
         edges = direct node,
         pipeline = pipeline andalso not (isSome (Base.cache_only_restriction node)) andalso
           LocalBuild.pipelinable_machine_theory policy plan node,
         proof_timeout = Proof.tactic_timeout policy, require_trace = Proof.trknl_enabled policy,
         extra_outputs = map relative (Base.source_extra_output_declarations plan node)}
      end
    fun batch_theory () =
      theory (closure_chunks (length all) (Plan.project_dependency_fold plan) dependency_chunk)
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
        fun generator path = (display_path (absolute (Path.concat (dir, path))), "generator_changed")
        val generators = map generator (List.concat (map paths (HolbuildProject.package_generators package)))
      in
        if Path.isAbsolute manifest then (display_path manifest, "manifest_changed") :: generators
        else generators
      end
    val physical_root = OS.FileSys.fullPath source_root
    fun resolved_path path =
      SOME (path_from physical_root (OS.FileSys.fullPath (absolute path)))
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
    val generators = getOpt (Option.map (#generators : generated -> Plan.generator list) generated, [])
    fun guard_generator ({node, outputs, ...} : Plan.generator, table) =
      List.foldl guard_package table
        ((display_path (Base.source_file node), "generator_changed") ::
         map (fn (_, path) => (display_path path, "generated_input_changed")) outputs)
    fun generator ({node, outputs, waits, ...} : Plan.generator) =
      Schema.object
        [Schema.field "theory" (encode (Plan.logical_name node)),
         Schema.field "outputs" (Schema.array (map (fn (declaration, path) =>
           Schema.object [Schema.field "declaration" (encode declaration), Schema.field "path" (encode (display_path path))])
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
    val _ = List.app (ignore o Plan.source_hash plan) all
    val _ = if generator_runs () = runs_before_render then ()
            else raise Options.Error "a generator ran while rendering the machine plan"
    val _ = Option.app reject_changed_input (Plan.changed_input plan)
    val _ = write_table (#load_index outputs, load_index) (fn path => fn index =>
      (File.ensure_parent path; File.write_text_atomic path (Descriptor.load_index_text index)))
    val deps_table = Option.map #1 plan_deps
    val _ = write_table (#plan_deps outputs, deps_table) (PlanDeps.write o PlanDeps.File)
  in
    [Schema.field "records" (Schema.array (Vector.foldr (fn (row, acc) => Records.source encoding row :: acc) [] records)),
     Schema.field "nodes" (Schema.array nodes),
     Schema.field "entry_sources" (Schema.array (map (Records.facts encoding) extra_entries)),
     Schema.field "guards" (Schema.array (map (fn (path, reason) => Records.guard encode {path = path, reason = reason})
                                             (Binarymap.listItems guards))),
     Schema.field "load_index"
       (Schema.nullable load_table (if isSome (#load_index outputs) then NONE else load_index))] @
    table_keys (Option.map #key load_index) (Option.map PlanDeps.key deps_table) @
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
               Schema.field "guards" "[]", Schema.field "load_index" "null"] @
              table_keys (SOME (HolbuildHash.string_sha256 index_text)) (SOME (PlanDeps.key empty_deps)) @
              (if !HolbuildSourceIndex.generated_inputs then generated_fields {complete = true, generators = []} else [])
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

exception Fallback of string * string

fun fallback reason path = raise Fallback (reason, path)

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
        val path = case change of Records.Modified path => path | Records.Added path => path | Records.Deleted path => path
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
                else if Path.isAbsolute path orelse escapes path then fallback "external_path_changed" path
                else
                  case change of
                      Records.Modified _ => path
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
    fun request path =
      let
        val before_edit =
          case Binarymap.peek (by_path, path) of
              SOME value => value
            | NONE => fallback "unindexed_file_changed" path
        val source_path = Path.concat (root, path)
        val stat = Posix.FileSys.lstat source_path
          handle error as OS.SysErr (_, SOME err) =>
            if err = Posix.Error.noent orelse err = Posix.Error.notdir then fallback "file_deleted" path
            else raise error
        val _ = if Posix.FileSys.ST.isReg stat andalso OS.FileSys.fullPath source_path = source_path then ()
                else fallback "file_kind_changed" path
        val source_text =
          if Binaryset.member (theories, path) then SOME (HolbuildFileUtil.read_regular_text source_path) else NONE
        val source_hash = case source_text of
            SOME text => HolbuildHash.string_sha256 text
          | NONE => HolbuildHash.file_sha256 source_path
      in ({source_path = source_path, source_hash = source_hash, source_text = source_text}, before_edit) end
    val requested = map request paths
    val fresh = List.filter (fn ({source_hash, ...}, old) => source_hash <> #sha256 (source_file old)) requested
    val _ = if null fresh then () else Deps.configure_analyser_for_holdir (#holdir (tc : TC.t))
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
        val after_edit = dependency_facts current
        val _ = if #dependencies old = after_edit then () else fallback "dependency_facts_changed" path
        val literals = Option.map PlanDeps.literal_ml_dependencies source_text
      in (Binarymap.insert (acc, path, (source_hash, literals)), pending) end
  in
    #1 (List.foldl record (Binarymap.mkDict String.compare, Deps.analyse_inputs other) fresh)
  end

fun refresh_facts hashes (old as {file = {path, ...}, dependencies} : Records.facts) =
  case Binarymap.peek (hashes, path) of
      NONE => old
    | SOME (sha256, _) => {file = {path = path, sha256 = sha256}, dependencies = dependencies}

fun refresh_records hashes boundary records =
  let
    val base = index #key (records : Records.source list)
    fun refresh (old : Records.source, (done, updated)) =
      let
        val {key, kind, facts, extra_inputs, edges, template, input_lines, input_key, self_input_key} = old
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
        val {input_key, self_input_key} =
          if deps_changed orelse facts <> fresh then
            let
              val source_hash =
                case fresh of SOME f => #sha256 (source_file f)
                            | NONE => fallback "toolchain_source_affected" ""
            in Plan.action_keys_from_template template
                 {inputs = input_lines, source_hash = source_hash, input_key_of = parent} end
          else {input_key = input_key, self_input_key = self_input_key}
        val row : Records.source =
          {key = key, kind = kind, facts = fresh, extra_inputs = extra_inputs, edges = edges,
           template = template, input_lines = input_lines, input_key = input_key, self_input_key = self_input_key}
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
    val chunks = closure_chunks (Vector.length entries) (Plan.closure_fold (Vector.length entries) successors)
      (fn ids => String.concat (map (fn id => Vector.sub (lines, id)) ids))
  in chunks o successors o lookup ids end

fun refresh_nodes jobs theory_key boundary base_libraries updated rows nodes =
  let
    val theories = index #key (nodes : Records.theory list)
    val libraries = index #1 base_libraries
    fun library key =
      Records.library_line
        (case Binarymap.peek (updated, key) of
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
        fun update (({key, input_key, self_input_key, kind, facts, ...} : Records.source),
                    deps_changed) =
          if kind <> "theory" then NONE
          else
            let
              val {id, stem, deps_key, descriptor, preloads, libraries, run_contract, target, edges, pipeline,
                   proof_timeout, extra_outputs, require_trace, ...} = lookup theories key
              val deps_key =
                if deps_changed then
                  deps_key_for key preloads
                else deps_key
              val descriptor =
                case (descriptor, facts) of
                    (SOME text, SOME source) =>
                      SOME (Descriptor.rekey {input_key = input_key, deps_key = deps_key,
                                              source_sha256 = #sha256 (source_file source)} text)
                  | _ => descriptor
            in
              SOME ({key = key, id = id, stem = stem, input_key = input_key,
                self_key = Records.self_key self_input_key (map library libraries),
                deps_key = deps_key, descriptor = descriptor, preloads = preloads, libraries = libraries,
                run_contract = run_contract, target = target, edges = edges, pipeline = pipeline,
                proof_timeout = proof_timeout, extra_outputs = extra_outputs, require_trace = require_trace} : Records.theory)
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

fun incremental holdir flags request jobs path delta_output =
  let
    val slice = Base.detail_time_phase "plan.slice.read" (fn () => Records.read_slice path)
    val {minimum_version, toolchain = base_tc, changes, guards, entry_sources, records, nodes,
         boundary, libraries, load_index_key, plan_deps_key, ...} = slice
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
    val jobs = getOpt (jobs, HolbuildCliProjectContext.default_jobs ())
    val _ = Deps.set_analyser_jobs jobs
    val hashes = Base.detail_time_phase "plan.slice.analysis" (fn () =>
      refresh_sources tc paths records entry_sources)
    val boundary = index #key boundary
    val (updated, rows) = Base.detail_time_phase "plan.slice.action-keys" (fn () =>
      refresh_records hashes boundary records)
    fun write_delta {base, output} =
      let
        val key = case plan_deps_key of SOME value => value | NONE => invalid "missing plan_deps_key"
        val previous = index #key records
        fun changed ((current : Records.source, _), acc) =
          let
            val {key, kind, input_key, self_input_key, facts, ...} = current
            val old = lookup previous key
            val edited = facts <> #facts old
          in
            if edited orelse input_key <> #input_key old orelse self_input_key <> #self_input_key old then
              let
                val (source_hash, literals) =
                  if edited then
                    case facts of
                        SOME {file = {path, ...}, ...} =>
                          let val (digest, names) = lookup hashes path
                          in (if kind = "theory" then NONE else SOME digest, names) end
                      | NONE => (NONE, NONE)
                  else (NONE, NONE)
              in {key = key, input_key = input_key, self_input_key = self_input_key,
                  source_hash = source_hash, literal_ml_dependencies = literals} :: acc end
            else acc
          end
      in PlanDeps.write_delta {key = key, base = base, output = output} (List.foldl changed [] rows) end
    val refreshed = Base.detail_time_phase "plan.slice.nodes" (fn () =>
      refresh_nodes jobs theory_key boundary libraries updated rows nodes)
    val _ = Option.app write_delta delta_output
  in
    Base.detail_time_phase "plan.slice.render" (fn () =>
      let val encoding = Records.inline ()
      in result "delta"
        ([Schema.field "records" (Schema.array (map (Records.source encoding o #1) rows)),
         Schema.field "nodes" (Schema.array (map (Records.theory encoding) refreshed)),
         Schema.field "entry_sources" (Schema.array (map (Records.facts encoding o refresh_facts hashes) entry_sources))] @
         table_keys load_index_key plan_deps_key)
      end)
  end
  handle Fallback (reason, path) =>
    result "fallback"
      [JSON.json_string_field "reason" reason, Schema.field "path" (Schema.nullable Schema.string
         (if path = "" then NONE else SOME path))]
       | Descriptor.Invalid detail => invalid detail
       | Records.Invalid detail => invalid detail
       | PlanDeps.Invalid detail => raise Options.Error detail

end
end

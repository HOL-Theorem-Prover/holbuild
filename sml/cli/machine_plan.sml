structure HolbuildCliMachinePlan : sig
  val build_flags : string list -> string list * string list
  val toolchain : (unit -> unit) -> string option -> int option -> int option -> string list -> HolbuildToolchain.t
  val render : HolbuildToolchain.t -> HolbuildProject.t -> HolbuildBuildExecProofSetup.build_options ->
               HolbuildBuildPlan.t -> string -> (string, string) Binarymap.dict -> string
end =
struct
local
  structure Options = HolbuildCliOptions
  structure Plan = HolbuildBuildPlan
  structure Base = HolbuildBuildExecBase
  structure Proof = HolbuildBuildExecProofSetup
  structure Actions = HolbuildBuildExecTheoryActions
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure Schema = HolbuildMachineOutput
  structure JSON = HolbuildStatus
  structure Cache = HolbuildBuildExecTheoryCache
  structure TC = HolbuildToolchain

  val switches = ["--trknl", "--skip-proof-steps", "--check-only",
                  "--skip-checkpoints", "--no-checkpoint-saves", "--probes-may-follow"]

  fun escapes path = List.exists (fn arc => arc = "..") (#arcs (OS.Path.fromString path))

  fun relative path =
    let val normalized = OS.Path.mkCanonical path
    in
      if OS.Path.isAbsolute normalized orelse normalized = "." orelse
         escapes normalized then
        raise Options.Error ("plan cannot represent path " ^ HolbuildHash.quote path)
      else normalized
    end

  fun file root path hash =
    let
      val absolute = OS.Path.mkAbsolute {path = path, relativeTo = root}
      val rel = OS.Path.mkRelative {path = absolute, relativeTo = root}
    in
      Schema.object [JSON.json_string_field "path" (if escapes rel then absolute else rel),
                     JSON.json_string_field "sha256" hash]
    end

  fun hol_pin resolution project =
    case HolbuildProject.resolved_hol_dependency_with resolution project of
        SOME (HolbuildProject.Dependency {source = HolbuildProject.GitSource source, ...}) => source
      | _ => raise Options.Error "machine commands require a git dependencies.hol"

  fun run_contract (Proof.CheckpointPolicy
        {checkpoint, theorem_checkpoints, checkpoint_saves, checkpoint_target, checkpoint_seconds,
         proof_steps, tactic_timeout, heavy_tactic_timeout, trace_steps, repl_on_failure, trknl,
         promote_preload, check_only, probe_points}) =
    let
      val bool = Proof.bool_text
    in
      HolbuildHash.string_sha256 (HolbuildKVCodec.render
        ["holbuild-run-contract-v1", bool checkpoint, bool theorem_checkpoints,
         bool checkpoint_saves, bool (checkpoint andalso checkpoint_saves andalso checkpoint_target), Real.toString checkpoint_seconds,
         bool proof_steps, Cache.timeout_text tactic_timeout, Cache.timeout_text heavy_tactic_timeout,
         bool trace_steps, bool repl_on_failure, bool trknl, bool promote_preload,
         bool check_only, bool probe_points])
    end
in

fun build_flags args =
  let
    fun parse kept (name, value, _) =
      case (name, value) of
          ("--tactic-timeout", _) => Options.read_operand "--tactic-timeout requires SECONDS or none"
            (fn time => (if time = "none" then "0" else time) :: name :: kept)
        | (_, NONE) => if List.exists (fn flag => flag = name) switches
                       then Options.Consume (name :: kept) else Options.Keep kept
        | _ => Options.Keep kept
    val (flags, rest) = Options.split_options parse [] args
  in (rev flags, rest) end

fun toolchain check holdir maxheap jobs flags =
  case holdir of
      NONE => HolbuildCliProjectContext.toolchain_for_command NONE maxheap jobs flags
    | SOME path =>
        let
          val holdir = OS.FileSys.fullPath path
            handle OS.SysErr _ => raise Options.Error ("cannot open --holdir " ^ HolbuildHash.quote path)
          val kernel_variant = if List.exists (fn flag => flag = "--trknl") flags
                               then HolbuildHolToolchainConfig.TracingKernel
                               else HolbuildHolToolchainConfig.StandardKernel
          val {rev, ...} = hol_pin {kernel_variant = kernel_variant} (HolbuildCliProjectContext.load ())
        in
          if HolbuildHolSharedCache.lease_explicit_holdir check holdir {rev = rev, kernel_variant = kernel_variant}
          then {holdir = holdir, maxheap = maxheap, kernel_variant = kernel_variant}
          else raise Options.Error "--holdir must match the project's HOL revision and requested kernel"
        end

fun render tc project options plan exact_key keys =
  let
    val root = Base.project_artifact_root project
    val source_root = #root project
    val resolution = HolbuildCliProjectContext.resolution_for_toolchain tc
    val {git, rev} = hol_pin resolution project
    val theory_key = HolbuildRemoteBuild.action_toolchain_key tc exact_key
    val config = Actions.build_config_lines_for_node options project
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
    val library_ids = Array.array (length all, Binaryset.empty Int.compare)
    val all_nodes = Vector.fromList all
    val library_nodes = Array.array (length all, NONE)
    fun direct_libraries node =
      List.foldl (fn (dep, acc) =>
        if is_theory dep then acc
        else
          let val id = Plan.plan_node_id plan dep
          in Binaryset.add (Binaryset.union (acc, Array.sub (library_ids, id)), id) end)
        (Binaryset.empty Int.compare) (Plan.direct_project_deps plan node)
    val _ = Vector.app (fn node =>
      let val id = Plan.plan_node_id plan node
      in
        Array.update (library_ids, id, direct_libraries node);
        if is_theory node then () else Array.update (library_nodes, id,
          SOME (node, "lib " ^ Plan.self_input_key plan config theory_key node))
      end) all_nodes
    fun source dep = file source_root (Base.source_file dep) (Plan.source_hash plan dep)
    fun json_real value = String.map (fn #"~" => #"-" | c => c) (Real.toString value)
    fun node_json node =
      let
        val policy = Actions.checkpoint_policy_for_node options project node
        val libraries =
          List.mapPartial (fn id => Array.sub (library_nodes, id))
            (Binaryset.listItems (Array.sub (library_ids, Plan.plan_node_id plan node)))
        val self = Plan.self_input_key plan config theory_key node
        val self_key =
          if null libraries then self
          else HolbuildHash.string_sha256 (HolbuildKVCodec.render
                 (self :: map #2 libraries))
        (* Local libraries' extra inputs are in the key through their self keys. *)
        val inputs =
          Plan.unique_strings (List.concat (map (fn n => map #from (#inputs (Actions.theory_inputs plan n)))
                                                (node :: map #1 libraries)))
        fun extra from = file source_root from (Plan.input_hash plan from)
      in
        Schema.object
          [JSON.json_string_field "id" (Plan.logical_name node),
           JSON.json_string_field "stem" (relative (Base.root_relative root (Base.load_stem node))),
           JSON.json_string_field "input_key" (Plan.input_key_for keys node),
           JSON.json_string_field "self_key" self_key,
           JSON.json_string_field "deps_key" (Proof.dependency_input_context_key theory_key plan keys node),
           JSON.json_string_field "run_contract" (run_contract policy),
           JSON.json_bool_field "target" (Binaryset.member (targets, Plan.key node)),
           Schema.field "edges" (Schema.array (map Int.toString (direct node))),
           JSON.json_bool_field "pipeline" (pipeline andalso not (isSome (Base.cache_only_restriction node)) andalso
                                            LocalBuild.pipelinable_machine_theory policy plan node),
           JSON.json_object_field "reuse"
             [Schema.field "proof_timeout" (Schema.nullable json_real (Proof.tactic_timeout policy)),
              Schema.field "extra_outputs" (Schema.array (map (Schema.string o relative) (Base.source_extra_output_declarations plan node))),
              JSON.json_bool_field "require_trace" (Proof.trknl_enabled policy)],
           Schema.field "sources" (Schema.array (map source (node :: map #1 libraries))),
           Schema.field "extra_inputs" (Schema.array (map extra inputs))]
      end
    val ids = map Plan.logical_name theories
    val _ =
      if length ids = Binaryset.numItems (Binaryset.addList (Binaryset.empty String.compare, ids)) then ()
      else raise Options.Error "plan cannot represent theories with duplicate names"
  in
    Schema.object
      [JSON.json_int_field "api_version" 1,
       JSON.json_string_field "minimum_version" HolbuildVersion.version,
       JSON.json_object_field "toolchain"
         [JSON.json_string_field "git" (HolbuildRemoteCacheConfig.node_identity git),
          JSON.json_string_field "rev" rev,
          JSON.json_string_field "kernel" (TC.kernel_variant_name (#kernel_variant tc)),
          JSON.json_string_field "theory_key" theory_key,
          JSON.json_string_field "exact_key" exact_key,
          JSON.json_string_field "base_state" (TC.file_hash (TC.base_state tc))],
       Schema.field "nodes" (Schema.array (map node_json theories))]
  end

end
end

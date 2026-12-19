structure HolbuildCliMachinePlan : sig
  val build_flags : string list -> string list * string list
  val toolchain : (unit -> unit) option -> string option -> int option -> string list -> HolbuildToolchain.t
  val run_contract_lines : HolbuildBuildExecProofSetup.checkpoint_policy -> string list
  val run_contract : HolbuildBuildExecProofSetup.checkpoint_policy -> string
  val self_key : string -> string list -> string
  val render : HolbuildToolchain.t -> string list -> HolbuildProject.t -> string ->
               (HolbuildBuildExecProofSetup.build_options * HolbuildBuildPlan.t *
                (string, string) Binarymap.dict) option -> string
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

fun run_contract_lines (Proof.CheckpointPolicy
        {checkpoint, theorem_checkpoints, checkpoint_saves, checkpoint_target, checkpoint_seconds,
         proof_steps, tactic_timeout, heavy_tactic_timeout, trace_steps, repl_on_failure, trknl,
         promote_preload, check_only, probe_points}) =
    let
      val bool = Proof.bool_text
    in
      ["holbuild-run-contract-v1", bool checkpoint, bool theorem_checkpoints,
         bool checkpoint_saves, bool (checkpoint andalso checkpoint_saves andalso checkpoint_target), Real.toString checkpoint_seconds,
         bool proof_steps, Cache.timeout_text tactic_timeout, Cache.timeout_text heavy_tactic_timeout,
         bool trace_steps, bool repl_on_failure, bool trknl, bool promote_preload,
         bool check_only, bool probe_points]
    end

fun run_contract policy =
  HolbuildHash.string_sha256 (HolbuildKVCodec.render (run_contract_lines policy))

fun self_key self library_lines =
  if null library_lines then self
  else HolbuildHash.string_sha256 (HolbuildKVCodec.render (self :: library_lines))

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

(* The toolchain the cache selects for the project pin, kernel and Poly/ML, which
   must be ready; HOLDIR, when given, must name it. *)
fun toolchain check holdir maxheap flags =
  let
    fun real path =
      OS.FileSys.fullPath path
      handle OS.SysErr _ => OS.Path.mkCanonical (OS.Path.mkAbsolute {path = path, relativeTo = OS.FileSys.getDir ()})
    fun acquire req =
      (Option.app (fn path =>
         if real path = real (HolbuildHolSharedCache.holdir_for_with_kernel req) then ()
         else raise Options.Error "--holdir must match the toolchain this cache selects for the project pin, kernel and Poly/ML")
         holdir;
       case check of
           NONE => HolbuildHolSharedCache.require_ready_with_kernel req
         | SOME check => HolbuildHolSharedCache.require_ready_checking check req)
  in
    HolbuildCliProjectContext.toolchain_using acquire (HolbuildCliProjectContext.command_kernel flags) maxheap
  end

local
fun render_nodes tc project options plan theory_key keys =
  let
    val root = Base.project_artifact_root project
    val source_root = #root project
    val hol_prefix = OS.Path.mkCanonical (#holdir tc) ^ "/"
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
    (* The selected toolchain supplies these files separately. The plan still
       uses their hashes when it computes the keys. *)
    fun file path hash =
      let
        val absolute = OS.Path.mkCanonical (OS.Path.mkAbsolute {path = path, relativeTo = source_root})
      in
        if String.isPrefix hol_prefix absolute then NONE
        else
          let val rel = OS.Path.mkRelative {path = absolute, relativeTo = source_root}
          in SOME (Schema.object
               [JSON.json_string_field "path" (if escapes rel then absolute else rel),
                JSON.json_string_field "sha256" hash])
          end
      end
    fun source dep = file (Base.source_file dep) (Plan.source_hash plan dep)
    fun input_paths node = map #from (#inputs (Actions.theory_inputs plan node))
    fun dependency node =
      (Proof.dependency_input_line keys node,
       if is_theory node then NONE
       else SOME {self_line = "lib " ^ Plan.self_input_key plan config theory_key node,
                  source = source node, input_paths = input_paths node})
    val dependencies = Vector.fromList (map dependency all)
    val fold_dependencies = Plan.project_dependency_fold plan
      (fn (id, (lines, libraries)) =>
        case Vector.sub (dependencies, id) of
            (line, NONE) => (line :: lines, libraries)
          | (line, SOME library) => (line :: lines, library :: libraries))
    fun json_real value = String.map (fn #"~" => #"-" | c => c) (Real.toString value)
    fun node_json node =
      let
        val policy = Actions.checkpoint_policy_for_node options project node
        val (dependency_lines, libraries) = fold_dependencies node ([], [])
        val libraries = rev libraries
        val self = Plan.self_input_key plan config theory_key node
        val self_key = self_key self (map #self_line libraries)
        (* Local libraries' extra inputs are in the key through their self keys. *)
        val inputs =
          Plan.unique_strings (input_paths node @ List.concat (map #input_paths libraries))
        fun extra from = file from (Plan.input_hash plan from)
        val sources = List.mapPartial (fn record => record) (source node :: map #source libraries)
      in
        Schema.object
          [JSON.json_string_field "id" (Plan.logical_name node),
           JSON.json_string_field "stem" (relative (Base.root_relative root (Base.load_stem node))),
           JSON.json_string_field "input_key" (Plan.input_key_for keys node),
           JSON.json_string_field "self_key" self_key,
           JSON.json_string_field "deps_key" (Proof.dependency_input_digest theory_key plan node (rev dependency_lines)),
           JSON.json_string_field "run_contract" (run_contract policy),
           JSON.json_bool_field "target" (Binaryset.member (targets, Plan.key node)),
           Schema.field "edges" (Schema.array (map Int.toString (direct node))),
           JSON.json_bool_field "pipeline" (pipeline andalso not (isSome (Base.cache_only_restriction node)) andalso
                                            LocalBuild.pipelinable_machine_theory policy plan node),
           JSON.json_object_field "reuse"
             [Schema.field "proof_timeout" (Schema.nullable json_real (Proof.tactic_timeout policy)),
              Schema.field "extra_outputs" (Schema.array (map (Schema.string o relative) (Base.source_extra_output_declarations plan node))),
              JSON.json_bool_field "require_trace" (Proof.trknl_enabled policy)],
           Schema.field "sources" (Schema.array sources),
           Schema.field "extra_inputs" (Schema.array (List.mapPartial extra inputs))]
      end
    val ids = map Plan.logical_name theories
    val _ =
      if length ids = length (Base.unique_strings ids) then ()
      else raise Options.Error "plan cannot represent theories with duplicate names"
  in map node_json theories end
in

fun render tc theories project exact_key planned =
  let
    val resolution = HolbuildCliProjectContext.resolution_for_toolchain tc
    val {git, rev} = hol_pin resolution project
    val theory_key = HolbuildRemoteBuild.action_toolchain_key tc exact_key
    val nodes =
      case planned of NONE => []
                    | SOME (options, plan, keys) => render_nodes tc project options plan theory_key keys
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
          JSON.json_string_field "base_state" (TC.file_hash (TC.base_state tc)),
          Schema.field "theories" (Schema.array (map Schema.string theories))],
       Schema.field "nodes" (Schema.array nodes)]
  end

end
end
end

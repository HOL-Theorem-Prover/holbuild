structure HolbuildCliSession : sig
  val run : HolbuildToolchain.t -> int option -> string list -> unit
  val repl : HolbuildToolchain.t -> int option -> string list -> unit
  val infer_from_targets :
    HolbuildToolchain.t -> HolbuildProject.t ->
    {index : HolbuildSourceIndex.t, components : HolbuildComponentProvider.project_components} ->
    string list -> string option
  val check_start :
    HolbuildToolchain.t -> HolbuildProject.t ->
    {index : HolbuildSourceIndex.t, components : HolbuildComponentProvider.project_components} ->
    string option -> HolbuildBuildExecRemoteClient.check_start
  val run_check :
    HolbuildToolchain.t -> HolbuildProject.t ->
    {index : HolbuildSourceIndex.t, components : HolbuildComponentProvider.project_components} ->
    string option -> string -> OS.Process.status
end =
struct

structure Options = HolbuildCliOptions
structure Build = HolbuildCliBuild
structure Project = HolbuildCliProjectContext
structure Base = HolbuildBuildExecBase
structure LocalBuild = HolbuildBuildExecLocalBuild
exception Error = Options.Error

fun split_run_options args =
  let
    fun select NONE theory =
          if theory = "" then raise Error "--from requires THEORY" else SOME theory
      | select (SOME _) _ = raise Error "--from given more than once"
    (* Remote options can follow operands. After the first operand all
       spellings of the context selector pass through to HOL. *)
    fun parse (leading, from, url, remote_only) (name, value, _) =
      case (name, value, leading) of
          ("--from", NONE, true) =>
            Options.read_operand "--from requires THEORY" (fn theory => (true, select from theory, url, remote_only))
        | ("--from", SOME theory, true) => Options.Consume (true, select from theory, url, remote_only)
        | ("--remote-exec", NONE, _) =>
            Options.read_operand "--remote-exec requires URL" (fn text => (leading, from, SOME text, remote_only))
        | ("--remote-only", NONE, _) => Options.Consume (leading, from, url, true)
        | _ => Options.Keep (false, from, url, remote_only)
    val ((_, from, url, remote_only), rest) = Options.split_options parse (true, NONE, NONE, false) args
  in
    ({from = from, url = url, remote_only = remote_only}, rest)
  end

(* A .sig/.sml pair shares a logical name; a theory's name is unique. *)
fun from_theory_node plan theory =
  let
    val nodes = HolbuildBuildPlan.lookup plan theory
  in
    case (List.find (HolbuildNames.is_theory_source o HolbuildBuildPlan.source_of) nodes, nodes) of
        (SOME node, _) => node
      | (NONE, node :: _) =>
          raise Error ("--from requires a theory target, not " ^ HolbuildBuildPlan.logical_name node)
      | (NONE, []) => raise Error ("--from " ^ theory ^ ": unknown build target: " ^ theory)
  end

fun prepare_from tc project =
  Project.prepare_source_index "run.from" (Project.resolution_for_toolchain tc) project

fun resolve_from_theory tc {index, components} theory =
  let
    val target = hd (HolbuildSourceIndex.resolve_path_targets index [theory])
                 handle HolbuildSourceIndex.Error msg => raise Error ("--from " ^ theory ^ ": " ^ msg)
    val plan = HolbuildToolchain.time_phase "run.from.plan"
                 (fn () => HolbuildBuildPlan.plan_targets components (#holdir tc) index [target])
                 handle HolbuildBuildPlan.Error msg => raise Error ("--from " ^ theory ^ ": " ^ msg)
                      | HolbuildBuildPlan.UnknownTarget unknown =>
                          raise Error ("--from " ^ theory ^ ": " ^ HolbuildBuildPlan.unknown_target_message unknown)
    val node = from_theory_node plan target
  in
    {plan = plan, node = node}
  end

fun from_theory_state tc project (prepared as {index, components}) theory =
  let
    val {plan, node} = resolve_from_theory tc prepared theory
    val keys = Build.default_build_input_keys tc project index components plan
  in
    LocalBuild.run_from_state tc project plan keys node
  end

fun check_start _ _ _ NONE = HolbuildBuildExecRemoteClient.BaseStart
  | check_start tc project prepared (SOME theory) =
      case from_theory_state tc project prepared theory of
          LocalBuild.DepsLoadedState {load, ...} =>
            HolbuildBuildExecRemoteClient.DepsStart {theory = theory, load_target = Option.isSome load}
        | LocalBuild.NoRunFromState _ => HolbuildBuildExecRemoteClient.BaseStart

fun checkpoint_start path loads =
  {holstate = path, context_lines = HolbuildBuildExecBase.child_policy_reset_lines, loads = loads}

datatype run_from = FromTheory of string | FromScripts of string list | NoFrom

(* Of the root-package targets and their ancestors, pick the theory with
   the most ancestors. *)
fun infer_from_targets tc project {index, components} targets =
  let
    val root = HolbuildProject.root_package_name project
    fun root_source name =
      List.exists (fn (source : HolbuildSourceIndex.source) =>
                     #logical_name source = name andalso #package source = root)
                  index
    val targets =
      List.foldr (fn (name, kept) => if List.exists (fn k => k = name) kept then kept else name :: kept)
        [] (List.filter root_source targets)
  in
    if null targets then NONE
    else
      let
        val plan = HolbuildToolchain.time_phase "run.infer.plan"
                     (fn () => HolbuildBuildPlan.plan_targets components (#holdir tc) index targets)
        val theories =
          List.filter (fn node => HolbuildNames.is_theory_source (HolbuildBuildPlan.source_of node) andalso
                                 HolbuildBuildPlan.package node = root)
            (HolbuildBuildPlan.selected_nodes plan)
        fun ancestors node =
          length (List.filter (HolbuildNames.is_theory_source o HolbuildBuildPlan.source_of)
                              (HolbuildBuildPlan.transitive_project_deps plan node))
        fun deeper (node, NONE) = SOME node
          | deeper (node, SOME best) = SOME (if ancestors node > ancestors best then node else best)
      in
        Option.map HolbuildBuildPlan.logical_name (List.foldl deeper NONE theories)
      end
  end

(* Infer targets from scripts using the same dependency analysis as builds. *)
fun infer_from_theory tc project scripts =
  let
    val _ = HolbuildDependencies.configure_analyser_for_holdir (#holdir tc)
    val prepared = Project.prepare_source_index "run.infer" (Project.resolution_for_toolchain tc) project
    fun referenced script =
      let val {loads, holdep_mentions, ...} = HolbuildDependencies.extract script
      in loads @ holdep_mentions end
  in
    infer_from_targets tc project prepared (List.concat (map referenced scripts))
  end

(* A usable --from checkpoint takes precedence over [run].heap; without one,
   run starts from [run].heap when RUN_HEAP and it is configured, and from the
   base state otherwise. *)
fun run_start tc project prepare run_heap from =
  let
    val (fallback, fallback_name) =
      case (run_heap, HolbuildProject.abs_run_heap project) of
          (true, SOME heap) => (heap, "[run].heap " ^ heap)
        | _ => (HolbuildToolchain.base_state tc, "the HOL base state")
    val fallback_start = {holstate = fallback, context_lines = [], loads = []}
    val prefix_deps_only =
      (case OS.Process.getEnv "HOLBUILD_MCP_PREFIX_DEPS_ONLY" of
           SOME "1" => true
         | _ => false)
    fun start label theory =
      let
        fun note text =
          if run_heap then HolbuildStatus.message_stderr ("holbuild: " ^ label ^ ": " ^ text ^ "\n")
          else ()
      in
        case from_theory_state tc project (prepare ()) theory of
            LocalBuild.DepsLoadedState {path, load = SOME stem} =>
              if prefix_deps_only then
                (note ("starting from its deps_loaded checkpoint, which has only its ancestors loaded");
                 checkpoint_start path [])
              else
                (note ("starting from its deps_loaded checkpoint and loading " ^ OS.Path.file stem);
                 checkpoint_start path [stem])
          | LocalBuild.DepsLoadedState {path, load = NONE} =>
              (note ("it is not built for its current source; starting from its deps_loaded " ^
                     "checkpoint, which has only its ancestors loaded");
               checkpoint_start path [])
          | LocalBuild.NoRunFromState reason =>
              (note (reason ^ "; starting from " ^ fallback_name); fallback_start)
      end
  in
    case from of
        NoFrom => fallback_start
      | FromTheory theory => start ("--from " ^ theory) theory
      | FromScripts scripts =>
          (* Nobody asked for a theory, so a script or project the analysis or
             checkpoint lookup cannot handle starts HOL as it would without
             inference. *)
          (case infer_from_theory tc project scripts of
               NONE => fallback_start
             | SOME theory => start ("--from " ^ theory ^ " (inferred from the scripts' dependencies)") theory)
          handle exn =>
            case Build.build_iteration_error_message exn of
                SOME msg =>
                  (HolbuildStatus.message_stderr
                     ("holbuild: could not infer --from from the scripts' dependencies: " ^ msg ^
                      "; starting from " ^ fallback_name ^ "\n");
                   fallback_start)
              | NONE => raise exn
  end

fun remote_from_targets tc project from =
  case from of
      NoFrom => []
    | FromTheory theory =>
        [HolbuildBuildPlan.logical_name (#node (resolve_from_theory tc (prepare_from tc project) theory))]
    | FromScripts scripts =>
        ((case infer_from_theory tc project scripts of
              NONE => []
            | SOME theory => [theory])
         handle exn =>
           case Build.build_iteration_error_message exn of
               SOME _ => []
             | NONE => raise exn)

(* Builds record a script's location as `$(package)/path` (HolbuildBuildPlan.
   default_source_name); a run binds each package's name to its root, so the
   session can resolve what the theorems it loaded record. A name HOL
   already has (HOLDIR) keeps its binding. *)
fun package_holpath_lines packages =
  map (fn package =>
         "val _ = case holpathdb.lookup_holpath {vname = " ^
         HolbuildToolchain.sml_string (HolbuildProject.package_name package) ^
         "} of NONE => holpathdb.extend_db {vname = " ^
         HolbuildToolchain.sml_string (HolbuildProject.package_name package) ^
         ", path = " ^ HolbuildToolchain.sml_string (HolbuildProject.package_root package) ^
         "} | SOME _ => ();")
      packages

fun run_session runner tc project {holstate, context_lines, loads} load_dirs run_loads subcommand user_args =
  HolbuildToolchain.with_run_context project
    {prelude_lines = context_lines @
                     package_holpath_lines
                       (Project.resolved_packages (Project.resolution_for_toolchain tc) project),
     load_dirs = load_dirs, ancestor_replay = NONE, from_loads = loads, loads = run_loads}
    (fn context => runner (HolbuildToolchain.hol_subcommand_argv tc subcommand @
                           ["--holstate", holstate, context] @ user_args))

fun run_status runner tc cli_jobs build_mode from subcommand user_args =
  let
    val configured_project = HolbuildToolchain.time_phase "project.discover" Project.load
    val run_loads = #run_loads configured_project
    val extra_targets =
      case build_mode of
          Build.RemoteExec _ =>
            List.filter (fn t => not (List.exists (fn l => l = t) run_loads))
              (remote_from_targets tc configured_project from)
        | _ => []
    val project =
      case run_loads @ extra_targets of
          [] => configured_project
        | targets =>
            (Build.prebuild build_mode tc cli_jobs
               (HolbuildCliBuildOptions.prebuild_request {for_check = false} targets);
             HolbuildToolchain.time_phase "run.project.rediscover" Project.load)
    val start = run_start tc project (fn () => prepare_from tc project) true from
    val packages = Project.resolved_packages (Project.resolution_for_toolchain tc) project
    val load_dirs = HolbuildToolchain.run_context_load_path_dirs project packages
  in
    run_session runner tc project start load_dirs (#run_loads project) subcommand user_args
  end

fun run_hol_with runner tc cli_jobs subcommand args =
  let
    val ({from, url, remote_only}, user_args) = split_run_options args
    val build_mode =
      case url of
          SOME url => Build.remote_prebuild_mode url remote_only 0
        | NONE =>
            if remote_only then raise Error "--remote-only needs --remote-exec URL"
            else Build.BuildTargets
    val run_from =
      case from of
          SOME theory => FromTheory theory
        | NONE =>
            (case List.filter
                    (fn arg => String.isSuffix ".sml" arg andalso
                               (OS.FileSys.access (arg, [OS.FileSys.A_READ]) handle OS.SysErr _ => false))
                    user_args of
                 [] => NoFrom
               | scripts => FromScripts scripts)
  in
    if HolbuildToolchain.success
         (run_status runner tc cli_jobs build_mode run_from subcommand user_args)
    then ()
    else raise Error ("hol " ^ subcommand ^ " failed")
  end

fun run tc cli_jobs args = run_hol_with HolbuildToolchain.run_reserved tc cli_jobs "run" args
fun repl tc cli_jobs args = run_hol_with HolbuildToolchain.run_interactive tc cli_jobs "repl" args

fun check_load_stems (index : HolbuildSourceIndex.t) name =
  let
    val sources = List.filter (fn source => #logical_name source = name) index
    val (signatures, implementations) =
      List.partition (fn source => #kind source = HolbuildSourceIndex.Sig) sources
    val implementation =
      case implementations of
          source :: _ => Base.source_load_stem source
        | [] => raise Error ("run load has no theory or structure: " ^ name)
    val interface =
      case signatures of
          companion :: _ => Base.source_load_stem companion
        | [] => implementation
  in
    {interface = interface, implementation = implementation}
  end

fun with_check_loads index names body =
  let
    val stems = map (check_load_stems index) names
    fun split {interface, implementation} = interface <> implementation
  in
    if List.exists split stems then
      let
        val dir = HolbuildTempPath.temporary "check-loads"
        fun place from to =
          (Base.link_or_copy_file from to; Base.place_root_object to)
        (* Meta.load opens both manifests at one stem. *)
        fun load_stem (pair as {interface, implementation}) =
          if split pair then
            let val stem = OS.Path.concat (dir, OS.Path.file implementation)
            in
              place (interface ^ ".ui") (stem ^ ".ui");
              place (implementation ^ ".uo") (stem ^ ".uo");
              stem
            end
          else implementation
        fun cleanup () = Base.remove_tree dir
      in
        (body (map load_stem stems) before cleanup ())
        handle e => (cleanup (); raise e)
      end
    else body (map #implementation stems)
  end

fun run_check tc project (prepared as {index, ...}) theory_opt script =
  let
    val from = case theory_opt of SOME theory => FromTheory theory | NONE => NoFrom
    (* A configured run heap could keep an older copy of a checked theory. *)
    val start = run_start tc project (fn () => prepared) false from
    val load_dirs = HolbuildSourceIndex.existing_object_dirs index
  in
    with_check_loads index (#run_loads project)
      (fn loads => run_session HolbuildToolchain.run_reserved tc project start load_dirs loads "run" [script])
  end

end

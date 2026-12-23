structure HolbuildCliArtifact : sig
  val clean : string list -> unit
  val build_image : HolbuildToolchain.t -> int option -> string -> string list -> unit
end =
struct

structure Build = HolbuildCliBuild
structure BuildOptions = HolbuildCliBuildOptions
structure Project = HolbuildCliProjectContext
exception Error = HolbuildCliOptions.Error

val time = HolbuildToolchain.time_phase

fun clean args =
  let
    val project = time "project.discover" Project.load
    val _ = if null args then raise Error "usage: holbuild clean THEORY..." else ()
    val _ = Project.reject_object_targets args
  in
    HolbuildBuildExecCheckpointStorage.with_project_lock project "clean" (fn () =>
      let
        val _ = Project.reset_extra_output_roots HolbuildProject.standard_resolution project
        val {index, components} = Project.prepare_source_index "clean"
                                  HolbuildProject.standard_resolution project
        val args = HolbuildSourceIndex.resolve_path_targets index args
        val plan = time "build.plan"
                     (fn () => HolbuildBuildPlan.plan_targets components "" index args)
        fun target_nodes target =
          case HolbuildBuildPlan.lookup plan target of
              [] => raise Error ("unknown clean target: " ^ target)
            | matches => matches
        fun require_theory node =
          case #kind (HolbuildBuildPlan.source_of node) of
              HolbuildSourceIndex.TheoryScript => node
            | _ => raise Error ("clean only supports theory targets: " ^ HolbuildBuildPlan.logical_name node)
        val theory_nodes = map require_theory (List.concat (map target_nodes args))
      in
        List.app (HolbuildBuildExecProofSetup.clean_theory_node project plan) theory_nodes;
        List.app (fn node => print ("cleaned " ^ HolbuildBuildPlan.logical_name node ^ "\n")) theory_nodes;
        print "note: subsequent builds may restore cleaned targets from the global cache; use `holbuild build --no-cache TARGET...` to force a local rebuild\n"
      end)
  end

fun heap_named (project : HolbuildProject.t) command target =
  case List.find (fn HolbuildProject.Heap {name, ...} => name = target) (#heaps project) of
      SOME (heap as HolbuildProject.Heap {kind, ...}) =>
        let val name = HolbuildNames.heap_kind_name kind
        in if name = command then heap
           else raise Error (target ^ " is a " ^ name ^ " target, not a " ^ command ^ " target")
        end
    | NONE =>
        raise Error ("unknown " ^ command ^ " target: " ^ target ^
                     HolbuildSuggest.did_you_mean target
                       (HolbuildNames.heap_names command (#heaps project)))

fun build_image tc cli_jobs command args =
  let
    val ({url, remote_only}, args) = BuildOptions.split_remote_prebuild_flags command args
    val target =
      case args of
          [target] => target
        | _ => raise Error ("usage: holbuild " ^ command ^ " NAME")
    val project = time "project.discover" Project.load
    val jobs = Project.effective_jobs project cli_jobs
    val _ = HolbuildDependencies.set_analyser_jobs jobs
    fun prepare_objects objects =
      let
        val prepared as {index, ...} =
          Project.prepare_source_index "heap" (Project.resolution_for_toolchain tc) project
        val targets = HolbuildSourceIndex.expand_group_tokens index (HolbuildProject.project_package project) objects
      in
        if null targets then raise Error (command ^ " target has no objects: " ^ target)
        else (prepared, targets)
      end
    val _ = Option.app (fn url =>
      let
        val HolbuildProject.Heap {objects, ...} = heap_named project command target
        val _ = prepare_objects objects
      in
        Build.prebuild (Build.remote_prebuild_mode url remote_only 0) tc cli_jobs
          (BuildOptions.prebuild_request {for_check = false, late_targets = []} objects)
      end) url
  in
    HolbuildBuildExecCheckpointStorage.with_project_lock project (command ^ " " ^ target) (fn () =>
      let
        val HolbuildProject.Heap {output, objects, kind, ...} = heap_named project command target
        fun plan_heap () =
          let
            val ({index, components}, objects) = prepare_objects objects
            val plan = time "build.plan" (fn () => HolbuildBuildPlan.plan_targets components (#holdir tc) index objects)
            (* Unused without proof steps, but resolved so invalid configuration is
               reported here as it is by build. *)
            val _ = HolbuildTacticTimeoutPolicy.theory_timeouts project index plan
          in
            {index = index, components = components, plan = plan}
          end
        val _ = Project.reset_extra_output_roots (Project.resolution_for_toolchain tc) project
        val toolchain_key = time "toolchain.key" (fn () => HolbuildToolchain.toolchain_key tc)
        val output_path = HolbuildProject.abs_under (#root project) output
        fun options already_ran =
          BuildOptions.execution_defaults
            {proof_steps = false, already_ran = already_ran, node_tactic_timeouts = HolbuildTacticTimeoutPolicy.no_timeouts,
             trknl = HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc)}
        fun input_keys plan =
          HolbuildRemoteBuild.build_input_keys tc project (options (Binaryset.empty String.compare)) plan toolchain_key
        fun build_plan plan keys already_ran =
          HolbuildBuildExecScheduling.build_checked NONE [] (options already_ran) tc project plan keys
            toolchain_key jobs (fn _ => NONE)
        val initial = plan_heap ()
        fun observe plan = if Option.isSome url then () else HolbuildCommandSummary.observe_plan project plan
        val ({plan, ...}, already_ran, _) =
          Project.build_generated_input_owners project (#holdir tc)
            {view = fn {index, components, plan} => {index = index, components = SOME components, plan = plan},
             plan_keys = input_keys o #plan, keys_of = fn _ => input_keys, build = fn _ => build_plan,
             replan = plan_heap} initial
          handle e => (observe (#plan initial); raise e)
        val _ = observe plan
        val keys = input_keys plan
      in
        build_plan plan keys (already_ran plan keys);
        HolbuildBuildExecWorkerAction.export_heap tc project plan output_path kind
      end);
    HolbuildCliGc.automatic (fn () => SOME project)
  end

end

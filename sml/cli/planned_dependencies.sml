local
  type planned_run =
    {node : HolbuildBuildPlan.node, key : string, policy : HolbuildBuildExecProofSetup.checkpoint_policy,
     plan : HolbuildBuildPlan.t, project : HolbuildProject.t, options : HolbuildBuildExecProofSetup.build_options,
     keys : (string, string) Binarymap.dict, tc : HolbuildToolchain.t, toolchain_key : string,
     context : HolbuildBuildExecTheoryCache.hol_context, control : HolbuildTheoryControl.t,
     root : string, cache : string, start : Time.time, load_index : HolbuildTheoryDescriptor.load_index option,
     late : string list, tool_cache : string option, edit_base : string option, first_changed : int option,
     failed_prefix_only : bool, write_cone : string option}
  type late = {pending : HolbuildBuildPlan.node list, ahead : HolbuildBuildPlan.node list}
in
structure HolbuildPlannedDependencies :> sig
  type planned_run = planned_run
  type late = late
  type t
  val require_cacheable : HolbuildBuildPlan.node -> unit
  val lock : HolbuildProject.t -> HolbuildBuildPlan.node -> (unit -> 'a) -> 'a
  val create : planned_run -> {forced : bool} -> t
  val all : t -> HolbuildBuildPlan.node list
  val late : t -> late
  val pipelined : t -> bool
  val preload_inputs : t -> {project : (string * string) list, loads : HolbuildBuildExecBase.theory_load list}
  val restore : t -> unit
  val restore_final : t -> HolbuildBuildPlan.node -> unit
  val await_final : t -> HolbuildBuildPlan.node -> Time.time
  val restored : t -> bool
  val materialize : t -> HolbuildBuildPlan.node -> HolbuildBuildExecProofSetup.checkpoint_policy ->
    HolbuildBuildExecTheoryCache.theory_cache_restore
  val parents_match : t -> HolbuildRunTheoryDependencies.t option -> (string * string) list -> bool
  val verify_parents : t -> HolbuildRunTheoryDependencies.t option -> HolbuildBuildPlan.node -> string -> unit
end =
struct
  structure Options = HolbuildCliOptions
  structure Plan = HolbuildBuildPlan
  structure Base = HolbuildBuildExecBase
  structure Deps = HolbuildRunTheoryDependencies
  structure Proof = HolbuildBuildExecProofSetup
  structure Actions = HolbuildBuildExecTheoryActions
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure Cache = HolbuildBuildExecTheoryCache
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure Control = HolbuildTheoryControl
  structure Failure = HolbuildBuildExecWorkerInputs

  type planned_run = planned_run
  type late = late
  type t =
    {all : Plan.node list, late : late, pipelined : bool,
     preload_inputs : unit -> {project : (string * string) list, loads : HolbuildBuildExecBase.theory_load list},
     restore : unit -> unit, restore_final : Plan.node -> unit, await_final : Plan.node -> Time.time,
     restored : unit -> bool, materialize : Plan.node -> Proof.checkpoint_policy -> Cache.theory_cache_restore,
     parents_match : Deps.t option -> (string * string) list -> bool,
     verify_parents : Deps.t option -> Plan.node -> string -> unit}

  fun theory node = #kind (Plan.source_of node) = HolbuildSourceIndex.TheoryScript
  fun missing key detail = raise Failure.ActionFailed (Failure.InputMissing ["theory " ^ key], detail)
  fun lock project node = HolbuildFileLock.with_exclusive_path_wait {path = Cache.metadata_path project node ^ ".run.lock"}
  fun require_cacheable n =
    Option.app (fn reason => raise Options.Error (Base.logical_name n ^ " sets " ^ reason))
      (Base.cache_only_restriction n)

  fun create ({node, plan, root, control, edit_base, late, options, project, tc, toolchain_key,
               keys, policy, ...} : planned_run) {forced} : t =
    let
      val target = Base.logical_name node
      fun check () = Control.check control
      val allow_timeout_discrepancy = #allow_cache_timeout_discrepancy options
      val deps = Plan.transitive_project_deps plan node
      val theory_deps = List.filter theory deps
      fun node_keys nodes = Binaryset.addList (Binaryset.empty String.compare, map Plan.key nodes)
      fun late_node name =
        case List.filter (fn dep => Base.logical_name dep = name) theory_deps of
            [dep] => (require_cacheable dep; dep)
          | _ => raise Options.Error ("--late-parent must name a theory dependency of " ^ target ^ ": " ^ name)
      val late_keys = node_keys (map late_node late)
      val _ = if Binaryset.numItems late_keys = length late then () else raise Options.Error "duplicate --late-parent"
      val can_speculate = not (isSome edit_base)
      val pipelined =
        can_speculate andalso Control.present control andalso not forced andalso LocalBuild.pipeline_enabled options andalso
        LocalBuild.pipelinable_machine_theory policy plan node andalso HolbuildToolchain.has_context_tactics tc andalso
        (null late orelse not (isSome (!HolbuildMachineMemory.settings)))
      fun visit (dep, seen) =
        if Binaryset.member (seen, Plan.key dep) then seen
        else List.foldl visit (Binaryset.add (seen, Plan.key dep)) (Base.project_preload_deps plan dep)
      val preloaded = if null late then Binaryset.empty String.compare
                      else List.foldl visit (Binaryset.empty String.compare) (Base.project_preload_deps plan node)
      fun named_late dep = Binaryset.member (late_keys, Plan.key dep)
      (* A finished dependency needs its own parents installed before it can be restored. *)
      val needed_by_finished =
        if null late then Binaryset.empty String.compare
        else List.foldr (fn (dep, needed) =>
                if (theory dep andalso not (named_late dep)) orelse Binaryset.member (needed, Plan.key dep)
                then List.foldl (fn (parent, set) => Binaryset.add (set, Plan.key parent))
                       needed (Base.project_preload_deps plan dep)
                else needed) (Binaryset.empty String.compare) deps
      fun is_late dep = pipelined andalso named_late dep andalso
                         not (Binaryset.member (needed_by_finished, Plan.key dep))
      val pending = List.filter is_late theory_deps
      val late_nodes = List.filter (fn dep => Binaryset.member (preloaded, Plan.key dep)) pending

      fun input_key n = Plan.input_key_for keys n
      fun verify_parents cached n path =
        let
          fun matches view {thy, hash} = List.all (fn actual => actual = hash) (Deps.parent_hashes view thy)
          val resident = Actions.dat_parent_hashes_match (Storage.new_file_hash_cache ()) plan n path
        in
          if resident andalso
             (case cached of NONE => true | SOME view => List.all (matches view) (Actions.read_dat_parents path))
          then () else missing (input_key n) ("parent outputs changed for " ^ Base.logical_name n)
        end
      fun materialize n policy =
        Cache.materialize_theory_cache true allow_timeout_discrepancy project plan (input_key n)
          (Proof.tactic_timeout policy) (Proof.trknl_enabled policy) n
      fun restore reuse_installed dep =
        lock project dep (fn () =>
          if reuse_installed andalso LocalBuild.node_is_up_to_date options project plan keys toolchain_key dep then ()
          else if isSome (Base.cache_only_restriction dep) then
            missing (input_key dep) ("dependency is not up to date and cannot be restored: " ^ Base.logical_name dep)
          else
            let val dep_policy = Actions.checkpoint_policy_for_node options project dep
            in
              (Base.remove_file (Cache.metadata_path project dep);
               case materialize dep dep_policy of
                  Cache.CacheMiss => missing (input_key dep) ("missing cached dependency " ^ Base.logical_name dep)
                | Cache.CacheRestored {proof_timeout, ...} =>
                    (verify_parents NONE dep (#data_path (Base.theory_outputs dep));
                     Base.with_owned_extra_outputs project plan dep (fn () =>
                       Actions.write_metadata false dep_policy proof_timeout
                         project plan keys (input_key dep) toolchain_key dep)))
              handle Cache.NonportableTheorySml msg => missing (input_key dep) msg
                   | Actions.DatParentHeaderError msg => missing (input_key dep) msg
            end)
      fun await_final dep =
        let
          val key = input_key dep
          fun final (Control.ParentFinal key') = if key' = key then SOME () else NONE
            | final _ = NONE
        in
          case Control.take control final of
              SOME () => Time.zeroTime
            | NONE =>
                let val timer = Timer.startRealTimer ()
                in Control.await control final; Timer.checkRealTimer timer end
        end
      val deps_restored = ref false
      fun restore_deps () =
        if !deps_restored then ()
        else (List.app (fn dep =>
          if is_late dep then ()
          else
            case #kind (Plan.source_of dep) of
                HolbuildSourceIndex.TheoryScript =>
                  if named_late dep then (ignore (await_final dep); restore false dep) else restore true dep
              | HolbuildSourceIndex.Sig => lock project dep (fn () => Actions.build_sml_like plan dep ".ui")
              | HolbuildSourceIndex.Sml => lock project dep (fn () => Actions.build_sml_like plan dep ".uo"))
          deps;
          deps_restored := true;
          check ())

      val parent_index = ref NONE
      fun project_parents () =
        case !parent_index of
            SOME parents => parents
          | NONE =>
              let
                val parents = List.foldl (fn (dep, parents) =>
                  let val name = Actions.theory_name_from_logical (Base.logical_name dep)
                  in Binarymap.insert (parents, name, dep :: getOpt (Binarymap.peek (parents, name), [])) end)
                  (Binarymap.mkDict String.compare) theory_deps
              in parent_index := SOME parents; parents end
      fun parents_match cached recorded =
        let
          val hashes = Storage.new_file_hash_cache ()
          val project_parents = project_parents ()
          fun matches (parent, hash) =
            case Binarymap.peek (project_parents, parent) of
                NONE => Storage.installed_parent_matches (#holdir tc) (parent, hash)
              | SOME deps =>
                  case cached of
                      SOME view => (case Deps.parent_hashes view parent of
                                      [] => false
                                    | actual => List.all (fn value => value = hash) actual)
                    | NONE =>
                        List.all (fn dep => Storage.cached_file_hash hashes (#data_path (Base.theory_outputs dep))
                                             = SOME hash) deps
        in List.all matches recorded end

      fun preload_inputs () =
        {project = map (fn dep => (Actions.theory_name_from_logical (Base.logical_name dep), Base.load_stem dep))
                       (List.filter (not o is_late) theory_deps),
         loads = List.concat (map (Base.preload_loads root plan) (late_nodes @ [node]))}
    in
      {all = deps, late = {pending = pending, ahead = late_nodes}, pipelined = pipelined,
       preload_inputs = preload_inputs, restore = restore_deps, restore_final = restore false,
       await_final = await_final, restored = fn () => !deps_restored, materialize = materialize,
       parents_match = parents_match, verify_parents = verify_parents}
    end

  fun all (deps : t) = #all deps
  fun late (deps : t) = #late deps
  fun pipelined (deps : t) = #pipelined deps
  fun preload_inputs (deps : t) = #preload_inputs deps ()
  fun restore (deps : t) = #restore deps ()
  fun restore_final (deps : t) = #restore_final deps
  fun await_final (deps : t) = #await_final deps
  fun restored (deps : t) = #restored deps ()
  fun materialize (deps : t) = #materialize deps
  fun parents_match (deps : t) = #parents_match deps
  fun verify_parents (deps : t) = #verify_parents deps
end
end

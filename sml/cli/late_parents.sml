structure HolbuildLateParents :> sig
  type t
  val with_attempt : HolbuildPlannedDependencies.planned_run -> HolbuildPlannedDependencies.t -> (t -> 'a) -> 'a
  val home : t -> string
  val name : t -> string
  val ahead_dir : t -> string
  val stand_in : t -> HolbuildBuildPlan.node -> string
  val view : t -> string -> string option
  val build_libraries : t -> unit
  val arrive : t -> HolbuildBuildPlan.node -> string option
  val confirm : t -> string -> {load_wait_ms : LargeInt.int, final_wait_ms : LargeInt.int}
  val unconfirmed : t -> bool
end =
struct
  structure Plan = HolbuildBuildPlan
  structure Base = HolbuildBuildExecBase
  structure Proof = HolbuildBuildExecProofSetup
  structure Cache = HolbuildBuildExecTheoryCache
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure Actions = HolbuildBuildExecTheoryActions
  structure Schedule = HolbuildBuildExecScheduling
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure Modules = HolbuildBuildExecWorkerModules
  structure Options = HolbuildCliOptions
  structure Deps = HolbuildPlannedDependencies
  structure Control = HolbuildTheoryControl
  structure Path = OS.Path

  type t =
    {home : string, name : string, ahead_dir : string, stand_in : Plan.node -> string,
     view : string -> string option, build_libraries : unit -> unit, arrive : Plan.node -> string option,
     confirm : string -> {load_wait_ms : LargeInt.int, final_wait_ms : LargeInt.int}, unconfirmed : unit -> bool}

  fun with_attempt ({root, plan, project, options, cache, keys, control, node, ...} : Deps.planned_run) dependencies body =
    let
      val {pending, ahead = late_nodes} = Deps.late dependencies
      val deps = Deps.all dependencies
      val late_loaded = Binaryset.addList (Binaryset.empty String.compare, map Plan.key late_nodes)
      val allow_timeout_discrepancy = #allow_cache_timeout_discrepancy options
      val input_key = Plan.input_key_for keys
      fun theory node = #kind (Plan.source_of node) = HolbuildSourceIndex.TheoryScript
      fun check () = Control.check control
      val attempt = HolbuildTempPath.new_token ()
      val home = Path.concat (root, ".holbuild/run-theory/" ^ attempt)
      val ahead_dir = Path.concat (home, "ahead")
      val library_dir = Path.concat (home, "libraries")
      val loaded_dir = Path.concat (home, "loaded")
      fun run () =
        let
          val arrivals = ref (Binarymap.mkDict String.compare)
          fun stem_at dir dep = LocalBuild.outline_path root dir (Base.load_stem dep)
          fun is_loaded dep = Binaryset.member (late_loaded, Plan.key dep)
          fun mark_library (dep, (affected, views)) =
            if not (theory dep) andalso
               List.exists (fn parent => Binaryset.member (affected, Plan.key parent))
                 (Base.project_preload_deps plan dep)
            then (Binaryset.add (affected, Plan.key dep),
                  Binarymap.insert (views, Base.load_stem dep, stem_at library_dir dep))
            else (affected, views)
          val library_views = #2 (List.foldl mark_library (late_loaded, Binarymap.mkDict String.compare) deps)
          val ahead_views = List.foldl (fn (dep, views) =>
            Binarymap.insert (views, Base.load_stem dep, stem_at ahead_dir dep)) library_views late_nodes
          fun view stem = Binarymap.peek (ahead_views, stem)
          fun resolve name =
            Option.map (fn (stem, order) => (LocalBuild.view_stem view stem, order)) (Cache.plan_load_stem plan name)
          fun restore_snapshot dep entry_key stem =
            let
              val dep_policy = Actions.checkpoint_policy_for_node options project dep
              val entry = Cache.checked_cache_entry allow_timeout_discrepancy
                {root = cache, input_key = entry_key, subject = Base.logical_name dep,
                 expected_extra_outputs = NONE, requested_timeout = Proof.tactic_timeout dep_policy,
                 require_trace = Proof.trknl_enabled dep_policy}
              val fetch = Cache.install_blob (HolbuildCache.restore_blob cache)
              fun manifests metadata =
                (Base.write_object_manifest (stem ^ ".ui") [stem ^ ".sig"];
                 Base.write_object_manifest (stem ^ ".uo")
                   (Cache.generated_theory_loads resolve metadata @ [stem ^ ".sml"]))
            in
              ignore (Cache.install_cache_entry
                {theory_blob = fetch, sml_text = fn hash => fn dst => (fetch hash dst; Base.read_text dst),
                 object = Base.place_root_object, refresh = fn () => HolbuildCache.touch_action cache entry_key}
                entry_key (Base.logical_name dep) entry
                {outputs = {sig_path = stem ^ ".sig", sml_path = stem ^ ".sml", data_path = stem ^ ".dat"},
                 install_extra = fn _ => (), write_manifests = manifests})
            end
          fun abandon why = raise LocalBuild.AheadAbandoned why
          fun arrive dep =
            let
              val dep_key = input_key dep
              fun select (Control.ParentOutline {input_key, outline_key}) =
                    if input_key = dep_key then SOME (SOME outline_key) else NONE
                | select (Control.ParentFinal key) = if key = dep_key then SOME NONE else NONE
                | select _ = NONE
              fun available parent = not (is_loaded parent) orelse
                isSome (Binarymap.peek (!arrivals, Plan.key parent))
              fun install outline =
                let
                  val _ =
                    if Option.isSome outline andalso outline <> SOME (Modules.outline_action_key dep_key)
                    then raise Options.Error "unexpected parent outline key" else ()
                  val staged = stem_at loaded_dir dep
                  val stem = stem_at ahead_dir dep
                  fun dat_path parent = LocalBuild.view_stem view (Base.load_stem parent) ^ ".dat"
                  val _ =
                    (restore_snapshot dep (getOpt (outline, dep_key)) staged;
                     if Actions.dat_parent_hashes_match_at (Storage.new_file_hash_cache ()) plan dep (staged ^ ".dat") dat_path
                     then () else abandon ("parent outputs changed for " ^ Base.logical_name dep))
                    handle e => abandon ("could not load " ^ Base.logical_name dep ^ ": " ^ Schedule.build_error_message e)
                  fun copy suffix =
                    let val path = stem ^ suffix
                    in Base.copy_binary (staged ^ suffix) path; Base.place_root_object path end
                in
                  List.app copy [".sig", ".sml", ".dat"];
                  arrivals := Binarymap.insert (!arrivals, Plan.key dep, isSome outline);
                  staged
                end
            in
              if List.all available (Actions.project_theory_deps plan dep)
              then Option.map install (Control.take control select) else NONE
            end
          fun settle dep =
            case Binarymap.peek (!arrivals, Plan.key dep) of
                NONE => Deps.await_final dependencies dep before Deps.restore_final dependencies dep
              | SOME false => (Deps.restore_final dependencies dep; Time.zeroTime)
              | SOME true =>
                  let
                    val waited = Deps.await_final dependencies dep
                    val reason =
                      (Deps.restore_final dependencies dep; LocalBuild.outline_mismatch root home ahead_dir dep)
                      handle e => (check (); SOME (Schedule.build_error_message e))
                  in
                    Option.app (fn why => abandon ("outline for " ^ Base.logical_name dep ^
                                                   " differs from its final export: " ^ why)) reason;
                    waited
                  end

          fun load_wait dep =
            let
              val name = Path.file (stem_at ahead_dir dep)
              fun stamp prefix = SOME (OS.FileSys.modTime (Path.concat (ahead_dir, prefix ^ name)))
                handle OS.SysErr _ => NONE
            in
              case (stamp "waiting-", stamp "arrived-") of
                  (SOME waiting, SOME arrived) =>
                    if Time.> (arrived, waiting) then Time.- (arrived, waiting) else Time.zeroTime
                | _ => Time.zeroTime
            end

          fun build_libraries () =
            List.app (fn dep =>
              if not (theory dep) andalso isSome (Binarymap.peek (library_views, Base.load_stem dep))
              then LocalBuild.build_outline project plan view library_dir dep else ()) deps
          fun confirm stage =
            let
              fun sum measure deps = Time.toMilliseconds
                (List.foldl (fn (dep, elapsed) => Time.+ (elapsed, measure dep)) Time.zeroTime deps)
              val final_wait_ms = sum settle pending
              val _ = check ()
              val dat = Storage.staged_theory_file stage (Base.logical_name node) ".dat"
            in
              if Actions.dat_parent_hashes_match (Storage.new_file_hash_cache ()) plan node dat
              then {load_wait_ms = sum load_wait late_nodes, final_wait_ms = final_wait_ms}
              else abandon "staged theory no longer matches its final parents"
            end
          fun unconfirmed () = List.exists #2 (Binarymap.listItems (!arrivals))
        in
          body {home = home, name = attempt, ahead_dir = ahead_dir, stand_in = stem_at ahead_dir,
                view = view, build_libraries = build_libraries, arrive = arrive, confirm = confirm,
                unconfirmed = unconfirmed}
        end
    in
      (run () before Base.remove_tree home) handle e => (Base.remove_tree home; raise e)
    end

  fun home (attempt : t) = #home attempt
  fun name (attempt : t) = #name attempt
  fun ahead_dir (attempt : t) = #ahead_dir attempt
  fun stand_in (attempt : t) = #stand_in attempt
  fun view (attempt : t) = #view attempt
  fun build_libraries (attempt : t) = #build_libraries attempt ()
  fun arrive (attempt : t) = #arrive attempt
  fun confirm (attempt : t) = #confirm attempt
  fun unconfirmed (attempt : t) = #unconfirmed attempt ()
end

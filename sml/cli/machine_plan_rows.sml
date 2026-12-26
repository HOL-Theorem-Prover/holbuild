(* The rows of a machine plan, rendered from a build plan.  A full plan renders
   all its nodes, a dependency edit the edited and new ones. *)
structure HolbuildMachinePlanRows : sig
  type paths =
    {absolute : string -> string, display : string -> string,
     file : string -> string -> HolbuildMachinePlanRecords.file option}
  type context =
    {project : HolbuildProject.t, options : HolbuildBuildExecProofSetup.build_options, tc : HolbuildToolchain.t,
     plan : HolbuildBuildPlan.t, theory_key : string, paths : paths,
     source_hash : HolbuildBuildPlan.node -> string,
     facts : HolbuildBuildPlan.node -> HolbuildMachinePlanRecords.facts option}
  type entry =
    {key : string, input_key : string, self_input_key : string, edges : string list, timeout : string option}
  type closure =
    {lines : string list, timeouts : string list, libraries : (string * string) list, edges : int list}
  exception Fallback of string * string
  val fallback : string -> string -> 'a
  val escapes : string -> bool
  val path_from : string -> string -> string
  val paths : {source_root : string, holdir : string} -> paths
  val dependency_facts : HolbuildDependencies.analysis -> string list list
  val source : context -> (string -> string) -> HolbuildBuildPlan.node -> HolbuildMachinePlanRecords.source
  val dependency_rows : context -> {jobs : int, source : HolbuildBuildPlan.node -> HolbuildMachinePlanRecords.source} ->
    HolbuildBuildPlan.node list -> HolbuildPlanDeps.row list * HolbuildPlanDeps.checkout list
  val closure_chunks : int -> ((int * unit -> unit) -> 'a -> unit -> unit) -> (int list -> 'b) -> 'a -> 'b list
  (* ENTRIES come after their dependencies. *)
  val closures : entry list -> unit -> string -> closure
  (* An old row with the keys its inputs have now. *)
  val rekey_source : (string -> string) -> HolbuildMachinePlanRecords.facts option -> HolbuildMachinePlanRecords.source ->
    HolbuildMachinePlanRecords.source
  val rekey_theory : {source : HolbuildMachinePlanRecords.source, deps_key : string, dependency_timeouts : string option,
                      libraries : (string * string) list, edges : int list} ->
    HolbuildMachinePlanRecords.theory -> HolbuildMachinePlanRecords.theory
  val theory : context ->
    {git : string, load_index_key : string option, plan_deps_key : HolbuildBuildPlan.node -> string option option,
     keys : (string, string) Binarymap.dict, targets : string list} ->
    HolbuildMachinePlanRecords.source * closure -> HolbuildBuildPlan.node -> HolbuildMachinePlanRecords.theory
end =
struct
  structure Records = HolbuildMachinePlanRecords
  structure Descriptor = HolbuildTheoryDescriptor
  structure Plan = HolbuildBuildPlan
  structure Base = HolbuildBuildExecBase
  structure Proof = HolbuildBuildExecProofSetup
  structure Actions = HolbuildBuildExecTheoryActions
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure Cache = HolbuildBuildExecTheoryCache
  structure PlanDeps = HolbuildPlanDeps
  structure Path = OS.Path

  type paths =
    {absolute : string -> string, display : string -> string, file : string -> string -> Records.file option}
  type context =
    {project : HolbuildProject.t, options : Proof.build_options, tc : HolbuildToolchain.t, plan : Plan.t,
     theory_key : string, paths : paths, source_hash : Plan.node -> string, facts : Plan.node -> Records.facts option}
  type entry =
    {key : string, input_key : string, self_input_key : string, edges : string list, timeout : string option}
  type closure =
    {lines : string list, timeouts : string list, libraries : (string * string) list, edges : int list}

  exception Fallback of string * string
  fun fallback reason path = raise Fallback (reason, path)

  fun escapes path = List.exists (fn arc => arc = "..") (#arcs (Path.fromString path))

  fun relative path =
    let val normalized = Path.mkCanonical path
    in
      if Path.isAbsolute normalized orelse normalized = "." orelse escapes normalized then
        raise HolbuildCliOptions.Error ("plan cannot represent path " ^ HolbuildHash.quote path)
      else normalized
    end

  fun path_from root path =
    let val rel = Path.mkRelative {path = path, relativeTo = root}
    in if escapes rel then path else rel end

  fun paths {source_root, holdir} : paths =
    let
      val hol_prefix = Path.mkCanonical holdir ^ "/"
      fun absolute path = Path.mkCanonical (Path.mkAbsolute {path = path, relativeTo = source_root})
      val display = path_from source_root
      fun file path sha256 =
        let val abs = absolute path
        in if String.isPrefix hol_prefix abs then NONE else SOME {path = display abs, sha256 = sha256} end
    in {absolute = absolute, display = display, file = file} end

  fun dependency_facts ({deps = {loads, uses, extra_deps, extra_outputs, holdep_mentions}, headers}
                        : HolbuildDependencies.analysis) =
    [loads, uses, extra_deps, extra_outputs, holdep_mentions, headers]

  fun source ({project, options, plan, theory_key, paths = {file, ...}, source_hash, facts, ...} : context) input_key_of =
    let
      val config = Actions.build_config_lines_for_node options project
      fun row node : Records.source =
        let
          val {inputs, ...} = Actions.planned_theory_inputs plan node
          val template = Plan.action_template plan config theory_key node
          val input_lines = Plan.action_extra_input_lines plan node
          val {input_key, self_input_key} = Plan.action_keys_from_template template
            {inputs = input_lines, source_hash = source_hash node, input_key_of = input_key_of}
          val kind =
            case #kind (Plan.source_of node) of
                HolbuildSourceIndex.TheoryScript => "theory"
              | HolbuildSourceIndex.Sml => "sml"
              | HolbuildSourceIndex.Sig => "sig"
        in
          {key = Plan.key node, kind = kind, facts = facts node,
           extra_inputs = List.mapPartial (fn {from, ...} => file from (Plan.snapshot_input_hash plan from)) inputs,
           edges = map Plan.key (Plan.direct_project_deps plan node),
           template = template, input_lines = input_lines, input_key = input_key, self_input_key = self_input_key}
        end
    in row end

  fun dependency_rows ({project, options, tc, plan, source_hash, ...} : context) {jobs, source} =
    let val policy = Actions.checkpoint_policy_for_node options project
    in
      PlanDeps.source_rows
        {jobs = jobs, root = Base.project_artifact_root project, holdir = #holdir tc, plan = plan,
         source_hash = source_hash, source = source, timeout = Cache.timeout_text o Proof.tactic_timeout o policy,
         trace = Proof.trknl_enabled o policy}
    end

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

  fun closures (entries : entry list) =
    let
      val entries = Vector.fromList entries
      val size = Vector.length entries
      val ids = Vector.foldli (fn (id, {key, ...}, table) => Binarymap.insert (table, key, id))
        (Binarymap.mkDict String.compare) entries
      fun id_of key = Binarymap.find (ids, key)
      val successors = Vector.map (map id_of o #edges) entries
      fun is_theory id = isSome (#timeout (Vector.sub (entries, id)))
      (* A theory's edges name theories by position among the theories, looking through libraries. *)
      val ordinals = Array.array (size, NONE)
      val _ = Vector.foldli (fn (id, _, n) =>
        if is_theory id then (Array.update (ordinals, id, SOME n); n + 1) else n) 0 entries
      val theory_edges = Array.array (size, [])
      fun through dep =
        case Array.sub (ordinals, dep) of SOME n => [n] | NONE => Array.sub (theory_edges, dep)
      val _ = Vector.appi (fn (id, deps) => Array.update (theory_edges, id,
        Binaryset.listItems (Binaryset.addList (Binaryset.empty Int.compare, List.concat (map through deps)))))
        successors
      val lines = Vector.map (fn {key, input_key, ...} => Proof.project_input_line key input_key ^ "\n") entries
      fun library id =
        let val {key, self_input_key, timeout, ...} = Vector.sub (entries, id)
        in if isSome timeout then NONE else SOME (key, self_input_key) end
      fun timeout_line id =
        let val {key, timeout, ...} = Vector.sub (entries, id)
        in Option.map (Descriptor.timeout_line key) timeout end
      fun render chunk =
        {lines = String.concat (map (fn id => Vector.sub (lines, id)) chunk),
         timeouts = String.concat (List.mapPartial timeout_line chunk),
         libraries = List.mapPartial library chunk}
    in
      fn () =>
        let val chunks_of = closure_chunks size (Plan.closure_fold size (fn id => Vector.sub (successors, id))) render
        in
          fn key =>
            let
              val id = id_of key
              val chunks = chunks_of (Vector.sub (successors, id))
            in
              {lines = map #lines chunks, timeouts = map #timeouts chunks,
               libraries = List.concat (map #libraries chunks), edges = Array.sub (theory_edges, id)}
            end
        end
    end

  fun rekey_source input_key_of facts ({key, kind, extra_inputs, edges, template, input_lines, ...} : Records.source) =
    let
      val source_hash = case facts of SOME {file = {sha256, ...}, ...} => sha256
                                    | NONE => fallback "toolchain_source_affected" ""
      val {input_key, self_input_key} = Plan.action_keys_from_template template
        {inputs = input_lines, source_hash = source_hash, input_key_of = input_key_of}
    in
      {key = key, kind = kind, facts = facts, extra_inputs = extra_inputs, edges = edges, template = template,
       input_lines = input_lines, input_key = input_key, self_input_key = self_input_key} : Records.source
    end

  fun self_key self libraries = Records.self_key self (map (Records.library_line o #2) libraries)

  fun rekey_theory {source = {input_key, self_input_key, facts, ...} : Records.source, deps_key, dependency_timeouts,
                    libraries, edges}
                   ({key, id, stem, descriptor, preloads, run_contract, target, pipeline, proof_timeout, extra_outputs,
                     require_trace, ...} : Records.theory) : Records.theory =
    let
      fun refreshed text =
        case facts of
            NONE => text
          | SOME {file = {sha256, ...}, ...} =>
              Descriptor.rekey {input_key = input_key, deps_key = deps_key, source_sha256 = sha256,
                                dependency_timeouts = dependency_timeouts} text
    in
      {key = key, id = id, stem = stem, input_key = input_key, self_key = self_key self_input_key libraries,
       deps_key = deps_key, descriptor = Option.map refreshed descriptor, preloads = preloads,
       libraries = map #1 libraries, run_contract = run_contract, target = target, edges = edges, pipeline = pipeline,
       proof_timeout = proof_timeout, extra_outputs = extra_outputs, require_trace = require_trace}
    end

  fun theory ({project, options, tc, plan, theory_key, source_hash, ...} : context)
             {git, load_index_key, plan_deps_key, keys, targets} =
    let
      val root = Base.project_artifact_root project
      val pipeline = LocalBuild.pipeline_enabled options andalso HolbuildToolchain.has_context_tactics tc
      val targets = Binaryset.addList (Binaryset.empty String.compare, targets)
      val policy_of = Actions.checkpoint_policy_for_node options project
      val digest = Proof.dependency_input_digest_for_chunks theory_key
      val descriptor =
        case (load_index_key, PlanDeps.portable_git git) of
            (SOME key, true) =>
              let val describe = Descriptor.from_plan
                    {project = project, plan = plan, tc = tc, toolchain_key = theory_key, load_index_key = key,
                     keys = keys, source_hash = source_hash}
              in fn (node, deps_key, preloads, timeouts, policy) =>
                Option.mapPartial (fn plan_deps_key =>
                  describe {node = node, deps_key = deps_key, preloads = preloads, dependency_timeouts = timeouts,
                            plan_deps_key = plan_deps_key, policy = policy}) (plan_deps_key node)
              end
          | _ => (fn _ => NONE)
    in
      fn ({key, input_key, self_input_key, ...} : Records.source, {lines, timeouts, libraries, edges} : closure) => fn node =>
        let
          val policy = policy_of node
          (* A build that names nothing starts its own targets early too, though they save checkpoints when run plainly.
             A run can't do that with a failure scan. *)
          val early_policy =
            if LocalBuild.pipelinable options project plan node andalso not (isSome (Proof.scan_failures policy))
            then Proof.without_checkpoint_target policy
            else policy
          val preloads = Proof.preload_order_lines plan node
          val deps_key = digest lines preloads
        in
          {key = key, id = Plan.logical_name node, stem = relative (Base.root_relative root (Base.load_stem node)),
           input_key = input_key, self_key = self_key self_input_key libraries, deps_key = deps_key,
           descriptor = descriptor (node, deps_key, preloads, Descriptor.dependency_timeout_key timeouts, policy),
           preloads = preloads, libraries = map #1 libraries, run_contract = Descriptor.run_contract policy,
           target = Binaryset.member (targets, key), edges = edges,
           pipeline = pipeline andalso not (isSome (Base.cache_only_restriction node)) andalso
             LocalBuild.pipelinable_machine_theory early_policy plan node,
           proof_timeout = Proof.tactic_timeout policy, require_trace = Proof.trknl_enabled policy,
           extra_outputs = map relative (Base.source_extra_output_declarations plan node)}
        end
    end
end

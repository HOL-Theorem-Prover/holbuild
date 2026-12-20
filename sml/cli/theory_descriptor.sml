structure HolbuildTheoryDescriptor : sig
  type t
  val version : int
  exception Invalid of string
  type load_index = {key : string, modules : (string * string) list, owners : (string * string) list}
  val plan_load_index : string -> HolbuildBuildPlan.t -> load_index
  val write_load_index : string -> load_index -> unit
  val read_load_index : string -> string -> load_index
  val load_index_key : t -> string
  val extra_output_paths : t -> string list
  type description =
    {roots : HolbuildTheorySources.roots, checkout : string, git_deps : HolbuildTheorySources.git_dep list, action : HolbuildBuildExecBase.theory_action, toolchain_key : string,
     exact_toolchain : string, heap_runtime : string, source_sha256 : string, install_dependencies_first : bool,
     preload_order_lines : string list, dependency_timeouts : string, load_index_key : string,
     policy : HolbuildBuildExecProofSetup.checkpoint_policy,
     input_hash : string -> string, extra_output_path : string -> string, theory_ui : string, theory_uo : string,
     script_uo : string, script_loads : HolbuildBuildExecBase.theory_load list}
  val rekey : {input_key : string, deps_key : string, source_sha256 : string} -> string -> string
  val render : description -> string option
  val dependency_timeout_line : HolbuildBuildExecProofSetup.checkpoint_policy -> HolbuildBuildPlan.node -> string
  val dependency_timeout_key : string list -> string
  val dependency_timeouts : t -> string
  val run_contract : HolbuildBuildExecProofSetup.checkpoint_policy -> string
  val install_dependencies_first : HolbuildBuildPlan.t -> HolbuildBuildPlan.node -> bool
  val from_plan : {project : HolbuildProject.t, plan : HolbuildBuildPlan.t, tc : HolbuildToolchain.t,
                   toolchain_key : string, load_index_key : string option, keys : (string, string) Binarymap.dict} ->
    {node : HolbuildBuildPlan.node, deps_key : string, preloads : string list, dependency_timeouts : string,
     policy : HolbuildBuildExecProofSetup.checkpoint_policy} -> string option
  val read : HolbuildTheorySources.roots -> string -> t
  val git_deps : t -> HolbuildTheorySources.git_dep list
  val verify_dependencies : t -> string list -> string list -> string list -> unit
  val action : t -> HolbuildBuildExecBase.theory_action
  val checkout : t -> string
  val policy : t -> HolbuildBuildExecProofSetup.checkpoint_policy
  val requires_files : t -> bool
  val validate : t -> HolbuildToolchain.t -> string -> unit
  val heap_key : t -> string -> string
  val tool_key : t -> string -> string
  val install_extra_outputs : t -> string -> unit
  val install_manifests : t -> (string -> (string * HolbuildBuildPlan.load_order) option) ->
    {parents : string list, mldeps : string list} -> unit
end =
struct
  structure Base = HolbuildBuildExecBase
  structure Plan = HolbuildBuildPlan
  structure Proof = HolbuildBuildExecProofSetup
  structure Actions = HolbuildBuildExecTheoryActions
  structure Cache = HolbuildBuildExecTheoryCache
  structure Record = HolbuildPlanRecord
  structure Hash = HolbuildHash
  structure Path = OS.Path

  exception Invalid of string
  exception Nonportable
  val version = 2
  val format = "holbuild-theory-descriptor-v" ^ Int.toString version
  val load_format = "holbuild-load-index-v1"
  structure Sources = HolbuildTheorySources
  type load_index = {key : string, modules : (string * string) list, owners : (string * string) list}

  type description =
    {roots : HolbuildTheorySources.roots, checkout : string, git_deps : HolbuildTheorySources.git_dep list, action : HolbuildBuildExecBase.theory_action, toolchain_key : string,
     exact_toolchain : string, heap_runtime : string, source_sha256 : string, install_dependencies_first : bool,
     preload_order_lines : string list, dependency_timeouts : string, load_index_key : string,
     policy : HolbuildBuildExecProofSetup.checkpoint_policy,
     input_hash : string -> string, extra_output_path : string -> string, theory_ui : string, theory_uo : string,
     script_uo : string, script_loads : Base.theory_load list}

  type t =
    {action : Base.theory_action, checkout : string, git_deps : Sources.git_dep list, toolchain_key : string, exact_toolchain : string, heap_runtime : string,
     source_sha256 : string, requires_files : bool, preloads : string list, dependency_timeouts : string, load_index_key : string,
     policy : Proof.checkpoint_policy,
     input_digests : (string * string) list, destinations : (string * string) list,
     theory_ui : string, theory_uo : string, script_uo : string, script_loads : Base.theory_load list}

  fun run_contract_lines (Proof.CheckpointPolicy
        {checkpoint, theorem_checkpoints, checkpoint_saves, checkpoint_target, checkpoint_seconds,
         proof_steps, tactic_timeout, heavy_tactic_timeout, trace_steps, repl_on_failure, trknl,
         promote_preload, check_only, probe_points, goal_differences, ...}) =
    let
      val bool = Proof.bool_text
      val goal_format = if goal_differences then ["goal-differences"] else []
    in
      ["holbuild-run-contract-v1", bool checkpoint, bool theorem_checkpoints,
       bool checkpoint_saves, bool (checkpoint andalso checkpoint_saves andalso checkpoint_target),
       Real.toString checkpoint_seconds, bool proof_steps, Cache.timeout_text tactic_timeout,
       Cache.timeout_text heavy_tactic_timeout, bool trace_steps, bool repl_on_failure, bool trknl,
       bool promote_preload, bool check_only, bool probe_points] @ goal_format
    end

  fun run_contract policy = Hash.string_sha256 (HolbuildKVCodec.render (run_contract_lines policy))

  fun dependency_timeout_line policy node =
    Plan.key node ^ " " ^ Cache.timeout_text (Proof.tactic_timeout policy)

  fun dependency_timeout_key lines =
    Hash.string_sha256 (HolbuildKVCodec.render ("holbuild-dependency-timeouts-v1" :: lines))

  fun portable path = path <> "." andalso Sources.portable path

  fun load_body modules owners =
    let fun rows tag entries = String.concat (map (fn (name, row) => Record.line tag ["", name] ^ row) entries)
    in rows "M" modules ^ rows "S" owners end

  fun load_key body = Hash.string_sha256 (load_format ^ "\n" ^ body)

  fun write_load_index path ({key, modules, owners} : load_index) =
    HolbuildFileUtil.write_text_atomic path (load_format ^ "\n" ^ key ^ "\n" ^ load_body modules owners)

  fun read_load_index path expected =
    let
      fun invalid () = raise Invalid "invalid theory load index"
      val text = HolbuildFileUtil.read_regular_text path
      val header = load_format ^ "\n" ^ expected ^ "\n"
      val _ = if String.isPrefix header text then () else invalid ()
      val body = String.extract (text, size header, NONE)
      val _ = if load_key body = expected then () else invalid ()
      fun parse (["M", name] :: (row as ["L", _, _, _, _, _]) :: rest) modules owners =
            parse rest ((name, Record.line "" row) :: modules) owners
        | parse (["S", name] :: (row as ["O", _, _]) :: rest) modules owners =
            parse rest modules ((name, Record.line "" row) :: owners)
        | parse (["S", name] :: ["X"] :: rest) modules owners = parse rest modules ((name, "X\n") :: owners)
        | parse [[""]] modules owners = {key = expected, modules = rev modules, owners = rev owners}
        | parse _ _ _ = invalid ()
    in parse (Record.lines_fields body) [] [] end

  fun plan_load_index root plan : load_index =
    let
      val roots = {root = root, holdir = Plan.holdir plan}
      val nodes = Plan.universe_nodes plan
      val names = Binaryset.listItems (Binaryset.addList (Binaryset.empty String.compare, map Base.logical_name nodes))
      fun entry name =
        Option.map (fn (stem, {tier, package, dir, file}) =>
          (Record.check_text name, Record.line "L" ("" :: map Record.check_text
            [Base.root_relative root stem, Int.toString tier, package, dir, file])))
          (Cache.plan_load_stem plan name)
      fun owner (node, acc) =
        if HolbuildNames.is_theory_source (Plan.source_of node) then
          let
            val row = Record.line "O" ("" :: map (Record.check_text o Sources.encode roots)
                        [Base.source_file node, Plan.extra_output_path node "."])
              handle Sources.Invalid _ => "X\n"
          in Binarymap.insert (acc, Base.extra_output_owner_key (Base.extra_output_owner node), row) end
        else acc
      val modules = List.mapPartial entry names
      val owners = Binarymap.listItems (List.foldl owner (Binarymap.mkDict String.compare) nodes)
      val key = load_key (load_body modules owners)
    in {key = key, modules = modules, owners = owners} end

  fun install_dependencies_first plan node =
    case List.find (fn pkg => HolbuildProject.package_name pkg = Base.package node)
                   (Plan.analysis_packages (Plan.analysis_state plan)) of
        NONE => true
      | SOME pkg => HolbuildProject.package_install_dependencies_first pkg

  fun key_line input_key deps_key source_sha256 inputs_key timeouts load_index =
    Record.line "K" ["", input_key, deps_key, source_sha256, inputs_key, timeouts, load_index]

  fun render ({roots as {root, ...}, checkout, git_deps, action, toolchain_key, exact_toolchain, heap_runtime, source_sha256,
               install_dependencies_first, preload_order_lines, dependency_timeouts, load_index_key, policy, input_hash, extra_output_path,
               theory_ui, theory_uo, script_uo, script_loads} : description) =
    let
      val {sig_path, sml_path, data_path} = #outputs action
      val checked = map Record.check_text
      val relative = Sources.encode roots
      fun extra name = Record.parts [name, relative (extra_output_path name)]
      fun input {path, from} =
        if portable path then Record.parts [path, relative from, input_hash from]
        else raise Nonportable
      fun loads entries = Record.items (map Base.theory_load_key_line entries)
      val checkout_row =
        if checkout = root then ""
        else Record.line "C" ["", Record.check_text (Path.mkRelative {path = checkout, relativeTo = root})]
    in
      SOME (String.concat
        [format ^ "\n", Record.line "T" ["", toolchain_key, exact_toolchain, heap_runtime],
         key_line (#input_key action) (#deps_key action) source_sha256 (getOpt (#inputs_key action, ""))
                  dependency_timeouts load_index_key,
         checkout_row,
         Record.line "N" ("" :: checked [#package action, #logical action, #relative_path action,
                      relative (#source_file action), #source_name action, #script_dir action,
                      Proof.bool_text install_dependencies_first]),
         Record.line "P" ["", Record.items (run_contract_lines policy)],
         Record.line "G" ["", Record.items (map (Record.parts o Sources.git_fields) git_deps)],
         Record.line "L" ["", Record.items preload_order_lines, loads (#loads action), loads script_loads],
         Record.line "I" ["", Record.items (map input (#inputs action))],
         Record.line "O" ("" :: checked [sig_path, sml_path, data_path, relative theory_ui, relative theory_uo, relative script_uo] @
                          [Record.items (map extra (#extra_outputs action))]),
         "E\n"])
    end handle Nonportable => NONE | Record.Unencodable _ => NONE | Sources.Invalid _ => NONE

  fun from_plan {project, plan, tc, toolchain_key, load_index_key, keys} =
    let
      val root = Base.project_artifact_root project
      val roots = {root = root, holdir = #holdir tc}
      fun add (pkg, acc) = Binarymap.insert (acc, HolbuildProject.package_name pkg, Sources.package pkg)
      val packages = List.foldl add (Binarymap.mkDict String.compare)
        (Plan.analysis_packages (Plan.analysis_state plan))
      val needs_packages = List.exists (fn (_, Sources.Local) => false | _ => true) (Binarymap.listItems packages)
      val empty = (true, Binarymap.mkDict String.compare)
      val packages_by_node =
        if not needs_packages then Vector.fromList []
        else
          let
            val all = Plan.selected_nodes plan
            val rows = Array.array (length all, empty)
            val id = Plan.plan_node_id plan
            fun merge ((ok1, left), (ok2, right)) =
              (ok1 andalso ok2, List.foldl (fn ((key, dep), git) => Binarymap.insert (git, key, dep))
                left (Binarymap.listItems right))
            fun node dep =
              let
                val own =
                  case Binarymap.peek (packages, Base.package dep) of
                      SOME Sources.Unsupported => (false, #2 empty)
                    | SOME (Sources.Git (info as {name, ...})) =>
                        (true, Binarymap.insert (#2 empty, name, info))
                    | _ => empty
                val inherited = List.foldl (fn (parent, acc) => merge (acc, Array.sub (rows, id parent)))
                  own (Plan.direct_project_deps plan dep)
              in Array.update (rows, id dep, inherited) end
            val _ = List.app node all
          in Array.vector rows end
      fun package_set node =
        if needs_packages then Vector.sub (packages_by_node, Plan.plan_node_id plan node) else empty
      val exact_toolchain = Base.exact_toolchain_key tc
      val heap_runtime = Proof.heap_runtime_identity ()
      fun describe {node, deps_key, preloads, dependency_timeouts, policy} =
        case load_index_key of
            NONE => NONE
          | SOME key =>
              if isSome (Base.cache_only_restriction node) then NONE
              else
                let
                  val {theory_ui, theory_uo, script_uo, ...} = Base.theory_outputs node
                  val (supported, git) = package_set node
                in
                  if not supported then NONE
                  else render {roots = roots, checkout = #root project, git_deps = map #2 (Binarymap.listItems git),
                          action = Actions.theory_action_from_planned_inputs root plan keys toolchain_key deps_key node,
                          toolchain_key = toolchain_key, exact_toolchain = exact_toolchain, heap_runtime = heap_runtime,
                          source_sha256 = Plan.source_hash plan node, install_dependencies_first = install_dependencies_first plan node,
                          preload_order_lines = preloads, dependency_timeouts = dependency_timeouts, load_index_key = key, policy = policy,
                          input_hash = Plan.snapshot_input_hash plan,
                          extra_output_path = Plan.extra_output_path node, theory_ui = theory_ui, theory_uo = theory_uo,
                          script_uo = script_uo, script_loads = Cache.theory_script_loads plan node (Base.root_relative root o Base.load_stem)}
                end
    in describe end

  fun bad field = raise Invalid ("invalid theory descriptor " ^ field)
  fun rekey {input_key, deps_key, source_sha256} text =
    let
      val lines = String.fields (fn c => c = #"\n") text
    in
      case lines of
          version :: toolchain :: keys :: rest =>
            (case Record.fields_on #"\001" keys of
                 ["K", _, _, _, inputs_key, timeouts, load_index] =>
                   if version = format then
                     version ^ "\n" ^ toolchain ^ "\n" ^
                     key_line input_key deps_key source_sha256 inputs_key timeouts load_index ^
                     String.concatWith "\n" rest
                   else bad "format"
               | _ => bad "keys")
        | _ => bad "format"
    end

  fun digest value = if Hash.valid_sha256 value then value else bad "digest"
  fun relative value = if portable value then value else bad "path"
  fun basename value = if Path.file value = value then relative value else bad "name"

  fun read_policy lines =
    let
      fun b "true" = true
        | b "false" = false
        | b _ = bad "run contract boolean"
      fun time value =
        case Real.fromString value of
            SOME n => if Real.isFinite n andalso n >= 0.0 then n else bad "run contract time"
          | NONE => bad "run contract time"
      fun timeout "none" = NONE
        | timeout value = SOME (time value)
      val policy =
        case lines of
            "holbuild-run-contract-v1" :: checkpoint :: theorems :: saves :: target :: seconds ::
            steps :: normal :: heavy :: trace :: repl :: trknl :: promote :: check_only :: probes :: goal_format =>
              Proof.CheckpointPolicy
                {checkpoint = b checkpoint, theorem_checkpoints = b theorems,
                 checkpoint_saves = b saves, checkpoint_target = b target, checkpoint_seconds = time seconds,
                 proof_steps = b steps, tactic_timeout = timeout normal, heavy_tactic_timeout = timeout heavy, scan_failures = NONE,
                 trace_steps = b trace, repl_on_failure = b repl, trknl = b trknl,
                 promote_preload = b promote, check_only = b check_only, probe_points = b probes,
                 goal_differences = (case goal_format of
                     [] => false
                   | ["goal-differences"] => true
                   | _ => bad "run contract goal format")}
          | _ => bad "run contract"
    in if run_contract_lines policy = lines then policy else bad "run contract" end

  fun read (roots as {root, ...} : Sources.roots) path : t =
    let
      val text = Base.read_text path
        handle IO.Io _ => raise Invalid "theory descriptor is unavailable"
             | OS.SysErr _ => raise Invalid "theory descriptor is unavailable"
      val absolute = Sources.resolve roots
      fun load line =
        let val (kind, suffix) = Substring.position " " (Substring.full line)
            val value = Substring.string (Substring.triml 1 suffix)
        in case Substring.string kind of
               "theory" => Base.LoadTheory (basename value)
             | "library" => Base.LoadLibrary (basename value)
             | "object" => Base.LoadObject (relative value)
             | _ => bad "load"
        end
      fun input entry =
        case Record.split_parts entry of
            [path, from, hash] => ({path = relative path, from = absolute from}, digest hash)
          | _ => bad "input"
      val split = Record.split_items
      val (checkout, rows) =
        case Record.lines_fields text of
            version :: toolchain :: keys :: ["C", path] :: rows =>
              if path = "" orelse Path.isAbsolute path orelse Path.mkCanonical path <> path then bad "checkout"
              else (Path.mkAbsolute {path = path, relativeTo = root}, version :: toolchain :: keys :: rows)
          | rows => (root, rows)
    in
      case rows of
          [[version], ["T", toolchain_key, exact_toolchain, heap_runtime],
           ["K", input_key, deps_key, source_sha256, inputs_key, dependency_timeouts, load_index_key],
           ["N", package, logical, relative_path, source_file, source_name, script_dir, install],
           ["P", policy], ["G", git], ["L", preloads, loads, script_loads], ["I", inputs],
           ["O", sig_path, sml_path, data_path, theory_ui, theory_uo, script_uo, extras], ["E"], [""]] =>
            let
              val _ = if version = format then () else bad "format"
              val script_dir = if script_dir = "" orelse script_dir = "." then script_dir else relative script_dir
              fun output entry =
                case Record.split_parts entry of
                    [name, dst] => (ignore (relative (Path.mkCanonical (Base.in_root script_dir name)));
                                    (name, absolute dst))
                  | _ => bad "extra output"
              val inputs = map input (split inputs)
              val destinations = map output (split extras)
            in
              {action = {input_key = digest input_key, deps_key = digest deps_key,
                         inputs_key = if inputs_key = "" then NONE else SOME (digest inputs_key),
                         package = basename package, logical = basename logical, relative_path = relative relative_path,
                         source_file = absolute source_file, source_name = source_name, script_dir = script_dir,
                         inputs = map #1 inputs, loads = map load (split loads),
                         outputs = {sig_path = relative sig_path, sml_path = relative sml_path, data_path = relative data_path},
                         extra_outputs = map #1 destinations},
               checkout = checkout, git_deps = map (Sources.git_dep o Record.split_parts) (split git), toolchain_key = digest toolchain_key, exact_toolchain = digest exact_toolchain,
               heap_runtime = digest heap_runtime, source_sha256 = digest source_sha256,
               requires_files = (case install of "true" => true | "false" => false | _ => bad "dependency policy"),
               preloads = split preloads, dependency_timeouts = digest dependency_timeouts, load_index_key = digest load_index_key,
               policy = read_policy (split policy),
               input_digests = map (fn ({from, ...}, hash) => (from, hash)) inputs,
               destinations = destinations, theory_ui = absolute theory_ui, theory_uo = absolute theory_uo,
               script_uo = absolute script_uo, script_loads = map load (split script_loads)}
            end
        | _ => bad "rows"
    end handle Sources.Invalid detail => raise Invalid detail

  fun action (descriptor : t) = #action descriptor
  fun checkout (descriptor : t) = #checkout descriptor
  fun git_deps (descriptor : t) = #git_deps descriptor

  fun verify_dependencies (descriptor : t) project_lines preloads timeout_lines =
    if preloads = #preloads descriptor andalso
       Proof.dependency_input_digest_for_order (#toolchain_key descriptor) project_lines preloads
         = #deps_key (#action descriptor) andalso dependency_timeout_key timeout_lines = #dependency_timeouts descriptor
    then ()
    else raise Invalid "theory dependency table differs from the descriptor"

  fun policy (descriptor : t) = #policy descriptor
  fun requires_files (descriptor : t) = #requires_files descriptor
  fun dependency_timeouts (descriptor : t) = #dependency_timeouts descriptor
  fun load_index_key (descriptor : t) = #load_index_key descriptor
  fun extra_output_paths (descriptor : t) = map #2 (#destinations descriptor)

  fun validate (descriptor : t) tc source_sha256 =
    let
      fun verify (path, expected) =
        let val actual = Hash.file_sha256 path
              handle IO.Io _ => raise Invalid "declared extra input is unavailable"
                   | OS.SysErr _ => raise Invalid "declared extra input is unavailable"
        in if actual = expected then () else raise Invalid "declared extra input changed" end
    in
      if Base.exact_toolchain_key tc <> #exact_toolchain descriptor orelse
         Proof.heap_runtime_identity () <> #heap_runtime descriptor then raise Invalid "theory descriptor toolchain changed"
      else if source_sha256 <> #source_sha256 descriptor then raise Invalid "theory descriptor source changed"
      else List.app verify (#input_digests descriptor)
    end

  fun heap_key (descriptor : t) output_key =
    Proof.dependency_output_digest (#toolchain_key descriptor) (#preloads descriptor) output_key

  fun tool_key (descriptor : t) name =
    HolbuildActionAuxKeys.tool_cache_key (#toolchain_key descriptor) (#deps_key (#action descriptor)) name

  fun install_extra_outputs (descriptor : t) stage =
    List.app (fn (name, dst) => Base.install_staged_extra_output (Base.staged_extra_output_path stage name) dst)
      (#destinations descriptor)

  fun install_manifests (descriptor : t) resolve metadata =
    let val {source_file, outputs = {sig_path, sml_path, ...}, ...} = #action descriptor
        val root = OS.FileSys.getDir ()
        fun script_load (Base.LoadObject stem) = Base.in_root root stem
          | script_load load = Base.load_name load
    in
      Base.write_object_manifest (#theory_ui descriptor) [Base.in_root root sig_path];
      Base.write_object_manifest (#theory_uo descriptor)
        (Cache.generated_theory_loads resolve metadata @ [Base.in_root root sml_path]);
      Base.write_object_manifest (#script_uo descriptor) (map script_load (#script_loads descriptor) @ [source_file])
    end
end

structure HolbuildTheoryDescriptor : sig
  type t
  type unresolved = {logical : string, input_key : string,
    policy : HolbuildBuildExecProofSetup.checkpoint_policy, resolve : string option -> t}
  exception Invalid of string
  type load_index = {key : string, modules : (string * string) list, owners : (string * string) list}
  val plan_load_index : int -> {root : string, holdir : string} -> HolbuildBuildPlan.t -> load_index
  val load_index_key : t -> string
  val extra_output_paths : t -> string list
  val version : int
  val encode_path : {root : string, holdir : string} -> string -> string option
  val encode_output_path : {root : string, holdir : string} -> string -> string option
  val is_toolchain_path : string -> bool
  val resolve_path : {root : string, holdir : string option} -> string -> string
  val load_index_text : load_index -> string
  val read_load_index : string -> string -> load_index
  type load_table
  val load_table : load_index -> load_table
  val read_load_table : string -> string -> load_table
  val write_load_table : string -> load_table -> unit
  val module_load : load_table -> string -> (string * HolbuildBuildPlan.load_order) option
  val owner_paths : load_table -> string -> {script : string, dir : string} option
  val dependency_context : t -> {toolchain_key : string, preloads : string list, plan_deps_key : string option}
  val module_stem : string -> string
  val rekey : {input_key : string, deps_key : string, source_sha256 : string, dependency_timeouts : string option} ->
    string -> string
  val dependency_timeout_line : HolbuildBuildExecProofSetup.checkpoint_policy -> HolbuildBuildPlan.node -> string
  val timeout_line : string -> string -> string
  val dependency_timeout_key : string list -> string
  val dependency_timeouts : t -> string
  val run_contract : HolbuildBuildExecProofSetup.checkpoint_policy -> string
  val install_dependencies_first : HolbuildBuildPlan.t -> HolbuildBuildPlan.node -> bool
  val from_plan : {project : HolbuildProject.t, plan : HolbuildBuildPlan.t, tc : HolbuildToolchain.t,
                   toolchain_key : string, load_index_key : string, keys : (string, string) Binarymap.dict,
                   source_hash : HolbuildBuildPlan.node -> string} ->
    {node : HolbuildBuildPlan.node, deps_key : string, preloads : string list, dependency_timeouts : string,
     plan_deps_key : string option,
     policy : HolbuildBuildExecProofSetup.checkpoint_policy} -> string option
  val read : string option -> string -> t
  val read_unresolved : string -> unresolved
  val action : t -> HolbuildBuildExecBase.theory_action
  val checkout : t -> string
  val policy : t -> HolbuildBuildExecProofSetup.checkpoint_policy
  val requires_files : t -> bool
  val validate_inputs : t -> HolbuildToolchain.t -> unit
  val validate_staged_inputs : t -> string -> unit
  val validate : t -> HolbuildToolchain.t -> string -> unit
  val confirmed_key : t -> {path : string, sha256 : string, source_sha256 : string} -> string
  val heap_key : t -> string -> string
  val tool_key : t -> string -> string
  val remove_failed_outputs : t -> unit
  val install_extra_outputs : t -> {input_key : string, stage : string} -> unit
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
  fun bad field = raise Invalid ("invalid theory descriptor " ^ field)
  type load_index = {key : string, modules : (string * string) list, owners : (string * string) list}

  type description =
    {root : string, holdir : string, checkout : string, action : HolbuildBuildExecBase.theory_action, toolchain_key : string,
     exact_toolchain : string, heap_runtime : string, source_sha256 : string, install_dependencies_first : bool,
     preload_order_lines : string list, dependency_timeouts : string, load_index_key : string,
     plan_deps_key : string option,
     policy : HolbuildBuildExecProofSetup.checkpoint_policy,
     input_hash : string -> string, extra_output_path : string -> string, theory_ui : string, theory_uo : string,
     script_uo : string, script_loads : Base.theory_load list}

  type t =
    {text : string, action : Base.theory_action, checkout : string, toolchain_key : string, exact_toolchain : string, heap_runtime : string,
     source_sha256 : string, requires_files : bool, preloads : string list, dependency_timeouts : string, load_index_key : string,
     policy : Proof.checkpoint_policy, plan_deps_key : string option,
     input_digests : ({path : string, from : string} * string) list, destinations : (string * string) list,
     theory_ui : string, theory_uo : string, script_uo : string, script_loads : Base.theory_load list}

  type unresolved = {logical : string, input_key : string, policy : Proof.checkpoint_policy,
    resolve : string option -> t}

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

  (* With its newline, so that joined lines hash as the lines do. *)
  fun timeout_line key timeout = String.concat [key, " ", timeout, "\n"]

  fun dependency_timeout_line policy node =
    timeout_line (Plan.key node) (Cache.timeout_text (Proof.tactic_timeout policy))

  fun dependency_timeout_key lines =
    HolbuildToolchain.hash_chunks ("holbuild-dependency-timeouts-v1\n" :: lines)

  fun portable path =
    path <> "" andalso Path.mkCanonical path = path andalso not (Path.isAbsolute path) andalso
    path <> "." andalso not (List.exists (fn arc => arc = "..") (#arcs (Path.fromString path)))

  val holdir_prefix = "$HOLDIR/"
  val is_toolchain_path = String.isPrefix holdir_prefix

  fun relative value = if portable value then value else bad "path"

  fun physical_path path = OS.FileSys.fullPath path handle OS.SysErr _ => path

  fun encode_path_with follow {root, holdir} =
    let
      fun beneath base =
        let
          val base = Path.mkCanonical base
          val prefix = if base = "/" then base else base ^ "/"
        in
          fn path =>
            if path = base then SOME "."
            else if String.isPrefix prefix path then SOME (String.extract (path, size prefix, NONE)) else NONE
        end
      val beneath_holdir = beneath holdir
      val beneath_physical_holdir = beneath (physical_path holdir)
      val beneath_root = beneath root
      fun encode path =
        let val lexical = Path.mkCanonical path
        in
          case beneath_holdir lexical of
              SOME rel => SOME (holdir_prefix ^ rel)
            | NONE =>
                (case beneath_physical_holdir (Path.mkCanonical (follow path)) of
                     SOME rel => SOME (holdir_prefix ^ rel)
                   | NONE =>
                       (case beneath_root lexical of
                            SOME rel => if is_toolchain_path rel then NONE else SOME rel
                          | NONE => NONE))
        end
    in encode end

  fun encode_path paths =
    let val full_path = HolbuildFileUtil.full_paths ()
    in encode_path_with (fn path => full_path path handle OS.SysErr _ => path) paths end
  fun encode_output_path paths = encode_path_with (fn path => path) paths

  fun resolve_path {root, holdir} value =
    if is_toolchain_path value then
      case holdir of
          NONE => bad "path requires --holdir"
        | SOME dir =>
            let val rel = String.extract (value, size holdir_prefix, NONE)
            in if rel = "." then dir else Base.in_root dir (relative rel) end
    else if value = "." then root else Base.in_root root (relative value)

  val load_index_format = "holbuild-plan-load-index-v1"

  fun index_text modules owners =
    let fun rows tag entries = String.concat (map (fn (name, row) => Record.line tag ["", name] ^ row) entries)
    in load_index_format ^ "\n" ^ rows "M" modules ^ rows "S" owners end

  fun load_index_text ({modules, owners, ...} : load_index) = index_text modules owners

  (* The text of a load index, whose digest is its key. *)
  type load_table = string
  val load_table = load_index_text

  fun read_load_table key path =
    let val text = HolbuildFileUtil.read_regular_text path
    in
      if Hash.string_sha256 text <> key then bad "load index digest mismatch"
      else if String.isPrefix (load_index_format ^ "\n") text then text
      else bad "load index format"
    end
    handle IO.Io _ => bad "load index is unavailable"
         | OS.SysErr _ => bad "load index is unavailable"

  val write_load_table = HolbuildFileUtil.write_text_atomic

  (* The fields of the row for NAME among the rows of TAG, by binary search.
     Each row is a line that names it, starting with M or S, and a line of
     fields. index_text puts them in the order of the first lines. *)
  fun table_row text tag name =
    let
      val wanted = tag ^ "\001" ^ name
      fun line_start i = if String.sub (text, i - 1) = #"\n" then i else line_start (i - 1)
      fun line_end i = if String.sub (text, i) = #"\n" then i else line_end (i + 1)
      fun row_start i =
        let val start = line_start i
        in if Char.contains "MS" (String.sub (text, start)) then start else line_start (start - 1) end
      (* LOW and HIGH are starts of rows, or HIGH is the end of TEXT. *)
      fun search low high =
        if low >= high then NONE
        else
          let
            val start = row_start ((low + high) div 2)
            val name_end = line_end start
            val row_end = line_end (name_end + 1)
          in
            case String.compare (wanted, String.substring (text, start, name_end - start)) of
                EQUAL => SOME (Record.fields_on #"\001" (String.substring (text, name_end + 1, row_end - name_end - 1)))
              | LESS => search low start
              | GREATER => search (row_end + 1) high
          end
    in search (size load_index_format + 1) (size text) end

  fun module_load text name =
    case table_row text "M" name of
        NONE => NONE
      | SOME ["L", stem, tier, package, dir, file] =>
          SOME (stem, {tier = Record.parse_int tier, package = package, dir = dir, file = file})
      | SOME _ => bad "load index rows"

  fun owner_paths text owner =
    case table_row text "S" owner of
        NONE => NONE
      | SOME ["O", script, dir] => SOME {script = script, dir = dir}
      | SOME _ => bad "extra-output owner is outside the run root"

  fun read_load_index key path : load_index =
    let
      val text = read_load_table key path
      fun add name row (entries as (previous, _) :: _) =
            if String.compare (previous, name) = LESS then (name, row) :: entries
            else bad "load index names are not in order"
        | add name row [] = [(name, row)]
      fun parse [[""]] modules owners = {key = key, modules = rev modules, owners = rev owners}
        | parse (["M", name] :: ["L", stem, tier, package, dir, file] :: rest) modules owners =
            parse rest (add name (Record.line "L" ["", stem, tier, package, dir, file]) modules) owners
        | parse (["S", name] :: ["O", script, dir] :: rest) modules owners =
            parse rest modules (add name (Record.line "O" ["", script, dir]) owners)
        | parse (["S", name] :: ["X"] :: rest) modules owners =
            parse rest modules (add name "X\n" owners)
        | parse _ _ _ = bad "load index rows"
    in
      parse (tl (Record.lines_fields text)) [] []
    end

  (* The load stem in a module's row of the load index. *)
  fun module_stem row =
    case Record.lines_fields row of
        ["L", stem, _, _, _, _] :: _ => stem
      | _ => bad "load index rows"

  fun plan_load_index jobs (paths as {root, ...}) plan : load_index =
    let
      val nodes = Plan.universe_nodes plan
      val names = Binaryset.listItems (Binaryset.addList (Binaryset.empty String.compare, map Base.logical_name nodes))
      fun entry name =
        Option.map (fn (stem, {tier, package, dir, file}) =>
          (Record.check_text name, Record.line "L" ("" :: map Record.check_text
            [Base.root_relative root stem, Int.toString tier, package, dir, file])))
          (Cache.plan_load_stem plan name)
      fun owner () =
        let
          val encode = encode_path paths
          val encode_output = encode_output_path paths
        in
          fn node =>
            (Base.extra_output_owner_key (Base.extra_output_owner node),
             case (encode (Base.source_file node), encode_output (Plan.extra_output_path node ".")) of
                 (SOME script, SOME dir) => Record.line "O" ("" :: map Record.check_text [script, dir])
               | _ => "X\n")
        end
      val modules = List.mapPartial (fn row => row) (Proof.parallel_map jobs (fn () => entry) names)
      val owners = Proof.parallel_map jobs owner
        (List.filter (HolbuildNames.is_theory_source o Plan.source_of) nodes)
      val owners = Binarymap.listItems
        (List.foldl (fn ((key, row), acc) => Binarymap.insert (acc, key, row)) (Binarymap.mkDict String.compare) owners)
      val key = Hash.string_sha256 (index_text modules owners)
    in {key = key, modules = modules, owners = owners} end

  fun install_dependencies_first plan node =
    case List.find (fn pkg => HolbuildProject.package_name pkg = Base.package node)
                   (Plan.analysis_packages (Plan.analysis_state plan)) of
        NONE => true
      | SOME pkg => HolbuildProject.package_install_dependencies_first pkg

  fun key_line input_key deps_key source_sha256 inputs_key timeouts load_index =
    Record.line "K" ["", input_key, deps_key, source_sha256, inputs_key, timeouts, load_index]

  fun render ({root, holdir, checkout, action, toolchain_key, exact_toolchain, heap_runtime, source_sha256,
               install_dependencies_first, preload_order_lines, dependency_timeouts, load_index_key, plan_deps_key, policy, input_hash, extra_output_path,
               theory_ui, theory_uo, script_uo, script_loads} : description) =
    let
      val {sig_path, sml_path, data_path} = #outputs action
      val checked = map Record.check_text
      val encode = encode_path {root = root, holdir = holdir}
      val encode_output = encode_output_path {root = root, holdir = holdir}
      fun relative encoder path =
        case encoder path of
            SOME value => if value = "." then raise Nonportable else value
          | NONE => raise Nonportable
      fun extra name =
        if portable (Path.mkCanonical (Base.in_root (#script_dir action) name)) then
          Record.parts [name, relative encode_output (extra_output_path name)]
        else raise Nonportable
      fun input {path, from} =
        if portable path then Record.parts [path, relative encode from, input_hash from]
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
         checkout_row, Record.line "G" ["", getOpt (plan_deps_key, "")],
         Record.line "N" ("" :: checked [#package action, #logical action, #relative_path action,
                      relative encode (#source_file action), #source_name action, #script_dir action,
                      Proof.bool_text install_dependencies_first]),
         Record.line "P" ["", Record.items (run_contract_lines policy)],
         Record.line "L" ["", Record.items preload_order_lines, loads (#loads action), loads script_loads],
         Record.line "I" ["", Record.items (map input (#inputs action))],
         Record.line "O" ("" :: checked ([sig_path, sml_path, data_path] @ map (relative encode_output) [theory_ui, theory_uo, script_uo]) @
                          [Record.items (map extra (#extra_outputs action))]),
         "E\n"])
    end handle Nonportable => NONE | Record.Unencodable _ => NONE

  fun from_plan {project, plan, tc, toolchain_key, load_index_key, keys, source_hash} =
    let
      val root = Base.project_artifact_root project
      val exact_toolchain = Base.exact_toolchain_key tc
      val heap_runtime = Proof.heap_runtime_identity ()
      fun describe {node, deps_key, preloads, dependency_timeouts, plan_deps_key, policy} =
        let val {theory_ui, theory_uo, script_uo, ...} = Base.theory_outputs node
        in
          render {root = root, holdir = #holdir tc, checkout = #root project,
                  action = Actions.theory_action_from_planned_inputs root plan keys toolchain_key deps_key node,
                  toolchain_key = toolchain_key, exact_toolchain = exact_toolchain, heap_runtime = heap_runtime,
                  source_sha256 = source_hash node, install_dependencies_first = install_dependencies_first plan node,
                  preload_order_lines = preloads, dependency_timeouts = dependency_timeouts,
                  load_index_key = load_index_key, plan_deps_key = plan_deps_key, policy = policy,
                  input_hash = Plan.snapshot_input_hash plan,
                  extra_output_path = Plan.extra_output_path node, theory_ui = theory_ui, theory_uo = theory_uo,
                  script_uo = script_uo, script_loads = Cache.theory_script_loads plan node (Base.root_relative root o Base.load_stem)}
        end
    in describe end

  fun rekey {input_key, deps_key, source_sha256, dependency_timeouts} text =
    let
      val lines = String.fields (fn c => c = #"\n") text
    in
      case lines of
          version :: toolchain :: keys :: rest =>
            (case Record.fields_on #"\001" keys of
                 ["K", _, _, _, inputs_key, timeouts, load_index] =>
                   if version = format then
                     version ^ "\n" ^ toolchain ^ "\n" ^
                     key_line input_key deps_key source_sha256 inputs_key (getOpt (dependency_timeouts, timeouts)) load_index ^
                     String.concatWith "\n" rest
                   else bad "format"
               | _ => bad "keys")
        | _ => bad "format"
    end

  fun digest value = if Hash.valid_sha256 value then value else bad "digest"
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

  fun read_descriptor path =
    Base.read_text path
      handle IO.Io _ => raise Invalid "theory descriptor is unavailable"
           | OS.SysErr _ => raise Invalid "theory descriptor is unavailable"

  fun read_unresolved path : unresolved =
    let
      val text = read_descriptor path
      val root = OS.FileSys.getDir ()
      fun load line =
        let val (kind, suffix) = Substring.position " " (Substring.full line)
            val value = Substring.string (Substring.triml 1 suffix)
        in case Substring.string kind of
               "theory" => Base.LoadTheory (basename value)
             | "library" => Base.LoadLibrary (basename value)
             | "object" => Base.LoadObject (relative value)
             | _ => bad "load"
        end
      fun input absolute entry =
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
      val (plan_deps_key, rows) =
        case rows of
            version :: toolchain :: keys :: ["G", key] :: rest =>
              (if key = "" then NONE else SOME (digest key), version :: toolchain :: keys :: rest)
          | _ => (NONE, rows)
    in
      case rows of
          [[version], ["T", toolchain_key, exact_toolchain, heap_runtime],
           ["K", input_key, deps_key, source_sha256, inputs_key, dependency_timeouts, load_index_key],
           ["N", package, logical, relative_path, source_file, source_name, script_dir, install],
           ["P", policy], ["L", preloads, loads, script_loads], ["I", inputs],
           ["O", sig_path, sml_path, data_path, theory_ui, theory_uo, script_uo, extras], ["E"], [""]] =>
            let
              val _ = if version = format then () else bad "format"
              val script_dir = if script_dir = "" orelse script_dir = "." then script_dir else relative script_dir
              val logical = basename logical
              val input_key = digest input_key
              val policy = read_policy (split policy)
              fun output absolute entry =
                case Record.split_parts entry of
                    [name, dst] => (ignore (relative (Path.mkCanonical (Base.in_root script_dir name)));
                                    (name, absolute dst))
                  | _ => bad "extra output"
              fun resolve holdir : t =
                let
                  val absolute = resolve_path {root = root, holdir = Option.map HolbuildProject.absolute_from_cwd holdir}
                  val inputs = map (input absolute) (split inputs)
                  val destinations = map (output absolute) (split extras)
                in
                  {text = text, action = {input_key = input_key, deps_key = digest deps_key,
                             inputs_key = if inputs_key = "" then NONE else SOME (digest inputs_key),
                             package = basename package, logical = logical, relative_path = relative relative_path,
                             source_file = absolute source_file, source_name = source_name, script_dir = script_dir,
                             inputs = map #1 inputs, loads = map load (split loads),
                             outputs = {sig_path = relative sig_path, sml_path = relative sml_path, data_path = relative data_path},
                             extra_outputs = map #1 destinations},
                   checkout = checkout, toolchain_key = digest toolchain_key, exact_toolchain = digest exact_toolchain,
                   heap_runtime = digest heap_runtime, source_sha256 = digest source_sha256,
                   requires_files = (case install of "true" => true | "false" => false | _ => bad "dependency policy"),
                   preloads = split preloads, dependency_timeouts = digest dependency_timeouts, load_index_key = digest load_index_key,
                   policy = policy, plan_deps_key = plan_deps_key,
                   input_digests = inputs,
                   destinations = destinations, theory_ui = absolute theory_ui, theory_uo = absolute theory_uo,
                   script_uo = absolute script_uo, script_loads = map load (split script_loads)}
                end
            in {logical = logical, input_key = input_key, policy = policy, resolve = resolve}
            end
        | _ => bad "rows"
    end

  fun read holdir path = #resolve (read_unresolved path) holdir

  fun action (descriptor : t) = #action descriptor
  fun dependency_context ({toolchain_key, preloads, plan_deps_key, ...} : t) =
    {toolchain_key = toolchain_key, preloads = preloads, plan_deps_key = plan_deps_key}
  fun checkout (descriptor : t) = #checkout descriptor
  fun policy (descriptor : t) = #policy descriptor
  fun requires_files (descriptor : t) = #requires_files descriptor
  fun dependency_timeouts (descriptor : t) = #dependency_timeouts descriptor
  fun load_index_key (descriptor : t) = #load_index_key descriptor
  fun extra_output_paths (descriptor : t) = map #2 (#destinations descriptor)

  fun verify_inputs place (descriptor : t) =
    let
      fun verify (input, expected) =
        let val actual = Hash.file_sha256 (place input)
              handle IO.Io _ => raise Invalid "declared extra input is unavailable"
                   | OS.SysErr _ => raise Invalid "declared extra input is unavailable"
        in if actual = expected then () else raise Invalid "declared extra input changed" end
    in List.app verify (#input_digests descriptor) end

  fun validate_inputs (descriptor : t) tc =
    if HolbuildToolchain.action_toolchain_key tc Base.exact_toolchain_key <> #toolchain_key descriptor orelse
       Proof.heap_runtime_identity () <> #heap_runtime descriptor then raise Invalid "theory descriptor toolchain changed"
    else verify_inputs #from descriptor

  fun validate_staged_inputs descriptor stage_root =
    verify_inputs (fn {path, ...} => Base.normalize_path (Base.in_root stage_root path)) descriptor

  fun validate (descriptor : t) tc source_sha256 =
    if source_sha256 <> #source_sha256 descriptor then raise Invalid "theory descriptor source changed"
    else validate_inputs descriptor tc

  (* The input key of the descriptor at PATH, which must be this one with only
     another script. Another build of the HOL may have planned it. *)
  fun confirmed_key ({text = old, action = {deps_key, ...}, ...} : t) {path, sha256, source_sha256} =
    let
      fun parse text =
        case Record.lines_fields text of
            version :: ["T", toolchain_key, _, heap_runtime] :: (keys as "K" :: input_key :: _) :: rest =>
              (digest input_key, version :: [toolchain_key, heap_runtime] :: keys :: rest)
          | _ => bad "keys"
      val text = read_descriptor path
      val (input_key, plan) = parse text
      val (_, expected) = parse (rekey {input_key = input_key, deps_key = deps_key, source_sha256 = source_sha256,
                                        dependency_timeouts = NONE} old)
    in
      if Hash.string_sha256 text <> sha256 then raise Invalid "theory descriptor digest mismatch"
      else if plan <> expected then raise Invalid "the new plan changes more than the script that this run read"
      else input_key
    end

  fun heap_key (descriptor : t) output_key =
    Proof.dependency_output_digest (#toolchain_key descriptor) (#preloads descriptor) output_key

  fun tool_key (descriptor : t) name =
    HolbuildActionAuxKeys.tool_cache_key (#toolchain_key descriptor) (#deps_key (#action descriptor)) name

  fun remove_failed_outputs (descriptor : t) =
    let
      val {sig_path, sml_path, data_path} = Actions.action_outputs (OS.FileSys.getDir ()) (#action descriptor)
    in
      Cache.remove_failed_theory_output_files
        {sig_path = sig_path, sml_path = sml_path, data_path = data_path,
         script_uo = #script_uo descriptor, theory_ui = #theory_ui descriptor, theory_uo = #theory_uo descriptor}
    end

  fun install_extra_outputs (descriptor : t) {input_key, stage} =
    List.app (fn (name, dst) =>
        Base.install_staged_extra_output input_key (Base.staged_extra_output_path stage name) dst)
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

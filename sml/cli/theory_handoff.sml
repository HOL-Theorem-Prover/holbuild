structure HolbuildTheoryHandoff : sig
  exception Error of string
  val version : int
  type options = {proof_steps : bool, proof_scope : HolbuildTacticTimeoutPolicy.proof_scope,
                  tactic_timeout : real option option}
  val write : string -> {project : HolbuildProject.t, graph : HolbuildProjectGraph.t,
    toolchain_key : string, options : options,
    planned : {index : HolbuildSourceIndex.t, plan : HolbuildBuildPlan.t,
               entry_plan : HolbuildBuildPlan.t option,
               timeouts : HolbuildTacticTimeoutPolicy.timeouts} option} -> unit
  val read : string -> {project : HolbuildProject.t, preparation : HolbuildPackagePrepare.t,
    index : HolbuildSourceIndex.t, holdir : string, toolchain_key : string,
    options : options, target : string} ->
    HolbuildBuildPlan.t * HolbuildTacticTimeoutPolicy.timeouts
end =
struct

structure Plan = HolbuildBuildPlan
structure Record = HolbuildPlanRecord
structure Hash = HolbuildHash
structure File = HolbuildFileUtil
structure Timeout = HolbuildTacticTimeoutPolicy

exception Error of string

val version = 1
val format = "holbuild-theory-handoff-v" ^ Int.toString version ^ "\n"

fun reject detail = raise Error ("theory plan handoff: " ^ detail)

fun identity (project : HolbuildProject.t) graph index =
  let
    fun manifest path = getOpt (HolbuildManifestUtil.fingerprint_manifest path, "")
    fun package p =
      Plan.canonical_fields
        [HolbuildProject.package_name p,
         HolbuildPackageDefinition.canonical_id (HolbuildProject.package_definition_of p),
         manifest (HolbuildProject.package_manifest p)]
  in
    Hash.string_sha256 (Plan.canonical_fields
      (HolbuildVersion.version :: manifest (OS.Path.concat (#root project, ".holconfig.toml")) ::
       map package (HolbuildProjectGraph.packages graph) @ map Plan.source_key index))
  end

fun require_no_generators graph =
  if List.exists (not o null o HolbuildProject.package_generators) (HolbuildProjectGraph.packages graph)
  then reject "projects with manifest generators require ordinary planning"
  else ()

type options = {proof_steps : bool, proof_scope : Timeout.proof_scope, tactic_timeout : real option option}

fun timeout_text NONE = "none"
  | timeout_text (SOME seconds) = Real.fmt (StringCvt.SCI (SOME 17)) seconds

fun options_text ({proof_steps, proof_scope, tactic_timeout} : options) =
  Record.items
    [Bool.toString proof_steps,
     case proof_scope of Timeout.ProofRoot => "root" | Timeout.ProofAll => "all",
     case tactic_timeout of NONE => "default" | SOME timeout => timeout_text timeout]

fun node_tag key = "N" ^ Record.items (String.fields (fn c => c = #"\000") key)

fun node_rows {index, plan, entry_plan, timeouts} =
  let
    val nodes = Plan.selected_nodes plan
    val positions = Plan.build_key_index nodes
    fun node n =
      Record.line ""
        ([node_tag (Plan.key n), Plan.source_hash plan n,
          timeout_text (Timeout.timeout_of timeouts (Plan.key n))] @
         Record.encode_dependencies plan (Plan.indexed_key_id positions) n)
    (* A timeout root outside the target's closure can grant or lose a path to it. *)
    val budget_sources =
      case entry_plan of
          NONE => []
        | SOME entries => List.concat
            (map (fn n => [node_tag (Plan.key n), Plan.source_hash entries n])
                 (Plan.selected_nodes entries))
  in
    (index, budget_sources, map node nodes)
  end

fun write path {project, graph, toolchain_key, options, planned} =
  let
    val _ = require_no_generators graph
    val (index, budget_sources, rows) = case planned of NONE => ([], [], []) | SOME plan => node_rows plan
    val text = String.concat
      (Record.line "H" [identity project graph index, toolchain_key, options_text options] ::
       Record.line "" ("B" :: budget_sources) :: rows)
  in
    File.write_text_atomic path (format ^ Hash.string_sha256 text ^ "\n" ^ text)
  end
  handle Record.Error msg => reject msg
       | Record.Unencodable _ => reject "a path or name contains an unsupported control character"
       | IO.Io {cause, ...} => reject ("cannot write " ^ Hash.quote path ^ ": " ^ General.exnMessage cause)
       | OS.SysErr (msg, _) => reject ("cannot write " ^ Hash.quote path ^ ": " ^ msg)

fun read path {project, preparation, index, holdir, toolchain_key, options, target} =
  let
    val text = File.read_regular_text path
    val framed = Substring.full text
    val (header, payload) = Substring.splitAt (framed, size format)
                            handle Subscript => reject "truncated header"
    val _ = if Substring.string header = format then () else reject "unsupported format"
    val (digest, body) = Substring.splitAt (payload, 65) handle Subscript => reject "truncated digest"
    val body = Substring.string body
    val _ = if Substring.string digest = Hash.string_sha256 body ^ "\n" then ()
            else reject "content digest mismatch"
    val rows = List.filter (fn row => row <> [""]) (Record.lines_fields body)
    val graph = HolbuildPackagePrepare.graph preparation
    val _ = require_no_generators graph
    val (saved_identity, budget_sources, nodes) =
      case rows of
          [tag, saved_tc, saved_options] :: ("B" :: sources) :: nodes =>
            (if saved_tc <> toolchain_key then reject "toolchain changed"
             else if saved_options <> options_text options then reject "planning options changed"
             else (tag, sources, Vector.fromList nodes))
        | _ => reject "missing request header"
    val universe = Vector.fromList index
    val by_key = Vector.foldli (fn (i, source, m) => Binarymap.insert (m, Plan.source_key source, i))
                   (Binarymap.mkDict String.compare) universe
    fun node_key tag =
      if String.isPrefix "N" tag
      then String.concatWith "\000" (Record.split_items (String.extract (tag, 1, NONE)))
      else reject "unknown entry"
    fun position_for key =
      case Binarymap.peek (by_key, key) of
          SOME position => position
        | NONE => reject ("source no longer exists: " ^ key)
    fun source_for key = Vector.sub (universe, position_for key)
    val target_tags =
      List.mapPartial (fn source =>
        if #kind source = HolbuildSourceIndex.TheoryScript andalso #logical_name source = target
        then SOME (node_tag (Plan.source_key source)) else NONE) index
    fun add_target (i, tag :: _, matches) =
          if List.exists (fn wanted => wanted = tag) target_tags then i :: matches else matches
      | add_target (_, [], matches) = matches
    val root =
      case Vector.foldli add_target [] nodes of
          [i] => i
        | _ => reject "--target must name one theory in the handoff"
    val _ = if saved_identity = "H" ^ identity project graph index then ()
            else reject "project configuration or source inventory changed"
    fun check_budget_sources [] = ()
      | check_budget_sources (tag :: expected :: rest) =
          let val path = #source_path (source_for (node_key tag))
          in
            if File.hash_regular path = expected then check_budget_sources rest
            else reject ("tactic timeout source changed: " ^ path)
          end
      | check_budget_sources _ = reject "invalid tactic timeout sources"
    val _ = check_budget_sources budget_sources
    val included = Array.array (Vector.length nodes, NONE)
    fun include_node position =
      if isSome (Array.sub (included, position)) then ()
      else
          case Vector.sub (nodes, position) of
              tag :: expected :: timeout :: fields =>
                let
                  val key = node_key tag
                  val position_in_universe = position_for key
                  val source = Vector.sub (universe, position_in_universe)
                  val hash = File.hash_regular (#source_path source)
                  val _ = if hash = expected then () else reject ("source changed: " ^ #source_path source)
                  val {deps, edges} = Record.decode_dependencies fields
                  fun include_dep (id, _, _) =
                    if id >= 0 andalso id < position then include_node id
                    else reject "dependency order is invalid"
                  val _ = List.app include_dep (#resolved edges)
                  val time =
                    case HolbuildTheoryCacheManifest.parse_timeout_text timeout of
                        SOME value => value
                      | NONE => reject "invalid proof timeout"
                in
                  Array.update (included, position, SOME (position_in_universe, (source, hash, deps), edges, (key, time)))
                end
            | _ => reject "invalid node entry"
    val _ = include_node root
    val positions = Array.array (Vector.length nodes, ~1)
    fun collect (old_id, SOME (position, fact, {symbolic, resolved, external}, timeout),
                 (selected, facts, edges, times)) =
          let
            val _ = Array.update (positions, old_id, position)
            val resolved = map (fn (id, name, reason) => (Array.sub (positions, id), name, reason)) resolved
          in
            (position :: selected, fact :: facts,
             {symbolic = symbolic, resolved = resolved, external = external} :: edges, timeout :: times)
          end
      | collect (_, NONE, acc) = acc
    val (selected, facts, edges, times) = Array.foldli collect ([], [], [], []) included
    val analysis = HolbuildComponentProvider.restored_analysis_state preparation (rev facts)
    val plan = Plan.restore {holdir = holdir, sources = index, roots = [Array.sub (positions, root)],
      selected = rev selected, analysis = analysis, edges = rev edges}
  in
    (plan, Timeout.replace_timeouts Timeout.no_timeouts times)
  end
  handle Record.Error msg => reject msg
       | Plan.Error msg => reject msg
       | IO.Io {name, cause, ...} => reject ("cannot read " ^ Hash.quote name ^ ": " ^ General.exnMessage cause)
       | OS.SysErr (msg, _) => reject msg

end

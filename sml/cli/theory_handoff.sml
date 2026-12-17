structure HolbuildTheoryHandoff : sig
  exception Error of string
  val version : int
  val write : string -> {project : HolbuildProject.t, graph : HolbuildProjectGraph.t,
    index : HolbuildSourceIndex.t, plan : HolbuildBuildPlan.t, toolchain_key : string,
    flags : string list, target : string, input_key : string,
    timeouts : HolbuildTacticTimeoutPolicy.timeouts} -> unit
  val read : string -> {project : HolbuildProject.t, preparation : HolbuildPackagePrepare.t,
    index : HolbuildSourceIndex.t, holdir : string, toolchain_key : string,
    flags : string list, target : string, input_key : string} ->
    HolbuildBuildPlan.t * HolbuildTacticTimeoutPolicy.timeouts
end =
struct

structure Plan = HolbuildBuildPlan
structure Record = HolbuildPlanRecord
structure Hash = HolbuildHash
structure File = HolbuildFileUtil
structure Timeout = HolbuildBuildExecTheoryCache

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

fun write path {project, graph, index, plan, toolchain_key, flags, target, input_key, timeouts} =
  let
    val _ = require_no_generators graph
    val nodes = Plan.selected_nodes plan
    val positions = Plan.build_key_index nodes
    fun timeout_text NONE = "none"
      | timeout_text (SOME seconds) = Real.fmt (StringCvt.SCI (SOME 17)) seconds
    fun node n =
      Record.line "N"
        ([Record.items (String.fields (fn c => c = #"\000") (Plan.key n)),
          Plan.source_hash plan n,
          timeout_text (HolbuildTacticTimeoutPolicy.timeout_of timeouts (Plan.key n))] @
         Record.encode_dependencies plan (Plan.indexed_key_id positions) n)
    val text = String.concat
      (Record.line "H" [identity project graph index, toolchain_key, Record.items flags,
                         Record.check_text target, input_key] :: map node nodes)
  in
    File.write_text_atomic path (format ^ Hash.string_sha256 text ^ "\n" ^ text)
  end
  handle Record.Error msg => reject msg
       | Record.Unencodable _ => reject "a path or name contains an unsupported control character"
       | IO.Io {cause, ...} => reject ("cannot write " ^ Hash.quote path ^ ": " ^ General.exnMessage cause)
       | OS.SysErr (msg, _) => reject ("cannot write " ^ Hash.quote path ^ ": " ^ msg)

fun read path {project, preparation, index, holdir, toolchain_key, flags, target, input_key} =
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
    val nodes =
      case rows of
          [tag, saved_tc, saved_flags, saved_target, saved_key] :: nodes =>
            (if saved_target <> target then reject "target does not match --target"
             else if saved_key <> input_key then reject "input key does not match --input-key"
             else if saved_tc <> toolchain_key then reject "toolchain changed"
             else if Record.split_items saved_flags <> flags then reject "planning options changed"
             else if tag <> "H" ^ identity project graph index
                  then reject "project configuration or source inventory changed"
             else nodes)
        | _ => reject "missing request header"
    val by_key = List.foldl (fn (source, m) => Binarymap.insert (m, Plan.source_key source, source))
                   (Binarymap.mkDict String.compare) index
    fun decode position (row, (sources, facts, edges, times, roots)) =
      case row of
          tag :: expected :: timeout :: fields =>
            let
              val key =
                if String.isPrefix "N" tag
                then String.concatWith "\000" (Record.split_items (String.extract (tag, 1, NONE)))
                else reject "unknown entry"
              val source =
                case Binarymap.peek (by_key, key) of
                    SOME source => source
                  | NONE => reject ("source no longer exists: " ^ key)
              val hash = File.hash_regular (#source_path source)
              val _ = if hash = expected then () else reject ("source changed: " ^ #source_path source)
              val {deps, edges = decoded} = Record.decode_dependencies fields
              fun prior (id, _, _) =
                if id >= 0 andalso id < position then () else reject "dependency order is invalid"
              val _ = List.app prior (#resolved decoded)
              val time =
                case Timeout.parse_timeout_text timeout of
                    SOME value => value
                  | NONE => reject "invalid proof timeout"
              val roots =
                if #kind source = HolbuildSourceIndex.TheoryScript andalso #logical_name source = target
                then position :: roots else roots
            in
              (source :: sources, (source, hash, deps) :: facts, decoded :: edges,
               (key, time) :: times, roots)
            end
        | _ => reject "invalid node entry"
    val (sources, facts, edges, times, roots) =
      List.foldl (fn ((i, row), state) => decode i (row, state)) ([], [], [], [], [])
        (ListPair.zipEq (List.tabulate (length nodes, fn i => i), nodes))
    val _ = if roots = [length nodes - 1] then () else reject "request does not name the handoff's sole theory root"
    val analysis = HolbuildComponentProvider.restored_analysis_state preparation (rev facts)
    val plan = Plan.restore {holdir = holdir, sources = rev sources, roots = roots,
      selected = List.tabulate (length nodes, fn i => i), analysis = analysis, edges = rev edges}
  in
    (plan, HolbuildTacticTimeoutPolicy.replace_timeouts HolbuildTacticTimeoutPolicy.no_timeouts times)
  end
  handle Record.Error msg => reject msg
       | Plan.Error msg => reject msg
       | IO.Io {name, cause, ...} => reject ("cannot read " ^ Hash.quote name ^ ": " ^ General.exnMessage cause)
       | OS.SysErr (msg, _) => reject msg

end

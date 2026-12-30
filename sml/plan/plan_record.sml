(* A stamp covers device, inode, size, mtime and ctime. Entries modified
   within a second of recording are racy and get checked again on restore. *)
local
  type stamp = HolbuildStatCache.ident
  type dir = {entries: string list, path: string, racy: bool, stamp: stamp}
  type expansion = {base: string, decl: string, dirs: string list, files: (string * string) list, package: string}
  type file = {hash: string, path: string, racy: bool, stamp: stamp}
  type node_entry =
   {config_lines: string list,
     deps: HolbuildDependencies.t,
     edges: string list,
     external: (string * HolbuildBuildPlan.external_dependency_kind * HolbuildBuildPlan.dependency_reason) list,
     extra_inputs_key: string option,
     hash: string,
     input_key: string,
     resolved: (int * string * HolbuildBuildPlan.dependency_reason) list, source: int, symbolic: (string * HolbuildBuildPlan.dependency_reason) list}
  type source_entry = {kind: HolbuildSourceIndex.kind, logical_name: string, package: int, relative_path: string, source_path: string}
  type stamped_dir = {path: string, racy: bool, stamp: stamp}
  type t =
   {action_toolchain_key: string,
     dirs: dir list,
     expansions: expansion list,
     files: file list,
     fingerprint: string,
     generator_files: string list,
     input_dirs: stamped_dir list,
     members: (string * string) list,
     packages: (string * string) list,
     roots: int list,
     selected: node_entry list,
     sources: source_entry list, targets: string list, toolchain: {hol: stamp, key: string, racy: bool, state: stamp}}
  type context =
   {action_toolchain_key: string,
     dirs: (string * stamp option * string list) list,
     fingerprint: string,
     graph: HolbuildProjectGraph.t,
     index: HolbuildSourceIndex.source list,
     members: (string * string) list,
     stamps: (string, stamp) Binarymap.dict,
     start_ns: LargeInt.int, targets: string list, toolchain: {hol: string, key: string, state: string}}
in
structure HolbuildPlanRecord : sig
  type stamp = stamp
  type dir = dir
  type file = file
  type node_entry = node_entry
  type stamped_dir = stamped_dir
  type t = t
  datatype check =
    Fallback of string
  | Restored of
      {changed: bool,
        index: HolbuildSourceIndex.source list,
        plan: HolbuildBuildPlan.t,
        record: t,
        rehashed: int,
        reresolved: bool, sliced: bool, stamps: (string, stamp) Binarymap.dict, targets: string list, toolchain_key: string}
  type context = context
  datatype mode = Check | Off | On
  datatype write_outcome = NotWritten of string | Written
  exception Error of string
  exception Fall of string
  exception Unencodable of string
  exception Unrecordable of string
  val bad: string -> 'a
  val bool_text: bool -> string
  val changed_keys: t -> HolbuildSourceIndex.source list -> HolbuildBuildPlan.t -> (string, string) Binarymap.dict -> int
  val check_text: string -> string
  val compare:
    ({components: 'a option, entry_plan: HolbuildBuildPlan.t option,
      index: HolbuildSourceIndex.source list, plan: HolbuildBuildPlan.t,
      targets: string list, toolchain_key: string} * (string, string) Binarymap.dict) *
    ({components: 'b option, entry_plan: HolbuildBuildPlan.t option,
      index: HolbuildSourceIndex.source list, plan: HolbuildBuildPlan.t,
      targets: string list, toolchain_key: string} * (string, string) Binarymap.dict) -> unit
  val decode_dependencies: string list ->
    {deps: HolbuildDependencies.t,
     edges: {symbolic: (string * HolbuildBuildPlan.dependency_reason) list,
             resolved: (int * string * HolbuildBuildPlan.dependency_reason) list,
             external: (string * HolbuildBuildPlan.external_dependency_kind * HolbuildBuildPlan.dependency_reason) list}}
  val encode_dependencies: HolbuildBuildPlan.t -> (string -> int) -> HolbuildBuildPlan.node -> string list
  val deps_fields: HolbuildDependencies.t -> string list
  val execution_env_prefixes: string list
  val caller_execution_env_prefixes: string list
  val fields_on: char -> string -> string list
  val fingerprint:
    {graph: HolbuildProjectGraph.t, holdir: string, kernel_variant: HolbuildHolToolchainConfig.kernel_variant,
     project: HolbuildProject.t, targets: string list} -> string
  val items: string list -> string
  val line: string -> string list -> string
  val lines_fields: string -> string list list
  val member_kind: string -> string
  val member_kinds: HolbuildProjectGraph.t -> (string * string) list
  val mode: unit -> mode
  val mode_change: (string -> bool) -> string * string list -> string option
  val parse_bool: string -> bool
  val parse_int: string -> int
  val parse_stamp: string -> stamp
  val parts: string list -> string
  val prune_records: string -> unit
  val racy_at: LargeInt.int -> HolbuildStatCache.ident -> bool
  val read_optional: string -> string option
  val record_dir: HolbuildProject.t -> string
  val records_newest_first: string -> string list
  val restore:
   {dir: string, fingerprint: string, graph: HolbuildProjectGraph.t, record_generator_runs: int -> unit,
    start_ns: IntInf.int,
    targets_of: (HolbuildSourceIndex.source list -> string list) option,
    tc: HolbuildToolchain.t} -> check
  val split_items: string -> string list
  val split_parts: string -> string list
  val stamp: string -> stamp option
  val stamp_text: stamp -> string
  val watched_dirs: HolbuildProjectGraph.t -> (string * string * 'a * 'b) list -> (string * 'a * 'b) list
  val write_record: string -> string -> unit
  val writer: string -> context -> t option -> HolbuildBuildPlan.t ->
    (string, string) Binarymap.dict -> t option * (unit -> write_outcome)
end =
struct

type stamp = stamp
type dir = dir
type file = file
type node_entry = node_entry
type stamped_dir = stamped_dir
type t = t
type context = context

structure BP = HolbuildBuildPlan
structure SI = HolbuildSourceIndex
structure SC = HolbuildStatCache

exception Error of string

val format = "holbuild-plan-record-v7"
val kept_records = 4

datatype mode = Off | On | Check

fun mode () =
  case OS.Process.getEnv "HOLBUILD_PLAN_RECORD" of
      NONE => On
    | SOME "" => On
    | SOME "on" => On
    | SOME "off" => Off
    | SOME "check" => Check
    | SOME other => raise Error ("HOLBUILD_PLAN_RECORD must be on, off or check, not " ^ other)

fun record_dir project =
  OS.Path.concat (OS.Path.concat (HolbuildProject.artifact_root project, ".holbuild"), "plan")

(* Records reject the field, list and item separators (\001, \002, \003)
   and newlines in their values. *)

val sep_field = #"\001"
val sep_item = #"\002"
val sep_part = #"\003"

fun encodable text =
  not (CharVector.exists (fn c => c = #"\n" orelse c = sep_field orelse c = sep_item orelse c = sep_part) text)

exception Unencodable of string

fun check_text text = if encodable text then text else raise Unencodable text

fun line tag fields = tag ^ String.concatWith (str sep_field) fields ^ "\n"
(* An item may itself be a list of parts. *)
fun items values =
  String.concatWith (str sep_item)
    (map (fn text => if CharVector.exists (fn c => c = #"\n" orelse c = sep_field orelse c = sep_item) text
                     then raise Unencodable text else text) values)
fun parts values = String.concatWith (str sep_part) (map check_text values)

(* String.fields on one separator, without a predicate call per character:
   records run to megabytes. *)
fun fields_on sep text =
  let
    fun loop i stop acc =
      if i < 0 then String.substring(text, 0, stop) :: acc
      else if String.sub(text, i) = sep then loop (i - 1) i (String.substring(text, i + 1, stop - i - 1) :: acc)
      else loop (i - 1) stop acc
  in
    loop (size text - 1) (size text) []
  end

fun split sep text = if text = "" then [] else fields_on sep text

fun lines_fields text =
  let
    fun piece i stop = String.substring(text, i + 1, stop - i - 1)
    fun loop i stop fields lines =
      if i < 0 then (String.substring(text, 0, stop) :: fields) :: lines
      else
        case String.sub(text, i) of
            #"\n" => loop (i - 1) i [] ((piece i stop :: fields) :: lines)
          | #"\001" => loop (i - 1) i (piece i stop :: fields) lines
          | _ => loop (i - 1) stop fields lines
  in
    loop (size text - 1) (size text) [] []
  end
fun split_items text = split sep_item text
fun split_parts text = fields_on sep_part text

fun bad what = raise Error ("malformed plan record: " ^ what)

fun marked_checkout () =
  case HolbuildManifestUtil.checkout_reads () of HolbuildManifestUtil.Untracked => false | _ => true

fun int_text n = Int.toString n
fun bad_number text = bad ("expected a number, found " ^ text)
fun parse_decimal text =
  if text = "" then bad_number text
  else
    CharVector.foldl
      (fn (c, n) => if Char.isDigit c then 10 * n + (ord c - ord #"0")
                    else bad_number text)
      0 text
    handle Overflow => bad_number text
fun parse_int text = if size text > 9 then bad_number text else parse_decimal text
fun large_text n = LargeInt.toString n
fun parse_large text =
  let val digits = if String.isPrefix "~" text then String.extract (text, 1, NONE) else text
  in
    if digits <> "" andalso CharVector.all Char.isDigit digits then
      case LargeInt.fromString text of SOME n => n | NONE => bad_number text
    else bad_number text
  end

fun bool_text true = "1"
  | bool_text false = "0"
fun parse_bool "1" = true
  | parse_bool "0" = false
  | parse_bool text = bad ("expected 0 or 1, found " ^ text)

fun stamp_text ({dev, ino, size, mtime_ns, ctime_ns} : stamp) =
  parts [dev, ino, int_text size, large_text mtime_ns, large_text ctime_ns]

fun parse_stamp text : stamp =
  case split_parts text of
      [dev, ino, size, mtime, ctime] =>
        {dev = dev, ino = ino, size = parse_decimal size,
         mtime_ns = parse_large mtime, ctime_ns = parse_large ctime}
    | _ => bad "stamp"

fun stamp path = SC.stat_ident path

val racy_at = SC.racy_at

fun kind_char SI.TheoryScript = "t"
  | kind_char SI.Sml = "m"
  | kind_char SI.Sig = "s"
fun parse_kind "t" = SI.TheoryScript
  | parse_kind "m" = SI.Sml
  | parse_kind "s" = SI.Sig
  | parse_kind text = bad ("source kind " ^ text)

fun reason_text reason = BP.dependency_reason_text reason
val reasons =
  [BP.ExtractedLoad, BP.ExtractedHoldepMention, BP.DeclaredActionDependency,
   BP.DeclaredActionLoad, BP.DeclaredExtraInput, BP.SignatureCompanionReason]
fun parse_reason text =
  case List.find (fn reason => reason_text reason = text) reasons of
      SOME reason => reason
    | NONE => bad ("dependency reason " ^ text)

fun external_kind_text BP.ExternalTheory = "theory"
  | external_kind_text BP.ExternalLibrary = "library"
  | external_kind_text BP.ExternalInput = "input"
fun parse_external_kind "theory" = BP.ExternalTheory
  | parse_external_kind "library" = BP.ExternalLibrary
  | parse_external_kind "input" = BP.ExternalInput
  | parse_external_kind text = bad ("external dependency kind " ^ text)

fun deps_fields ({loads, uses, extra_deps, extra_outputs, holdep_mentions} : HolbuildDependencies.t) =
  map items [loads, uses, extra_deps, extra_outputs, holdep_mentions]

(* Edges are stored against the node's symbolic dependencies, which start
   with its extracted loads and mentions: only the declared ones are kept,
   external edges as one kind letter (or "-") per symbolic dependency, and
   resolved edges by symbolic position and target. *)
exception Irregular
exception Unrecordable of string

fun extracted_symbolic ({loads, holdep_mentions, ...} : HolbuildDependencies.t) =
  map (fn name => (name, BP.ExtractedLoad)) loads @
  map (fn name => (name, BP.ExtractedHoldepMention)) holdep_mentions

fun external_kind_char BP.ExternalTheory = #"t"
  | external_kind_char BP.ExternalLibrary = #"l"
  | external_kind_char BP.ExternalInput = #"i"

fun compact_edges deps symbolic resolved external =
  let
    val extracted = extracted_symbolic deps
    val declared =
      if List.take (symbolic, length extracted) = extracted then List.drop (symbolic, length extracted)
      else raise Irregular
    fun external_codes ([], []) = []
      | external_codes ([], _ :: _) = raise Irregular
      | external_codes (dep :: deps, edges) =
          case edges of
              (name, kind, reason) :: rest =>
                if (name, reason) = dep then external_kind_char kind :: external_codes (deps, rest)
                else #"-" :: external_codes (deps, edges)
            | [] => #"-" :: external_codes (deps, [])
    fun positions _ _ [] = []
      | positions _ [] (_ :: _) = raise Irregular
      | positions i (deps as dep :: rest_deps) (edges as (target, name, reason) :: rest) =
          if (name, reason) = dep then (i, target) :: positions i deps rest
          else positions (i + 1) rest_deps edges
  in
    {declared = declared,
     external = String.implode (external_codes (symbolic, external)),
     resolved = positions 0 symbolic resolved}
  end
  handle Subscript => raise Irregular

fun encoded_edges deps symbolic resolved external =
  let val {declared, external, resolved} = compact_edges deps symbolic resolved external
  in
    [items (map (fn (name, reason) => parts [name, reason_text reason]) declared),
     external,
     items (map (fn (position, target) => parts [int_text position, int_text target]) resolved)]
  end

fun expand_edges deps declared external_codes resolved =
  let
    val symbolic = extracted_symbolic deps @ declared
    val symbolic_vector = Vector.fromList symbolic
    val _ = if size external_codes = Vector.length symbolic_vector then () else bad "external edges"
    fun external_at (i, c) =
      let val (name, reason) = Vector.sub(symbolic_vector, i)
      in
        case c of
            #"-" => NONE
          | #"t" => SOME (name, BP.ExternalTheory, reason)
          | #"l" => SOME (name, BP.ExternalLibrary, reason)
          | #"i" => SOME (name, BP.ExternalInput, reason)
          | _ => bad "external edge kind"
      end
  in
    {symbolic = symbolic,
     external = List.mapPartial external_at (List.tabulate (size external_codes, fn i => (i, String.sub(external_codes, i)))),
     resolved = map (fn (position, target) =>
                       let val (name, reason) = Vector.sub(symbolic_vector, position) handle Subscript => bad "resolved edge"
                       in (target, name, reason) end)
                    resolved}
  end

fun dependency_edges plan position node =
  {symbolic = map (fn BP.SymbolicDependency {name, reason, ...} => (name, reason))
                  (BP.symbolic_dependencies plan node),
   resolved = map (fn {to_node, symbolic_name, reason, ...} => (position to_node, symbolic_name, reason))
                  (BP.resolved_dependency_edges plan node),
   external = map (fn {name, kind, reason, ...} => (name, kind, reason))
                  (BP.external_dependencies plan node)}

fun encode_dependencies plan position node =
  let
    val deps = BP.dependencies plan node
    val {symbolic, resolved, external} = dependency_edges plan position node
  in
    deps_fields deps @ encoded_edges deps symbolic resolved external
  end
  handle Irregular => bad "dependency edges out of their usual order"

fun decode_dependencies [loads, uses, extra_deps, extra_outputs, mentions, declared, external, resolved] =
  let
    val deps =
      {loads = split_items loads, uses = split_items uses, extra_deps = split_items extra_deps,
       extra_outputs = split_items extra_outputs, holdep_mentions = split_items mentions}
    val edges =
      expand_edges deps
        (map (fn item => case split_parts item of
                             [name, reason] => (name, parse_reason reason)
                           | _ => bad "declared dependency") (split_items declared))
        external
        (map (fn item => case split_parts item of
                             [position, target] => (parse_int position, parse_int target)
                           | _ => bad "resolved edge") (split_items resolved))
  in
    {deps = deps, edges = edges}
  end
  | decode_dependencies _ = bad "dependency fields"

fun default_source_path root rel = root ^ "/" ^ rel

fun encode ({fingerprint, toolchain, action_toolchain_key, packages, members, dirs, files, generator_files,
             input_dirs, expansions, sources, roots, selected, targets} : t) =
  let
    val roots_of = Vector.fromList (map (fn (_, root) => root) packages)
    fun source ({package, kind, logical_name, relative_path, source_path} : source_entry) =
      line "S" [int_text package, kind_char kind, logical_name, relative_path,
                if source_path = default_source_path (Vector.sub(roots_of, package)) relative_path
                then "" else check_text source_path]
    fun node ({source, hash, deps, edges, config_lines, input_key, extra_inputs_key, ...} : node_entry) =
      line "N"
        ([int_text source, hash, input_key, getOpt (extra_inputs_key, ""), items config_lines] @
         deps_fields deps @ edges)
  in
    String.concat
      ([format ^ "\n",
        line "F" [fingerprint],
        line "T" [stamp_text (#hol toolchain), stamp_text (#state toolchain), bool_text (#racy toolchain), #key toolchain],
        line "A" [action_toolchain_key],
        line "G" [items targets],
        line "R" [items (map int_text roots)]] @
       map (fn (name, root) => line "P" [check_text name, check_text root]) packages @
       map (fn (path, kind) => line "M" [check_text path, kind]) members @
       map (fn ({path, stamp, racy, entries} : dir) =>
              line "D" [check_text path, stamp_text stamp, bool_text racy, items entries]) dirs @
       map (fn ({path, stamp, racy, hash} : file) =>
              line "f" [check_text path, stamp_text stamp, bool_text racy, hash]) files @
       map (fn path => line "g" [check_text path]) generator_files @
       map (fn ({path, stamp, racy} : stamped_dir) =>
              line "d" [check_text path, stamp_text stamp, bool_text racy]) input_dirs @
       map (fn ({package, base, decl, files, dirs} : expansion) =>
              line "X" [check_text package, check_text base, check_text decl,
                        items (map (fn (rel, abs) => parts [rel, abs]) files), items dirs]) expansions @
       map source sources @
       map node selected @
       ["E\n"])
  end

fun decode text : t =
  let
    val lines = lines_fields text
    val _ = case lines of
                [first] :: _ => if first = format then () else bad ("format " ^ first)
              | _ => bad ("format of " ^ String.substring(text, 0, Int.min(size text, 40)))
    val fingerprint = ref "" val toolchain = ref NONE val action_key = ref ""
    val targets = ref [] val roots = ref []
    val packages = ref [] val members = ref [] val dirs = ref [] val files = ref [] val generator_files = ref []
    val input_dirs = ref [] val expansions = ref [] val sources = ref [] val selected = ref []
    val complete = ref false
    val package_roots = ref (Vector.fromList [])
    fun source_line [package, kind, logical, rel, path] =
          let val package = parse_int package
              val _ = if Vector.length (!package_roots) = length (!packages) then ()
                      else package_roots := Vector.fromList (rev (map #2 (!packages)))
              val root = Vector.sub(!package_roots, package) handle Subscript => bad "package index"
          in
            {package = package, kind = parse_kind kind, logical_name = logical, relative_path = rel,
             source_path = if path = "" then default_source_path root rel else path}
          end
      | source_line _ = bad "source"
    fun node_line (source :: hash :: input_key :: extra_key :: config :: fields) =
          let val {deps, edges} = decode_dependencies fields
          in
            {source = parse_int source, hash = hash, input_key = input_key,
             extra_inputs_key = if extra_key = "" then NONE else SOME extra_key,
             config_lines = split_items config, deps = deps,
             symbolic = #symbolic edges, resolved = #resolved edges, external = #external edges,
             edges = List.drop (fields, 5)}
          end
      | node_line _ = bad "node"
    fun entry [""] = ()
      | entry [] = bad "empty entry"
      | entry (first :: rest) =
      if !complete then bad "text after the end marker"
      else
        let val fields = String.extract(first, 1, NONE) :: rest
        in
          case (String.sub(first, 0), fields) of
              (#"F", [value]) => fingerprint := value
            | (#"T", [hol, state, racy, key]) =>
                toolchain := SOME {hol = parse_stamp hol, state = parse_stamp state,
                                   racy = parse_bool racy, key = key}
            | (#"A", [value]) => action_key := value
            | (#"G", [values]) => targets := split_items values
            | (#"R", [values]) => roots := map parse_int (split_items values)
            | (#"P", [name, root]) => packages := (name, root) :: !packages
            | (#"M", [path, kind]) => members := (path, kind) :: !members
            | (#"D", [path, st, racy, entries]) =>
                dirs := {path = path, stamp = parse_stamp st, racy = parse_bool racy,
                         entries = split_items entries} :: !dirs
            | (#"f", [path, st, racy, hash]) =>
                files := {path = path, stamp = parse_stamp st, racy = parse_bool racy, hash = hash} :: !files
            | (#"g", [path]) => generator_files := path :: !generator_files
            | (#"d", [path, st, racy]) =>
                input_dirs := {path = path, stamp = parse_stamp st, racy = parse_bool racy} :: !input_dirs
            | (#"X", [package, base, decl, xfiles, xdirs]) =>
                expansions := {package = package, base = base, decl = decl,
                               files = map (fn item => case split_parts item of
                                                           [rel, abs] => (rel, abs)
                                                         | _ => bad "expanded input") (split_items xfiles),
                               dirs = split_items xdirs} :: !expansions
            | (#"S", fields) => sources := source_line fields :: !sources
            | (#"N", fields) => selected := node_line fields :: !selected
            | (#"E", [""]) => complete := true
            | (tag, _) => bad ("entry " ^ str tag)
        end
    val _ = List.app entry (tl lines)
    val _ = if !complete then () else bad "truncated"
  in
    {fingerprint = !fingerprint,
     toolchain = (case !toolchain of SOME value => value | NONE => bad "missing toolchain"),
     action_toolchain_key = !action_key,
     packages = rev (!packages), members = rev (!members), dirs = rev (!dirs), files = rev (!files),
     generator_files = rev (!generator_files), input_dirs = rev (!input_dirs), expansions = rev (!expansions), sources = rev (!sources),
     roots = !roots, selected = rev (!selected), targets = !targets}
  end
  handle Subscript => bad "short entry"

fun read_optional path = SOME (HolbuildFileUtil.read_text path) handle IO.Io _ => NONE

(* HOL and the packages inside it, which the toolchain's stamp covers. *)
fun is_hol_package package =
  case HolbuildPackageProvenance.snapshot (HolbuildProject.package_provenance package) of
      HolbuildPackageProvenance.ToolchainSnapshot _ => true
    | _ => false

(* A git dependency holbuild checked out at its pinned revision: the record
   keeps the files planning read there, but not what its directories hold. *)
fun is_pinned_git_package package =
  let val provenance = HolbuildProject.package_provenance package
  in
    case (HolbuildPackageProvenance.snapshot provenance, HolbuildPackageProvenance.retrieval provenance) of
        (HolbuildPackageProvenance.GitSnapshot _, HolbuildPackageProvenance.DeclaredGitRetrieval _) => true
      | (HolbuildPackageProvenance.GitSnapshot _, HolbuildPackageProvenance.AlternateGitRetrieval _) => true
      | _ => false
  end

(* The directories of OBSERVED, as discovery listed them, that the record
   watches: not those a scan of HOL or of a pinned checkout listed, whose
   entries change only with the pin, except those under the package's
   artifact root, where its theories write their extra outputs.  A directory
   listed twice, as a package with generators is, is watched as last listed. *)
fun watched_dirs graph observed =
  let
    val fixed =
      map (fn p => (HolbuildProject.package_name p, HolbuildProject.package_artifact_root p ^ "/"))
        (List.filter (fn p => is_hol_package p orelse is_pinned_git_package p)
           (HolbuildProjectGraph.packages graph))
    fun is_fixed (package, path) =
      List.exists (fn (name, artifacts) => name = package andalso not (String.isPrefix artifacts path)) fixed
  in
    #2 (List.foldr
          (fn ((package, path, stamp, entries), (seen, kept)) =>
             if is_fixed (package, path) orelse Binaryset.member(seen, path) then (seen, kept)
             else (Binaryset.add(seen, path), (path, stamp, entries) :: kept))
          (Binaryset.empty String.compare, []) observed)
  end

(* HOLBUILD_* variables read only to run, report or clean up a build, which
   don't change its plan. *)
val caller_execution_env_prefixes = ["HOLBUILD_CALLER_INVOCATION", "HOLBUILD_REMOTE_EXEC_TOKEN="]

val execution_env_prefixes =
  ["HOLBUILD_INTERNAL_MISMATCH_HINTS=", "HOLBUILD_TIMING_", "HOLBUILD_COMMAND_RECORD", "HOLBUILD_PLAN_RECORD=", "HOLBUILD_KEEP_BATCH_ON_INTERRUPT=",
   "HOLBUILD_REMOTE_CACHE_URL=", "HOLBUILD_REMOTE_CACHE_CURL_CONFIG=", "HOLBUILD_REMOTE_CACHE_PREFERRED_URLS=",
   "HOLBUILD_REMOTE_CACHE_ALLOWED_URLS=", "HOLBUILD_REMOTE_CACHE_DISCOVERY_URL=",
   "HOLBUILD_REMOTE_PREPARATION_", "HOLBUILD_REMOTE_CACHE_DISCOVERY_CURL_CONFIG=", "HOLBUILD_REMOTE_EXEC_CURL_CONFIG=",
   "HOLBUILD_BATCH_DEADLINE_SECONDS=",
   "HOLBUILD_COOPERATE_DIR=", "HOLBUILD_COOPERATE_LOCK_TIMEOUT=", "HOLBUILD_AUTO_GC=",
   "HOLBUILD_STATUS=", "HOLBUILD_CACHE_TRACE=", "HOLBUILD_ECHO_CHILD_LOGS=", "HOLBUILD_TEST_RESUBMIT_",
   "HOLBUILD_TEST_PLAN_RECORD_GENERATOR_GATE="] @ caller_execution_env_prefixes

fun recorded_env_var entry =
  String.isPrefix "HOLBUILD_" entry andalso
  not (List.exists (fn prefix => String.isPrefix prefix entry) execution_env_prefixes)

(* An argument naming a file names it through any links it follows, which
   no recorded stat covers. *)
fun argument_text arg =
  let val real = OS.FileSys.realPath arg handle OS.SysErr _ => arg
  in if real = arg then arg else arg ^ "\001" ^ real end

(* Every planning input that is not a scanned file.  Packages are named by
   their resolved roots and identities, after $VAR expansion, and by their
   manifests' text.  The fingerprint is the hash of every input but the
   targets, a dash, and the hash of the targets, so the records of other
   targets for the same inputs share its first part.

   The command line counts only through its targets: the options that
   change planning (--holdir, --source-dir, --offline) do so through the
   holdir and packages hashed here, and the rest only shape execution,
   whose options and keys each run computes afresh. *)
fun fingerprint {project : HolbuildProject.t, graph, holdir, kernel_variant, targets} =
  let
    val target_args = map argument_text targets
    fun manifest path = getOpt (HolbuildManifestUtil.fingerprint_manifest path, "\001")
    fun package_text package =
      [HolbuildProject.package_name package, HolbuildProject.package_root package,
       HolbuildProject.package_artifact_root package, HolbuildProject.package_manifest package,
       HolbuildProject.package_identity package,
       HolbuildPackageDefinition.canonical_id (HolbuildProject.package_definition_of package),
       String.concatWith "\002" (HolbuildProject.package_members package),
       String.concatWith "\002" (HolbuildProject.package_excludes package),
       String.concatWith "\002" (HolbuildProject.package_exclude_globs package),
       manifest (HolbuildProject.package_manifest package)]
  in
    HolbuildHash.string_sha256
      (BP.canonical_fields
        ([format, HolbuildVersion.version, OS.FileSys.getDir (), holdir,
          HolbuildHolToolchainConfig.kernel_variant_name kernel_variant,
          manifest (OS.Path.concat (#root project, ".holconfig.toml"))] @
         (if marked_checkout () then ["marked-checkout-with-hol-sources"] else []) @
         BP.canonical_list "env" (BP.sort_strings (List.filter recorded_env_var (Posix.ProcEnv.environ ()))) @
         List.concat (map (fn package => BP.canonical_list "package" (package_text package))
                          (HolbuildProjectGraph.packages graph))))
    ^ "-" ^ HolbuildHash.string_sha256 (BP.canonical_fields (BP.canonical_list "targets" target_args))
  end

fun inputs_part fingerprint =
  Substring.string (Substring.takel (fn c => c <> #"-") (Substring.full fingerprint))

fun member_kind path =
  if HolbuildFileUtil.is_dir path then "d"
  else if HolbuildFileUtil.readable path then "f"
  else "n"

fun member_kinds graph =
  let
    fun members package =
      map (fn member => let val path = HolbuildProject.abs_under (HolbuildProject.package_root package) member
                        in (path, member_kind path) end)
        (HolbuildProject.package_members package)
  in
    List.concat (map members (List.filter (not o is_hol_package) (HolbuildProjectGraph.packages graph)))
  end

fun under root path = path = root orelse String.isPrefix (root ^ "/") path

fun write_record path text =
  (HolbuildFileUtil.ensure_parent path;
   HolbuildFileUtil.write_text_atomic path text)

fun records_newest_first dir =
  let
    val stream = OS.FileSys.openDir dir
    fun loop acc =
      case OS.FileSys.readDir stream of
          NONE => acc
        | SOME name =>
            if String.isSuffix ".tmp" name orelse String.isPrefix "." name then loop acc
            else loop (OS.Path.concat (dir, name) :: acc)
    val paths = loop [] before OS.FileSys.closeDir stream
    val dated = List.mapPartial (fn path => SOME (OS.FileSys.modTime path, path) handle OS.SysErr _ => NONE) paths
  in
    map #2 (HolbuildBuildPlan.sort_pairs (fn ((a, _), (b, _)) => Time.compare(b, a)) dated)
  end
  handle OS.SysErr _ => []

(* Why the ENTRIES of the directory PATH, whose own stat held, no longer
   hold: a change of mode moves only the entry's own stat, which a record
   keeps only for the files it holds (KEPT). *)
fun mode_change kept (path, entries) =
  let
    fun changed entry =
      if SI.unreadable_entry entry then
        if SI.is_readable (SI.join path (SI.entry_name entry))
        then SOME ("an unreadable entry became readable in " ^ path) else NONE
      else if String.isPrefix "f" entry then
        let val entry_path = SI.join path (SI.entry_name entry)
        in
          if not (kept entry_path) andalso not (SI.is_readable entry_path)
          then SOME ("a source became unreadable in " ^ path) else NONE
        end
      else NONE
  in
    List.foldl (fn (entry, NONE) => changed entry | (_, found) => found) NONE entries
  end

fun prune_records dir =
  let
    fun drop (n, entries) = if n <= 0 then entries else case entries of [] => [] | _ :: rest => drop (n - 1, rest)
  in
    List.app HolbuildFileUtil.remove_file (drop (kept_records, records_newest_first dir))
  end

datatype write_outcome = Written | NotWritten of string

val source_key = BP.source_key

(* Refresh file facts and keys while reusing the prior record's graph. *)
fun build dir ({fingerprint, start_ns, toolchain, action_toolchain_key, graph, members, dirs,
                stamps, index, targets} : context) prior plan keys : t * (unit -> unit) =
  let
    val marked = marked_checkout ()
    val packages = HolbuildProjectGraph.packages graph
    val hol_roots = map HolbuildProject.package_root (List.filter is_hol_package packages)
    fun in_hol path = List.exists (fn root => under root path) hol_roots
    fun stamp_of path =
      case Binarymap.peek(stamps, path) of
          SOME st => st
        | NONE => (case stamp path of
                       SOME st => st
                     | NONE => raise Unrecordable ("cannot stat " ^ path))
    val racy = racy_at start_ns
    val selected = BP.selected_nodes plan
    fun known_of node =
      let
        val known =
          case BP.known_input_key plan node of
              SOME known => known
            | NONE => raise Error ("no input key for " ^ BP.logical_name node)
      in
        if #input_key known = BP.input_key_for keys node then known
        else raise Error ("stale input key for " ^ BP.logical_name node)
      end
    fun node_entry source hash deps (symbolic, resolved, external, edges)
                   (known : BP.known_input_key) : node_entry =
      {source = source, hash = hash, deps = deps,
       symbolic = symbolic, resolved = resolved, external = external, edges = edges,
       config_lines = #config_lines known, input_key = #input_key known,
       extra_inputs_key = #extra_inputs_key known}
    fun from_plan () =
      let
        val package_names = map HolbuildProject.package_name packages
        val package_ids =
          List.foldl (fn ((i, name), map) => Binarymap.insert(map, name, i)) (Binarymap.mkDict String.compare)
            (ListPair.zip (List.tabulate (length package_names, fn i => i), package_names))
        fun package_index name =
          case Binarymap.peek(package_ids, name) of
              SOME i => i
            | NONE => raise Error ("source of unknown package " ^ name)
        val positions =
          #2 (List.foldl (fn (source, (i, map)) => (i + 1, Binarymap.insert(map, source_key source, i)))
                         (0, Binarymap.mkDict String.compare) index)
        fun position_of_key key =
          case Binarymap.peek(positions, key) of
              SOME i => i
            | NONE => raise Error ("planned node missing from the discovered sources: " ^ String.toString key)
        fun position node = position_of_key (BP.key node)
        fun source_entry (source : SI.source) =
          {package = package_index (#package source), kind = #kind source, logical_name = #logical_name source,
           relative_path = #relative_path source, source_path = #source_path source}
        fun planned_node node =
          let
            val known = known_of node
            val deps = BP.dependencies plan node
            val {symbolic, resolved, external} = dependency_edges plan position_of_key node
          in
            node_entry (position node) (BP.source_hash plan node) deps
              (symbolic, resolved, external, encoded_edges deps symbolic resolved external) known
          end
      in
        {sources = map source_entry index, roots = map position (BP.root_nodes plan),
         selected = map planned_node selected}
      end
    fun from_record (record : t) =
      {sources = #sources record, roots = #roots record,
       selected =
         ListPair.mapEq
           (fn (node, {source, deps, symbolic, resolved, external, edges, ...} : node_entry) =>
              let val known = known_of node
              in
                node_entry source (BP.source_hash plan node) deps
                  (symbolic, resolved, external, edges) known
              end)
           (selected, #selected record)}
    val {sources, roots, selected = node_entries} =
      case prior of
          SOME record => from_record record
        | NONE => from_plan ()
    val source_files =
      List.mapPartial
        (fn node =>
           let val path = #source_path (BP.source_of node)
           in if in_hol path andalso not marked then NONE else SOME (path, BP.source_hash plan node) end)
        selected
    val expansions = BP.input_expansions plan
    val input_files = BP.input_hashes plan
    val _ =
      if marked then Option.app
        (fn path => raise Unrecordable ("the plan read different versions of " ^ path)) (BP.changed_input plan)
      else ()
    fun insert_hash ((path, hash), map) =
      case if marked then Binarymap.peek (map, path) else NONE of
          SOME prior =>
            if prior = hash then map
            else raise Unrecordable ("the plan read different versions of " ^ path)
        | NONE => Binarymap.insert (map, path, hash)
    val known_hashes =
      List.foldl insert_hash
        (Binarymap.mkDict String.compare) (source_files @ input_files)
    (* Do not record a graph that read an unsettled generator output or a file
       whose hash changed while planning. *)
    val _ = HolbuildHolSharedCache.wait_test_gate "HOLBUILD_TEST_PLAN_RECORD_GENERATOR_GATE"
    val generator_packages = List.filter (not o null o HolbuildProject.package_generators) packages
    val generator_cache =
      if null generator_packages then NONE
      else
        let val path = OS.Path.concat (OS.Path.dir dir, "plan-generator-stats")
        in SOME (SC.load {path = path}
                 handle Overflow => SC.new_instance true (SOME path) (SC.empty_entries ())) end
    val cached = case generator_cache of NONE => SC.empty_entries () | SOME cache => !(#entries cache)
    fun cached_hash path st =
      case Binarymap.peek (cached, path) of
          SOME (saved, hash) => if SC.same_ident (st, saved) andalso not (racy st) then SOME hash else NONE
        | NONE => NONE
    val generators = map (HolbuildGenerators.settled_files {marked = marked} cached_hash) generator_packages
    val _ =
      case List.find (fn path => Option.isSome (Binarymap.peek (known_hashes, path)))
             (List.concat (map #unsettled_outputs generators)) of
          SOME path => raise Unrecordable ("the plan read the output of a generator that would run: " ^ path)
        | NONE => ()
    val settled = List.concat (map #settled generators)
    val generator_data = List.concat (map #files settled)
    fun add_generator_file ((path, snapshot as (_, hash)), facts) =
      let
        fun check prior =
          if prior = hash then ()
          else raise Unrecordable ("a generator's file changed while planning: " ^ path)
        val _ = Option.app check (Binarymap.peek (known_hashes, path))
        val _ = Option.app (check o #2) (Binarymap.peek (facts, path))
      in
        Binarymap.insert (facts, path, snapshot)
      end
    val generator_facts =
      List.foldl add_generator_file (SC.empty_entries ()) (map #metadata settled @ generator_data)
    val generator_entries = Binarymap.listItems generator_facts
    fun save_generator_stats () =
      Option.app
        (fn cache =>
          let
            fun add ((path, snapshot as (st, _)), entries) =
              if racy st then entries else Binarymap.insert (entries, path, snapshot)
            val entries = List.foldl add (SC.empty_entries ()) generator_data
          in
            if Binarymap.listItems entries = Binarymap.listItems cached then ()
            else (#entries cache := entries; SC.flush cache)
          end)
        generator_cache
      handle IO.Io _ => () | OS.SysErr _ => ()
    val known_and_generator_hashes =
      List.foldl
        (fn ((path, (_, hash)), hashes) => Binarymap.insert (hashes, path, hash))
        known_hashes
        generator_entries
    (* Restore also checks the generated SML source hashes. *)
    val hash_generated = if marked then HolbuildFileUtil.hash_regular else HolbuildHash.file_sha256
    val file_hashes =
      List.foldl
        (fn (path, hashes) =>
           if Option.isSome (Binarymap.peek (hashes, path)) then hashes
           else Binarymap.insert (hashes, path, hash_generated path
                                               handle _ => raise Unrecordable ("cannot read " ^ path)))
        known_and_generator_hashes
        (List.concat (map (BP.generated_sources plan) (BP.generated_source_owner_nodes plan)))
    val prior_files =
      List.foldl (fn (entry : file, map) => Binarymap.insert (map, #path entry, entry))
        (Binarymap.mkDict String.compare)
        (case prior of SOME (record : t) => if marked then #files record else [] | NONE => [])
    fun verify path hash =
      let val (opened, actual) = HolbuildFileUtil.hash_regular_with_stat path
          handle IO.Io _ => raise Unrecordable ("cannot verify planned input: " ^ path)
      in
        if actual = hash then SC.ident_of_stat opened
        else raise Unrecordable ("a planned input changed before recording: " ^ path)
      end
    fun file_stamp path hash =
      if marked then
        case (Binarymap.peek (prior_files, path), Binarymap.peek (stamps, path)) of
            (SOME saved, SOME st) =>
              if #hash saved = hash andalso SC.same_ident (#stamp saved, st) then st else verify path hash
          | _ => verify path hash
      else
        case Binarymap.peek (generator_facts, path) of SOME (st, _) => st | NONE => stamp_of path
    val file_entries =
      map (fn (path, hash) =>
             let val st = file_stamp path hash
             in {path = path, stamp = st, racy = racy st, hash = hash} end)
        (Binarymap.listItems file_hashes)
    fun note_input_dir ((path, observed), checked) =
      let
        val prior = Binarymap.peek (checked, path)
        val st =
          case prior of
              SOME st => st
            | NONE =>
                if marked then
                  (case stamp path of
                       SOME st => st
                     | NONE => raise Unrecordable ("cannot stat " ^ path))
                else stamp_of path
      in
        if not marked orelse observed = SOME st then Binarymap.insert (checked, path, st)
        else raise Unrecordable ("extra-input path changed after planning: " ^ path)
      end
    val input_dir_entries =
      map (fn (path, st) => {path = path, stamp = st, racy = racy st})
        (Binarymap.listItems (List.foldl note_input_dir (Binarymap.mkDict String.compare)
          (List.concat (map (fn (_, _, _, {dirs, ...}) => dirs) expansions))))
    val dir_entries =
      map (fn (path, SOME st, entries) => {path = path, stamp = st, racy = racy st, entries = entries}
            | (path, NONE, _) => raise Unrecordable ("cannot stat " ^ path))
        dirs
    val hol_stamp = stamp_of (#hol toolchain)
    val state_stamp = stamp_of (#state toolchain)
  in
    ({fingerprint = fingerprint,
     toolchain = {hol = hol_stamp, state = state_stamp,
                  racy = racy hol_stamp orelse racy state_stamp, key = #key toolchain},
     action_toolchain_key = action_toolchain_key,
     packages = map (fn package => (HolbuildProject.package_name package, HolbuildProject.package_root package)) packages,
     members = members,
     dirs = dir_entries,
     files = file_entries,
     generator_files = map #1 generator_entries,
     input_dirs = input_dir_entries,
     expansions = map (fn (package, base, decl, {files, dirs}) =>
                         {package = package, base = base, decl = decl, files = files, dirs = map #1 dirs})
                    expansions,
     sources = sources,
     roots = roots,
     selected = node_entries,
     targets = targets},
     save_generator_stats)
  end

fun not_written (Unencodable text) = NotWritten ("a path or name holds a control character: " ^ String.toString text)
  | not_written (IO.Io {name, cause, ...}) = NotWritten ("cannot write " ^ name ^ ": " ^ General.exnMessage cause)
  | not_written (OS.SysErr (msg, _)) = NotWritten ("cannot write the record: " ^ msg)
  | not_written Irregular = NotWritten "dependency edges out of their usual order"
  | not_written (Unrecordable reason) = NotWritten reason
  | not_written e = raise e

(* Take stamps before deferring the write, or a replaced file could keep an old hash. *)
fun writer dir context prior plan keys : t option * (unit -> write_outcome) =
  let val (record, save_generator_stats) = build dir context prior plan keys
  in
    (SOME record,
     fn () => (write_record (OS.Path.concat (dir, #fingerprint record)) (encode record);
               prune_records dir;
               save_generator_stats ();
               Written)
              handle e => not_written e)
  end
  handle e => let val outcome = not_written e in (NONE, fn () => outcome) end

(* SLICED: the plan is for other targets than the record's, whose plan held
   them. *)
datatype check =
    Restored of {index : SI.source list, targets : string list, plan : BP.t,
                 toolchain_key : string, changed : bool, reresolved : bool, sliced : bool,
                 record : t, stamps : (string, stamp) Binarymap.dict, rehashed : int}
  | Fallback of string

fun same_stamp (a, b) = SC.same_ident (a, b)

exception Fall of string
fun fall reason = raise Fall reason

fun configure_analyser ({holdir, ...} : HolbuildToolchain.t) =
  HolbuildDependencies.configure_analyser_for_holdir holdir

fun restore_record {graph, tc : HolbuildToolchain.t, fingerprint, start_ns, record_generator_runs} text targets_of =
  let
    val record = decode text handle Error msg => fall msg
    val _ =
      case targets_of of
          NONE => if #fingerprint record = fingerprint then () else fall "plan record names other inputs"
        | SOME _ => if inputs_part (#fingerprint record) = inputs_part fingerprint then ()
                    else fall "plan record names other inputs"
    val packages = HolbuildProjectGraph.packages graph
    val _ = if map (fn package => (HolbuildProject.package_name package, HolbuildProject.package_root package)) packages =
               #packages record then ()
            else fall "packages changed"
    val package_vector = Vector.fromList packages
    val package_ids = Vector.map SI.source_graph_package_id package_vector
    val sources =
      map (fn ({package, kind, logical_name, relative_path, source_path} : source_entry) =>
             SI.restore_source (Vector.sub(package_vector, package)) (Vector.sub(package_ids, package))
               {kind = kind, logical_name = logical_name, source_path = source_path, relative_path = relative_path})
        (#sources record)
      handle Subscript => fall "malformed plan record: package index"
    val source_vector = Vector.fromList sources
    fun source_at i = Vector.sub(source_vector, i) handle Subscript => fall "malformed plan record: source index"
    val selected = #selected record
    (* A slice: the targets and their positions among the sources, each in
       the record's plan, so the part below them is too. *)
    val slice =
      case targets_of of
          NONE => NONE
        | SOME targets_of =>
            let
              val targets = targets_of sources handle SI.Error msg => fall msg
              val roots = BP.target_positions sources targets
                          handle BP.UnknownTarget (target, _) => fall ("no source for target " ^ target)
              val in_plan = Array.array(Vector.length source_vector, false)
              val _ = List.app (fn (entry : node_entry) => Array.update(in_plan, #source entry, true)) selected
                      handle Subscript => fall "malformed plan record: source index"
            in
              if List.all (fn i => Array.sub(in_plan, i)) roots then SOME (targets, roots)
              else fall "a target is outside the record's plan"
            end
    val changed = ref false
    val stamps = ref (Binarymap.mkDict String.compare)
    fun note_stamp path st = stamps := Binarymap.insert(!stamps, path, st)
    val {hol, state, racy, key} = #toolchain record
    val hol_path = HolbuildToolchain.hol tc
    val state_path = HolbuildToolchain.base_state tc
    val toolchain_key =
      case (stamp hol_path, stamp state_path) of
          (SOME h, SOME s) =>
            (note_stamp hol_path h; note_stamp state_path s;
             if not racy andalso same_stamp (h, hol) andalso same_stamp (s, state) then key
             else (changed := true; HolbuildToolchain.toolchain_key tc))
        | _ => fall "the toolchain is missing"
    val _ = if member_kinds graph = #members record then () else fall "a package member appeared or vanished"
    (* The directories whose stat held, whose entries' readability is
       checked once the files' stamps are known. *)
    fun check_dir ({path, stamp = recorded, racy, entries} : dir, held) =
      case stamp path of
          NONE => fall ("directory vanished: " ^ path)
        | SOME st =>
            (note_stamp path st;
             if not racy andalso same_stamp (st, recorded) then (path, entries) :: held
             else
               (changed := true;
                if (SI.observed_entries path handle SI.Error _ => fall ("cannot list " ^ path)) = entries then held
                else if SI.is_dir path then fall ("sources added, removed or renamed in " ^ path)
                else fall ("extra outputs declared in " ^ path ^ " changed")))
    val held_dirs = List.foldl check_dir [] (#dirs record)
    (* Files: the recorded hash while the stat holds, else a fresh one.  A
       generator's file must keep its content, as the plan holds what the
       generator made of it. *)
    val generator_files = Binaryset.addList (Binaryset.empty String.compare, #generator_files record)
    val rehashed = ref 0
    fun hash_file path st =
      case HolbuildManifestUtil.checkout_reads () of
          HolbuildManifestUtil.Untracked => HolbuildHash.file_sha256 path
        | _ => let val (opened, hash) = HolbuildFileUtil.hash_regular_with_stat path
               in if same_stamp (st, SC.ident_of_stat opened) then hash else fall ("file changed while opening " ^ path) end
    val hashes =
      List.foldl
        (fn ({path, stamp = recorded, racy, hash} : file, map) =>
           case SC.regular_ident path of
               NONE => fall ("not a regular file: " ^ path)
             | SOME st =>
                 (note_stamp path st;
                  if not racy andalso same_stamp (st, recorded) then Binarymap.insert(map, path, hash)
                  else
                    let val now = hash_file path st handle IO.Io _ => fall ("cannot read " ^ path)
                    in
                      if now <> hash andalso Binaryset.member(generator_files, path)
                      then fall ("a generator's file changed: " ^ path)
                      else (changed := true;
                            rehashed := !rehashed + 1;
                            Binarymap.insert(map, path, now))
                    end))
        (Binarymap.mkDict String.compare) (#files record)
    fun hash_of path = Binarymap.peek(hashes, path)
    val _ =
      List.app
        (fn dir => case mode_change (Option.isSome o hash_of) dir of SOME reason => fall reason | NONE => ())
        held_dirs
    val moved_input_dirs =
      List.foldl
        (fn ({path, stamp = recorded, racy} : stamped_dir, set) =>
           case stamp path of
               SOME st => (note_stamp path st;
                           if not racy andalso same_stamp (st, recorded) then set
                           else (changed := true; Binarymap.insert(set, path, ())))
             | NONE => (changed := true; Binarymap.insert(set, path, ())))
        (Binarymap.mkDict String.compare) (#input_dirs record)
    fun dir_moved path = Option.isSome (Binarymap.peek(moved_input_dirs, path))
    (* Sources whose content moved are analysed again through the .deps cache. *)
    val current_hash =
      map (fn (entry : node_entry) =>
             let val path = #source_path (source_at (#source entry))
             in getOpt (hash_of path, #hash entry) end)
        selected
    val moved =
      List.filter (fn (entry : node_entry, hash) => hash <> #hash entry) (ListPair.zip (selected, current_hash))
    val requests =
      map (fn (entry : node_entry, hash) =>
             let val source = source_at (#source entry)
             in {cache_path = BP.dependency_cache_path source, source_path = #source_path source, source_hash = hash} end)
        moved
    val _ = configure_analyser tc
    val facts = HolbuildDependencies.prefetch_cached_with_hash requests
    val moved_deps =
      ListPair.foldl
        (fn ((entry : node_entry, _), SOME deps, map) => Binarymap.insert(map, #source entry, deps)
          | ((entry, _), NONE, _) => fall ("cannot analyse " ^ #source_path (source_at (#source entry))))
        (Binarymap.mkDict Int.compare) (moved, facts)
    fun deps_of (entry : node_entry) = getOpt (Binarymap.peek(moved_deps, #source entry), #deps entry)
    val preparation = HolbuildPackagePrepare.prepare record_generator_runs graph
    val analysis =
      HolbuildComponentProvider.restored_analysis_state preparation
        (ListPair.map (fn (entry : node_entry, hash) => (source_at (#source entry), hash, deps_of entry))
                      (selected, current_hash))
    (* A dependency change replans over the recorded sources. A slice
       replans from its own roots. *)
    val reresolved = List.exists (fn (entry, _) => deps_of entry <> #deps entry) moved
    val root_positions = case slice of SOME (_, roots) => roots | NONE => #roots record
    val plan =
      if reresolved orelse Option.isSome slice then
        let
          val discovery = SI.restored_discovery packages sources
          val components =
            HolbuildComponentProvider.load HolbuildComponentProvider.LiveProvider
              {preparation = preparation, discovery = discovery}
          fun roots _ nodes =
            let val node_vector = Vector.fromList nodes
            in map (fn i => Vector.sub(node_vector, i)) root_positions end
            handle Subscript => fall "malformed plan record: root index"
        in
          BP.plan_roots components analysis (#holdir tc)
            (SI.sources_of discovery) roots
        end
      else
        (BP.restore {holdir = #holdir tc, sources = sources, roots = #roots record,
                     selected = map #source selected, analysis = analysis,
                     edges = map (fn ({symbolic, resolved, external, ...} : node_entry) =>
                                    {symbolic = symbolic, resolved = resolved, external = external}) selected}
         handle Subscript => fall "malformed plan record: node index")
    val recorded_key_at = Array.array(Vector.length source_vector, "")
    val _ = List.app (fn (entry : node_entry) => Array.update(recorded_key_at, #source entry, #input_key entry)) selected
    (* A node's project dependencies are its resolved targets, first
       appearance first, as BP.direct_project_deps lists them. *)
    fun recorded_dep_keys (entry : node_entry) =
      let
        fun add ((target, _, _), (seen, keys)) =
          if Option.isSome (Binarymap.peek(seen, target)) then (seen, keys)
          else (Binarymap.insert(seen, target, ()), Array.sub(recorded_key_at, target) :: keys)
      in
        rev (#2 (List.foldl add (Binarymap.mkDict Int.compare, []) (#resolved entry)))
      end
      handle Subscript => fall "malformed plan record: node index"
    val recorded_hashes =
      List.foldl (fn ({path, hash, ...} : file, map) => Binarymap.insert(map, path, hash))
        (Binarymap.mkDict String.compare) (#files record)
    val recorded_expansions =
      List.foldl (fn (expansion as {package, base, decl, ...} : expansion, map) =>
                    Binarymap.insert(map, package ^ "\000" ^ base ^ "\000" ^ decl, expansion))
        (Binarymap.mkDict String.compare) (#expansions record)
    fun file_unchanged (_, abs) =
      case (hash_of abs, Binarymap.peek(recorded_hashes, abs)) of
          (SOME now, SOME recorded) => now = recorded
        | _ => false
    (* The plan holds the SML sources theories write as the record found
       them; whether those theories are up to date the caller checks. *)
    val _ =
      List.app
        (fn path => if file_unchanged ("", path) then () else fall ("a generated SML source changed: " ^ path))
        (List.concat (map (BP.generated_sources plan) (BP.generated_source_owner_nodes plan)))
    (* Extra inputs of the selected nodes: an expansion whose directories
       moved is redone; file hashes come from the check above. *)
    fun recorded_expansion node (_, base, decl) =
      case Binarymap.peek(recorded_expansions,
                          #package (BP.source_of node) ^ "\000" ^ base ^ "\000" ^ decl) of
          SOME (expansion as {dirs, ...}) => if List.exists dir_moved dirs then NONE else SOME expansion
        | NONE => NONE
    val _ =
      List.app
        (fn node =>
           List.app
             (fn decl =>
                case recorded_expansion node decl of
                    NONE => ()
                  | SOME {package, base, decl, files, dirs} =>
                      (BP.remember_input_expansion plan package base decl
                         {files = files, dirs = map (fn path => (path, Binarymap.peek (!stamps, path))) dirs};
                       List.app (fn (_, abs) => Option.app (BP.remember_input_hash plan abs) (hash_of abs)) files))
             (BP.extra_input_decls plan node))
        (BP.selected_nodes plan)
    fun inputs_unchanged node =
      List.all
        (fn decl =>
           case recorded_expansion node decl of
               NONE => false
             | SOME {files, ...} => List.all file_unchanged files)
        (BP.extra_input_decls plan node)
    (* Input keys: a node keeps its recorded key while its source hash, its
       inputs and its dependencies' keys are unchanged. *)
    val recorded_nodes =
      ListPair.foldl
        (fn (entry : node_entry, hash, map) => Binarymap.insert(map, source_key (source_at (#source entry)), (entry, hash)))
        (Binarymap.mkDict String.compare) (selected, current_hash)
    val _ =
      List.app
        (fn node =>
           case Binarymap.peek(recorded_nodes, BP.key node) of
               SOME (entry, hash) =>
                 if hash <> #hash entry orelse not (inputs_unchanged node) then ()
                 else
                   BP.remember_input_key plan node
                     {toolchain_key = #action_toolchain_key record, config_lines = #config_lines entry,
                      dep_keys = recorded_dep_keys entry,
                      input_key = #input_key entry, extra_inputs_key = #extra_inputs_key entry}
             | NONE => ())
        (BP.selected_nodes plan)
  in
    Restored {index = sources, targets = case slice of SOME (targets, _) => targets | NONE => #targets record,
              plan = plan, toolchain_key = toolchain_key, changed = !changed, reresolved = reresolved,
              sliced = Option.isSome slice, record = record, stamps = !stamps, rehashed = !rehashed}
  end
  handle Fall reason => Fallback reason

fun other_records dir fingerprint =
  let
    val prefix = OS.Path.concat (dir, inputs_part fingerprint ^ "-")
    val exact = OS.Path.concat (dir, fingerprint)
  in
    List.filter (fn path => String.isPrefix prefix path andalso path <> exact) (records_newest_first dir)
  end

fun restore {dir, graph, tc, fingerprint, start_ns, targets_of, record_generator_runs} =
  let
    val inputs = {graph = graph, tc = tc, fingerprint = fingerprint, start_ns = start_ns,
                  record_generator_runs = record_generator_runs}
    val missing = Fallback "no plan record for these inputs"
    fun slice [] = missing
      | slice (path :: rest) =
          case read_optional path of
              NONE => slice rest
            | SOME text =>
                case restore_record inputs text targets_of of
                    Fallback _ => slice rest
                  | restored => restored
  in
    case (read_optional (OS.Path.concat (dir, fingerprint)), targets_of) of
        (SOME text, _) => restore_record inputs text NONE
      | (NONE, NONE) => missing
      | (NONE, SOME _) => slice (other_records dir fingerprint)
  end

fun changed_keys (record : t) index plan keys =
  let
    val sources = Vector.fromList index
    val recorded =
      List.foldl
        (fn (entry : node_entry, map) =>
           Binarymap.insert(map, source_key (Vector.sub(sources, #source entry)), #input_key entry))
        (Binarymap.mkDict String.compare) (#selected record)
  in
    List.foldl
      (fn (node, n) => if Binarymap.peek(recorded, BP.key node) = SOME (BP.input_key_for keys node) then n else n + 1)
      0 (BP.selected_nodes plan)
  end

(* A source as the plan reads it; restored sources keep no node identities
   or canonical artifacts (SI.restore_source). *)
fun source_text (source : SI.source) =
  let
    val node = #node source
    fun artifacts ({generated, objects, theory_data} : SI.artifacts) =
      String.concatWith "," (generated @ ["|"] @ objects @ ["|"] @ theory_data)
  in
    String.concatWith " "
      [#package source, #package_root source, SI.kind_string (#kind source), #logical_name source,
       #source_path source, #relative_path source, artifacts (#artifacts source),
       #package_id node, #relative_path node, #logical_name node, SI.kind_string (#kind node),
       SI.origin_tag (#origin node), SI.policy_render (#policy node), SI.execution_policy_render (#policy node),
       SI.policy_render (#policy source)]
  end

fun deps_text ({loads, uses, extra_deps, extra_outputs, holdep_mentions} : HolbuildDependencies.t) =
  String.concatWith " | " (map (String.concatWith ",") [loads, uses, extra_deps, extra_outputs, holdep_mentions])

fun plan_lines ({index, targets, plan, ...} : {index : SI.source list, targets : string list,
                                               entry_plan : BP.t option, plan : BP.t,
                                               toolchain_key : string, components : 'a option}, keys) =
  let
    fun node_lines node =
      let
        val name = BP.package node ^ ":" ^ BP.relative_path node
        fun tagged tag values = map (fn value => name ^ " " ^ tag ^ " " ^ value) values
        fun reason r = BP.dependency_reason_text r
      in
        tagged "source" [source_text (BP.source_of node)] @
        tagged "hash" [BP.source_hash plan node] @
        tagged "facts" [deps_text (BP.dependencies plan node)] @
        tagged "symbolic" (map (fn BP.SymbolicDependency {from_node, name, reason = r} =>
                                  String.toString from_node ^ " " ^ name ^ " " ^ reason r)
                             (BP.symbolic_dependencies plan node)) @
        tagged "resolved" (map (fn {from_node, to_node, symbolic_name, reason = r} =>
                                  String.toString from_node ^ " " ^ String.toString to_node ^ " " ^
                                  symbolic_name ^ " " ^ reason r)
                             (BP.resolved_dependency_edges plan node)) @
        tagged "external" (map (fn {from_node, name, kind, reason = r} =>
                                  String.toString from_node ^ " " ^ name ^ " " ^ external_kind_text kind ^ " " ^ reason r)
                             (BP.external_dependencies plan node)) @
        tagged "unresolved" (map (fn {from_node, name, reason = r} =>
                                    String.toString from_node ^ " " ^ name ^ " " ^ reason r)
                               (BP.unresolved_dependencies plan node)) @
        (* Only the set of incoming edges matters: full planning lists them
           in bootstrap order, which the record does not keep. *)
        tagged "reverse" (BP.sort_strings
                            (map (fn {from_node, to_node, symbolic_name, reason = r} =>
                                    String.toString from_node ^ " " ^ String.toString to_node ^ " " ^
                                    symbolic_name ^ " " ^ reason r)
                                 (BP.reverse_dependency_edges plan node))) @
        tagged "external_theories" [String.concatWith "," (BP.direct_external_theories plan node)] @
        tagged "external_libs" [String.concatWith "," (BP.direct_external_libs plan node)] @
        tagged "extra_inputs_key" [getOpt (BP.extra_inputs_key plan node, "none")] @
        tagged "input_key" [BP.input_key_for keys node]
      end
  in
    ["targets " ^ String.concatWith "," targets] @
    map (fn source => "discovered " ^ source_text source) index @
    map (fn node => "universe " ^ String.toString (BP.key node)) (BP.universe_nodes plan) @
    map (fn node => "root " ^ String.toString (BP.key node)) (BP.root_nodes plan) @
    map (fn node => "selected " ^ String.toString (BP.key node)) (BP.selected_nodes plan) @
    List.concat (map node_lines (BP.selected_nodes plan))
  end

fun compare ((from_record, record_keys), (from_full, full_keys)) =
  let
    fun first_difference (a :: rest_a, b :: rest_b) =
          if a = b then first_difference (rest_a, rest_b) else SOME (a, b)
      | first_difference ([], []) = NONE
      | first_difference (a :: _, []) = SOME (a, "(nothing)")
      | first_difference ([], b :: _) = SOME ("(nothing)", b)
  in
    case first_difference (plan_lines (from_record, record_keys), plan_lines (from_full, full_keys)) of
        NONE => ()
      | SOME (recorded, planned) =>
          raise Error ("plan record check failed: the plan from the record has\n  " ^ recorded ^
                       "\nwhere full planning has\n  " ^ planned)
  end

end
end

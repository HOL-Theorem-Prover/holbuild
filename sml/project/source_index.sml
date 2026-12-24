structure HolbuildSourceIndex : sig
  exception Error of string
  exception ErrorWithDebugArtifacts of
     string * HolbuildStatus.debug_artifacts

  datatype kind = TheoryScript | Sml | Sig
  datatype source_origin = DeclaredSource | GeneratedSource
  type artifacts =
    { generated : string list,
      objects : string list,
      theory_data : string list }
  type source_node =
    { package_id : string,
      relative_path : string,
      logical_name : string,
      kind : kind,
      origin : source_origin,
      policy : HolbuildProject.action_policy }
  type source =
    { node : source_node,
      package : string,
      package_root : string,
      kind : kind,
      logical_name : string,
      source_path : string,
      relative_path : string,
      artifacts : artifacts,
      policy : HolbuildProject.action_policy }
  type package_inventory
  type t = source list
  type discovery
  type observed_dir = string * string * HolbuildStatCache.ident option * string list

  val declared_root_entries:
     source list -> HolbuildProject.package -> (string * string) list
  val default_targets_with:
     HolbuildProject.resolution ->
       source list -> HolbuildProject.t -> string list
  val describe_source: source -> unit
  val dirname: string -> string
  (* Whether the package's `members` name the file at its relative path itself. *)
  val names_member: HolbuildProject.package -> string -> bool
  (* What discovery makes of a file at the relative path in a package with this identity. *)
  val source_at: HolbuildProject.package -> string -> string -> source option
  (* Whether discovery of the package takes the file at its relative path. *)
  val discovers_file: HolbuildProject.package -> string -> bool
  (* Whether discovery that scans the package's members under ROOT would reach
     PATH if a file were there.  PLACES gives the places a path is read through,
     the last being where it ends; PATH is a first place. *)
  val reaches_file: (string -> string list) -> HolbuildProject.package -> {root: string, path: string} -> bool
  val discover_package : (string * t) list -> HolbuildProject.package -> t
  val discover_prepared_with_inventories :
    {observe_dirs: bool} -> (string * t) list -> HolbuildPackagePrepare.t ->
      {discovery: discovery, dirs: observed_dir list}
  val drop_suffix: string -> string -> string
  val entry_name: string -> string
  val execution_policy_render:
     HolbuildPackageDefinition.action_policy -> string
  val existing_object_dirs: t -> string list
  val expand_group_tokens:
     source list -> HolbuildProject.package -> string list -> string list
  val extra_output_decl_problem: string -> string option
  val extra_output_declarations: string -> string list
  val extra_output_root_current: HolbuildProject.package -> string -> bool
  val extra_output_root_identity: HolbuildProject.package -> string
  val extra_output_root_marker: string -> string
  (* With --generated-inputs, the caller vouches for the generated files
     already in the checkout. *)
  val take_generated_inputs: unit -> unit
  val takes_generated_inputs: unit -> bool
  val glob_match: string -> string -> bool
  val inventories_of: discovery -> package_inventory list
  val inventory_nodes: package_inventory -> source_node list
  val inventory_package_name: package_inventory -> string
  val is_dir: string -> bool
  val is_link: string -> bool
  val is_path_target: CharVector.vector -> bool
  val is_readable: string -> bool
  val join: string -> string -> string
  val kind_string: kind -> string
  val normalize_path: string -> string
  val observed_entries: string -> string list
  val origin_tag: source_origin -> string
  val package_has_default_targets: HolbuildProject.package -> bool
  val path_target_candidates: string -> string list
  val policy_render: HolbuildPackageDefinition.action_policy -> string
  val prevalidate_graph : {observe_dirs: bool} -> HolbuildProjectGraph.t ->
    {scans: (string * t) list, dirs: observed_dir list}
  val relative_path: string -> string -> string
  val resolve_path_targets:
     source list -> CharVector.vector list -> string list
  val restore_source :
    HolbuildProject.package -> string ->
    {kind : kind, logical_name : string, relative_path : string, source_path : string} -> source
  val restored_discovery:
     HolbuildProject.package list -> source list -> discovery
  val root_package_targets: source list -> HolbuildProject.t -> string list
  val script_extra_outputs: source -> string list
  val skip_dir: string -> bool
  val sort_unique_strings: string list -> string list
  val source_graph_package_id: HolbuildProject.package -> string
  val source_module: string -> (kind * string) option
  val sources_of: discovery -> t
  val unreadable_entry: string -> bool
end =
struct

structure Path = OS.Path
structure FS = OS.FileSys

exception Error of string
exception ErrorWithDebugArtifacts of string * HolbuildStatus.debug_artifacts

datatype kind = TheoryScript | Sml | Sig
datatype source_origin = DeclaredSource | GeneratedSource

type artifacts =
  { generated : string list,
    objects : string list,
    theory_data : string list }

type source_node =
  { package_id : string,
    relative_path : string,
    logical_name : string,
    kind : kind,
    origin : source_origin,
    policy : HolbuildProject.action_policy }

type source =
  { node : source_node,
    package : string,
    package_root : string,
    kind : kind,
    logical_name : string,
    source_path : string,
    relative_path : string,
    artifacts : artifacts,
    policy : HolbuildProject.action_policy }

type package_inventory =
  { package_name : string,
    nodes : source_node list }

type t = source list

type discovery =
  { inventories : package_inventory list,
    sources : t }

val has_suffix = HolbuildFileUtil.has_suffix

fun drop_suffix suffix s =
  if has_suffix suffix s then String.substring(s, 0, size s - size suffix)
  else raise Error ("expected suffix " ^ suffix ^ " in " ^ s)

(* Path.concat, without its parse and rebuild of both paths when ROOT is
   non-empty and REL relative: discovery and the plan record join paths for
   every source. *)
fun join root rel =
  if rel = "" then root
  else if String.isPrefix "/" rel then Path.concat(root, rel)
  else if root = "" then rel
  else if String.isSuffix "/" root then root ^ rel
  else root ^ "/" ^ rel

fun normalize_path path = Path.mkCanonical path handle Path.InvalidArc => path

fun relative_path root path =
  let
    val root = normalize_path root
    val path = normalize_path path
    val root' = if has_suffix "/" root then root else root ^ "/"
  in
    if String.isPrefix root' path then String.extract(path, size root', NONE)
    else path
  end

(* Path.splitDirFile and Path.splitBaseExt on a relative path, by scanning
   for its last separator: the plan record rebuilds the artifacts of every
   discovered source. *)
fun last_index c text =
  let fun loop i = if i < 0 then NONE else if String.sub(text, i) = c then SOME i else loop (i - 1)
  in loop (size text - 1) end

fun dirname rel =
  case last_index #"/" rel of
      NONE => ""
    | SOME 0 => "/"
    | SOME i => String.substring(rel, 0, i)
fun filename rel =
  case last_index #"/" rel of
      NONE => rel
    | SOME i => String.extract(rel, i + 1, NONE)

(* REL without its extension, as Path.splitBaseExt finds it: a final dot
   that neither starts nor ends the file name. *)
fun base_of rel =
  let val start = case last_index #"/" rel of NONE => 0 | SOME i => i + 1
  in
    case last_index #"." rel of
        SOME i => if i > start andalso i < size rel - 1 then String.substring(rel, 0, i) else rel
      | NONE => rel
  end

fun obj_path artifact_root rel ext = join artifact_root (join "obj" (base_of rel ^ ext))

fun theory_artifacts root rel theory =
  let val dir = join root (join "obj" (dirname rel))
      fun at ext = join dir (theory ^ ext)
  in
    { generated = [at ".sig", at ".sml"],
      objects = [obj_path root rel ".uo", at ".ui", at ".uo"],
      theory_data = [at ".dat"] }
  end

fun sml_artifacts root rel =
  { generated = [], objects = [obj_path root rel ".ui", obj_path root rel ".uo"], theory_data = [] }

fun sig_artifacts root rel =
  { generated = [], objects = [obj_path root rel ".ui"], theory_data = [] }

fun frame text = Int.toString (size text) ^ ":" ^ text
fun framed fields = String.concat (map frame fields)
fun framed_list tag values = [tag, Int.toString (length values)] @ values

fun policy_render (HolbuildProject.ActionPolicy
      {logical, deps, loads, extra_inputs, ...}) =
  let fun extra (HolbuildProject.ExtraInput {path}) = path
  in
    framed
      (["holbuild-source-policy-v1", logical] @
       framed_list "deps" deps @ framed_list "loads" loads @
       framed_list "extra" (map extra extra_inputs))
  end

fun execution_policy_render (HolbuildProject.ActionPolicy
      {impure, cache, always_reexecute, ...}) =
  let fun bool true = "1" | bool false = "0"
  in framed ["holbuild-source-execution-policy-v1",
             bool impure, bool cache, bool always_reexecute] end

fun origin_tag DeclaredSource = "declared"
  | origin_tag GeneratedSource = "generated"

fun source_origin generated_paths relative_path =
  if List.exists (fn path => path = relative_path) generated_paths then
    GeneratedSource
  else DeclaredSource

fun make_source package package_id package_root policies generated_paths kind logical_name source_path relative_path artifacts =
  let
    val policy = HolbuildProject.action_policy_for policies logical_name
    val node =
      {package_id = package_id,
       relative_path = relative_path,
       logical_name = logical_name,
       kind = kind,
       origin = source_origin generated_paths relative_path,
       policy = policy}
  in
    {node = node,
     package = package,
     package_root = package_root,
     kind = kind,
     logical_name = logical_name,
     source_path = source_path,
     relative_path = relative_path,
     artifacts = artifacts,
     policy = policy}
  end

fun source_artifacts artifact_root kind relative_path logical_name =
  case kind of
      TheoryScript => theory_artifacts artifact_root relative_path logical_name
    | Sml => sml_artifacts artifact_root relative_path
    | Sig => sig_artifacts artifact_root relative_path

fun restore_source package package_id {kind, logical_name, source_path, relative_path} =
  let
    val artifact_root = HolbuildProject.package_artifact_root package
    val generated_paths =
      List.concat (map HolbuildProject.generator_outputs (HolbuildProject.package_generators package))
    val artifacts = source_artifacts artifact_root kind relative_path logical_name
  in
    make_source (HolbuildProject.package_name package) package_id (HolbuildProject.package_root package)
      (HolbuildProject.package_action_policies package) generated_paths kind logical_name source_path relative_path artifacts
  end

fun generated_theory_artifact file =
  has_suffix "Theory.sml" file orelse
  has_suffix "Theory.sig" file

(* The kind and logical name discovery gives a source file named FILE. *)
fun source_module file =
  if generated_theory_artifact file then NONE
  else if has_suffix "Script.sml" file then SOME (TheoryScript, drop_suffix "Script.sml" file ^ "Theory")
  else if has_suffix ".sml" file then SOME (Sml, drop_suffix ".sml" file)
  else if has_suffix ".sig" file then SOME (Sig, drop_suffix ".sig" file)
  else NONE

fun classify package package_id source_root artifact_root policies generated_paths abs_path =
  let val rel = relative_path source_root abs_path
  in
    Option.map (fn (kind, logical) =>
        make_source package package_id source_root policies generated_paths kind logical abs_path rel
          (source_artifacts artifact_root kind rel logical))
      (source_module (filename rel))
  end

fun source_at package package_id rel =
  let val root = HolbuildProject.package_root package
  in
    classify (HolbuildProject.package_name package) package_id root (HolbuildProject.package_artifact_root package)
      (HolbuildProject.package_action_policies package)
      (List.concat (map HolbuildProject.generator_outputs (HolbuildProject.package_generators package)))
      (join root rel)
  end

val is_dir = HolbuildFileUtil.is_dir
fun is_link path = FS.isLink path handle OS.SysErr _ => false
val is_readable = HolbuildFileUtil.readable

val glob_match = HolbuildManifestUtil.glob_match
val excluded = HolbuildManifestUtil.path_matches

fun insert_unique_string (value, values) =
  case values of
      [] => [value]
    | x :: xs =>
        (case String.compare(value, x) of
             LESS => value :: values
           | EQUAL => values
           | GREATER => x :: insert_unique_string (value, xs))

fun sort_unique_strings values = List.foldl insert_unique_string [] values

fun unique_strings values =
  let
    fun add (value, (seen, acc)) =
      if List.exists (fn existing => existing = value) seen then (seen, acc)
      else (value :: seen, value :: acc)
    val (_, acc) = List.foldl add ([], []) values
  in
    rev acc
  end

fun skip_dir name = String.isPrefix "." name orelse name = "_build"

fun list_dir path =
  let
    val stream = FS.openDir path
      handle OS.SysErr _ => raise Error ("could not read directory: " ^ path)
    fun loop acc =
      case FS.readDir stream of
          NONE => rev acc before FS.closeDir stream
        | SOME name => loop (name :: acc)
  in
    loop [] handle e => (FS.closeDir stream; raise e)
  end

fun list_dir_if_readable path = list_dir path handle Error _ => []

fun scan_file package package_id source_root artifact_root policies generated_paths excludes exclude_globs path acc =
  if excluded excludes exclude_globs (relative_path source_root path) then acc
  else case classify package package_id source_root artifact_root policies generated_paths path of
      NONE => acc
    | SOME source => source :: acc

fun source_or_manifest name =
  has_suffix ".sml" name orelse has_suffix ".sig" name orelse
  List.exists (fn manifest => manifest = name) HolbuildManifestUtil.manifest_filenames

(* An entry of directory PATH whose appearance, disappearance, renaming or
   change of kind can change what discovery finds, tagged with its kind: a
   subdirectory discovery may walk (d), a source or a manifest that makes a
   subdirectory a package of its own (f), or a link with such a name (l),
   which discovery skips but a manifest search follows.  D and F mark
   entries discovery skips because it cannot read them. *)
fun classified_entry path name =
  if String.isPrefix "." name then NONE
  else
    let
      val path' = join path name
      val stat = SOME (Posix.FileSys.lstat path') handle OS.SysErr _ => NONE
      fun is kind = case stat of NONE => false | SOME stat => kind stat
    in
      if is Posix.FileSys.ST.isLink then
        if source_or_manifest name then SOME ("l" ^ name) else NONE
      else if is Posix.FileSys.ST.isDir then
        if skip_dir name then NONE
        else SOME ((if is_readable path' then "d" else "D") ^ name)
      else if source_or_manifest name andalso not (generated_theory_artifact name)
      then SOME ((if is_readable path' then "f" else "F") ^ name)
      else NONE
    end

(* Sorted: the order readDir lists entries in can change with the entries. *)
fun classified_names path names = sort_unique_strings (List.mapPartial (classified_entry path) names)

fun classified_entries path = classified_names path (list_dir path)

(* Making an entry readable changes no directory's stat. *)
fun unreadable_entry entry = String.isPrefix "D" entry orelse String.isPrefix "F" entry
fun entry_name entry = String.extract (entry, 1, NONE)

(* The directories discovery listed, each with the package whose scan listed
   it, its stat taken before the listing and its classified entries, so a later run can tell from a stat
   whether discovery would find the same sources.  Subdirectories discovery
   skips because they hold a manifest are listed too: removing the manifest
   would make discovery walk them. *)
type observed_dir = string * string * HolbuildStatCache.ident option * string list

fun with_observed_dirs observe_dirs scan =
  if observe_dirs then
    let
      val dirs = ref ([] : observed_dir list)
      val result = scan (fn dir => dirs := dir :: !dirs)
    in
      (result, rev (!dirs))
    end
  else (scan ignore, [])

fun extra_output_decl_problem path =
  let
    val components = String.tokens (fn c => c = #"/" orelse c = #"\\") path
    fun bad problem = SOME (problem ^ ": " ^ path)
  in
    if path = "" then SOME "contains an empty path"
    else if Path.isAbsolute path then bad "path must be relative to the declaring source"
    else if List.exists (fn component => component = "." orelse component = "..") components then
      bad "path must not contain . or .. components"
    else if String.isSuffix "/" path orelse String.isSuffix "\\" path then
      bad "path must name a file, not a directory"
    else if CharVector.exists (fn c => c = #"*" orelse c = #"?" orelse c = #"[" orelse c = #"]") path then
      bad "path must be a fixed file path, not a glob"
    else if List.null components then bad "contains an invalid path"
    else NONE
  end

(* Declarations a build would refuse declare nothing to the lookups here. *)
fun valid_extra_output_decl path = not (Option.isSome (extra_output_decl_problem path))

fun extra_output_declarations path =
  let
    val regular =
      case HolbuildManifestUtil.checkout_reads () of HolbuildManifestUtil.Untracked => false | _ => true
  in
    List.filter valid_extra_output_decl (HolbuildDependencies.textual_extra_outputs {regular = regular} path)
  end

(* A common prefix preserves the declaration parser's sorted, unique order. *)
fun declaration_entries path =
  map (fn output => "o" ^ output) (extra_output_declarations path)
  handle IO.Io _ => raise Error ("cannot read " ^ path)
       | HolbuildDependencies.Error _ => []

fun observed_entries path = if is_dir path then classified_entries path else declaration_entries path

fun observe_declarations observe package path =
  let val stamp = HolbuildStatCache.stat_ident path
  in observe (package, path, stamp, declaration_entries path) end
  handle Error _ => ()

fun observe_boundary_dir observe package path =
  let val stamp = HolbuildStatCache.stat_ident path
  in observe (package, path, stamp, classified_entries path) end
  handle Error _ => ()

fun scan_dir observe package package_id source_root artifact_root policies generated_paths excludes exclude_globs path acc =
  let
    fun scan at_root path acc =
      let
        val stamp = HolbuildStatCache.stat_ident path
        val entries = List.mapPartial (classified_entry path) (list_dir_if_readable path)
        fun manifest entry =
          List.exists (fn name => entry_name entry = name) HolbuildManifestUtil.manifest_filenames
        fun scan_entry (entry, acc) =
          let val child = join path (entry_name entry)
          in
            case String.sub (entry, 0) of
                #"d" => scan false child acc
              | #"f" => scan_file package package_id source_root artifact_root policies generated_paths excludes exclude_globs child acc
              | _ => acc
          end
      in
        if not at_root andalso List.exists manifest entries
        then (observe (package, path, stamp, sort_unique_strings entries); acc)
        else if not at_root andalso excluded excludes exclude_globs (relative_path source_root path) then acc
        else
          let val result = List.foldl scan_entry acc entries
          in observe (package, path, stamp, sort_unique_strings entries); result end
      end
  in
    scan true path acc
  end

fun compare_source (a : source, b : source) =
  case String.compare(#package a, #package b) of
      EQUAL => String.compare(#relative_path a, #relative_path b)
    | order => order

fun compatible_same_name (a : source) (b : source) =
  #package a = #package b andalso
  (case (#kind a, #kind b) of
       (Sml, Sig) => true
     | (Sig, Sml) => true
     | _ => false)

fun by_logical (sources : source list) =
  let
    fun conflicts source other = not (compatible_same_name source other)
    fun insert (source, seen) =
      case Binarymap.peek(seen, #logical_name source) of
          NONE => Binarymap.insert(seen, #logical_name source, [source])
        | SOME same_name =>
            (case List.find (conflicts source) same_name of
                 NONE => Binarymap.insert(seen, #logical_name source,
                                          source :: same_name)
               | SOME other =>
                   raise HolbuildProject.Error ("duplicate logical name " ^ #logical_name source ^ ": " ^
                                                #package other ^ ":" ^ #relative_path other ^ " and " ^
                                                #package source ^ ":" ^ #relative_path source))
  in
    ignore (List.foldl insert (Binarymap.mkDict String.compare) sources);
    sources
  end

fun split_sources xs =
  let
    fun loop left right rest =
      case rest of
          [] => (left, right)
        | [x] => (x :: left, right)
        | x :: y :: more => loop (x :: left) (y :: right) more
  in
    loop [] [] xs
  end

fun merge_sources left right =
  case (left, right) of
      ([], _) => right
    | (_, []) => left
    | (l :: ls, r :: rs) =>
        if compare_source(l, r) <> GREATER then
          l :: merge_sources ls right
        else
          r :: merge_sources left rs

fun sort_sources sources =
  case sources of
      [] => []
    | [_] => sources
    | _ =>
        let val (left, right) = split_sources sources
        in merge_sources (sort_sources left) (sort_sources right) end

fun validate_action_policies package_name policies sources =
  let
    fun has_logical logical =
      List.exists
        (fn source => #package source = package_name andalso #logical_name source = logical)
        sources
    fun validate policy =
      let val logical = HolbuildProject.action_policy_logical policy
      in
        if has_logical logical then ()
        else raise HolbuildProject.Error ("action policy references unknown target " ^
                                          package_name ^ ":" ^ logical)
      end
  in
    List.app validate policies
  end

fun scan_member observe name package_id source_root artifact_root policies generated_paths excludes exclude_globs (member, acc) =
  if is_dir member then scan_dir observe name package_id source_root artifact_root policies generated_paths excludes exclude_globs member acc
  else if is_readable member then scan_file name package_id source_root artifact_root policies generated_paths excludes exclude_globs member acc
  else raise HolbuildProject.Error ("member does not exist: " ^ member)

fun source_graph_package_id package =
  let val definition = HolbuildProject.package_definition_of package
  in
    HolbuildHash.string_sha256
      (framed
        ["holbuild-source-graph-package-v1",
         HolbuildPackageDefinition.source_definition_id definition,
         HolbuildPackageDefinition.dependency_definition_id definition,
         HolbuildPackageDefinition.action_dependency_policy_id definition,
         HolbuildPackageDefinition.action_input_policy_id definition])
  end

fun member_contains member path =
  let
    val member = normalize_path member
    val path = normalize_path path
    val prefix = if has_suffix "/" member then member else member ^ "/"
  in
    path = member orelse String.isPrefix prefix path
  end

fun names_member package rel =
  let val root = HolbuildProject.package_root package
  in
    List.exists (fn member => normalize_path (HolbuildProject.abs_under root member) = normalize_path (join root rel))
      (HolbuildProject.package_members package)
  end

fun reaches_file places package {root, path} =
  let
    fun shown member rel = normalize_path (join member rel)
    val is_excluded = excluded (HolbuildProject.package_excludes package) (HolbuildProject.package_exclude_globs package)
    fun in_member member =
      let
        val found = places (normalize_path (HolbuildProject.abs_under root member))
        val top = List.last found
        fun walked "" = true
          | walked dir =
              not (skip_dir (filename dir)) andalso not (is_link (join top dir)) andalso
              not (is_excluded (shown member dir)) andalso
              not (isSome (HolbuildManifestUtil.select_manifest_in (join top dir))) andalso walked (dirname dir)
        val rel = relative_path top path
      in
        (path = hd found andalso not (is_excluded (normalize_path member))) orelse
        (path <> top andalso member_contains top path andalso not (String.isPrefix "." (filename rel)) andalso
         not (is_excluded (shown member rel)) andalso walked (dirname rel))
      end
  in List.exists in_member (HolbuildProject.package_members package) end

fun discovers_file package rel =
  let
    val root = HolbuildProject.package_root package
    val path = normalize_path (join root rel)
  in
    reaches_file (fn path => [path]) package {root = root, path = path} andalso
    classified_entry (dirname path) (filename path) = SOME ("f" ^ filename path)
  end

fun scan_key name source_root = name ^ "\000" ^ source_root

(* A pin or override can invalidate the files even if their declarations still match. *)
fun extra_output_root_identity package =
  let
    val provenance = HolbuildProject.package_provenance package
    fun location path = OS.FileSys.realPath path handle OS.SysErr _ => normalize_path path
  in
    String.concatWith "\n"
      [HolbuildPackageProvenance.snapshot_text (HolbuildPackageProvenance.snapshot provenance),
       HolbuildPackageProvenance.retrieval_text (HolbuildPackageProvenance.retrieval provenance),
       location (HolbuildPackageProvenance.source_root provenance),
       location (HolbuildPackageProvenance.package_root provenance)]
  end

fun extra_output_root_marker root = root ^ ".source"

local val taken = ref false
in
fun take_generated_inputs () = taken := true
fun takes_generated_inputs () = !taken
end

(* Only holders of the project lock can empty a stale extra-output root. *)
fun extra_output_root_current package root =
  is_dir root andalso
  (takes_generated_inputs () orelse
   (SOME (HolbuildFileUtil.read_text (extra_output_root_marker root))
    handle IO.Io _ => NONE) = SOME (extra_output_root_identity package))

fun package_source_scan observe package =
  let
    val name = HolbuildProject.package_name package
    val package_id = source_graph_package_id package
    val source_root = HolbuildProject.package_root package
    val artifact_root = HolbuildProject.package_artifact_root package
    val policies = HolbuildProject.package_action_policies package
    val generators = HolbuildProject.package_generators package
    val generated_paths = List.concat (map HolbuildProject.generator_outputs generators)
    val excludes = HolbuildProject.package_excludes package
    val exclude_globs = HolbuildProject.package_exclude_globs package
    val members =
      map (fn member => HolbuildProject.abs_under source_root member)
        (HolbuildProject.package_members package)
    fun scan_from root =
      scan_member observe name package_id root artifact_root policies generated_paths excludes exclude_globs
    fun declared_output (output, sources) =
      let
        val path = HolbuildProject.abs_under source_root output
        val rel = relative_path source_root path
      in
        if not (List.exists (fn member => member_contains member path) members) orelse
           excluded excludes exclude_globs rel then sources
        else
          case classify name package_id source_root artifact_root policies generated_paths path of
              NONE => sources
            | SOME source => source :: sources
      end
    fun add_generated sources = List.foldl declared_output sources generated_paths
  in
    {name = name, source_root = source_root, policies = policies, generators = generators,
     generated_paths = generated_paths, members = members, scan_from = scan_from, add_generated = add_generated}
  end

fun prevalidate_package observe package =
  let
    val {name, source_root, policies, generators, members, scan_from, add_generated, ...} =
      package_source_scan observe package
    val scan_tree_member = scan_from source_root
    fun scan_existing (member, sources) =
      if is_dir member orelse is_readable member then scan_tree_member (member, sources)
      else sources
    val existing = List.foldl scan_existing [] members
    val candidates = add_generated existing
    (* A dependency's targets may also be under its extra-output root, which
       discovery creates and scans, and checks its policies against. *)
    val _ =
      case HolbuildProject.package_extra_output_root package of
          NONE => validate_action_policies name policies candidates
        | SOME _ => ()
  in
    (* Without generators nothing can change the tree before discovery, so
       discovery reuses this scan instead of walking the tree again. *)
    if null generators andalso List.all (fn m => is_dir m orelse is_readable m) members then
      SOME (scan_key name source_root, existing)
    else NONE
  end

fun prevalidate_graph {observe_dirs} graph =
  let
    val (scans, dirs) = with_observed_dirs observe_dirs (fn observe =>
      List.mapPartial (prevalidate_package observe) (HolbuildProjectGraph.packages graph))
  in
    {scans = scans, dirs = dirs}
  end

fun with_package_root package_root
      ({node, package, kind, logical_name, source_path, relative_path, artifacts, policy, ...} : source) : source =
  {node = node, package = package, package_root = package_root, kind = kind, logical_name = logical_name,
   source_path = source_path, relative_path = relative_path, artifacts = artifacts, policy = policy}

fun deduplicate_sources sources =
  let
    fun add (source : source, (seen, kept)) =
      let val identity = #package source ^ "\000" ^ normalize_path (#source_path source)
      in
        if Redblackset.member(seen, identity) then (seen, kept)
        else (Redblackset.add(seen, identity), source :: kept)
      end
    val (_, kept) = List.foldr add (Redblackset.empty String.compare, []) sources
  in
    kept
  end

fun script_extra_outputs (script : source) =
  let val dir = Path.dir (normalize_path (#relative_path script))
  in
    if #kind script <> TheoryScript then []
    else
      map (fn output => normalize_path (if dir = "" then output else Path.concat(dir, output)))
          (extra_output_declarations (#source_path script))
      (* One the analyser can't read declares nothing here; it fails when
         a build selects it. *)
      handle IO.Io _ => [] | HolbuildDependencies.Error _ => []
  end

(* The package-relative paths the theories among SCRIPTS declare as extra
   outputs, reading only those whose directory holds one of RELS:
   declarations have no .. components, so a theory writes only under its own
   directory. *)
fun declared_extra_outputs (scripts : source list) rels =
  let
    fun under dir path = dir = "" orelse String.isPrefix (dir ^ "/") path
    fun relevant (script : source) =
      List.exists (under (Path.dir (normalize_path (#relative_path script)))) rels
  in
    List.concat (map script_extra_outputs (List.filter relevant scripts))
  end

fun discover_package_observing observe scans package =
  let
    val {name, source_root, policies, generated_paths, members, scan_from, add_generated, ...} =
      package_source_scan observe package
    val scan_tree_member = scan_from source_root
    fun generated_under member =
      List.exists
        (fn output => member_contains member (HolbuildProject.abs_under source_root output))
        generated_paths
    fun scan_existing (member, sources) =
      if is_dir member orelse is_readable member orelse not (generated_under member) then
        scan_tree_member (member, sources)
      else sources
    val existing =
      case (generated_paths, List.find (fn (k, _) => k = scan_key name source_root) scans) of
          ([], SOME (_, scanned)) => scanned
        | _ => List.foldl scan_existing [] members
    val tree_sources = deduplicate_sources (add_generated existing)
    (* An admitted extra-output source shadows the same path in the package tree. *)
    val overlay =
      case HolbuildProject.package_extra_output_root package of
          NONE => []
        | SOME root =>
            (* Under the project lock the root is current
               (HolbuildBuildExecBase.reset_extra_output_roots); outside it,
               one that isn't is as good as empty. *)
            if not (extra_output_root_current package root) then []
            else
            let
              val scan_overlay_member = scan_from root
              fun scan_overlay (member, acc) =
                let val path = HolbuildProject.abs_under root member
                in
                  if is_dir path orelse is_readable path then scan_overlay_member (path, acc)
                  else (observe_existing_ancestor path; acc)
                end
              (* A producer may make the member's directory later, which a
                 plan record must notice.  The walk ends at the root, never
                 above, where entries change with every build. *)
              and observe_existing_ancestor path =
                let val parent = Path.dir path
                in
                  if is_dir parent then observe_boundary_dir observe name parent
                  else if parent = root orelse parent = path orelse parent = "" then ()
                  else observe_existing_ancestor parent
                end
              val found =
                deduplicate_sources (List.foldl scan_overlay [] (HolbuildProject.package_members package))
              fun rel_of (source : source) = normalize_path (#relative_path source)
              val rels = map rel_of found
              (* Only outputs declared by current theories count. An admitted theory can
                 replace its tree copy and change those declarations, so iterate to a fixed point. *)
              fun scripts_with admitted =
                let val generated = List.filter (fn (output : source) => #kind output = TheoryScript) admitted
                in
                  List.filter (fn script => not (List.exists (fn output => rel_of output = rel_of script) generated))
                    tree_sources @ generated
                end
              fun admissions scripts =
                let val declarations = declared_extra_outputs scripts rels
                in List.filter (fn output => List.exists (fn path => path = rel_of output) declarations) found end
              fun paths sources = map (fn (source : source) => #source_path source) sources
              fun admit (rounds, admitted) =
                let
                  val scripts = scripts_with admitted
                  val next = admissions scripts
                in
                  if paths next = paths admitted then (next, scripts)
                  else if rounds = 0 then
                    raise HolbuildProject.Error ("the extra-output sources of " ^ name ^
                                                 " that its theories declare depend on one another without settling, under " ^ root)
                  else admit (rounds - 1, next)
                end
              fun under dir path = dir = "" orelse String.isPrefix (dir ^ "/") path
              fun relevant (script : source) =
                #kind script = TheoryScript andalso
                List.exists (under (Path.dir (rel_of script))) rels
            in
              if null found then []
              else
                let val (admitted, scripts) = admit (length found, admissions tree_sources)
                in
                  (* A plan record must notice a change to what they declare,
                     the tree's theories included: admission starts from
                     them, even where an admitted copy replaces one. *)
                  List.app (observe_declarations observe name) (sort_unique_strings
                    (map (fn (script : source) => #source_path script)
                       (List.filter relevant (tree_sources @ scripts))));
                  map (with_package_root source_root) admitted
                end
            end
    fun shadowed (source : source) =
      List.exists (fn (output : source) => #relative_path output = #relative_path source) overlay
    val sources = List.filter (not o shadowed) tree_sources @ overlay
    val _ = validate_action_policies name policies sources
  in
    sources
  end

fun discover_package scans package = discover_package_observing (fn _ => ()) scans package

fun package_inventory package sources : package_inventory =
  {package_name = HolbuildProject.package_name package,
   nodes = map (fn (source : source) => #node source) sources}

fun restored_discovery packages sources : discovery =
  {inventories =
     map (fn package =>
            package_inventory package
              (List.filter (fn (source : source) => #package source = HolbuildProject.package_name package) sources))
         packages,
   sources = sources}

fun discover_package_inventory observe scans package =
  let val sources = sort_sources (discover_package_observing observe scans package)
  in (package_inventory package sources, sources) end

fun discover_prepared_with_inventories {observe_dirs} scans preparation =
  let
    val graph = HolbuildPackagePrepare.graph preparation
    val (pairs, dirs) = with_observed_dirs observe_dirs (fn observe =>
      map (discover_package_inventory observe scans) (HolbuildProjectGraph.packages graph))
    val inventories = map #1 pairs
    val sources = by_logical (sort_sources (List.concat (map #2 pairs)))
  in
    {discovery = {inventories = inventories, sources = sources} : discovery, dirs = dirs}
  end

fun inventory_nodes (inventory : package_inventory) = #nodes inventory
fun inventory_package_name (inventory : package_inventory) = #package_name inventory
fun inventories_of ({inventories, ...} : discovery) = inventories
fun sources_of ({sources, ...} : discovery) = sources

fun existing_object_dirs (index : t) =
  let
    fun add_source (source, dirs) =
      Redblackset.addList (dirs, map dirname (#objects (#artifacts source)))
    val dirs = List.foldl add_source (Redblackset.empty String.compare) index
  in
    List.filter HolbuildFileUtil.is_dir (Redblackset.listItems dirs)
  end

fun kind_string kind =
  case kind of
      TheoryScript => "theory"
    | Sml => "sml"
    | Sig => "sig"

fun print_list label values =
  case values of
      [] => ()
    | _ => print ("  " ^ label ^ ": " ^ String.concatWith ", " values ^ "\n")

fun describe_source ({package, kind, logical_name, relative_path,
                      artifacts = {generated, objects, theory_data}, ...} : source) =
  (print (logical_name ^ " (" ^ kind_string kind ^ ", package " ^ package ^ ")\n");
   print ("  source: " ^ package ^ ":" ^ relative_path ^ "\n");
   print_list "generated" generated;
   print_list "objects" objects;
   print_list "theory_data" theory_data)

fun describe sources = List.app describe_source sources

fun root_candidate_paths source_root root =
  let
    val exact = HolbuildProject.abs_under source_root root
    val sml = exact ^ ".sml"
  in
    [relative_path source_root exact, relative_path source_root sml]
  end

fun source_matches_root package root =
  let
    val name = HolbuildProject.package_name package
    val candidates = root_candidate_paths (HolbuildProject.package_root package) root
  in
    fn (source : source) =>
      #package source = name andalso
      (#logical_name source = root orelse
       List.exists (fn rel => rel = #relative_path source) candidates)
  end

fun root_logical_name sources package root =
  case unique_strings
         (map #logical_name
              (List.filter (source_matches_root package root) sources)) of
      [] => raise Error ("unknown build root: " ^ HolbuildProject.package_name package ^ ":" ^ root)
    | [logical] => logical
    | _ => raise Error ("ambiguous build root: " ^ HolbuildProject.package_name package ^ ":" ^ root)

fun group_members sources package group =
  let
    val package_name = HolbuildProject.package_name package
    val group_name = HolbuildProject.group_name group
    val includes = HolbuildProject.group_includes group
    val include_globs = HolbuildProject.group_include_globs group
    val excludes = HolbuildProject.group_excludes group
    val exclude_globs = HolbuildProject.group_exclude_globs group
    fun source_member (source : source) =
      let val rel = #relative_path source
      in
        #package source = package_name andalso
        HolbuildManifestUtil.path_matches includes include_globs rel andalso
        not (HolbuildManifestUtil.path_matches excludes exclude_globs rel)
      end
    val members =
      sort_unique_strings
        (map (fn source : source => #logical_name source)
             (List.filter source_member sources))
  in
    case members of
        [] =>
          if HolbuildProject.group_allow_empty group then []
          else raise Error ("group " ^ package_name ^ ":" ^ group_name ^ " matched no sources")
      | _ => members
  end

fun lookup_group package name =
  case List.find (fn group => HolbuildProject.group_name group = name)
                 (HolbuildProject.package_groups package) of
      SOME group => group
    | NONE => raise Error ("unknown group: " ^ HolbuildProject.package_name package ^ ":" ^ name)

fun resolve_group_ref sources package name = group_members sources package (lookup_group package name)

fun group_member_sources sources package name =
  let
    val package_name = HolbuildProject.package_name package
    val members = resolve_group_ref sources package name
    fun source_for_logical logical =
      case List.filter
             (fn source => #package source = package_name andalso
                           #logical_name source = logical)
             sources of
          [] => raise Error ("group member disappeared: " ^ package_name ^ ":" ^ logical)
        | source :: _ => source
  in
    map source_for_logical members
  end

fun group_token_name token =
  let val name = String.extract(token, 1, NONE)
  in
    if HolbuildPackageDefinition.valid_group_name name then name
    else raise Error ("invalid group reference \"" ^ token ^ "\"")
  end

fun is_group_token token = size token > 0 andalso String.sub(token, 0) = #"@"

fun expand_group_tokens sources package tokens =
  unique_strings
    (List.concat
       (map (fn token =>
               if is_group_token token then resolve_group_ref sources package (group_token_name token)
               else [token])
            tokens))

fun root_for_package sources package root =
  if is_group_token root then resolve_group_ref sources package (group_token_name root)
  else [root_logical_name sources package root]

fun source_entry source = (#relative_path source, #logical_name source)

fun root_entries_for_package_root sources package root =
  if is_group_token root then
    map source_entry (group_member_sources sources package (group_token_name root))
  else [(root, root_logical_name sources package root)]

fun roots_for_package sources package =
  List.concat (map (root_for_package sources package) (HolbuildProject.package_roots package))

fun root_groups_for_package sources package =
  List.concat (map (resolve_group_ref sources package) (HolbuildProject.package_root_groups package))

fun root_group_entries_for_package sources package =
  List.concat (map (fn group => map source_entry (group_member_sources sources package group))
                   (HolbuildProject.package_root_groups package))

fun declared_root_entries sources package =
  (List.concat (map (root_entries_for_package_root sources package)
                    (HolbuildProject.package_roots package)) @
   root_group_entries_for_package sources package)
  handle Error msg => raise HolbuildProject.Error msg

fun default_package_targets sources package =
  roots_for_package sources package @ root_groups_for_package sources package

fun package_has_default_targets package =
  not (null (HolbuildProject.package_roots package)) orelse
  not (null (HolbuildProject.package_root_groups package))

fun default_targets_with resolution sources project =
  unique_strings
    (List.concat
       (map (default_package_targets sources)
            (List.filter package_has_default_targets
              (HolbuildProjectGraph.packages
                (HolbuildProjectGraph.resolve
                  {project = project, resolution = resolution})))))

fun root_package_targets sources project =
  let val root_name = HolbuildProject.root_package_name project
  in
    map (fn (source : source) => #logical_name source)
      (List.filter (fn (source : source) => #package source = root_name) sources)
  end

(* Command-line targets are logical names unless they look like a file path,
   in which case they are resolved relative to the current directory. *)
fun is_path_target token =
  CharVector.exists (fn c => c = #"/") token orelse
  has_suffix ".sml" token orelse has_suffix ".sig" token

fun existing_full_path path =
  SOME (OS.FileSys.fullPath path) handle OS.SysErr _ => NONE

fun path_target_candidates token =
  if has_suffix ".sml" token orelse has_suffix ".sig" token then [token]
  else [token, token ^ ".sml"]

fun path_target_logical_name sources token =
  let
    val candidates = path_target_candidates token
    val wanted = List.mapPartial existing_full_path candidates
    val wanted_files = map OS.Path.file candidates
    fun matches (source : source) =
      List.exists (fn file => file = OS.Path.file (#source_path source)) wanted_files andalso
      (case existing_full_path (#source_path source) of
           SOME full => List.exists (fn path => path = full) wanted
         | NONE => false)
  in
    case unique_strings (map #logical_name (List.filter matches sources)) of
        [] => raise Error ("build target path is not a known source: " ^ token)
      | [logical] => logical
      | _ => raise Error ("ambiguous build target path: " ^ token)
  end

fun resolve_path_targets sources tokens =
  map (fn token => if is_path_target token then path_target_logical_name sources token else token)
      tokens

end

structure HolbuildBuildPlan : sig
  datatype dependency_reason =
    DeclaredActionDependency
  | DeclaredActionLoad
  | DeclaredExtraInput
  | ExtractedHoldepMention
  | ExtractedLoad
  | SignatureCompanionReason
  datatype external_dependency_kind = ExternalInput | ExternalLibrary | ExternalTheory
  type external_dependency = {from_node: string, kind: external_dependency_kind, name: string, reason: dependency_reason}
  type input_expansion = {dirs: (string * HolbuildStatCache.ident option) list, files: (string * string) list}
  type known_input_key =
   {config_lines: string list, dep_keys: string list, extra_inputs_key: string option, input_key: string, toolchain_key: string}
  type load_order = {dir: string, file: string, package: string, tier: int}
  type node
  type resolved_dependency_edge = {from_node: string, reason: dependency_reason, symbolic_name: string, to_node: string}
  datatype symbolic_dependency = SymbolicDependency of {from_node: string, name: string, reason: dependency_reason}
  type t
  type unresolved_dependency = {from_node: string, name: string, reason: dependency_reason}
  exception Error of string
  exception UnknownTarget of string * string list
  datatype action_dependency = ExternalAction of string | ProjectAction of {key: string, name: string}
  type action_template =
    {head: string list, before_inputs: string list, after_inputs: string list, deps: action_dependency list}
  val action_template: t -> (node -> string list) -> string -> node -> action_template
  val action_extra_input_lines: t -> node -> string list
  val extra_input_lines_with: ((string * string * string) -> (string * string) list) ->
    (string -> string) -> (string * string * string) list -> string list
  val snapshot_input_files: t -> node -> string * string * string -> (string * string) list
  val snapshot_input_hash: t -> string -> string
  val action_keys_from_template: action_template -> {inputs: string list, source_hash: string,
    input_key_of: string -> string} -> {input_key: string, self_input_key: string}
  val action_parts_with:
   t ->
     (node -> string list) ->
       string -> (string, string) Binarymap.dict -> node -> {parts: {head: string list, tail: string list}, text: string}
  val action_text_of: {head: string list, tail: string list} -> string -> string
  val analysis_packages: HolbuildComponentProvider.analysis_state -> HolbuildProject.package list
  val analysis_state: t -> HolbuildComponentProvider.analysis_state
  val build_key_index: node list -> (string * int) vector
  val cached_dependency_context_key: t -> node -> string -> string option
  val cached_output_digest: t -> node -> string option
  val canonical_fields: string list -> string
  val canonical_list: string -> string list -> string list
  val changed_input: t -> string option
  val default_source_name: string -> string -> string
  val dependencies: t -> node -> HolbuildDependencies.t
  val dependency_cache_path: HolbuildSourceIndex.source -> string
  val dependency_reason_text: dependency_reason -> string
  val describe: (node -> string list) -> string -> t -> unit
  val direct_external_libs: t -> node -> string list
  val direct_external_theories: t -> node -> string list
  val direct_project_deps: t -> node -> node list
  val expand_extra_dep: string -> string -> (string * string) list
  val expand_input: t -> node -> string * string * string -> input_expansion
  val external_dependencies: t -> node -> external_dependency list
  val external_load_order: string -> load_order
  val extra_input_decls: t -> node -> (string * string * string) list
  val extra_inputs_key: t -> node -> string option
  val extra_output_path: node -> string -> string
  val forget_output_digest: t -> node -> unit
  val forget_output_digests: t -> unit
  val generated_extra_input_consumer: t -> node option
  val generated_input_owner_nodes: t -> node list
  val generated_input_owners: t -> string list
  val generated_source_owners: t -> string list
  val generated_sources: t -> node -> string list
  (* What planning reads of the selected theories' extra outputs.  OUTPUTS are
     a theory's own, as declaration and path.  WAITS are the other theories
     whose outputs it, or anything it depends on, reads, and NEEDS those of
     them read as extra inputs, without which it has no right key.  A BLOCKED
     one can't run yet: it reads an extra input that isn't there, its own
     output perhaps, or one of a theory that planning hasn't found yet. *)
  type generator = {node: node, outputs: (string * string) list, waits: node list, needs: node list, blocked: bool}
  (* MISSING are the theories that have yet to write an extra input. *)
  val generators: t -> {generators: generator list, missing: node list}
  val next_generators: t -> generator list -> node list -> node list
  val unblocked_generators: generator list -> node list -> generator list
  val is_generated_source: t -> node -> bool
  val indexed_key_id: (string * 'a) vector -> string -> 'a
  val input_expansions: t -> (string * string * string * input_expansion) list
  val input_hash: t -> string -> string
  val input_hashes: t -> (string * string) list
  val input_key_for: (string, 'a) Binarymap.dict -> node -> 'a
  val input_keys: (node -> string list) -> string -> t -> (string, string) Binarymap.dict
  val key: node -> string
  val known_input_key: t -> node -> known_input_key option
  val list_dir: string -> string list
  val load_order: t -> node -> load_order
  val logical_name: node -> string
  val lookup: t -> string -> node list
  val node_named: t -> string -> node option
  val package: node -> string
  val plan_node_id: t -> node -> int
  val closure_fold: int -> (int -> int list) -> (int * 'a -> 'a) -> int list -> 'a -> 'a
  val project_dependency_fold: t -> (int * 'a -> 'a) -> node -> 'a -> 'a
  val plan_roots: HolbuildComponentProvider.project_components -> HolbuildComponentProvider.analysis_state ->
   string -> HolbuildSourceIndex.source list -> ((string -> node list) -> node list -> node list) -> t
  val plan_targets: HolbuildComponentProvider.project_components -> string -> HolbuildSourceIndex.source list -> string list -> t
  val planned_input_expansion: t -> node -> string * string * string -> input_expansion
  val relative_path: node -> string
  val remember_dependency_context_key: t -> node -> string -> string -> unit
  val remember_input_expansion: t -> string -> string -> string -> input_expansion -> unit
  val remember_input_hash: t -> string -> string -> unit
  val remember_input_key: t -> node -> known_input_key -> unit
  val remember_output_digest: t -> node -> string -> unit
  val resolved_dependency_edges: t -> node -> resolved_dependency_edge list
  val restore:
   {analysis: HolbuildComponentProvider.analysis_state,
     edges:
     {external: (string * external_dependency_kind * dependency_reason) list,
       resolved: (int * string * dependency_reason) list, symbolic: (string * dependency_reason) list} list,
     holdir: string, roots: int list, selected: int list, sources: HolbuildSourceIndex.source list} -> t
  val reverse_dependency_edges: t -> node -> resolved_dependency_edge list
  val root_nodes: t -> node list
  val selected_closure: t -> node list -> node list
  val selected_nodes: t -> node list
  val self_input_key: t -> (node -> string list) -> string -> node -> string
  val sort_by_load_order: ('a -> load_order) -> 'a list -> 'a list
  val sort_pairs: ('a * 'a -> order) -> 'a list -> 'a list
  val sort_strings: string list -> string list
  val source_hash: t -> node -> string
  val source_inventory_changed: t -> bool
  val source_key: HolbuildSourceIndex.source -> string
  val source_name: t -> node -> string
  val source_of: node -> HolbuildSourceIndex.source
  val symbolic_dependencies: t -> node -> symbolic_dependency list
  val target_positions: HolbuildSourceIndex.source list -> string list -> int list
  val transitive_project_deps: t -> node -> node list
  val unique_strings: ''a list -> ''a list
  val universe_nodes: t -> node list
  val unknown_target_message: string * string list -> string
  val unresolved_dependencies: t -> node -> unresolved_dependency list
end =
struct

structure Path = OS.Path
structure FS = OS.FileSys

exception Error of string
exception UnknownTarget of string * string list

fun unknown_target_message (target, candidates) =
  "unknown build target: " ^ target ^ HolbuildSuggest.did_you_mean target candidates

(* `extra_output_dir` is the directory a theory's declared extra outputs are
   relative to: see extra_output_dir_of.  KEY, the node's identity, is
   computed once: plans compare it constantly. *)
type node =
  { source : HolbuildSourceIndex.source,
    external_dirs : string list,
    extra_output_dir : string,
    key : string }

datatype dependency_reason =
    ExtractedLoad
  | ExtractedHoldepMention
  | DeclaredActionDependency
  | DeclaredActionLoad
  | DeclaredExtraInput
  | SignatureCompanionReason

datatype symbolic_dependency =
  SymbolicDependency of
    {from_node : string, name : string, reason : dependency_reason}

type resolved_dependency_edge =
  {from_node : string, to_node : string,
   symbolic_name : string, reason : dependency_reason}

datatype external_dependency_kind = ExternalTheory | ExternalLibrary | ExternalInput
type external_dependency =
  {from_node : string, name : string,
   kind : external_dependency_kind, reason : dependency_reason}

type unresolved_dependency =
  {from_node : string, name : string, reason : dependency_reason}

type resolved_dependency_graph =
  {symbolic : (string * symbolic_dependency list) Vector.vector,
   resolved : (string * resolved_dependency_edge list) Vector.vector,
   external : (string * external_dependency list) Vector.vector,
   unresolved : (string * unresolved_dependency list) Vector.vector,
   reverse : (string * resolved_dependency_edge list) Vector.vector}

fun source_of ({source, ...} : node) = source

fun source_hash_of analysis ({source, ...} : node) =
  HolbuildComponentProvider.source_hash analysis source

(* A library's X.sig and X.sml both list X.ui first, so the .sml names its
   cache after X.uo to keep the two analyses apart. *)
fun dependency_cache_path source =
  case (#kind source, #objects (#artifacts source)) of
      (HolbuildSourceIndex.Sml, _ :: uo :: _) => uo ^ ".deps"
    | (_, object :: _) => object ^ ".deps"
    | (_, []) => #source_path source ^ ".holbuild-deps"

fun deps_of analysis ({source, ...} : node) =
  HolbuildComponentProvider.analysis_dependencies
    (HolbuildComponentProvider.analyse analysis {cache_path = dependency_cache_path source, source = source})
fun external_dirs_of ({external_dirs, ...} : node) = external_dirs
fun logical_name node = #logical_name (source_of node)
fun package node = #package (source_of node)
fun relative_path node = #relative_path (source_of node)
fun key ({key, ...} : node) = key

fun member value values = List.exists (fn x => x = value) values

fun add_unique (value, values) = if member value values then values else value :: values

fun unique_strings values = rev (List.foldl add_unique [] values)

fun normalize_path path = Path.mkCanonical path handle Path.InvalidArc => path

fun path_components path = String.tokens (fn c => c = #"/" orelse c = #"\\") path
val path_has_suffix = HolbuildFileUtil.has_suffix

fun validate_extra_output_decl node path =
  let
    val source = source_of node
    val context = "holbuild_extra_outputs in " ^ #source_path source
  in
    case HolbuildSourceIndex.extra_output_decl_problem path of
        SOME problem => raise HolbuildProject.Error (context ^ " " ^ problem)
      | NONE =>
      case #kind source of
          HolbuildSourceIndex.TheoryScript => ()
        | _ => raise HolbuildProject.Error (context ^ " is only supported for theory-script actions")
  end

fun extra_output_path ({extra_output_dir, ...} : node) declaration =
  normalize_path (Path.concat(extra_output_dir, declaration))

fun validate_extra_output_ownership analysis selected =
  let
    fun outputs node =
      let
        val declarations = #extra_outputs (deps_of analysis node)
        val _ = List.app (validate_extra_output_decl node) declarations
        fun output declaration =
          let val path = extra_output_path node declaration
          in
            if HolbuildFileUtil.is_dir path then
              raise HolbuildProject.Error ("holbuild_extra_outputs path is a directory: " ^ path)
            else (path, node)
          end
      in
        map output declarations
      end
    fun insert ((path, owner), owners) =
      case Binarymap.peek(owners, path) of
          NONE => Binarymap.insert(owners, path, owner)
        | SOME existing =>
            if key existing = key owner then owners
            else raise HolbuildProject.Error ("extra output has multiple owners: " ^ path ^ " (" ^
                                             logical_name existing ^ " and " ^ logical_name owner ^ ")")
    val _ = List.foldl insert (Binarymap.mkDict String.compare)
              (List.concat (map outputs selected))
  in
    ()
  end

type name_index = (string * node list) Vector.vector

(* Halving by position keeps sort_pairs stable: equal keys stay in input order. *)
fun split_pairs xs =
  let val half = length xs div 2
  in (List.take (xs, half), List.drop (xs, half)) end

fun merge_pairs compare left right =
  case (left, right) of
      ([], _) => right
    | (_, []) => left
    | (l :: ls, r :: rs) =>
        if compare (l, r) <> GREATER then
          l :: merge_pairs compare ls right
        else
          r :: merge_pairs compare left rs

fun sort_pairs compare pairs =
  case pairs of
      [] => []
    | [_] => pairs
    | _ =>
      let val (left, right) = split_pairs pairs
      in merge_pairs compare (sort_pairs compare left) (sort_pairs compare right) end

fun compare_pair_key ((left, _), (right, _)) = String.compare(left, right)

fun compare_name_pair ((left_name, left_node), (right_name, right_node)) =
  case String.compare(left_name, right_name) of
      EQUAL => String.compare(key left_node, key right_node)
    | order => order

fun build_name_index nodes =
  let
    val pairs = sort_pairs compare_name_pair (map (fn node => (logical_name node, node)) nodes)
    fun collect name acc rest =
      case rest of
          (name', node) :: more =>
            if name' = name then collect name (node :: acc) more
            else (name, rev acc) :: group rest
        | [] => [(name, rev acc)]
    and group rest =
      case rest of
          [] => []
        | (name, node) :: more => collect name [node] more
  in
    Vector.fromList (group pairs)
  end

fun lookup_index index name found missing =
  let
    fun search lo hi =
      if lo > hi then missing
      else
        let
          val mid = (lo + hi) div 2
          val (candidate, value) = Vector.sub(index, mid)
        in
          case String.compare(name, candidate) of
              LESS => search lo (mid - 1)
            | GREATER => search (mid + 1) hi
            | EQUAL => found value
        end
  in
    search 0 (Vector.length index - 1)
  end

fun indexed_nodes_named index name = lookup_index index name (fn nodes => nodes) []

type key_index = (string * int) Vector.vector

fun build_key_index nodes =
  let
    fun enumerate _ [] = []
      | enumerate i (node :: rest) = (key node, i) :: enumerate (i + 1) rest
  in
    Vector.fromList (sort_pairs compare_pair_key (enumerate 0 nodes))
  end

type input_expansion =
  {files : (string * string) list, dirs : (string * HolbuildStatCache.ident option) list}

type known_input_key =
  {toolchain_key : string, config_lines : string list, dep_keys : string list,
   input_key : string, extra_inputs_key : string option}

type t =
  {universe : node list,
   roots : node list,
   selected : node list,
   name_index : name_index,
   analysis : HolbuildComponentProvider.analysis_state,
   dependency_graph : resolved_dependency_graph,
   selected_key_index : key_index,
   selected_node_index : node Vector.vector,
   selected_adjacency : int list Vector.vector,
   dependency_closure_cache : node list option array,
   dependency_context_key_cache : (string * string) option array,
   output_digest_cache : string option array,
   extra_inputs_key_cache : string option option array,
   input_expansions : (string, input_expansion) Binarymap.dict ref,
   input_hashes : (string, string) Binarymap.dict ref,
   changed_input : string option ref,
   declared_outputs : (string, (string * string list) list) Binarymap.dict ref,
   known_input_keys : known_input_key option array,
   package_tiers : (string * int) list,
   holdir : string}

fun universe_nodes ({universe, ...} : t) = universe
fun root_nodes ({roots, ...} : t) = roots
fun selected_nodes ({selected, ...} : t) = selected
fun lookup ({name_index, ...} : t) = indexed_nodes_named name_index
fun node_named plan name =
  case lookup plan name of
      node :: _ => SOME node
    | [] => NONE
fun analysis_state ({analysis, ...} : t) = analysis
fun dependencies plan node = deps_of (analysis_state plan) node
fun source_hash plan node = source_hash_of (analysis_state plan) node
fun dependency_graph ({dependency_graph, ...} : t) = dependency_graph

(* The extra outputs of NODE that discovery would find as SML sources (.sml
   or .sig): not in a directory or file it skips, such as a dot-directory. *)
fun generated_sources plan node =
  let
    fun discoverable declaration =
      case rev (path_components declaration) of
          name :: dirs =>
            (path_has_suffix ".sml" name orelse path_has_suffix ".sig" name) andalso
            not (String.isPrefix "." name) andalso
            not (List.exists HolbuildSourceIndex.skip_dir dirs)
        | [] => false
  in
    map (extra_output_path node) (List.filter discoverable (#extra_outputs (dependencies plan node)))
  end

(* The selected theories that write SML sources discovery finds. *)
fun generated_source_owners plan =
  unique_strings (map logical_name (List.filter (not o null o generated_sources plan) (selected_nodes plan)))

fun find_key_id index node_key = lookup_index index node_key SOME NONE

fun indexed_key_id index node_key =
  case find_key_id index node_key of
      SOME id => id
    | NONE => raise Error ("internal missing node key: " ^ node_key)

datatype target_selection = AllTargets | SelectedTargets of string list

fun target_roots lookup nodes selection =
  case selection of
      AllTargets => nodes
    | SelectedTargets targets =>
      let
        fun find target =
          case lookup target of
              [] => raise UnknownTarget (target, HolbuildNames.target_names (map source_of nodes))
            | matches => matches
      in
        List.concat (map find targets)
      end

fun theory_name name =
  let val suffix = "Theory"
      val n = size name
      val m = size suffix
  in
    n > m andalso String.substring(name, n - m, m) = suffix
  end

fun bootstrap_dependency_names components analysis node =
  let
    fun logical fact =
      case fact of
          HolbuildPackageComponent.LogicalReference
            {logical_name, reason = HolbuildPackageComponent.DeclaredDependency, ...} =>
              SOME logical_name
        | HolbuildPackageComponent.LogicalReference
            {logical_name, reason = HolbuildPackageComponent.DeclaredLoad, ...} =>
              SOME logical_name
        | _ => NONE
    val declared =
      List.mapPartial logical
        (HolbuildComponentProvider.component_symbolic_facts
          components (source_of node))
  in
    unique_strings (#loads (deps_of analysis node) @ declared)
  end

fun unique_nodes nodes =
  let
    fun add (node, (seen, kept)) =
      let val node_key = key node
      in
        if Option.isSome (Binarymap.peek(seen, node_key)) then (seen, kept)
        else (Binarymap.insert(seen, node_key, ()), node :: kept)
      end
  in
    rev (#2 (List.foldl add (Binarymap.mkDict String.compare, []) nodes))
  end

fun bootstrap_holdep_project_deps analysis lookup node =
  let
    val mentions = #holdep_mentions (deps_of analysis node)
    fun not_self candidate = key candidate <> key node
  in
    unique_nodes (List.filter not_self (List.concat (map lookup mentions)))
  end

val readable_path = HolbuildFileUtil.readable

fun signature_companion_deps_with lookup node =
  case #kind (source_of node) of
      HolbuildSourceIndex.Sml =>
        List.filter
          (fn candidate =>
              package candidate = package node andalso
              #kind (source_of candidate) = HolbuildSourceIndex.Sig)
          (lookup (logical_name node))
    | _ => []

fun bootstrap_project_deps components analysis lookup node =
  let
    fun not_self candidate = key candidate <> key node
    val named_deps = List.concat (map lookup (bootstrap_dependency_names components analysis node))
  in
    unique_nodes (List.filter not_self
                    (signature_companion_deps_with lookup node @ named_deps @
                     bootstrap_holdep_project_deps analysis lookup node))
  end

fun graph_values index node = lookup_index index (key node) (fn values => values) []

fun symbolic_dependencies plan node =
  graph_values (#symbolic (dependency_graph plan)) node
fun resolved_dependency_edges plan node =
  graph_values (#resolved (dependency_graph plan)) node
fun external_dependencies plan node =
  graph_values (#external (dependency_graph plan)) node
fun unresolved_dependencies plan node =
  graph_values (#unresolved (dependency_graph plan)) node
fun reverse_dependency_edges plan node =
  graph_values (#reverse (dependency_graph plan)) node

(* The selection is closed under resolved edges, which adjacency keeps in edge order. *)
fun direct_project_deps
      ({selected_key_index, selected_node_index, selected_adjacency, ...} : t) node =
  case find_key_id selected_key_index (key node) of
      NONE => []
    | SOME id =>
        unique_nodes (map (fn dep => Vector.sub(selected_node_index, dep))
                          (Vector.sub(selected_adjacency, id)))

fun direct_external_theories plan node =
  unique_strings
    (List.mapPartial
      (fn {name, kind = ExternalTheory, ...} => SOME name | _ => NONE)
      (external_dependencies plan node))

fun direct_external_libs plan node =
  let
    val dependencies = external_dependencies plan node
    fun names reason =
      List.mapPartial
        (fn {name, kind = ExternalLibrary, reason = reason', ...} =>
              if reason = reason' then SOME name else NONE
          | _ => NONE)
        dependencies
  in
    unique_strings
      (names DeclaredActionLoad @ names ExtractedHoldepMention @
       names ExtractedLoad)
  end

fun reject_source_uses analysis plan =
  let
    fun check node =
      case #uses (deps_of analysis node) of
          [] => ()
        | used :: _ =>
            raise HolbuildProject.Error ("unsupported use " ^ used ^ " in " ^
                                         package node ^ ":" ^ relative_path node ^
                                         "; declare a project module and load it instead")
  in
    List.app check plan
  end

fun cycle_message path node =
  "dependency cycle: " ^
  String.concatWith " -> " (rev (logical_name node :: map logical_name path))

fun topo_sort roots key_index dependencies =
  let
    val count = Vector.length key_index
    val visited = Array.array(count, false)
    val active = Array.array(count, false)
    fun visit path node order =
      let val id = indexed_key_id key_index (key node)
      in
        if Array.sub(visited, id) then order
        else if Array.sub(active, id) then raise HolbuildProject.Error (cycle_message path node)
        else
          let
            val _ = Array.update(active, id, true)
            val order' = List.foldl (fn (dep, acc) => visit (node :: path) dep acc)
                                    order (dependencies node)
            val _ = Array.update(active, id, false)
            val _ = Array.update(visited, id, true)
          in
            node :: order'
          end
      end
  in
    rev (List.foldl (fn (root, order) => visit [] root order) [] roots)
  end

fun bootstrap_topo_sort components analysis lookup nodes roots =
  topo_sort roots (build_key_index nodes)
    (bootstrap_project_deps components analysis lookup)

fun topo_sort_resolved nodes roots (graph : resolved_dependency_graph) =
  let
    val key_index = build_key_index nodes
    val node_index = Vector.fromList nodes
    fun dependencies node =
      map (fn (edge : resolved_dependency_edge) =>
        case find_key_id key_index (#to_node edge) of
            SOME id => Vector.sub(node_index, id)
          | NONE => raise Error ("internal resolved dependency target is missing: " ^ #to_node edge))
        (graph_values (#resolved graph) node)
  in
    topo_sort roots key_index dependencies
  end

(* Keep resolved edge order in the adjacency vector for selected_closure. *)
fun build_selected_adjacency key_index selected (graph : resolved_dependency_graph) =
  Vector.fromList
    (map (fn node =>
            map (fn (edge : resolved_dependency_edge) => indexed_key_id key_index (#to_node edge))
                (graph_values (#resolved graph) node))
         selected)

(* Visit each ID after its dependencies, in the order of the resolved edges. *)
fun closure_fold count successors step =
  let
    val visited = Array.array(count, 0)
    val generation = ref 0
    fun fold roots initial =
      let
        val visit_id = !generation + 1
        val () = generation := visit_id
        fun visit [] acc = acc
          | visit (id :: rest) acc =
              if Array.sub(visited, id) = visit_id then visit rest acc
              else
                (Array.update(visited, id, visit_id);
                 visit rest (step (id, visit (successors id) acc)))
      in visit roots initial end
  in fold end

fun adjacency_fold adjacency =
  closure_fold (Vector.length adjacency) (fn id => Vector.sub(adjacency, id))

fun project_dependency_fold ({selected_key_index, selected_adjacency, ...} : t) step =
  let val fold = adjacency_fold selected_adjacency step
  in
    fn node => fold (Vector.sub(selected_adjacency, indexed_key_id selected_key_index (key node)))
  end

fun selected_closure
      ({selected_key_index, selected_node_index, selected_adjacency, ...} : t) roots =
  let
    val fold = adjacency_fold selected_adjacency
      (fn (id, acc) => Vector.sub(selected_node_index, id) :: acc)
    val root_ids = map (fn root => indexed_key_id selected_key_index (key root)) roots
  in
    rev (fold root_ids [])
  end

fun transitive_project_deps
      (plan as {dependency_closure_cache, selected_key_index, ...} : t) node =
  let val id = indexed_key_id selected_key_index (key node)
  in
    case Array.sub(dependency_closure_cache, id) of
        SOME dependencies => dependencies
      | NONE =>
          let
            val dependencies = selected_closure plan (direct_project_deps plan node)
          in
            Array.update(dependency_closure_cache, id, SOME dependencies);
            dependencies
          end
  end

fun plan_node_id ({selected_key_index, ...} : t) node =
  indexed_key_id selected_key_index (key node)

fun cached_dependency_context_key
      (plan as {dependency_context_key_cache, ...} : t) node context_id =
  case Array.sub(dependency_context_key_cache, plan_node_id plan node) of
      SOME (cached_context_id, value) =>
        if cached_context_id = context_id then SOME value else NONE
    | NONE => NONE

fun remember_dependency_context_key
      (plan as {dependency_context_key_cache, ...} : t) node context_id value =
  Array.update(dependency_context_key_cache, plan_node_id plan node,
               SOME (context_id, value))

(* A node's output digest, memoized while its outputs stay as they are; see
   output_digest in build_exec.sml. *)
fun cached_output_digest (plan as {output_digest_cache, ...} : t) node =
  Array.sub(output_digest_cache, plan_node_id plan node)

fun remember_output_digest (plan as {output_digest_cache, ...} : t) node digest =
  Array.update(output_digest_cache, plan_node_id plan node, SOME digest)

fun forget_output_digest (plan as {output_digest_cache, ...} : t) node =
  Array.update(output_digest_cache, plan_node_id plan node, NONE)

fun forget_output_digests ({output_digest_cache, ...} : t) =
  Array.modify (fn _ => NONE) output_digest_cache

(* The script's own directory in the root package; in a dependency, its
   directory under the package's extra-output root, so that no project writes
   into a dependency's sources. *)
fun extra_output_root_of packages (source : HolbuildSourceIndex.source) =
  case List.find (fn package => HolbuildProject.package_name package = #package source) packages of
      NONE => raise Error ("no package " ^ #package source ^ " for " ^ #source_path source)
    | SOME package => HolbuildProject.package_extra_output_root package

fun extra_output_dir_of packages (source : HolbuildSourceIndex.source) =
  case extra_output_root_of packages source of
      NONE => Path.dir (#source_path source)
    | SOME root =>
        case Path.dir (#relative_path source) of
            "" => root
          | dir => Path.concat(root, dir)

fun analysis_packages (analysis : HolbuildComponentProvider.analysis_state) =
  HolbuildProjectGraph.packages (HolbuildPackagePrepare.graph (#preparation analysis))

fun source_key (source : HolbuildSourceIndex.source) =
  #package source ^ "\000" ^ #relative_path source ^ "\000" ^ #logical_name source

fun source_inventory_changed plan =
  let
    val {discovery, ...} = HolbuildSourceIndex.discover_prepared_with_inventories
      {observe_dirs = false} [] (#preparation (analysis_state plan))
    fun identity source = (source_key source, #source_path source, #kind source)
  in
    map identity (HolbuildSourceIndex.sources_of discovery) <>
    map (identity o source_of) (universe_nodes plan)
  end

fun make_node packages external_dirs source =
  {source = source, external_dirs = external_dirs,
   extra_output_dir = extra_output_dir_of packages source,
   key = source_key source}

fun bootstrap_prefetch_nodes analysis nodes =
  HolbuildComponentProvider.prefetch analysis
    (map (fn node => {source = source_of node,
                      cache_path = dependency_cache_path (source_of node)}) nodes)

(* Prefetch only reachable sources, marking each frontier before following edges.
   The later topological sort reports cycles. *)
fun bootstrap_reachable_frontier components analysis lookup nodes roots =
  let
    val key_index = build_key_index nodes
    val expanded = Array.array(length nodes, false)
    fun take_fresh frontier =
      let
        fun take ([], acc) = rev acc
          | take (node :: rest, acc) =
              let val id = indexed_key_id key_index (key node)
              in
                if Array.sub(expanded, id) then take (rest, acc)
                else (Array.update(expanded, id, true); take (rest, node :: acc))
              end
      in
        take (frontier, [])
      end
    fun loop frontier =
      case take_fresh frontier of
          [] => ()
        | fresh =>
            (bootstrap_prefetch_nodes analysis fresh;
             loop (List.concat (map (bootstrap_project_deps components analysis lookup) fresh)))
  in
    loop roots
  end

fun canonical_frame text = Int.toString (size text) ^ ":" ^ text
fun canonical_fields values = String.concat (map canonical_frame values)
fun canonical_list tag values = [tag, Int.toString (length values)] @ values

fun dependency_reason_text ExtractedLoad = "extracted-load"
  | dependency_reason_text ExtractedHoldepMention = "holdep-mention"
  | dependency_reason_text DeclaredActionDependency = "declared-dependency"
  | dependency_reason_text DeclaredActionLoad = "declared-load"
  | dependency_reason_text DeclaredExtraInput = "extra-input"
  | dependency_reason_text SignatureCompanionReason = "signature-companion"

fun dependency_pairs_from pairs = Vector.fromList (sort_pairs compare_pair_key pairs)

fun dependency_pairs nodes values_for =
  dependency_pairs_from (map (fn node => (key node, values_for node)) nodes)

fun reverse_dependency_pairs nodes resolved =
  let
    val all_edges = List.concat (map (graph_values resolved) nodes)
    val incoming_index =
      List.foldr
        (fn (edge : resolved_dependency_edge, index) =>
          Binarymap.insert(index, #to_node edge,
            edge :: getOpt(Binarymap.peek(index, #to_node edge), [])))
        (Binarymap.mkDict String.compare) all_edges
    fun incoming node = getOpt(Binarymap.peek(incoming_index, key node), [])
  in
    dependency_pairs nodes incoming
  end

fun build_resolved_dependency_graph components analysis lookup selected =
  let
    fun compare_external ((dir, name), (dir', name')) =
      case String.compare (dir, dir') of
          EQUAL => String.compare (name, name')
        | order => order
    val available = ref (Binarymap.mkDict compare_external)
    fun external_load_available node name =
      List.exists
        (fn dir =>
           case Binarymap.peek (!available, (dir, name)) of
               SOME found => found
             | NONE =>
                 let val found = readable_path (Path.concat (dir, name ^ ".uo")) orelse
                                 readable_path (Path.concat (dir, name ^ ".ui"))
                 in available := Binarymap.insert (!available, (dir, name), found); found end)
        (external_dirs_of node)
    fun symbolic_for node =
      let
        val from = key node
        val deps = deps_of analysis node
        fun fact reason name =
          SymbolicDependency {from_node = from, name = name, reason = reason}
        fun component_fact symbolic =
          case symbolic of
              HolbuildPackageComponent.LogicalReference
                {logical_name, reason, ...} =>
                  fact
                    (case reason of
                        HolbuildPackageComponent.DeclaredDependency =>
                          DeclaredActionDependency
                      | HolbuildPackageComponent.DeclaredLoad =>
                          DeclaredActionLoad
                      | HolbuildPackageComponent.SignatureCompanion =>
                          SignatureCompanionReason
                      | HolbuildPackageComponent.DeclaredExtraInput =>
                          raise Error "internal logical extra-input component fact")
                    logical_name
            | HolbuildPackageComponent.InputReference {relative_path, ...} =>
                fact DeclaredExtraInput relative_path
        val declared =
          map component_fact
            (HolbuildComponentProvider.component_symbolic_facts
              components (source_of node))
      in
        map (fact ExtractedLoad) (#loads deps) @
        map (fact ExtractedHoldepMention) (#holdep_mentions deps) @ declared
      end
    fun candidates node reason name =
      case reason of
          SignatureCompanionReason => signature_companion_deps_with lookup node
        | DeclaredExtraInput => []
        | _ => List.filter (fn candidate => key candidate <> key node) (lookup name)
    fun resolve_fact node (SymbolicDependency {from_node, name, reason}) =
      map (fn target =>
        {from_node = from_node, to_node = key target,
         symbolic_name = name, reason = reason})
        (candidates node reason name)
    fun resolved_for node facts = List.concat (map (resolve_fact node) facts)
    fun no_candidate node reason name = null (candidates node reason name)
    fun external_for node facts =
      let
        fun one (SymbolicDependency {from_node, name, reason}) =
          case reason of
              (* A project module is loaded by path; by name, only a
                 project-aware loadPath would find it. *)
              DeclaredActionLoad =>
                if no_candidate node reason name then
                  [{from_node = from_node, name = name,
                    kind = ExternalLibrary, reason = reason}]
                else []
            | DeclaredExtraInput =>
                [{from_node = from_node, name = name,
                  kind = ExternalInput, reason = reason}]
            | _ => if not (no_candidate node reason name) then []
              else case reason of
                ExtractedLoad =>
                  if theory_name name then
                    [{from_node = from_node, name = name,
                      kind = ExternalTheory, reason = reason}]
                  else if external_load_available node name then
                    [{from_node = from_node, name = name,
                      kind = ExternalLibrary, reason = reason}]
                  else []
              | ExtractedHoldepMention =>
                  if external_load_available node name then
                    [{from_node = from_node, name = name,
                      kind = if theory_name name then ExternalTheory else ExternalLibrary,
                      reason = reason}]
                  else []
              | _ => []
      in List.concat (map one facts) end
    fun unresolved_for node facts =
      let
        fun one (SymbolicDependency {from_node, name, reason}) =
          if not (no_candidate node reason name) then []
          else
            case reason of
                DeclaredActionDependency =>
                  [{from_node = from_node, name = name, reason = reason}]
              | ExtractedLoad =>
                  if theory_name name orelse external_load_available node name then []
                  else [{from_node = from_node, name = name, reason = reason}]
              (* Naming a theory nothing provides can only fail to compile.
                 A script's own theory has no candidate, as candidates skip
                 the node itself. *)
              | ExtractedHoldepMention =>
                  if theory_name name andalso name <> logical_name node andalso
                     not (external_load_available node name)
                  then [{from_node = from_node, name = name, reason = reason}]
                  else []
              | _ => []
      in List.concat (map one facts) end
    val node_facts = map (fn node => (node, symbolic_for node)) selected
    fun pairs values =
      dependency_pairs_from (map (fn (node, facts) => (key node, values node facts)) node_facts)
    val symbolic = pairs (fn _ => fn facts => facts)
    val resolved = pairs resolved_for
    val external = pairs external_for
    val unresolved = pairs unresolved_for
    val reverse = reverse_dependency_pairs selected resolved
  in
    {symbolic = symbolic, resolved = resolved, external = external,
     unresolved = unresolved, reverse = reverse}
  end

fun reject_graph_unresolved (graph : resolved_dependency_graph) selected =
  let
    fun check node =
      case graph_values (#unresolved graph) node of
          [] => ()
        | {name, reason = DeclaredActionDependency, ...} :: _ =>
            raise HolbuildProject.Error ("unresolved action dependency " ^ name ^ " in " ^
                                        package node ^ ":" ^ relative_path node)
        | {name, reason = ExtractedHoldepMention, ...} :: _ =>
            raise HolbuildProject.Error ("unknown theory " ^ name ^ " in " ^
                                         package node ^ ":" ^ relative_path node ^
                                         ": no source in the project, its packages or HOL provides it")
        | {name, ...} :: _ =>
            raise HolbuildProject.Error ("unresolved load " ^ name ^ " in " ^
                                         package node ^ ":" ^ relative_path node)
  in List.app check selected end

fun write_test_dependency_graph (graph : resolved_dependency_graph) =
  if Vector.length (#symbolic graph) = 0 then ()
  else
  case OS.Process.getEnv "HOLBUILD_TEST_RESOLVED_GRAPH" of
      NONE => ()
    | SOME path =>
        let
          val output = TextIO.openOut path
          fun each_vector write vector =
            Vector.app (fn (_, values) => List.app write values) vector
          fun safe text =
            String.translate (fn #"\000" => ":" | c => String.str c) text
          fun symbolic (SymbolicDependency {from_node, name, reason}) =
            TextIO.output(output, "symbolic " ^ safe from_node ^ " " ^
              dependency_reason_text reason ^ " " ^ name ^ "\n")
          fun resolved ({from_node, to_node, symbolic_name, reason} : resolved_dependency_edge) =
            TextIO.output(output, "resolved " ^ safe from_node ^ " " ^ safe to_node ^ " " ^
              dependency_reason_text reason ^ " " ^ symbolic_name ^ "\n")
          fun reverse ({from_node, to_node, symbolic_name, reason} : resolved_dependency_edge) =
            TextIO.output(output, "reverse " ^ safe to_node ^ " " ^ safe from_node ^ " " ^
              dependency_reason_text reason ^ " " ^ symbolic_name ^ "\n")
          fun external ({from_node, name, kind, reason} : external_dependency) =
            TextIO.output(output, "external " ^ safe from_node ^ " " ^
              (case kind of ExternalTheory => "theory" | ExternalLibrary => "library" |
                            ExternalInput => "input") ^
              " " ^ dependency_reason_text reason ^ " " ^ name ^ "\n")
          fun unresolved ({from_node, name, reason} : unresolved_dependency) =
            TextIO.output(output, "unresolved " ^ safe from_node ^ " " ^
              dependency_reason_text reason ^ " " ^ name ^ "\n")
          val _ = each_vector symbolic (#symbolic graph)
          val _ = each_vector resolved (#resolved graph)
          val _ = each_vector reverse (#reverse graph)
          val _ = each_vector external (#external graph)
          val _ = each_vector unresolved (#unresolved graph)
        in TextIO.closeOut output end

(* Each package's load-order tier, by name: 1 for a package that depends on
   no package but HOL, else one more than its deepest dependency.  HOL's own
   directories, and the packages taken from them (`from = "hol"`), are tier 0,
   so dependencies load before what depends on them, as they do under Holmake
   when HOL and the packages sit side by side. *)
fun package_tiers graph =
  let
    fun from_hol package =
      case HolbuildPackageProvenance.snapshot (HolbuildProject.package_provenance package) of
          HolbuildPackageProvenance.ToolchainSnapshot _ => true
        | _ => false
    val packages =
      map (fn package => (HolbuildProjectGraph.package_id package, HolbuildProject.package_name package))
          (HolbuildProjectGraph.packages graph)
    val hol_ids =
      map HolbuildProjectGraph.package_id (List.filter from_hol (HolbuildProjectGraph.packages graph))
    val edges = HolbuildProjectGraph.edges graph
    fun dependencies id =
      List.mapPartial
        (fn {declaring_package, dependency_package, ...} =>
           if declaring_package = id andalso not (member dependency_package hol_ids)
           then SOME dependency_package else NONE)
        edges
    fun tier visiting id =
      if member id visiting then 1
      else 1 + List.foldl Int.max 0 (map (tier (id :: visiting)) (dependencies id))
  in
    map (fn (id, name) => (name, tier [] id)) packages
  end

fun assemble {nodes, name_index, roots, selected, analysis, dependency_graph, holdir} : t =
  let
    val selected_key_index = build_key_index selected
  in
    {universe = nodes, roots = roots, selected = selected, name_index = name_index, analysis = analysis,
     dependency_graph = dependency_graph,
     selected_key_index = selected_key_index,
     selected_node_index = Vector.fromList selected,
     selected_adjacency =
       build_selected_adjacency selected_key_index selected dependency_graph,
     dependency_closure_cache = Array.array(length selected, NONE),
     dependency_context_key_cache = Array.array(length selected, NONE),
     output_digest_cache = Array.array(length selected, NONE),
     extra_inputs_key_cache = Array.array(length selected, NONE),
     input_expansions = ref (Binarymap.mkDict String.compare),
     input_hashes = ref (Binarymap.mkDict String.compare),
     changed_input = ref NONE,
     declared_outputs = ref (Binarymap.mkDict String.compare),
     known_input_keys = Array.array(length selected, NONE),
     package_tiers =
       package_tiers (HolbuildPackagePrepare.graph (#preparation (analysis : HolbuildComponentProvider.analysis_state))),
     holdir = holdir}
  end

fun plan_roots components analysis holdir sources roots_of =
  let
    val _ = HolbuildDependencies.configure_analyser_for_holdir holdir
    val external_dirs = [normalize_path (Path.concat(holdir, "sigobj"))]
    val nodes = map (make_node (analysis_packages analysis) external_dirs) sources
    val index = build_name_index nodes
    val lookup = indexed_nodes_named index
    val roots = roots_of lookup nodes
    val _ = bootstrap_reachable_frontier components analysis lookup nodes roots
    val reachable = bootstrap_topo_sort components analysis lookup nodes roots
    val dependency_graph =
      HolbuildToolchain.time_phase "dependency.resolve"
        (fn () => build_resolved_dependency_graph components analysis lookup reachable)
    val selected =
      HolbuildToolchain.time_phase "dependency.toposort"
        (fn () => topo_sort_resolved reachable roots dependency_graph)
    val _ = write_test_dependency_graph dependency_graph
    val _ = reject_graph_unresolved dependency_graph selected
    val _ = reject_source_uses analysis selected
    val _ = validate_extra_output_ownership analysis selected
  in
    assemble {nodes = nodes, name_index = index, roots = roots, selected = selected, analysis = analysis,
              dependency_graph = dependency_graph, holdir = holdir}
  end

fun plan_selection components holdir sources selection =
  plan_roots components (HolbuildComponentProvider.new_analysis_state components) holdir sources
    (fn lookup => fn nodes => target_roots lookup nodes selection)

(* The plan an earlier planning run made over the same discovered sources,
   from what the plan record kept: the selection, each selected node's
   analysis and dependency edges.  Nodes are given
   by position in SOURCES; EDGES has one entry per selected node, in order. *)
fun restore {holdir, sources, roots, selected, analysis, edges} =
  let
    val external_dirs = [normalize_path (Path.concat(holdir, "sigobj"))]
    val universe = Vector.fromList (map (make_node (analysis_packages analysis) external_dirs) sources)
    val nodes = Vector.foldr (op ::) [] universe
    val selected_nodes = map (fn i => Vector.sub(universe, i)) selected
    val keys = Vector.map key universe
    fun edge_target i = Vector.sub(keys, i)
    val selected_edges =
      ListPair.mapEq
        (fn ((i, node), {symbolic, resolved, external}) =>
           let val from = Vector.sub(keys, i)
           in
             (node,
              map (fn (name, reason) => SymbolicDependency {from_node = from, name = name, reason = reason}) symbolic,
              map (fn (target, name, reason) =>
                     {from_node = from, to_node = edge_target target, symbolic_name = name, reason = reason})
                  resolved,
              map (fn (name, kind, reason) => {from_node = from, name = name, kind = kind, reason = reason})
                  external)
           end)
        (ListPair.zipEq (selected, selected_nodes), edges)
    fun pairs value = dependency_pairs_from (map (fn entry as (node, _, _, _) => (key node, value entry)) selected_edges)
    val resolved = pairs #3
    val dependency_graph =
      {symbolic = pairs #2, resolved = resolved, external = pairs #4,
       unresolved = pairs (fn _ => []),
       reverse = reverse_dependency_pairs selected_nodes resolved}
    val _ = validate_extra_output_ownership analysis selected_nodes
  in
    assemble {nodes = nodes, name_index = build_name_index nodes,
              roots = map (fn i => Vector.sub(universe, i)) roots,
              selected = selected_nodes, analysis = analysis,
              dependency_graph = dependency_graph, holdir = holdir}
  end

fun plan_targets components holdir sources targets =
  plan_selection components holdir sources (SelectedTargets targets)

fun target_positions sources targets =
  let
    val nodes =
      map (fn source => {source = source, external_dirs = [], extra_output_dir = "", key = source_key source})
        sources
    val positions = build_key_index nodes
    val roots = target_roots (indexed_nodes_named (build_name_index nodes)) nodes (SelectedTargets targets)
  in
    map (fn node => indexed_key_id positions (key node)) roots
  end

fun kind_name source = HolbuildSourceIndex.kind_string (#kind source)

val readable = HolbuildFileUtil.readable

fun unavailable_extra_input path =
  let
    val exists = HolbuildFileUtil.entry_exists true path
      handle OS.SysErr (msg, _) => raise Error msg
  in
    if exists then raise Error ("cannot read extra dependency: " ^ path)
    else raise HolbuildProject.Error ("extra dependency not found: " ^ path)
  end

fun file_hash path =
  if readable path then (HolbuildFileUtil.hash_regular path
                         handle IO.Io {cause, ...} => raise Error (General.exnMessage cause))
  else unavailable_extra_input path

val is_dir = HolbuildFileUtil.is_dir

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

val path_has_glob = HolbuildManifestUtil.glob_like

fun join root rel = if rel = "" then root else Path.concat(root, rel)

fun sort_strings xs =
  let
    fun insert x [] = [x]
      | insert x (y :: ys) =
          if String.compare(x, y) = LESS then x :: y :: ys else y :: insert x ys
  in
    List.foldl (fn (x, acc) => insert x acc) [] xs
  end

fun track_extra_input_stamps () =
  case HolbuildManifestUtil.checkout_reads () of HolbuildManifestUtil.Untracked => false | _ => true

fun observe_input_path tracked path =
  (path, if tracked then HolbuildStatCache.stat_ident path else NONE)

(* Watch unreadable files too: chmod does not change the containing directory stat.
   Skip .holbuild, which other jobs can change during the walk. *)
fun files_under tracked abs rel (files, dirs) =
  let
    val observed = if tracked then (SOME (Posix.FileSys.stat abs) handle OS.SysErr _ => NONE) else NONE
    val directory =
      if tracked then (case observed of SOME st => Posix.FileSys.ST.isDir st | NONE => false)
      else is_dir abs
    val watched = (abs, Option.map HolbuildStatCache.ident_of_stat observed)
  in
    if directory then
      List.foldl (fn (name, acc) => files_under tracked (Path.concat(abs, name)) (join rel name) acc)
        (files, watched :: dirs)
        (List.filter (fn name => name <> ".holbuild") (list_dir abs))
    else if readable abs then
      ((rel, abs) :: files, if tracked andalso HolbuildSourceIndex.is_link abs then watched :: dirs else dirs)
    else (files, watched :: dirs)
  end

fun walked_files_under abs rel =
  let
    val (files, dirs) = files_under (track_extra_input_stamps ()) abs rel ([], [])
  in {files = rev files, dirs = rev dirs} end

fun expand_extra_dep_walk base decl : input_expansion =
  if path_has_glob decl then
    let val {files, dirs} = walked_files_under base ""
    in {files = List.filter (fn (rel, _) => HolbuildSourceIndex.glob_match decl rel) files, dirs = dirs} end
  else
    let val abs = normalize_path (if Path.isAbsolute decl then decl else Path.concat(base, decl))
    in
      if is_dir abs then walked_files_under abs decl
      else if readable abs then {files = [(decl, abs)], dirs = []}
      else unavailable_extra_input abs
    end

fun expand_extra_dep base decl = #files (expand_extra_dep_walk base decl)

(* In a dependency, what a declaration names depends on the package too: its
   extra-output root and its theories' declarations. *)
fun expansion_key package base decl = package ^ "\000" ^ base ^ "\000" ^ decl

(* A later generator can rewrite an input already read by this plan. *)
fun keeps_inputs plan = not (HolbuildComponentProvider.runs_generators (analysis_state plan))

fun note_changed_input ({changed_input, ...} : t) path =
  if Option.isSome (!changed_input) then () else changed_input := SOME path

fun sort_input_files files =
  sort_pairs (fn ((left, _), (right, _)) => String.compare (left, right)) files

fun input_expansion (plan as {input_expansions, ...} : t) expand package base decl =
  let val key = expansion_key package base decl
      val prior = Binarymap.peek(!input_expansions, key)
  in
    case if keeps_inputs plan then prior else NONE of
        SOME expansion => expansion
      | NONE =>
          let val expansion = expand ()
          in Option.app (fn old =>
               if sort_input_files (#files old) = sort_input_files (#files expansion) then ()
               else note_changed_input plan decl) prior;
             input_expansions := Binarymap.insert(!input_expansions, key, expansion);
             expansion
          end
  end

fun remember_input_expansion ({input_expansions, ...} : t) package base decl expansion =
  input_expansions := Binarymap.insert(!input_expansions, expansion_key package base decl, expansion)

fun input_hash (plan as {input_hashes, ...} : t) path =
  let val prior = Binarymap.peek(!input_hashes, path)
  in
    case if keeps_inputs plan then prior else NONE of
        SOME hash => hash
      | NONE =>
          let val hash = file_hash path
          in Option.app (fn old => if old = hash then () else note_changed_input plan path) prior;
             input_hashes := Binarymap.insert(!input_hashes, path, hash);
             hash
          end
  end

fun remember_input_hash ({input_hashes, ...} : t) path hash =
  input_hashes := Binarymap.insert(!input_hashes, path, hash)

fun input_expansions ({input_expansions, ...} : t) =
  map (fn (key, expansion) =>
         case String.fields (fn c => c = #"\000") key of
             [package, base, decl] => (package, base, decl, expansion)
           | _ => raise Error ("internal malformed expansion key: " ^ String.toString key))
      (Binarymap.listItems (!input_expansions))

fun input_hashes ({input_hashes, ...} : t) = Binarymap.listItems (!input_hashes)

fun bool_text true = "true"
  | bool_text false = "false"

fun hash_text text = HolbuildHash.string_sha256 text

fun lookup_key keys dep =
  case Binarymap.peek(keys, key dep) of
      SOME input_key => input_key
    | NONE => raise Error ("missing action key for dependency: " ^ logical_name dep)

(* The theories in directory DIR of PACKAGE, each as its file and the
   package-relative extra outputs it declares, read once per plan. *)
fun declaring_scripts_in (plan as {declared_outputs, ...} : t) package dir =
  let val memo_key = package ^ "\000" ^ dir
  in
    case Binarymap.peek(!declared_outputs, memo_key) of
        SOME scripts => scripts
      | NONE =>
          let
            val scripts =
              map (fn script => (#source_path script, HolbuildSourceIndex.script_extra_outputs script))
                (List.filter
                   (fn script => #package script = package andalso #kind script = HolbuildSourceIndex.TheoryScript andalso
                                 Path.dir (normalize_path (#relative_path script)) = dir)
                   (map source_of (universe_nodes plan)))
          in
            declared_outputs := Binarymap.insert(!declared_outputs, memo_key, scripts);
            scripts
          end
  end

fun declared_outputs_in plan package dir =
  List.concat (map #2 (declaring_scripts_in plan package dir))

(* The directories a theory declaring REL as an output may be in: REL's own
   and its ancestors, as declarations have no .. components. *)
fun output_dirs rel =
  let
    fun up dir = if dir = "" then [""] else dir :: up (Path.dir dir)
  in
    up (Path.dir rel)
  end

(* Those of RELS, paths in NODE's package, that a theory of the package
   declares as extra outputs. *)
fun declared_outputs_among plan node rels =
  List.filter
    (fn rel =>
       List.exists
         (fn dir => List.exists (fn output => output = rel) (declared_outputs_in plan (package node) dir))
         (output_dirs rel))
    rels

fun is_generated_source plan node =
  #origin (#node (source_of node)) = HolbuildSourceIndex.GeneratedSource orelse
  not (null (declared_outputs_among plan node [relative_path node]))

fun declaring_script_files plan node rels =
  HolbuildSourceIndex.sort_unique_strings (List.concat
    (map (fn dir => map #1 (declaring_scripts_in plan (package node) dir))
       (HolbuildSourceIndex.sort_unique_strings (List.concat (map output_dirs rels)))))

(* A dependency's declared extra outputs are written under its extra-output
   root (extra_output_dir_of), not next to its sources.  For an extra-input
   declaration of NODE relative to package directory DIR: SOME of the
   directory under that root matching DIR; NONE in the root package. *)
fun input_overlay plan node dir =
  case extra_output_root_of (analysis_packages (analysis_state plan)) (source_of node) of
      NONE => NONE
    | SOME root => SOME (if dir = "" then root else Path.concat(root, dir))

fun package_path dir rel = normalize_path (if dir = "" then rel else Path.concat(dir, rel))

fun input_dir node label = if label = "extra_dep" then "" else Path.dir (relative_path node)

(* The node's extra-input declarations, manifest-declared first, as
   (label, base directory, declaration).  In a dependency, a declaration that
   names an extra output a theory of the package declares is based under the
   package's extra-output root, where that output is written, whether or not
   it exists yet; the others are based in the package's source tree, even for
   a theory another theory generated under that root. *)
fun extra_input_decls plan node =
  let
    val source = source_of node
    val script_base =
      case input_overlay plan node "" of
          NONE => Path.dir (#source_path source)
        | SOME _ =>
            let val dir = input_dir node "source_extra_dep"
            in if dir = "" then #package_root source else package_path (#package_root source) dir end
    fun base_of base label decl =
      let val dir = input_dir node label
      in
        case input_overlay plan node dir of
            NONE => base
          | SOME overlay =>
              (* A declaration naming a directory there is one a build of
                 its theory rejects, so it declares nothing. *)
              if not (path_has_glob decl) andalso not (Path.isAbsolute decl) andalso
                 not (null (declared_outputs_among plan node [package_path dir decl])) andalso
                 not (is_dir (normalize_path (Path.concat(overlay, decl))))
              then overlay
              else base
      end
    val manifest =
      map (fn input =>
             let val decl = HolbuildProject.extra_input_path input
             in ("extra_dep", base_of (#package_root source) "extra_dep" decl, decl) end)
        (HolbuildProject.action_extra_inputs (#policy source))
    val declared =
      map (fn decl =>
             ("source_extra_dep",
              base_of script_base "source_extra_dep" decl, decl))
        (#extra_deps (dependencies plan node))
  in
    manifest @ declared
  end

type generator = {node : node, outputs : (string * string) list, waits : node list, needs : node list, blocked : bool}

fun theory_outputs plan node =
  if #kind (source_of node) <> HolbuildSourceIndex.TheoryScript then []
  else map (fn declaration => (declaration, extra_output_path node declaration)) (#extra_outputs (dependencies plan node))

(* The selected theories' extra outputs that an extra input of a node names,
   each with its writer.  They are indexed by the paths a declaration reaches
   them from: their own and the directories above it, up to a .holbuild
   directory, which files_under skips. *)
fun generated_extra_inputs plan =
  let
    fun add ((path, writer), table) =
      let
        fun reached_from dir table =
          let
            val table = Binarymap.insert (table, dir, (path, writer) :: getOpt (Binarymap.peek (table, dir), []))
            val parent = Path.dir dir
          in if parent = dir orelse Path.file dir = ".holbuild" then table else reached_from parent table end
      in reached_from path table end
    fun outputs node = map (fn (_, path) => (path, node)) (theory_outputs plan node)
    val outputs =
      List.foldl add (Binarymap.mkDict String.compare) (List.concat (map outputs (selected_nodes plan)))
    fun under path = getOpt (Binarymap.peek (outputs, path), [])
    fun matching base decl =
      if path_has_glob decl then
        let val root = normalize_path base
        in List.filter (fn (path, _) =>
             HolbuildSourceIndex.glob_match decl (Path.mkRelative {path = path, relativeTo = root})) (under root) end
      else under (normalize_path (if Path.isAbsolute decl then decl else Path.concat (base, decl)))
    fun inputs node (label, base, decl) =
      matching base decl @
      (if Path.isAbsolute decl then []
       else case input_overlay plan node (input_dir node label) of
                SOME dir => matching dir decl
              | NONE => [])
  in
    if Binarymap.numItems outputs = 0 then fn _ => []
    else fn node => List.concat (map (inputs node) (extra_input_decls plan node))
  end

(* A selected theory whose extra input names a selected theory's extra output. *)
fun generated_extra_input_consumer plan =
  List.find (not o null o generated_extra_inputs plan) (selected_nodes plan)

(* Which of a theory's outputs planning reads: SML sources and the selected
   nodes' EXTRA_INPUTS. *)
fun outputs_read plan extra_inputs =
  let val read = Redblackset.addList (Redblackset.empty String.compare, map #1 extra_inputs)
  in
    fn node =>
      let val sources = generated_sources plan node
      in List.filter (fn (_, path) => Redblackset.member (read, path) orelse member path sources)
           (theory_outputs plan node) end
  end

(* The selected theories whose outputs planning reads.  Until such a theory
   runs, its files are missing or may be stale, so the plan cannot have a node
   for them or a key for their content. *)
fun generated_input_owner_nodes plan =
  let val selected = selected_nodes plan
  in List.filter (not o null o outputs_read plan (List.concat (map (generated_extra_inputs plan) selected))) selected end

fun generated_input_owners plan = unique_strings (map logical_name (generated_input_owner_nodes plan))

(* Whether NODE names an extra input that isn't there. *)
fun lacks_extra_input plan node =
  let
    fun absent dir decl = not (HolbuildFileUtil.path_exists (Path.concat (dir, decl)))
    fun lacks (label, base, decl) =
      not (path_has_glob decl) andalso
      (if Path.isAbsolute decl then not (HolbuildFileUtil.path_exists decl)
       else absent base decl andalso
            getOpt (Option.map (fn dir => absent dir decl) (input_overlay plan node (input_dir node label)), true))
  in List.exists lacks (extra_input_decls plan node) end

fun generators plan =
  let
    val selected = selected_nodes plan
    val inputs = Vector.fromList (map (generated_extra_inputs plan) selected)
    fun inputs_of node = Vector.sub (inputs, plan_node_id plan node)
    val extra_inputs = List.concat (Vector.foldr op:: [] inputs)
    fun add_module ((path, writer), table) =
      case HolbuildSourceIndex.source_module (Path.file path) of
          NONE => table
        | SOME (_, name) =>
            Binarymap.insert (table, name, (path, writer) :: getOpt (Binarymap.peek (table, name), []))
    val modules = List.foldl add_module (Binarymap.mkDict String.compare)
      (List.concat (map (fn node => map (fn path => (path, node)) (generated_sources plan node)) selected))
    fun mentioned node =
      List.concat (map
        (fn SymbolicDependency {name, reason, ...} =>
           if reason = DeclaredExtraInput then [] else getOpt (Binarymap.peek (modules, name), []))
        (symbolic_dependencies plan node))
    fun writers files =
      map #2 (Binarymap.listItems
        (List.foldl (fn ((_, node), table) => Binarymap.insert (table, key node, node))
          (Binarymap.mkDict String.compare) files))
    val outputs_of = outputs_read plan extra_inputs
    val unwritten = List.filter (not o HolbuildFileUtil.readable o #1) extra_inputs
    val unwritten_paths = Redblackset.addList (Redblackset.empty String.compare, map #1 unwritten)
    fun generator node =
      case outputs_of node of
          [] => NONE
        | outputs =>
            let
              val cone = node :: transitive_project_deps plan node
              val others = List.filter (fn other => key other <> key node) o writers
              val extra = List.concat (map inputs_of cone)
            in
              SOME {node = node, outputs = outputs, needs = others extra,
                    waits = others (extra @ List.concat (map mentioned cone)),
                    blocked = List.exists (fn (path, _) => Redblackset.member (unwritten_paths, path)) extra orelse
                              List.exists (lacks_extra_input plan) cone}
            end
  in
    {generators = List.mapPartial generator selected, missing = writers unwritten}
  end

(* The keys of the GENERATORS that wait for one of PENDING, directly or
   through others.  OTHERS_OF gives those one waits for. *)
fun blocked_generators others_of generators pending =
  let
    fun add_readers (generator : generator, table) =
      List.foldl (fn (other, table) =>
          Binarymap.insert (table, key other,
            key (#node generator) :: getOpt (Binarymap.peek (table, key other), [])))
        table (others_of generator)
    val readers = List.foldl add_readers (Binarymap.mkDict String.compare) generators
    fun block (name, blocked) =
      List.foldl (fn (reader, blocked) =>
          if Redblackset.member (blocked, reader) then blocked
          else block (reader, Redblackset.add (blocked, reader)))
        blocked (getOpt (Binarymap.peek (readers, name), []))
  in
    List.foldl block (Redblackset.empty String.compare) (map key pending)
  end

fun is_among nodes ({node, ...} : generator) = List.exists (fn other => key other = key node) nodes

(* The GENERATORS that can run while PENDING ones haven't.  A mentioned name
   can be misread, so if every pending one waits for another, only extra
   inputs, which are declared, count as waits. *)
fun unblocked_generators generators pending =
  let
    fun by others_of =
      let val blocked = blocked_generators others_of generators pending
      in List.filter (fn {node, blocked = unready, ...} => not (unready orelse Redblackset.member (blocked, key node))) generators end
    val ready = by #waits
  in
    if List.exists (is_among pending) ready then ready
    else map (fn {node, outputs, needs, blocked, ...} =>
               {node = node, outputs = outputs, waits = needs, needs = needs, blocked = blocked}) (by #needs)
  end

(* Those of UNSETTLED, whose files aren't right yet, to run next: the ones that
   wait for no other.  If each does, there is no right order, so one runs
   alone.  It depends on no other, which would rewrite its files in the same
   run: if possible one that can run, and of those the one the most others
   wait for. *)
fun next_generators plan generators unsettled =
  let
    val waiting = blocked_generators #waits generators unsettled
    val candidates = List.filter (is_among unsettled) generators
    fun is_ready ({node, blocked, ...} : generator) = not (blocked orelse Redblackset.member (waiting, key node))
    fun depends_on_another ({node, ...} : generator) =
      List.exists (fn other => List.exists (fn one => key one = key other) unsettled) (transitive_project_deps plan node)
    fun rank ({node, blocked, ...} : generator) =
      (not blocked, Redblackset.numItems (blocked_generators #needs generators [node]))
    fun better ((ready, readers), (ready', readers')) =
      if ready = ready' then readers > readers' else ready
    fun best (generator, chosen) = if better (rank generator, rank chosen) then generator else chosen
  in
    map #node
      (case List.filter is_ready candidates of
           [] =>
             let val alone = List.filter (not o depends_on_another) candidates
             in [List.foldl best (hd alone) (tl alone)] end
         | ready => ready)
  end

(* Watch the declaring scripts and nearest existing overlay ancestor for outputs not on disk yet. *)
fun expand_input plan node (label, base, decl) : input_expansion =
  let val dir = input_dir node label
      val watch = observe_input_path (track_extra_input_stamps ())
  in
    case input_overlay plan node dir of
        NONE => expand_extra_dep_walk base decl
      | SOME overlay =>
          let
            val root = valOf (input_overlay plan node "")
            (* Planning under the project lock finds the root current;
               outside it, one that isn't is as good as empty. *)
            val current =
              case List.find (fn package => HolbuildProject.package_name package = #package (source_of node))
                     (analysis_packages (analysis_state plan)) of
                  SOME package => HolbuildSourceIndex.extra_output_root_current package root
                | NONE => false
          in
            if Path.isAbsolute decl then expand_extra_dep_walk base decl
            else if base = overlay then
              if current then expand_extra_dep_walk base decl
              else raise HolbuildProject.Error ("extra dependency not found: " ^ normalize_path (Path.concat(base, decl)))
            else
              let
                fun existing path =
                  if path = root orelse is_dir path then path else existing (Path.dir path)
                val glob = path_has_glob decl
                val start = normalize_path (Path.concat(overlay, decl))
                val found =
                  if not current then {files = [], dirs = []}
                  else if glob then
                    if is_dir overlay then
                      let val {files, dirs} = walked_files_under overlay ""
                      in {files = List.filter (fn (rel, _) => HolbuildSourceIndex.glob_match decl rel) files, dirs = dirs} end
                    else {files = [], dirs = [watch (existing overlay)]}
                  else if is_dir start then walked_files_under start decl
                  else if is_dir (normalize_path (Path.concat(base, decl))) then {files = [], dirs = [watch (existing start)]}
                  else {files = [], dirs = []}
                val declared = declared_outputs_among plan node (map (fn (rel, _) => package_path dir rel) (#files found))
                val outputs =
                  List.filter (fn (rel, _) => List.exists (fn output => output = package_path dir rel) declared)
                    (#files found)
                val tree =
                  if null outputs then expand_extra_dep_walk base decl
                  else
                    let
                      val tree_path = if glob then base else normalize_path (Path.concat(base, decl))
                      fun existing_dir path =
                        if is_dir path orelse Path.dir path = path then path else existing_dir (Path.dir path)
                    in
                      if HolbuildFileUtil.path_exists tree_path then expand_extra_dep_walk base decl
                      else {files = [], dirs = [watch (existing_dir tree_path)]}
                    end
                (* Keep declared output directories for validation to reject. *)
                val strays =
                  List.filter (fn output => not (is_dir (normalize_path (Path.concat(root, output)))))
                    (declared_outputs_among plan node (map (fn (rel, _) => package_path dir rel) (#files tree)))
                fun stray (rel, _) = List.exists (fn output => output = package_path dir rel) strays
                val scripts =
                  declaring_script_files plan node
                    (map (fn (rel, _) => package_path dir rel) (#files tree @ #files found))
              in
                {files = List.filter (not o stray) (#files tree) @ outputs,
                 dirs = #dirs tree @ #dirs found @ map watch scripts}
              end
          end
  end

fun planned_input_expansion plan node (decl as (_, base, rel)) =
  input_expansion plan (fn () => expand_input plan node decl) (#package (source_of node)) base rel

fun extra_input_lines_with expand hash decls =
  let
    fun lines (entry as (label, _, decl)) =
      (label ^ "_decl=" ^ decl) ::
      map (fn line => label ^ "=" ^ line)
        (sort_strings (map (fn (rel, abs) => rel ^ "@" ^ hash abs) (expand entry)))
  in List.concat (map lines decls) end

fun extra_input_lines plan node =
  let
    val source = source_of node
    val decls = extra_input_decls plan node
    val _ =
      List.app
        (fn (_, base, decl) =>
           HolbuildComponentProvider.ensure_extra_input (analysis_state plan) source base decl)
        decls
  in
    extra_input_lines_with (#files o planned_input_expansion plan node) (input_hash plan) decls
  end

fun snapshot_input_files ({input_expansions, ...} : t) node (_, base, decl) =
  case Binarymap.peek (!input_expansions, expansion_key (#package (source_of node)) base decl) of
      SOME {files, ...} => sort_input_files files
    | NONE => raise Error ("missing planned extra input expansion for " ^ decl)

fun snapshot_input_hash ({input_hashes, ...} : t) path =
  case Binarymap.peek (!input_hashes, path) of
      SOME hash => hash
    | NONE => raise Error ("missing planned extra input digest for " ^ path)

fun changed_input (plan as {changed_input, ...} : t) =
  if isSome (!changed_input) orelse
     HolbuildComponentProvider.generator_runs (analysis_state plan) = 0
  then !changed_input
  else
    let
      fun changed_hash (path, hash) =
        (file_hash path <> hash handle Error _ => true | HolbuildProject.Error _ => true)
      fun changed_expansion node decl =
        (sort_input_files (#files (expand_input plan node decl)) <> snapshot_input_files plan node decl
         handle Error _ => true | HolbuildProject.Error _ => true)
      fun first_changed_expansion [] = NONE
        | first_changed_expansion (node :: rest) =
            case List.find (changed_expansion node) (extra_input_decls plan node) of
                SOME (_, base, decl) => SOME (if Path.isAbsolute decl then decl else Path.concat (base, decl))
              | NONE => first_changed_expansion rest
    in
      case List.find changed_hash (input_hashes plan) of
          SOME (path, _) => SOME path
        | NONE => first_changed_expansion (selected_nodes plan)
    end

fun extra_input_lines_key [] = NONE
  | extra_input_lines_key lines =
      SOME (hash_text (HolbuildKVCodec.render ("holbuild-extra-inputs-v1" :: lines)))

fun remember_extra_inputs_key (plan as {extra_inputs_key_cache, ...} : t) node lines =
  Array.update (extra_inputs_key_cache, plan_node_id plan node, SOME (extra_input_lines_key lines))

(* Record this with the action key so checkpoint validation uses the same bytes. *)
fun extra_inputs_key (plan as {extra_inputs_key_cache, ...} : t) node =
  case Array.sub(extra_inputs_key_cache, plan_node_id plan node) of
      SOME value => value
    | NONE => raise Error ("internal error: extra-inputs key not computed for " ^ logical_name node)

(* The script's path in recorded theorem locations, in holpathdb form so that
   a cached theory carries no path of the checkout that built it: a package's
   sources under its package name by default, and sources under the HOL
   toolchain under `$(HOLDIR)`, as HOL records its own theories. *)
fun default_source_name package relative_path = "$(" ^ package ^ ")/" ^ relative_path

(* The script's recorded path when it isn't the default: a package can sit
   under the toolchain without being `hol`, so this needs the source's path,
   which only the planning side has.  The action text carries it to workers. *)
fun toolchain_source_name ({holdir, ...} : t) node =
  let
    val source = source_of node
    val root = normalize_path (#package_root source)
    val physical = normalize_path (#source_path source)
    (* A source under a dependency's extra-output root counts as at its
       place in the package's tree. *)
    val path =
      if String.isPrefix (root ^ "/") physical then physical
      else normalize_path (Path.concat(root, #relative_path source))
    val dir = normalize_path holdir
  in
    if holdir <> "" andalso String.isPrefix (dir ^ "/") path then
      SOME ("$(HOLDIR)/" ^ String.extract(path, size dir + 1, NONE))
    else NONE
  end

(* Where an object sits in the order Holmake loads a target's dependencies:
   sorted by directory, then file name.  HOL's directories come first, then
   each package's, by tier and then name, so the order doesn't depend on
   where the trees are checked out.  Equal keys keep their input order. *)
type load_order = {tier : int, package : string, dir : string, file : string}

fun compare_load_order ({tier, package, dir, file} : load_order, b : load_order) =
  case Int.compare (tier, #tier b) of
      EQUAL =>
        (case String.compare (package, #package b) of
             EQUAL =>
               (case String.compare (dir, #dir b) of
                    EQUAL => String.compare (file, #file b)
                  | order => order)
           | order => order)
    | order => order

fun external_load_order name : load_order = {tier = 0, package = "", dir = "sigobj", file = name}

(* Package hol's modules are installed in sigobj, so they sort with the
   external ones; other packages from the HOL tree keep their directory. *)
fun load_order (plan as {package_tiers, ...} : t) node : load_order =
  if package node = "hol" then external_load_order (logical_name node)
  else
    case toolchain_source_name plan node of
        SOME name =>
          {tier = 0, package = "",
           dir = HolbuildSourceIndex.dirname (String.extract (name, size "$(HOLDIR)/", NONE)),
           file = logical_name node}
      | NONE =>
          {tier = case List.find (fn (name, _) => name = package node) package_tiers of
                      SOME (_, tier) => tier
                    | NONE => 1,
           package = package node, dir = HolbuildSourceIndex.dirname (relative_path node),
           file = logical_name node}

fun sort_by_load_order order values =
  map #2 (sort_pairs (fn ((a, _), (b, _)) => compare_load_order (a, b))
                     (map (fn value => (order value, value)) values))

fun source_name plan node =
  case toolchain_source_name plan node of
      SOME name => name
    | NONE => default_source_name (package node) (#relative_path (source_of node))

datatype action_dependency = ExternalAction of string | ProjectAction of {key: string, name: string}
type action_template =
  {head: string list, before_inputs: string list, after_inputs: string list, deps: action_dependency list}

fun action_template plan config_lines_for_node toolchain_key node : action_template =
  let
    val source = source_of node
    val analysis = analysis_state plan
    val project_deps = map (fn dep => (load_order plan dep,
      ProjectAction {key = key dep, name = package dep ^ ":" ^ logical_name dep}))
      (direct_project_deps plan node)
    val external_deps =
      map (fn name => (external_load_order name, ExternalAction ("HOL:" ^ name)))
        (direct_external_theories plan node)
    val external_libs =
      map (fn name => (external_load_order name, ExternalAction ("HOLLIB:" ^ name)))
        (direct_external_libs plan node)
    val policy = #policy source
  in
    {head =
       ["holbuild-action-v1",
        "toolchain=" ^ toolchain_key,
        "kind=" ^ kind_name source,
        "package=" ^ #package source,
        "logical=" ^ #logical_name source,
        "source=" ^ #relative_path source],
     before_inputs =
       (case (#kind source, toolchain_source_name plan node) of
            (HolbuildSourceIndex.TheoryScript, SOME name) => ["source-name=" ^ name]
          | _ => []) @
       ["cache=" ^ bool_text (HolbuildProject.action_cache_enabled policy),
        "always_reexecute=" ^ bool_text (HolbuildProject.action_always_reexecute policy)] @
       config_lines_for_node node @
       map (fn dep => "declared_dep=" ^ dep) (HolbuildProject.action_deps policy) @
       map (fn dep => "declared_load=" ^ dep) (HolbuildProject.action_loads policy),
     after_inputs = map (fn output => "source_extra_output=" ^ output) (#extra_outputs (deps_of analysis node)),
     deps = map #2 (sort_by_load_order #1 (project_deps @ external_deps @ external_libs))}
  end

fun action_parts ({head, before_inputs, after_inputs, deps} : action_template) project_dep inputs =
  let
    fun line (ExternalAction name) = "dep=" ^ name
      | line (ProjectAction dep) = "dep=" ^ project_dep dep
  in {head = head, tail = before_inputs @ inputs @ after_inputs @ map line deps} end

fun action_lines_of {head, tail} source_hash = head @ ["source-sha256=" ^ source_hash] @ tail

fun action_text_of parts source_hash = HolbuildKVCodec.render (action_lines_of parts source_hash)

fun action_extra_input_lines plan node =
  extra_input_lines_with (snapshot_input_files plan node) (snapshot_input_hash plan) (extra_input_decls plan node)

fun keyed_project_dep name input_key = name ^ "@" ^ input_key

fun action_parts_with plan config_lines_for_node toolchain_key keys node =
  let
    val inputs = extra_input_lines plan node
    val _ = remember_extra_inputs_key plan node inputs
    fun project_dep {key, name} =
      case Binarymap.peek (keys, key) of
          SOME input_key => keyed_project_dep name input_key
        | NONE => raise Error ("missing action key for dependency: " ^ name)
    val parts = action_parts (action_template plan config_lines_for_node toolchain_key node) project_dep inputs
  in
    {parts = parts, text = action_text_of parts (source_hash_of (analysis_state plan) node)}
  end

fun action_text_with plan config_lines_for_node toolchain_key keys node =
  #text (action_parts_with plan config_lines_for_node toolchain_key keys node)

(* Name project dependencies without their keys so cutoff can compare a node apart from its dependencies. *)
fun self_key template extra source_hash =
  let val inputs = case extra of NONE => [] | SOME key => ["extra_inputs=" ^ key]
  in hash_text (HolbuildKVCodec.render
       ("holbuild-self-input-v1" :: action_lines_of (action_parts template #name inputs) source_hash))
  end

fun self_input_key plan config_lines_for_node toolchain_key node =
  self_key (action_template plan config_lines_for_node toolchain_key node)
    (extra_inputs_key plan node) (source_hash_of (analysis_state plan) node)

fun action_keys_from_template template {inputs, source_hash, input_key_of} =
  let
    val parts = action_parts template (fn {key, name} => keyed_project_dep name (input_key_of key)) inputs
  in {input_key = hash_text (action_text_of parts source_hash),
      self_input_key = self_key template (extra_input_lines_key inputs) source_hash}
  end

(* The caller that installs a known key vouches for the source and extra-input bytes. *)
fun input_key_with (plan as {known_input_keys, extra_inputs_key_cache, ...} : t)
                   config_lines_for_node toolchain_key keys node =
  let
    val id = plan_node_id plan node
    val config_lines = config_lines_for_node node
    val dep_keys = map (lookup_key keys) (direct_project_deps plan node)
    fun fresh () =
      let val input_key = hash_text (action_text_with plan config_lines_for_node toolchain_key keys node)
      in
        Array.update(known_input_keys, id,
          SOME {toolchain_key = toolchain_key, config_lines = config_lines, dep_keys = dep_keys,
                input_key = input_key, extra_inputs_key = extra_inputs_key plan node});
        input_key
      end
  in
    case Array.sub(known_input_keys, id) of
        SOME (known : known_input_key) =>
          if #toolchain_key known = toolchain_key andalso #config_lines known = config_lines andalso
             #dep_keys known = dep_keys then
            (Array.update(extra_inputs_key_cache, id, SOME (#extra_inputs_key known));
             #input_key known)
          else fresh ()
      | NONE => fresh ()
  end

fun add_input_key_with plan config_lines_for_node toolchain_key (node, keys) =
  Binarymap.insert(keys, key node, input_key_with plan config_lines_for_node toolchain_key keys node)

fun known_input_key (plan as {known_input_keys, ...} : t) node =
  Array.sub(known_input_keys, plan_node_id plan node)

fun remember_input_key (plan as {known_input_keys, ...} : t) node known =
  Array.update(known_input_keys, plan_node_id plan node, SOME known)

fun compute_input_keys_with plan config_lines_for_node toolchain_key =
  List.foldl
    (fn (node, keys) => add_input_key_with plan config_lines_for_node toolchain_key (node, keys))
    (Binarymap.mkDict String.compare) (selected_nodes plan)

fun input_keys_with plan config_lines_for_node toolchain_key =
  HolbuildToolchain.time_phase "build.keys"
    (fn () => compute_input_keys_with plan config_lines_for_node toolchain_key)

fun input_keys config_lines_for_node toolchain_key plan =
  input_keys_with plan config_lines_for_node toolchain_key

fun input_key_for keys node = lookup_key keys node

fun print_external_deps plan node =
  case direct_external_theories plan node of
      [] => ()
    | deps => print ("  external theories: " ^ String.concatWith ", " deps ^ "\n")

fun print_external_libs plan node =
  case direct_external_libs plan node of
      [] => ()
    | deps => print ("  external libs: " ^ String.concatWith ", " deps ^ "\n")

fun print_project_deps plan node =
  case direct_project_deps plan node of
      [] => ()
    | deps => print ("  project deps: " ^
                     String.concatWith ", " (map logical_name deps) ^ "\n")

fun describe_node plan keys node =
  (HolbuildSourceIndex.describe_source (source_of node);
   print ("  input_key: " ^ input_key_for keys node ^ "\n");
   print_project_deps plan node;
   print_external_deps plan node;
   print_external_libs plan node)

fun describe config_lines_for_node toolchain_key plan =
  let
    val nodes = selected_nodes plan
    val keys = input_keys config_lines_for_node toolchain_key plan
  in
    List.app (describe_node plan keys) nodes
  end

end

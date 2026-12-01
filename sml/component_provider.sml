structure HolbuildComponentProvider =
struct

exception Error of string

datatype provider = LiveProvider

type project_components =
  { provider : provider,
    preparation : HolbuildPackagePrepare.t,
    graph : HolbuildProjectGraph.t,
    instances : HolbuildPackageComponent.instance list,
    sources : HolbuildSourceIndex.t,
    resolution_context_id : string }

fun frame text = Int.toString (size text) ^ ":" ^ text
fun framed fields = String.concat (map frame fields)
fun list_fields tag values = [tag, Int.toString (length values)] @ values
fun insert_string value values =
  case values of
      [] => [value]
    | existing :: rest =>
        if String.compare(value, existing) = LESS then value :: values
        else existing :: insert_string value rest
fun sort_strings values =
  List.foldl (fn (value, sorted) => insert_string value sorted) [] values
fun hash fields = HolbuildHash.string_sha256 (framed fields)

fun inventory_named inventories name =
  List.find
    (fn inventory => HolbuildSourceIndex.inventory_package_name inventory = name)
    inventories

fun sources_for sources package =
  let val name = HolbuildProject.package_name package
  in List.filter (fn (source : HolbuildSourceIndex.source) => #package source = name) sources end

fun live_instance inventories sources package =
  let
    val name = HolbuildProject.package_name package
    val inventory =
      case inventory_named inventories name of
          SOME inventory => inventory
        | NONE => raise Error ("source discovery did not produce an inventory for package " ^ name)
    val requires_live_preparation =
      not (null (HolbuildProject.package_generators package))
    val component =
      HolbuildPackageComponent.make
        {package = package, inventory = inventory,
         requires_live_preparation = requires_live_preparation}
  in
    {package = package, component = component,
     sources = sources_for sources package}
  end

fun edge_text ({declaring_package, dependency_name, dependency_package} :
                HolbuildProjectGraph.edge) =
  framed [declaring_package, dependency_name, dependency_package]

fun resolution_context_text graph instances =
  let
    val bindings =
      sort_strings
        (map (fn instance =>
          framed
            [HolbuildProject.package_identity
               (HolbuildPackageComponent.package_of instance),
             HolbuildPackageComponent.id
               (HolbuildPackageComponent.component_of instance)]) instances)
    val edges = sort_strings (map edge_text (HolbuildProjectGraph.edges graph))
  in
    framed
      (["holbuild-resolution-context-v2", HolbuildProjectGraph.root graph,
        HolbuildProjectGraph.hol graph] @
       list_fields "bindings" bindings @ list_fields "edges" edges)
  end

fun context_id graph instances =
  HolbuildHash.string_sha256 (resolution_context_text graph instances)

fun write_test_components instances resolution_context_id =
  case OS.Process.getEnv "HOLBUILD_TEST_PACKAGE_COMPONENTS" of
      NONE => ()
    | SOME path =>
        let
          val output = TextIO.openOut path
          fun write_instance instance =
            TextIO.output
              (output,
               HolbuildProject.package_name
                 (HolbuildPackageComponent.package_of instance) ^ " " ^
               HolbuildPackageComponent.id
                 (HolbuildPackageComponent.component_of instance) ^ "\n")
          val _ = List.app write_instance instances
          val _ = TextIO.output(output, "context " ^ resolution_context_id ^ "\n")
        in TextIO.closeOut output end

fun load LiveProvider {preparation, discovery} : project_components =
  let
    val graph = HolbuildPackagePrepare.graph preparation
    val inventories = HolbuildSourceIndex.inventories_of discovery
    val sources = HolbuildSourceIndex.sources_of discovery
    val instances =
      map (live_instance inventories sources) (HolbuildProjectGraph.packages graph)
    val resolution_context_id = context_id graph instances
    val _ = write_test_components instances resolution_context_id
  in
    {provider = LiveProvider,
     preparation = preparation,
     graph = graph,
     instances = instances,
     sources = sources,
     resolution_context_id = resolution_context_id}
  end

type node_analysis =
  {node_id : string,
   source_hash : string,
   symbolic_dependencies : HolbuildDependencies.t}

(* RESTORED: the analysis is the plan record's. *)
type analysis_state =
  {provider : provider,
   preparation : HolbuildPackagePrepare.t,
   restored : bool,
   hashes : (string, string) Binarymap.dict ref,
   analyses : (string, node_analysis) Binarymap.dict ref}

fun new_analysis_state components : analysis_state =
  {provider = #provider (components : project_components),
   preparation = #preparation components,
   restored = false,
   hashes = ref (Binarymap.mkDict String.compare),
   analyses = ref (Binarymap.mkDict String.compare)}

fun lookup key entries = Binarymap.peek(entries, key)

(* A package's file names one source, whose node identity sources the plan
   record restores do not keep. *)
fun analysis_key (source : HolbuildSourceIndex.source) =
  #package source ^ "\000" ^ #relative_path source

(* The analysis an earlier planning run made, as the plan record kept it:
   each analysed source with its content hash and dependency facts. *)
fun restored_analysis_state preparation entries : analysis_state =
  let
    fun add ((source, hash, deps), (hashes, analyses)) =
      let val key = analysis_key source
      in
        (Binarymap.insert(hashes, key, hash),
         Binarymap.insert(analyses, key,
           {node_id = HolbuildSourceIndex.source_id source, source_hash = hash,
            symbolic_dependencies = deps}))
      end
    val (hashes, analyses) =
      List.foldl add (Binarymap.mkDict String.compare, Binarymap.mkDict String.compare) entries
  in
    {provider = LiveProvider, preparation = preparation, restored = true,
     hashes = ref hashes, analyses = ref analyses}
  end

fun ensure_output ({preparation, ...} : analysis_state)
                  (source : HolbuildSourceIndex.source) relative_path =
  HolbuildPackagePrepare.ensure_output preparation (#package source) relative_path

(* Whether planning may run generators, which can rewrite files planning
   has already read.  Not from a plan record, which held only while no
   generator's file changed: one that runs sends planning back to the start. *)
fun runs_generators ({preparation, restored, ...} : analysis_state) =
  not restored andalso HolbuildPackagePrepare.requires_live_preparation preparation

fun ensure_extra_input ({preparation, ...} : analysis_state)
                       (source : HolbuildSourceIndex.source) base relative_path =
  let
    val absolute = OS.Path.mkCanonical (OS.Path.concat(base, relative_path))
    (* Match the extra-input walk, which skips .holbuild children but accepts
       an explicitly named file or starting directory inside .holbuild. *)
    fun walked_from root path =
      let
        val root = OS.Path.mkCanonical root
        val prefix = if String.isSuffix "/" root then root else root ^ "/"
      in
        String.isPrefix prefix path andalso
        not (List.exists (fn part => part = ".holbuild")
          (String.tokens (fn c => c = #"/") (String.extract(path, size prefix, NONE))))
      end
    val glob = CharVector.exists (fn c => c = #"*" orelse c = #"?") relative_path
    fun matches output =
      let
        val path = OS.Path.mkCanonical (OS.Path.concat(#package_root source, output))
      in
        if glob then
          walked_from base path andalso
          HolbuildSourceIndex.glob_match relative_path
            (HolbuildSourceIndex.relative_path base path)
        else path = absolute orelse walked_from absolute path
      end
  in
    HolbuildPackagePrepare.ensure_outputs preparation (#package source) matches
  end

fun source_hash (state as {hashes, ...} : analysis_state) source =
  let
    val _ = ensure_output state source (#relative_path source)
    val key = analysis_key source
  in
    case lookup key (!hashes) of
        SOME value => value
      | NONE =>
          let
            val value = HolbuildToolchain.time_phase "source.hash"
                          (fn () => HolbuildHash.file_sha256 (#source_path source))
          in hashes := Binarymap.insert(!hashes, key, value); value end
  end

(* Live providers analyse only an explicitly requested frontier node. Future
   immutable and incremental providers implement this same request without
   changing component consumers. The immutable result keeps extracted symbolic
   facts separate from project-wide resolved edges. *)
fun analyse state {source, cache_path} : node_analysis =
  case #provider (state : analysis_state) of LiveProvider =>
  let
    val id = HolbuildSourceIndex.source_id source
    val key = analysis_key source
  in
    case lookup key (!(#analyses (state : analysis_state))) of
        SOME analysis => analysis
      | NONE =>
          let
            val source_hash = source_hash state source
            val symbolic_dependencies =
              HolbuildToolchain.time_phase "dependency.extract"
                (fn () => HolbuildDependencies.extract_cached_with_hash
                  {cache_path = cache_path,
                   source_path = #source_path (source : HolbuildSourceIndex.source),
                   source_hash = source_hash})
            val analysis =
              {node_id = id, source_hash = source_hash,
               symbolic_dependencies = symbolic_dependencies}
          in
            #analyses state := Binarymap.insert(!(#analyses state), key, analysis);
            analysis
          end
  end

(* Analyse a reachable frontier as one batch: hash its unhashed sources with
   one external process and keep the dependency facts that the batched cache
   read or analyser run produces, so analyse finds them without reading the
   cache again. *)
fun prefetch (state as {hashes, analyses, ...} : analysis_state) requests =
  case #provider state of LiveProvider =>
  let
    fun analysed ({source, ...} : {source : HolbuildSourceIndex.source, cache_path : string}) =
      Option.isSome (lookup (analysis_key source) (!analyses))
    val fresh = List.filter (not o analysed) requests
    val _ = List.app (fn {source, ...} => ensure_output state source (#relative_path source)) fresh
    val unhashed =
      List.filter (fn {source, ...} => not (Option.isSome (lookup (analysis_key source) (!hashes)))) fresh
    val digests =
      HolbuildToolchain.time_phase "source.hash"
        (fn () => HolbuildHash.files_sha256 (map (fn {source, ...} => #source_path source) unhashed))
    val _ =
      ListPair.appEq
        (fn ({source, ...}, digest) => hashes := Binarymap.insert(!hashes, analysis_key source, digest))
        (unhashed, digests)
    fun request {source, cache_path} =
      {cache_path = cache_path, source_path = #source_path source,
       source_hash = source_hash state source}
    val results =
      HolbuildToolchain.time_phase "dependency.extract"
        (fn () => HolbuildDependencies.prefetch_cached_with_hash (map request fresh))
    fun record ({source, ...}, SOME deps) =
          analyses := Binarymap.insert(!analyses, analysis_key source,
                        {node_id = HolbuildSourceIndex.source_id source,
                         source_hash = source_hash state source,
                         symbolic_dependencies = deps})
      | record (_, NONE) = ()
  in
    ListPair.appEq record (fresh, results)
  end

fun analysis_dependencies ({symbolic_dependencies, ...} : node_analysis) =
  symbolic_dependencies

fun provider ({provider, ...} : project_components) = provider
fun component_symbolic_facts ({instances, ...} : project_components) source =
  let
    val package_name = #package (source : HolbuildSourceIndex.source)
    val node_id = HolbuildSourceIndex.source_id source
    fun matching_instance instance =
      HolbuildProject.package_name (HolbuildPackageComponent.package_of instance) =
      package_name
    fun matching_fact fact =
      case fact of
          HolbuildPackageComponent.LogicalReference {from_node, ...} =>
            from_node = node_id
        | HolbuildPackageComponent.InputReference {from_node, ...} =>
            from_node = node_id
  in
    case List.find matching_instance instances of
        NONE => raise Error ("component instance is missing for package " ^ package_name)
      | SOME instance =>
          List.filter matching_fact
            (HolbuildPackageComponent.symbolic_facts
              (HolbuildPackageComponent.component_of instance))
  end
fun sources ({sources, ...} : project_components) = sources
fun instances ({instances, ...} : project_components) = instances
fun graph ({graph, ...} : project_components) = graph
fun resolution_context_id ({resolution_context_id, ...} : project_components) =
  resolution_context_id

end

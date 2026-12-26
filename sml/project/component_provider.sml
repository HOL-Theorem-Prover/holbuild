structure HolbuildComponentProvider : sig
  exception Error of string

  datatype provider = LiveProvider
  type project_components
  type node_analysis
  type analysis_state

  val analyse:
     analysis_state ->
       {cache_path: string, source: HolbuildSourceIndex.source} ->
         node_analysis
  val analysis_dependencies: node_analysis -> HolbuildDependencies.t
  val analysis_key: HolbuildSourceIndex.source -> string
  val component_symbolic_facts:
     project_components ->
       HolbuildSourceIndex.source ->
         HolbuildPackageComponent.symbolic_fact list
  val ensure_extra_input:
     analysis_state ->
       HolbuildSourceIndex.source -> string -> string -> unit
  val load:
     provider ->
       {discovery: HolbuildSourceIndex.discovery,
         preparation: HolbuildPackagePrepare.t} -> project_components
  val new_analysis_state: project_components -> analysis_state
  val prefetch:
     analysis_state ->
       {cache_path: string, source: HolbuildSourceIndex.source} list ->
         unit
  val restored_analysis_state:
     HolbuildPackagePrepare.t ->
       (HolbuildSourceIndex.source * string * HolbuildDependencies.t) list
         -> analysis_state
  val generator_runs: analysis_state -> int
  val runs_generators: analysis_state -> bool
  val source_hash: analysis_state -> HolbuildSourceIndex.source -> string
  val sources: project_components -> HolbuildSourceIndex.t
end =
struct

exception Error of string

datatype provider = LiveProvider

type project_components =
  { provider : provider,
    preparation : HolbuildPackagePrepare.t,
    graph : HolbuildProjectGraph.t,
    instances : HolbuildPackageComponent.instance list,
    sources : HolbuildSourceIndex.t }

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

fun load LiveProvider {preparation, discovery} : project_components =
  let
    val graph = HolbuildPackagePrepare.graph preparation
    val inventories = HolbuildSourceIndex.inventories_of discovery
    val sources = HolbuildSourceIndex.sources_of discovery
    val instances =
      map (live_instance inventories sources) (HolbuildProjectGraph.packages graph)
  in
    {provider = LiveProvider,
     preparation = preparation,
     graph = graph,
     instances = instances,
     sources = sources}
  end

type node_analysis =
  {source_hash : string,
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

fun file_key package relative_path = package ^ "\000" ^ relative_path

fun analysis_key (source : HolbuildSourceIndex.source) =
  file_key (#package source) (#relative_path source)

(* The analysis an earlier planning run made, as the plan record kept it:
   each analysed source with its content hash and dependency facts. *)
fun restored_analysis_state preparation entries : analysis_state =
  let
    fun add ((source, hash, deps), (hashes, analyses)) =
      let val key = analysis_key source
      in
        (Binarymap.insert(hashes, key, hash),
         Binarymap.insert(analyses, key,
           {source_hash = hash,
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

fun generator_runs ({preparation, ...} : analysis_state) =
  HolbuildPackagePrepare.generator_runs preparation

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
    val glob = HolbuildManifestUtil.glob_like relative_path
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

fun source_hash (state as {hashes, preparation, ...} : analysis_state) source =
  let
    val key = analysis_key source
    val known = lookup key (!hashes)
    val _ =
      if Option.isSome known andalso not (HolbuildGenerators.may_run ()) then
        HolbuildPackagePrepare.recheck_output preparation (#package source)
          (fn output => lookup (file_key (#package source) output) (!hashes)) (#relative_path source)
      else ensure_output state source (#relative_path source)
  in
    case known of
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
              {source_hash = source_hash,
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
                        {source_hash = source_hash state source,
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
    val relative_path = #relative_path source
    fun matching_instance instance =
      HolbuildProject.package_name (HolbuildPackageComponent.package_of instance) =
      package_name
    fun matching_fact fact =
      case fact of
          HolbuildPackageComponent.LogicalReference {from_node, ...} =>
            from_node = relative_path
        | HolbuildPackageComponent.InputReference {from_node, ...} =>
            from_node = relative_path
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

end

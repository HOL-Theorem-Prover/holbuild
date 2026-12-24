(* The files that theories write and planning reads, for a caller that runs those
   theories itself and then plans again. *)
structure HolbuildGeneratedInputs : sig
  (* A selected theory with the extra outputs that planning reads, as declaration
     and path, and the other ones whose files it, or anything it depends on, reads. *)
  type generator = {node: HolbuildBuildPlan.node, outputs: (string * string) list, waits: HolbuildBuildPlan.node list}
  (* LACKING are the nodes with an extra input that isn't there yet.  READY are
     the generators that don't depend on one. *)
  type t = {generators: generator list, ready: generator list, lacking: HolbuildBuildPlan.node list}
  val find: HolbuildBuildPlan.t -> t
  (* A selected node that needs an SML source which a selected theory writes,
     whether or not it is there: it names the module, or is that source or a
     link to it. *)
  val reader: HolbuildBuildPlan.t ->
    {reader: HolbuildBuildPlan.node, file: string, generator: HolbuildBuildPlan.node} option
  (* Raises HolbuildBuildPlan.Error if a plan of the whole selection or a part of
     it read a file that a selected theory writes under another name than one that
     is listed.  WHOLE is the plan that FIND was given, and ROOT the project's,
     which the message leaves out.  The plan's keys must be computed. *)
  val check: {root: string, whole: HolbuildBuildPlan.t, plan: HolbuildBuildPlan.t} -> t -> unit
end =
struct

structure BP = HolbuildBuildPlan
structure Index = HolbuildSourceIndex
structure FileUtil = HolbuildFileUtil
structure Path = OS.Path
structure FS = OS.FileSys

type generator = {node : BP.node, outputs : (string * string) list, waits : BP.node list}
type t = {generators : generator list, ready : generator list, lacking : BP.node list}

val no_strings = Redblackset.empty String.compare
fun string_set strings = Redblackset.addList (no_strings, strings)
fun canonical path = Path.mkCanonical path handle Path.InvalidArc => path

fun group pairs =
  let
    val table = List.foldl (fn ((name, value), table) =>
        Binarymap.insert (table, name, value :: getOpt (Binarymap.peek (table, name), [])))
      (Binarymap.mkDict String.compare) pairs
  in fn name => getOpt (Binarymap.peek (table, name), []) end

(* A path and the directories above it that a walk reaches it from: one skips
   .holbuild directories. *)
fun reached_from path =
  let val parent = Path.dir path
  in if parent = path orelse Path.file path = ".holbuild" then [path] else path :: reached_from parent end

fun theory_outputs plan node =
  if #kind (BP.source_of node) <> Index.TheoryScript then []
  else map (fn declaration => (declaration, BP.extra_output_path node declaration))
         (#extra_outputs (BP.dependencies plan node))

fun written_files plan =
  List.concat (map (fn node => map (fn (_, path) => (path, node)) (theory_outputs plan node)) (BP.selected_nodes plan))

(* Which of a node's outputs are SML sources.  One that isn't written counts
   too, as only discovery knows whether it will find it. *)
fun written_sources plan =
  let
    val found = string_set (map (canonical o #source_path o BP.source_of) (BP.universe_nodes plan))
    fun is_source discoverable path =
      List.exists (fn other => other = path) discoverable orelse
      isSome (Index.source_module (Path.file path)) andalso
      (Redblackset.member (found, path) orelse not (FileUtil.readable path))
  in
    fn node =>
      case theory_outputs plan node of
          [] => []
        | outputs => List.filter (is_source (BP.generated_sources plan node)) (map #2 outputs)
  end

fun by_module files =
  group (List.mapPartial (fn file as (path, _) =>
    Option.map (fn (_, name) => (name, file)) (Index.source_module (Path.file path))) files)

fun mentions plan node =
  List.mapPartial
    (fn BP.SymbolicDependency {name, reason, ...} => if reason = BP.DeclaredExtraInput then NONE else SOME name)
    (BP.symbolic_dependencies plan node)

(* Whether an extra input a node names isn't there, once a [[generate]] command
   that makes it has run. *)
fun lacks_extra_input plan node =
  let
    fun missing (decl as (_, base, name)) =
      let fun absent () = not (List.exists (FileUtil.path_exists o #root) (BP.input_places plan node decl))
      in
        not (HolbuildManifestUtil.glob_like name) andalso absent () andalso
        (HolbuildComponentProvider.ensure_extra_input (BP.analysis_state plan) (BP.source_of node) base name; absent ())
      end
  in List.exists missing (BP.extra_input_decls plan node) end

fun find plan =
  let
    val selected = BP.selected_nodes plan
    val under = group (List.concat (map (fn file as (path, _) =>
      map (fn dir => (dir, file)) (reached_from path)) (written_files plan)))
    fun named node decl =
      List.concat (map (fn {root, names} => List.filter (names o #1) (under root)) (BP.input_places plan node decl))
    fun per_node f =
      let val values = Vector.fromList (map f selected)
      in fn node => Vector.sub (values, BP.plan_node_id plan node) end
    val extra_inputs = per_node (fn node => List.concat (map (named node) (BP.extra_input_decls plan node)))
    val sources = per_node (written_sources plan)
    val read = string_set (List.concat (map (map #1 o extra_inputs) selected))
    val unwritten = Redblackset.filter (not o FileUtil.readable) read
    val lacking = List.filter (fn node =>
      List.exists (fn (path, _) => Redblackset.member (unwritten, path)) (extra_inputs node) orelse
      lacks_extra_input plan node) selected
    val lacking_keys = string_set (map BP.key lacking)
    val modules = by_module (List.concat (map (fn node => map (fn path => (path, node)) (sources node)) selected))
    fun mentioned node = map #2 (List.concat (map modules (mentions plan node)))
    fun generator node =
      let
        val own = sources node
        fun is_read (_, path) = Redblackset.member (read, path) orelse List.exists (fn other => other = path) own
      in
        case List.filter is_read (theory_outputs plan node) of
            [] => NONE
          | outputs =>
              let
                val cone = node :: BP.transitive_project_deps plan node
                fun add (other, table) =
                  if BP.key other = BP.key node then table else Binarymap.insert (table, BP.key other, other)
                val waits = List.foldl add (Binarymap.mkDict String.compare)
                  (List.concat (map (fn other => map #2 (extra_inputs other) @ mentioned other) cone))
                val is_ready = not (List.exists (fn other => Redblackset.member (lacking_keys, BP.key other)) cone)
              in SOME ({node = node, outputs = outputs, waits = map #2 (Binarymap.listItems waits)}, is_ready) end
      end
    val generators = List.mapPartial generator selected
  in
    {generators = map #1 generators, ready = map #1 (List.filter #2 generators), lacking = lacking}
  end

(* Where a file is: the real directory with the file's own name, since writing
   an output replaces a link there. *)
fun place_in_real_dir () =
  let
    val dirs = ref (Binarymap.mkDict String.compare)
    fun real dir =
      case Binarymap.peek (!dirs, dir) of
          SOME path => path
        | NONE => let val path = FS.fullPath dir in dirs := Binarymap.insert (!dirs, dir, path); path end
  in fn path => Path.concat (real (Path.dir path), Path.file path) end

(* The places a file that exists is read through, one link at a time. *)
fun trail place path =
  let val here = place path
  in
    here ::
    (if Index.is_link here then
       let val target = FS.readLink here
       in trail place (if Path.isAbsolute target then target else Path.concat (Path.dir here, target)) end
     else [])
  end

fun reader plan =
  let val selected = BP.selected_nodes plan
  in
    case List.concat (map (fn node => map (fn path => (path, node)) (BP.generated_sources plan node)) selected) of
        [] => NONE
      | written =>
          let
            val place = place_in_real_dir ()
            val modules = by_module written
            val places = group (map (fn file as (path, _) => (place path, file)) (List.filter (FileUtil.readable o #1) written))
            fun first _ [] = NONE
              | first needed (node :: rest) =
                  case needed node of
                      (file, generator) :: _ => SOME {reader = node, file = file, generator = generator}
                    | [] => first needed rest
            fun named node = List.concat (map modules (mentions plan node))
            fun is_one node =
              modules (BP.logical_name node) @ List.concat (map places (trail place (#source_path (BP.source_of node))))
          in case first named selected of NONE => first is_one selected | found => found end
  end

fun check {root, whole, plan} (generated : t) =
  case List.filter (FileUtil.readable o #1) (written_files whole) of
      [] => ()
    | present =>
        let
          val place = place_in_real_dir ()
          val listed = string_set (List.concat (map (map #2 o #outputs) (#generators generated)))
          val written = group (map (fn file as (path, _) => (place path, file)) present)
          val shown = Index.relative_path root
          fun check_name read (path, node) =
            if read = path andalso Redblackset.member (listed, path) then ()
            else raise BP.Error (shown read ^ " is read by planning, and " ^ BP.logical_name node ^ " writes it as " ^
                                 shown path ^ ": read it by the declared name")
          fun check_read read = List.app (List.app (check_name read) o written) (trail place read)
          fun input_files node = List.concat (map (map #2 o BP.snapshot_input_files plan node) (BP.extra_input_decls plan node))
          val sources = map (#source_path o BP.source_of) (BP.universe_nodes plan)
          val inputs = List.concat (map input_files (BP.selected_nodes plan))
        in Redblackset.app check_read (string_set (map canonical (sources @ inputs))) end

end

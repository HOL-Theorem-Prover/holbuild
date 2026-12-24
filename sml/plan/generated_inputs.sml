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
  (* Both raise HolbuildProject.Error if a selected node needs a file that a
     selected theory writes.  REFUSE_NAMED goes by the modules and extra inputs
     that the node names, there or not.  REFUSE_READ goes by the files that
     planning read, so the plan's keys must be computed.  ROOT is the project's,
     which the message leaves out. *)
  val refuse_named: {root: string, plan: HolbuildBuildPlan.t} -> unit
  val refuse_read: {root: string, plan: HolbuildBuildPlan.t} -> unit
  (* Raises HolbuildBuildPlan.Error if a plan of the whole selection or a part of
     it read a file that a selected theory writes under another name than one that
     is listed.  WHOLE is the plan that FIND was given, and ROOT the project's,
     which the message leaves out.  The plan's keys must be computed. *)
  val check: {root: string, whole: HolbuildBuildPlan.t, plan: HolbuildBuildPlan.t} -> t -> unit
end =
struct

structure BP = HolbuildBuildPlan
structure Index = HolbuildSourceIndex
structure Project = HolbuildProject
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

(* The written files that a node's extra inputs name. *)
fun named_inputs plan =
  let
    val under = group (List.concat (map (fn file as (path, _) =>
      map (fn dir => (dir, file)) (reached_from path)) (written_files plan)))
    fun named node decl =
      List.concat (map (fn {root, names} => List.filter (names o #1) (under root)) (BP.input_places plan node decl))
  in fn node => List.concat (map (named node) (BP.extra_input_decls plan node)) end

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
    fun per_node f =
      let val values = Vector.fromList (map f selected)
      in fn node => Vector.sub (values, BP.plan_node_id plan node) end
    val extra_inputs = per_node (named_inputs plan)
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

(* Which of FILES, all there, is read as PATH, through links too. *)
fun written_as files =
  let
    val place = place_in_real_dir ()
    val written = group (map (fn file as (path, _) => (place path, file)) files)
  in fn path => List.concat (map written (trail place path)) end

fun input_files plan node =
  List.concat (map (map #2 o BP.snapshot_input_files plan node) (BP.extra_input_decls plan node))

(* PATHS with the inputs of the [[generate]] commands that make them. *)
fun with_command_inputs plan =
  let
    fun made_in package =
      let
        val commands = Project.package_generators package
        val under_root = map (canonical o Project.abs_under (Project.package_root package))
        fun inputs command =
          under_root (Project.generator_inputs command) @
          List.concat (map (fn dep => List.concat (map inputs
            (List.filter (fn other => Project.generator_name other = dep) commands))) (Project.generator_deps command))
        fun made command =
          let val read = inputs command
          in map (fn output => (output, read)) (under_root (Project.generator_outputs command)) end
      in List.concat (map made commands) end
    val inputs = group (List.concat (map made_in (BP.analysis_packages (BP.analysis_state plan))))
    fun add (path, seen) =
      if Redblackset.member (seen, path) then seen
      else List.foldl add (Redblackset.add (seen, path)) (List.concat (inputs path))
  in fn paths => Redblackset.listItems (List.foldl add no_strings paths) end

fun refuse {root, plan} needs =
  let
    fun reason (file, generator) =
      if List.exists (fn source => source = file) (BP.generated_sources plan generator)
      then "machine plan cannot include theories that generate SML sources"
      else "machine plan cannot key theory-generated extra inputs"
    fun check_node node =
      case needs node of
          [] => ()
        | (written as (file, generator)) :: _ =>
            raise Project.Error (reason written ^ ": " ^ BP.logical_name node ^ " needs " ^
                                 Index.relative_path root file ^ ", which " ^ BP.logical_name generator ^ " writes")
  in List.app check_node (BP.selected_nodes plan) end

fun refuse_named (project as {plan, ...}) =
  if null (written_files plan) then ()
  else
    let
      val selected = BP.selected_nodes plan
      val sources = map (#source_path o BP.source_of) selected
      val (paths, names) = (string_set sources, string_set (map Path.file sources))
      (* Another source has the file's name, so naming the module means that one. *)
      fun is_other (path, _) = Redblackset.member (names, Path.file path) andalso not (Redblackset.member (paths, path))
      fun written node = map (fn path => (path, node)) (BP.generated_sources plan node)
      val modules = by_module (List.filter (not o is_other) (List.concat (map written selected)))
      val inputs = named_inputs plan
    in
      refuse project (fn node => List.concat (map modules (mentions plan node)) @ inputs node);
      (* One half of a module can be written, and the other one there. *)
      refuse project (modules o BP.logical_name)
    end

fun refuse_read (project as {plan, ...}) =
  case List.filter (FileUtil.readable o #1) (written_files plan) of
      [] => ()
    | present =>
        let
          val written = written_as present
          val all_read = with_command_inputs plan
        in refuse project (fn node =>
             List.concat (map written (all_read (#source_path (BP.source_of node) :: input_files plan node)))) end

fun check {root, whole, plan} (generated : t) =
  case List.filter (FileUtil.readable o #1) (written_files whole) of
      [] => ()
    | present =>
        let
          val listed = string_set (List.concat (map (map #2 o #outputs) (#generators generated)))
          val written = written_as present
          val shown = Index.relative_path root
          fun check_name read (path, node) =
            if read = path andalso Redblackset.member (listed, path) then ()
            else raise BP.Error (shown read ^ " is read by planning, and " ^ BP.logical_name node ^ " writes it as " ^
                                 shown path ^ ": read it by the declared name")
          fun check_read read = List.app (check_name read) (written read)
          val sources = map (#source_path o BP.source_of) (BP.universe_nodes plan)
          val inputs = List.concat (map (input_files plan) (BP.selected_nodes plan))
        in Redblackset.app check_read (string_set (map canonical (sources @ inputs))) end

end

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
  (* Raises HolbuildBuildPlan.Error if an extra input that LACKING nodes of the
     plan name is a generated file under another name than the declared one.  ROOT
     is the project's, which the message leaves out. *)
  val check_lacking: {root: string, plan: HolbuildBuildPlan.t} -> t -> unit
  (* The same for the files read by a plan of the whole selection or a part of
     it, WHOLE being the plan that FIND was given.  Covers the files that would
     have been read had they been written.  The plan's keys must be computed. *)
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

(* The extra inputs a node names that aren't there, once a [[generate]] command
   that makes one has run. *)
fun missing_extra_inputs plan node =
  let
    fun missing (decl as (_, base, name)) =
      let
        val paths = map #root (BP.input_places plan node decl)
        fun absent () = not (List.exists FileUtil.path_exists paths)
      in
        if HolbuildManifestUtil.glob_like name orelse not (absent ()) then []
        else (HolbuildComponentProvider.ensure_extra_input (BP.analysis_state plan) (BP.source_of node) base name;
              if absent () then paths else [])
      end
  in List.concat (map missing (BP.extra_input_decls plan node)) end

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
      not (null (missing_extra_inputs plan node))) selected
    val lacking_keys = string_set (map BP.key lacking)
    val modules = group (List.concat (map (fn node =>
      List.mapPartial (fn path => Option.map (fn (_, name) => (name, node)) (Index.source_module (Path.file path)))
        (sources node)) selected))
    fun mentioned node =
      List.concat (map
        (fn BP.SymbolicDependency {name, reason, ...} => if reason = BP.DeclaredExtraInput then [] else modules name)
        (BP.symbolic_dependencies plan node))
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
fun real_places () =
  let
    val dirs = ref (Binarymap.mkDict String.compare)
    fun real dir =
      case Binarymap.peek (!dirs, dir) of
          SOME path => path
        | NONE =>
            let val path = FS.fullPath dir handle OS.SysErr _ => if Path.dir dir = dir then dir else place dir
            in dirs := Binarymap.insert (!dirs, dir, path); path end
    and place path = Path.concat (real (Path.dir path), Path.file path)
  in {real = real, place = place} end

(* The places a path leads through, one link at a time. *)
fun trail place path =
  let
    fun follow 0 _ = []
      | follow left path =
          let val here = place path
          in
            here ::
            (if Index.is_link here then
               let val target = FS.readLink here
               in follow (left - 1) (if Path.isAbsolute target then target else Path.concat (Path.dir here, target)) end
             else [])
          end
  in follow 40 path end

(* A check that a path read is no generated file under another name. *)
fun name_check root whole (generated : t) {place, real = _} =
  let
    val listed = string_set (List.concat (map (map #2 o #outputs) (#generators generated)))
    val written = group (map (fn file as (path, _) => (place path, file)) (written_files whole))
    val shown = Index.relative_path root
    fun check_name read (path, node) =
      if read = path andalso Redblackset.member (listed, path) then ()
      else raise BP.Error (shown read ^ " is read by planning, and " ^ BP.logical_name node ^ " writes it as " ^ shown path ^
                           ": read it by the declared name")
  in
    {check_name = check_name,
     check_read = fn read => List.app (List.app (check_name read) o written) (trail place read)}
  end

fun check_lacking {root, plan} (generated : t) =
  let val {check_read, ...} = name_check root plan generated (real_places ())
  in List.app (List.app check_read o missing_extra_inputs plan) (#lacking generated) end

fun check {root, whole, plan} generated =
  let
    val places as {real, place} = real_places ()
    val files = written_files whole
    val {check_name, check_read} = name_check root whole generated places
    val unwritten = map (fn file as (path, _) => (place path, file)) (List.filter (not o FileUtil.readable o #1) files)
    fun by_directory files = group (List.concat (map (fn (at, file) =>
      map (fn dir => (dir, (at, file))) (reached_from at)) files))
    val under = by_directory unwritten
    (* What a directory under its real name can show under another one. *)
    val renamed_under = by_directory (List.filter (fn (at, (path, _)) => at <> path) unwritten)
    val output_roots = List.mapPartial HolbuildProject.package_extra_output_root
      (BP.analysis_packages (BP.analysis_state plan))
    fun is_inside dir path = path = dir orelse String.isPrefix (dir ^ "/") path
    fun check_unwritten places seen_at at files =
      List.app (fn (file_at, file) =>
        let val read = canonical (seen_at ^ String.extract (file_at, size at, NONE))
        in if List.exists (fn {names, ...} => names read) places then check_name read file else () end) files
    fun check_directory places dir =
      let
        val at = real dir
        val _ = check_unwritten places dir at ((if at = dir then renamed_under else under) at)
        fun check_link name =
          let val link = Path.concat (dir, name)
          in
            if Index.is_link link andalso not (FileUtil.path_exists link) then
              List.app (fn at => check_unwritten places link at (under at)) (trail place link)
            else ()
          end
      in List.app check_link (BP.list_dir dir) end
    fun check_input node (decl as (_, base, name), seen) =
      let val id = String.concatWith "\000" [BP.package node, base, name]
      in
        if Redblackset.member (seen, id) then seen
        else
          let
            val {files, dirs} = BP.planned_input_expansion plan node decl
            fun is_walked dir = FileUtil.is_dir dir andalso not (List.exists (fn root => is_inside root dir) output_roots)
          in
            List.app (check_read o canonical o #2) files;
            if null unwritten then ()
            else List.app (check_directory (BP.input_places plan node decl)) (List.filter is_walked (map (canonical o #1) dirs));
            Redblackset.add (seen, id)
          end
      end
  in
    if null files then ()
    else
      (List.app (check_read o canonical o #source_path o BP.source_of) (BP.universe_nodes plan);
       ignore (List.foldl (fn (node, seen) => List.foldl (check_input node) seen (BP.extra_input_decls plan node))
         no_strings (BP.selected_nodes plan)))
  end

end

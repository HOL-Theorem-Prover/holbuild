structure HolbuildCliLibraryWarnings : sig
  val run : HolbuildToolchain.t -> HolbuildProject.t -> HolbuildBuildPlan.t -> unit
end =
struct

structure Plan = HolbuildBuildPlan
structure Source = HolbuildSourceIndex
structure Toolchain = HolbuildToolchain
structure Project = HolbuildCliProjectContext

fun compile_script dirs paths stems =
  String.concatWith "\n"
    ["val () = loadPath := " ^ Toolchain.sml_list dirs ^ " @ !loadPath;",
     Toolchain.runtime_line (),
     "local",
     "  val libraries = Binaryset.addList (Binaryset.empty String.compare, " ^ Toolchain.sml_list paths ^ ")",
     "  fun use_with_warnings file =",
     "    let",
     "      open PolyML.Compiler",
     "      val original = (!reportUnreferencedIds, !reportDiscardNonUnit)",
     "      val path = OS.Path.mkAbsolute {path = holpathdb.subst_pathvars file, relativeTo = OS.FileSys.getDir ()}",
     "      val enabled = Binaryset.member (libraries, path)",
     "      fun set (unreferenced, discard) =",
     "        (reportUnreferencedIds := unreferenced; reportDiscardNonUnit := discard)",
     "    in",
     "      set (enabled, enabled);",
     "      (Meta.qquse file before set original)",
     "      handle e => (set original; PolyML.Exception.reraise e)",
     "    end",
     "in",
     "  fun load module = Meta.loadPlan use_with_warnings module",
     "end;",
     "val () = List.app load " ^ Toolchain.sml_list stems ^ ";",
     ""]

fun run tc project plan =
  let
    val hol = Project.hol_package_id tc project
    val hol_root = OS.Path.mkCanonical (#holdir tc) ^ "/"
    fun library node =
      let val source = Plan.source_of node
      in
        #kind source = Source.Sml andalso #package_id (#node source) <> hol andalso
        not (String.isPrefix hol_root (OS.Path.mkCanonical (#source_path source))) andalso
        not (Plan.is_generated_source plan node)
      end
    val libraries =
      map Plan.source_of
        (Plan.sort_by_load_order (Plan.load_order plan) (List.filter library (Plan.selected_nodes plan)))
    val index = map Plan.source_of (Plan.universe_nodes plan)
    fun compile stems =
      let
        val dirs = Source.existing_object_dirs index
        val paths = map (OS.Path.mkCanonical o #source_path) libraries
        val dir = HolbuildTempPath.temporary "library-warnings"
        val script = OS.Path.concat (dir, "warnings.sml")
        val log = OS.Path.concat (dir, "warnings.log")
        val argv = Toolchain.hol_subcommand_argv tc "run" @ ["--holstate", Toolchain.base_state tc, script]
        fun cleanup () = HolbuildBuildExecBase.remove_tree dir
        fun execute () =
          let
            val _ = HolbuildFileUtil.ensure_dir dir
            val _ = HolbuildFileUtil.write_text script (compile_script dirs paths stems)
            val status = Toolchain.run_hol_in_dir_to_file dir argv log
            val output = HolbuildFileUtil.read_text log
            val _ = if output = "" then () else HolbuildStatus.message_stderr output
          in
            if Toolchain.success status then ()
            else raise HolbuildCliOptions.Error "--library-warnings: could not compile the selected libraries"
          end
      in
        (execute () before cleanup ()) handle e => (cleanup (); raise e)
      end
  in
    if null libraries then ()
    else Project.with_load_stems index
           (map #logical_name libraries) compile
  end

end

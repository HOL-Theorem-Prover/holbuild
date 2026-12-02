structure HolbuildBuildExec =
struct

structure Path = OS.Path
structure FS = OS.FileSys

exception Error of string
exception ErrorWithDebugArtifacts of string * HolbuildStatus.debug_artifacts
exception RetryInvalidCheckpoint

(* Run before a theory child starts from a fresh preload, not from a
   checkpoint: a worker's light action installs its dependencies then
   (exec_action, build_light). *)
val before_fresh_preload = ref (fn () => ())
(* Run with the child's build log once it passed, before its outputs are
   checked or installed in the root: a worker's light action reruns if HOL
   found no file it asked for, and installs its dependencies otherwise,
   which empties the action's own output stem (exec_action, build_light). *)
val after_child_passed = ref (fn (_ : string) => ())
(* Whether a theory child writes, on a line of its own, each load that found
   no file, a quiet one too: a worker's light action reruns on what its log
   names (exec_action, build_light; missing_loads_line). *)
val report_missing_loads = ref false
(* The environment variable that has such a child write them. *)
val report_missing_loads_env = "HOLBUILD_REPORT_MISSING_LOADS"

(* How HOL says a load or use found no file (tools-poly/poly/poly-init2.ML),
   before the path it was given. *)
val missing_file_messages = ["Cannot find file ", "Use: non-existent file "]

fun normalize_path path = Path.mkCanonical path handle Path.InvalidArc => path

fun warn msg = HolbuildStatus.message_stderr ("holbuild: warning: " ^ msg ^ "\n")

fun detail_time_phase name f =
  if HolbuildToolchain.timing_detail_at 1 then HolbuildToolchain.time_phase name f
  else f ()

fun has_suffix suffix s =
  let
    val n = size s
    val m = size suffix
  in
    n >= m andalso String.substring(s, n - m, m) = suffix
  end

val ensure_dir = HolbuildFileUtil.ensure_dir
val ensure_parent = HolbuildFileUtil.ensure_parent

fun temp_near path =
  HolbuildTempPath.near path ".tmp"

val remove_file = HolbuildFileUtil.remove_file
val rename_replace = HolbuildFileUtil.rename_replace

val remove_tree = HolbuildRemoveTree.remove

fun remove_trees paths = List.app remove_tree paths

fun copy_binary src dst =
  let
    val input = BinIO.openIn src
      handle e => raise Error ("could not read " ^ src ^ ": " ^ General.exnMessage e)
    val _ = ensure_parent dst
    val tmp = temp_near dst
    val output = BinIO.openOut tmp
      handle e => (BinIO.closeIn input; raise Error ("could not write " ^ dst ^ ": " ^ General.exnMessage e))
    fun close_input () = BinIO.closeIn input handle _ => ()
    fun close_output () = BinIO.closeOut output handle _ => ()
    fun loop () =
      let val chunk = BinIO.inputN(input, 65536)
      in
        if Word8Vector.length chunk = 0 then ()
        else (BinIO.output(output, chunk); loop ())
      end
  in
    (loop ();
     BinIO.closeIn input;
     BinIO.closeOut output;
     rename_replace {old = tmp, new = dst})
    handle e => (close_input (); close_output (); remove_file tmp; raise e)
  end

(* Shared cache blobs still cross the filesystem backend's copying boundary. *)
fun link_or_copy_file src dst =
  (ensure_parent dst;
   remove_file dst;
   if HolbuildActionSandbox.active () then copy_binary src dst
   else Posix.FileSys.link {old = src, new = dst}
   handle OS.SysErr _ => copy_binary src dst)

fun read_text path =
  let
    val input = TextIO.openIn path
    (* inputAll can exhaust Poly/ML 5.9.2's small initial heap on a
       multi-megabyte artifact; use the plan-record reader's chunk size. *)
    fun loop pieces =
      case TextIO.inputN (input, 65536) of
          "" => String.concat (rev pieces)
        | piece => loop (piece :: pieces)
  in loop [] before TextIO.closeIn input
     handle e => (TextIO.closeIn input; raise e)
  end

(* The start of the file at PATH: the shortest run of reads for which
   ENOUGH holds of the text, or the whole file.  Each read doubles the
   text, so a file read whole is copied a bounded number of times. *)
fun read_prefix enough path =
  let
    val input = TextIO.openIn path
    fun loop text =
      case TextIO.inputN (input, Int.max (65536, size text)) of
          "" => text
        | chunk =>
            let val text = text ^ chunk
            in if enough text then text else loop text end
  in loop "" before TextIO.closeIn input
     handle e => (TextIO.closeIn input; raise e)
  end

fun write_text path text =
  let
    val _ = ensure_parent path
    val tmp = temp_near path
    val output = TextIO.openOut tmp
      handle e => raise Error ("could not write " ^ path ^ ": " ^ General.exnMessage e)
    fun close_output () = TextIO.closeOut output handle _ => ()
  in
    (HolbuildBoundedOutput.text (output, text);
     TextIO.closeOut output;
     rename_replace {old = tmp, new = path})
    handle e => (close_output (); remove_file tmp; raise e)
  end

fun replace_all needle replacement text =
  let
    val needle_len = size needle
    fun loop rest pieces =
      let val (prefix, suffix) = Substring.position needle rest
      in
        if Substring.isEmpty suffix then
          if null pieces then text else Substring.concat (rev (rest :: pieces))
        else
          loop (Substring.triml needle_len suffix)
               (Substring.full replacement :: prefix :: pieces)
      end
  in
    if needle = "" then text else loop (Substring.full text) []
  end

fun rewrite_all replacements text =
  List.foldl (fn ((old_text, new_text), current) => replace_all old_text new_text current)
             text replacements

fun copy_rewriting_path {src, dst, replacements} =
  write_text dst (rewrite_all replacements (read_text src))

fun source_file node = #source_path (HolbuildBuildPlan.source_of node)
fun source_artifacts node = #artifacts (HolbuildBuildPlan.source_of node)
fun source_policy node = #policy (HolbuildBuildPlan.source_of node)
fun source_deps plan node = HolbuildBuildPlan.dependencies plan node
fun source_extra_output_declarations plan node = #extra_outputs (source_deps plan node)
fun source_extra_output_paths plan node =
  map (HolbuildBuildPlan.extra_output_path node) (source_extra_output_declarations plan node)
fun staged_extra_output_path stage declaration = normalize_path (Path.concat(stage, declaration))
fun logical_name node = HolbuildBuildPlan.logical_name node
fun package node = HolbuildBuildPlan.package node
fun cache_enabled node = HolbuildProject.action_cache_enabled (source_policy node)
fun always_reexecute node = HolbuildProject.action_always_reexecute (source_policy node)
fun impure node = HolbuildProject.action_impure (source_policy node)

fun one_with_suffix suffix paths =
  case List.filter (has_suffix suffix) paths of
      [path] => path
    | [] => raise Error ("missing expected " ^ suffix ^ " output")
    | _ => raise Error ("multiple " ^ suffix ^ " outputs")

fun script_base node =
  let val name = Path.file (source_file node)
  in HolbuildSourceIndex.drop_suffix ".sml" name end

fun manifest_text lines = String.concatWith "\n" lines ^ "\n"

fun write_manifest path lines = write_text path (manifest_text lines)

fun hfs_remapped_path path = Path.concat(Path.concat(Path.dir path, ".hol/objs"), Path.file path)

fun write_object_manifest path lines =
  (write_manifest path lines;
   write_manifest (hfs_remapped_path path) lines)

(* The .hol/objs copy of PATH, a file a hydrate installs in the action root.
   A theory action's child writes only its write dirs, so the copy can be a
   link; a run action's child may write the whole root, so it gets a copy. *)
fun place_root_object path =
  let val dst = hfs_remapped_path path
  in
    if Option.isSome (!HolbuildActionSandbox.action_write_dirs) then
      (ensure_parent dst;
       remove_file dst;
       Posix.FileSys.link {old = path, new = dst}
       handle OS.SysErr _ => copy_binary path dst)
    else link_or_copy_file path dst
  end

fun write_root_object_manifest path lines =
  (write_manifest path lines;
   place_root_object path)

val runtime_line = HolbuildToolchain.runtime_line

fun load_theory_line name = "HolbuildRuntime.load " ^ HolbuildToolchain.sml_string name ^ ";"

fun drop_suffix suffix path =
  if has_suffix suffix path then String.substring(path, 0, size path - size suffix)
  else raise Error ("expected suffix " ^ suffix ^ " in " ^ path)

fun object_stem_with_suffix suffix dep =
  drop_suffix suffix (one_with_suffix suffix (#objects (source_artifacts dep)))

fun loadable_project_dep dep =
  case #kind (HolbuildBuildPlan.source_of dep) of
      HolbuildSourceIndex.Sig => false
    | _ => true

fun load_stem dep =
  case #kind (HolbuildBuildPlan.source_of dep) of
      HolbuildSourceIndex.TheoryScript =>
        drop_suffix ".uo" (one_with_suffix (HolbuildBuildPlan.logical_name dep ^ ".uo")
                                          (#objects (source_artifacts dep)))
    | HolbuildSourceIndex.Sml => object_stem_with_suffix ".uo" dep
    | HolbuildSourceIndex.Sig => object_stem_with_suffix ".ui" dep

(* Preserve first appearance while testing membership by a string key. *)
fun unique_by key values =
  let
    fun add (value, (seen, acc)) =
      let val k = key value
      in
        if Binaryset.member (seen, k) then (seen, acc)
        else (Binaryset.add (seen, k), value :: acc)
      end
  in
    rev (#2 (List.foldl add (Binaryset.empty String.compare, []) values))
  end

fun unique_strings values = unique_by (fn value => value) values

fun load_project_line dep = "HolbuildRuntime.load " ^ HolbuildToolchain.sml_string dep ^ ";"

(* What a theory's preload loads, in order. *)
datatype theory_load =
    LoadTheory of string   (* a HOL theory, by name *)
  | LoadLibrary of string  (* a HOL library, by name *)
  | LoadObject of string   (* a project theory or library: its object stem in the action root *)

(* A theory action: everything building one theory needs, without the build
   plan.  Paths in the action root, the directory that holds `.holbuild/`,
   are relative to it and made absolute only when the action runs: the
   preload's objects and `outputs`.  `inputs` are staged under
   the stage root, which mirrors the package layout; each `path` is relative
   to it, and `from` says where the file's bytes are read.  `script_dir` is
   the script's directory in the stage ("" when the script lies outside its
   package root), `extra_outputs` are declared relative to it, and
   `source_file` is where the script is read from and what diagnostics name.
   `inputs_key` hashes the extra inputs, for the checkpoint keys. *)
type theory_action =
  {input_key : string,
   deps_key : string,
   inputs_key : string option,
   package : string,
   logical : string,
   relative_path : string,
   source_file : string,
   source_name : string,
   script_dir : string,
   inputs : {path : string, from : string} list,
   loads : theory_load list,
   outputs : {sig_path : string, sml_path : string, data_path : string},
   extra_outputs : string list}

fun in_root root path = if Path.isAbsolute path then path else Path.concat(root, path)

fun root_relative root path =
  let
    val prefix = if has_suffix "/" root then root else root ^ "/"
    val rel = if String.isPrefix prefix path then String.extract(path, size prefix, NONE) else ""
  in
    if rel <> "" andalso in_root root rel = path then rel
    else raise Error ("internal error: " ^ path ^ " is not under the action root " ^ root)
  end

fun theory_load_line _ (LoadTheory name) = load_theory_line name
  | theory_load_line _ (LoadLibrary name) = load_project_line name
  | theory_load_line root (LoadObject stem) = load_project_line (in_root root stem)

fun checkpoint_ok_path path = HolbuildCheckpointStore.ok_path path

fun remove_checkpoint path = HolbuildCheckpointStore.remove_checkpoint path

fun checkpoint_ok_text kind fields = HolbuildCheckpointStore.ok_text kind fields

fun checkpoint_save_runtime_helper_path () =
  Path.concat(HolbuildRuntimePaths.runtime_root (), "sml/checkpoint_save_runtime.sml")

fun checkpoint_save_runtime_line () =
  "HolbuildRuntime.use " ^ HolbuildToolchain.sml_string (checkpoint_save_runtime_helper_path ()) ^ ";"

(* PolyML.SaveState.showModuleDependencies, where holbuild's own Poly/ML
   has it, looked up by name so that holbuild builds on any Poly/ML.  A
   Poly/ML without it can't read a state saved with modules, not even its
   parent, so then the toolchain's, which may have it, saves none
   (save_deps_heap_expr). *)
val show_module_dependencies : (string -> (string * string) list) option =
  let
    fun contents s = PolyML.NameSpace.Structures.contents s
    val save_state =
      Option.mapPartial (fn polyml => #lookupStruct (contents polyml) "SaveState")
                        (#lookupStruct PolyML.globalNameSpace "PolyML")
  in
    Option.map RunCall.unsafeCast
      (Option.mapPartial (PolyML.CodeTree.evalue o PolyML.NameSpace.Values.code)
         (Option.mapPartial (fn s => #lookupVal (contents s) "showModuleDependencies") save_state))
  end

(* Whether holbuild reads deps heaps saved with modules. *)
val module_heaps_read = Option.isSome show_module_dependencies

(* PolyML child heaps remember their parent-chain filenames. The shared runtime
   helper saves checkpoints directly to the final .save path and publishes .ok
   metadata last via an atomic .ok.tmp rename. *)
fun save_deps_heap_expr {label, output, ok_text} =
  String.concat
    ["HolbuildCheckpointSaveRuntime.save_deps_checkpoint {label = ",
     HolbuildToolchain.sml_string label,
     ", path = ", HolbuildToolchain.sml_string output,
     ", ok_text = ", HolbuildToolchain.sml_string ok_text,
     ", depth = HolbuildRuntime.save_hierarchy_depth ()",
     ", modules = ", Bool.toString module_heaps_read, "}"]

fun direct_external_loads plan node =
  unique_strings
    (HolbuildBuildPlan.direct_external_theories plan node @
     HolbuildBuildPlan.direct_external_libs plan node)

(* An action `deps` entry orders builds but must not itself be loaded into the
   HOL session: loading it causes HOL to export the dependency as a theory
   parent.  Only source-discovered loads/mentions and explicit action `loads`
   belong in the preload heap. *)
fun project_preload_deps plan node =
  let
    val source = HolbuildBuildPlan.source_of node
    val deps = source_deps plan node
    val load_names =
      unique_strings
        (#loads deps @ #holdep_mentions deps @
         HolbuildProject.action_loads (#policy source))
    fun signature_companion dep =
      #kind source = HolbuildSourceIndex.Sml andalso
      #kind (HolbuildBuildPlan.source_of dep) = HolbuildSourceIndex.Sig andalso
      HolbuildBuildPlan.package dep = HolbuildBuildPlan.package node andalso
      HolbuildBuildPlan.logical_name dep = HolbuildBuildPlan.logical_name node
    fun needed dep = List.exists (fn name => name = HolbuildBuildPlan.logical_name dep) load_names orelse
                     signature_companion dep
  in
    List.filter needed (HolbuildBuildPlan.direct_project_deps plan node)
  end

(* A node's HOL loads and those of DEPS, in Holmake's load order, each
   project object named by OBJECT. *)
fun ordered_loads plan node object deps =
  map #2
    (HolbuildBuildPlan.sort_by_load_order #1
       (map (fn name => (HolbuildBuildPlan.external_load_order name, LoadTheory name))
            (HolbuildBuildPlan.direct_external_theories plan node) @
        map (fn name => (HolbuildBuildPlan.external_load_order name, LoadLibrary name))
            (HolbuildBuildPlan.direct_external_libs plan node) @
        map (fn dep => (HolbuildBuildPlan.load_order plan dep, LoadObject (object dep)))
            (List.filter loadable_project_dep deps)))

fun preload_loads root plan node =
  ordered_loads plan node (fn dep => root_relative root (load_stem dep)) (project_preload_deps plan node)

fun load_name (LoadTheory name) = name
  | load_name (LoadLibrary name) = name
  | load_name (LoadObject stem) = stem

(* What an object manifest loads before the node's own source. *)
fun manifest_loads plan node =
  map load_name (ordered_loads plan node load_stem (HolbuildBuildPlan.direct_project_deps plan node))

(* Where a preload asks the parent to take the deps heap it saved, and waits
   until the parent removes the request (with_deps_heap_capture). *)
fun deps_heap_capture_request deps_loaded = deps_loaded ^ ".capture"

(* Where that preload lists, before it asks, the modules HOL refused that
   the deps heap may require (module_loader_line). *)
fun deps_heap_refused_modules deps_loaded = deps_loaded ^ ".refused"

(* Compiles [code] when HOL's module helper, once loaded, has the [values].
   It restates some of the helper's functions; a helper they don't match
   fails to compile them and keeps its own. *)
fun if_theory_modules_has values code =
  "val _ = case #lookupStruct PolyML.globalNameSpace \"TheoryModules\" of " ^
  "NONE => () | SOME modules => " ^
  "if List.all (Option.isSome o #lookupVal (PolyML.NameSpace.Structures.contents modules)) " ^
  HolbuildToolchain.sml_list values ^ " then " ^
  "(CompilerSpecific.quietbind " ^ HolbuildToolchain.sml_string code ^ " handle _ => ()) else ();"

(* A preload's line after its loads (and after the deps heap's save, so
   that the heap holds what it did without it): how many theories its
   process loaded from their modules (hits), from their .dat files
   (misses) and how many modules it wrote, as HOL's theory module cache
   counts them, printed as holmodhitn, holmodmissn and holmodwriten phases
   (hol_log_phases).  Without HOL's module cache it prints nothing. *)
val module_statistics_line =
  if_theory_modules_has ["statistics"]
    ("val _ = let val {hits, misses, writes} = TheoryModules.statistics () in " ^
     "TextIO.output (TextIO.stdErr, \"holbuild hol-phases holmodhitn=\" ^ Int.toString hits ^ " ^
     "\" holmodmissn=\" ^ Int.toString misses ^ \" holmodwriten=\" ^ Int.toString writes ^ \"\\n\") end;")

(* The deps heap keeps only the toolchain's load path, not the project's
   directories HOL put there: other trees of the project resume from it.
   The save's time is printed as a holsave phase (hol_log_phases); the
   timing binds nothing, so the heap holds what it did without it.  With
   CAPTURE, the child then waits for the parent to hash the heap before it
   runs any script code.  The wait comes after the save, so it isn't in the
   heap and needs no key of its own. *)
fun write_preload capture load_lines deps_loaded deps_ok path =
  let
    val save = save_deps_heap_expr {label = "deps_loaded", output = deps_loaded, ok_text = deps_ok}
    val request = HolbuildToolchain.sml_string (deps_heap_capture_request deps_loaded)
    val refused = HolbuildToolchain.sml_string (deps_heap_refused_modules deps_loaded)
    (* A list left by an earlier run goes, even where the loader's lines
       didn't compile. *)
    val list_refused =
      "val _ = OS.FileSys.remove " ^ refused ^ " handle OS.SysErr _ => ();\n" ^
      "val _ = if Option.isSome (#lookupVal PolyML.globalNameSpace \"holbuild_unreleased_modules\") then " ^
      "CompilerSpecific.quietbind " ^
      HolbuildToolchain.sml_string
        ("val _ = case !holbuild_unreleased_modules of [] => () | ids => " ^
         "let val out = TextIO.openOut " ^ refused ^ " in " ^
         "List.app (fn id => TextIO.output (out, id ^ \"\\n\")) ids; TextIO.closeOut out end;") ^
      " else ();"
    val wait =
      "val _ = (TextIO.closeOut (TextIO.openOut " ^ request ^ "); " ^
      "while OS.FileSys.access (" ^ request ^ ", []) do OS.Process.sleep (Time.fromMilliseconds 5));"
    val lines = runtime_line () ::
                (load_lines @
                 [checkpoint_save_runtime_line (),
                  "val _ = let val start = Time.now () in " ^
                  "HolbuildCheckpointSaveRuntime.with_toolchain_load_path (fn () => " ^ save ^ "); " ^
                  "TextIO.output (TextIO.stdErr, \"holbuild hol-phases holsave=\" ^ " ^
                  "LargeInt.toString (LargeInt.max (0, Time.toMilliseconds (Time.- (Time.now (), start)))) ^ \"\\n\") end;",
                  module_statistics_line] @
                 (if capture then [list_refused, wait] else []))
  in
    write_text path (String.concatWith "\n" lines ^ "\n")
  end

fun write_plain_preload load_lines path =
  write_text path (String.concatWith "\n" (runtime_line () :: load_lines @ [module_statistics_line]) ^ "\n")

(* Where a promoting preload saves its transient heap: in the stage, which
   the parent clears of it once the child has ended (run_theory_action). *)
fun promote_scratch_path preload = preload ^ ".promote.save"

(* The local heap in use from which a preload is promoted: 1 GiB, or
   HOLBUILD_PROMOTE_PRELOAD_BYTES for tests. *)
fun promote_preload_threshold () =
  case Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_PROMOTE_PRELOAD_BYTES") of
      SOME bytes => bytes
    | NONE => 1073741824

(* A theory without checkpoints keeps its preloaded ancestors in Poly/ML's
   local heap, which --maxheap limits, and which a large preload can leave
   too little of for the script: a build's deps heap save moves them out of
   it (save_deps_checkpoint), as any saveChild promotes what it saves to
   permanent space.  So once the loads hold the threshold or more, this
   preload saves a transient child heap the same way, with or without
   modules, and removes it at once: the promoted data stays in memory,
   nothing reads the file.  Poly/ML promotes once it has opened the file,
   before writing it, so a failed write leaves the data promoted if the
   file exists, and a failed open leaves the preload as it was.  The
   child's log says what was in use, whether it was promoted, and which
   step (write, fileSize, remove) failed.  A later saveChild here would
   name the removed file as its parent, so only a theory that saves no
   checkpoint promotes. *)
fun write_promoting_preload load_lines path =
  let
    val scratch = HolbuildToolchain.sml_string (promote_scratch_path path)
    val promote =
      String.concat
        ["val _ = let\n",
         "  val {sizeHeap, sizeHeapFreeLastGC, ...} = PolyML.Statistics.getLocalStats ()\n",
         "  val in_use = sizeHeap - sizeHeapFreeLastGC\n",
         "  val threshold : LargeInt.int = ", Int.toString (promote_preload_threshold ()), "\n",
         "  fun report text = TextIO.output (TextIO.stdErr, \"holbuild preload in_use=\" ^ LargeInt.toString in_use ^ \" threshold=\" ^ LargeInt.toString threshold ^ \" \" ^ text ^ \"\\n\")\n",
         "  fun seconds (a, b) = Real.fmt (StringCvt.FIX (SOME 3)) (Time.toReal (Time.- (b, a)))\n",
         "  val step = ref \"write\"\n",
         "  fun promote () =\n",
         "    let\n",
         "      val share = HolbuildRuntime.deps_save_shares true\n",
         "      val save = case HolbuildRuntime.save_child_with_modules of\n",
         "                     SOME save => if share then PolyML.SaveState.saveChild else save\n",
         "                   | NONE => PolyML.SaveState.saveChild\n",
         "      val t0 = Time.now ()\n",
         "      val _ = if share then PolyML.shareCommonData PolyML.rootFunction else ()\n",
         "      val t1 = Time.now ()\n",
         "      val _ = OS.FileSys.remove ", scratch, " handle OS.SysErr _ => ()\n",
         "      val _ = save (", scratch, ", HolbuildRuntime.save_hierarchy_depth ())\n",
         "      val _ = step := \"fileSize\"\n",
         "      val size = OS.FileSys.fileSize ", scratch, "\n",
         "      val _ = step := \"remove\"\n",
         "      val _ = OS.FileSys.remove ", scratch, "\n",
         "    in\n",
         "      report (\"promoted share=\" ^ Bool.toString share ^ \" share_s=\" ^ seconds (t0, t1) ^\n",
         "              \" save_s=\" ^ seconds (t1, Time.now ()) ^ \" size=\" ^ Position.toString size)\n",
         "    end\n",
         "    handle OS.SysErr (msg, SOME err) =>\n",
         "      if List.exists (fn e => e = err)\n",
         "           ([Posix.Error.nospc, Posix.Error.fbig, Posix.Error.acces, Posix.Error.perm, Posix.Error.rofs, Posix.Error.io] @\n",
         "            List.mapPartial Posix.Error.syserror [\"EDQUOT\"])\n",
         "      then let\n",
         "             val promoted = !step <> \"write\" orelse (OS.FileSys.access (", scratch, ", []) handle OS.SysErr _ => false)\n",
         "           in\n",
         "             OS.FileSys.remove ", scratch, " handle OS.SysErr _ => ();\n",
         "             report ((if promoted then \"promoted, then \" else \"not promoted: \") ^ !step ^ \" failed: \" ^ msg)\n",
         "           end\n",
         "      else raise OS.SysErr (msg, SOME err)\n",
         "in\n",
         "  if in_use < threshold then report \"not promoted\" else promote ()\n",
         "end;"]
  in
    write_text path (String.concatWith "\n" (runtime_line () :: load_lines @ [module_statistics_line, promote]) ^ "\n")
  end

(* HOL's theory exporter enables generated HTML documentation by default.  A
   holbuild child runs in a disposable stage and these files are not build
   artifacts, so generating them only adds pretty-printing and I/O to the
   critical export path.  Keep this policy in its own first-loaded file: unlike
   the regular preload, it must also run when a child resumes from any saved
   checkpoint.  The trace was renamed in HOL, so tolerate either spelling. *)
val child_policy_traces = ["TheoryPP.include_docs", "TheoryPP.include_html_docs"]

fun module_stores () =
  HolbuildCache.theory_modules_dir
    (Path.mkAbsolute {path = HolbuildCacheConfig.cache_root (), relativeTo = FS.getDir ()})

(* Each HOL toolchain keeps its modules in its own directory, named by its
   HOL directory.  A worker may trust any HOL repository, and a toolchain's
   module writer runs that toolchain's code, so it must not be able to put
   a module where another toolchain loads from.  On a worker the HOL
   directory is named by the toolchain's repository, commit and kernel. *)
fun module_store_id holdir =
  HolbuildHash.string_sha256 (Path.mkAbsolute {path = holdir, relativeTo = FS.getDir ()})

(* The toolchain's exact key (HolbuildToolchain.toolchain_key), hashed once
   per process for each HOL directory and kernel, as a build keys its
   actions by the toolchain's files as they were when it started. *)
val module_store_keys : (string * string) list ref = ref []

fun module_store_key tc =
  let val toolchain = #holdir tc ^ "\n" ^ HolbuildToolchain.kernel_variant_name (#kernel_variant tc)
  in
    case List.find (fn (t, _) => t = toolchain) (!module_store_keys) of
        SOME (_, key) => key
      | NONE =>
          let val key = HolbuildToolchain.toolchain_key tc
          in module_store_keys := (toolchain, key) :: !module_store_keys; key end
  end

(* The v3, v4 and v5 stores use the HOL directory and the exact toolchain
   key: rebuilding HOL in the same directory can change its base state id.
   Each new prefix isolates the store from older workers that can still
   replace modules in the previous ones.  Remote lookups keep using
   module_remote_key. *)
fun exact_module_store prefix tc =
  Path.concat (module_stores (),
               prefix ^ HolbuildHash.string_sha256
                          (Path.mkAbsolute {path = #holdir tc, relativeTo = FS.getDir ()} ^ "\n" ^
                           module_store_key tc))

fun module_store tc = exact_module_store "v5-" tc

(* Older exact stores' prefixes, newest first. *)
val legacy_exact_module_store_prefixes = ["v4-", "v3-"]
fun module_store_v2 holdir = Path.concat (module_stores (), "v2-" ^ module_store_id holdir)

(* Held by the worker process whose writer is filling a store
   (write_missing_modules); the cache cap's sweep leaves that store alone. *)
val module_store_writer_lock = "writer.lock"

(* Older HOL installations lack some of what a child uses.  Compile [code]
   only after checking that [name] has the optional [values]. *)
fun if_structure_has name values code =
  "val _ = case #lookupStruct PolyML.globalNameSpace " ^ HolbuildToolchain.sml_string name ^ " of " ^
  "NONE => () | SOME found => " ^
  "if List.all (Option.isSome o #lookupVal (PolyML.NameSpace.Structures.contents found)) " ^
  "[" ^ String.concatWith ", " (map HolbuildToolchain.sml_string values) ^ "] then " ^
  "CompilerSpecific.quietbind " ^ HolbuildToolchain.sml_string code ^ " else ();"

(* The ids, in hex, of the modules HOL refused that the loader below
   couldn't release (unreleased_modules_line), which a deps heap saved
   with modules would require. *)
val unreleased_modules_line = "val holbuild_unreleased_modules = ref ([] : string list);"

(* HOL's theory loader, except for a module HOL refuses (one whose
   theory's .dat file, hence its file name, is unchanged, but whose
   parents' kernel entries differ here).  HOL keeps such a module loaded,
   so a deps heap saved with modules would require it, though nothing
   uses it; and it writes the theory's module again, under the same name,
   with another id, over the file other heaps require.  Here the module is
   released before HOL loads the theory (its data stays, copied into the
   process's heap), and HOL is told it found no module, so it loads the
   theory from its .dat and leaves the file alone.  A module Poly/ML can't
   release is recorded in holbuild_unreleased_modules.  RELEASE is the
   function releasing it. *)
fun module_loader_line release =
  if_theory_modules_has ["found", "usable", "report_refused"]
    ("val _ = let " ^
     "val loader = !Meta.moduleSourceLoader " ^
     "fun hex id = String.concat (map (fn b => StringCvt.padLeft #\"0\" 2 (Word8.toString b)) " ^
     "(Word8Vector.foldr op:: [] id)) " ^
     "fun release base = case List.find (fn (b, _) => b = base) (!TheoryModules.found) of " ^
     "SOME (_, f as {module = SOME m, ...}) => " ^
     "if TheoryModules.usable m then () " ^
     "else ((" ^ release ^ " (#id m) " ^
     "handle e as Interrupt => PolyML.Exception.reraise e " ^
     "| _ => holbuild_unreleased_modules := hex (#id m) :: !holbuild_unreleased_modules); " ^
     "TheoryModules.report_refused (#1 (#header f)); " ^
     "TheoryModules.found := map (fn (b, g) => if b = base then " ^
     "(b, {module = NONE, refused = false, header = #header f, dat_digest = #dat_digest f}) " ^
     "else (b, g)) (!TheoryModules.found)) " ^
     "| _ => () " ^
     "in Meta.moduleSourceLoader := (fn use => fn file => " ^
     "((if OS.Path.ext file <> SOME \"sig\" andalso String.isSuffix \"Theory.sml\" file " ^
     "then release (OS.Path.base file) else ()); loader use file)) end;")

(* The child policy's theory-module lines.  A remote action only reads the
   host's modules: the worker writes them (fill_module_store).  quietbind
   runs only the first declaration of its code, so each policy is one
   declaration; the loader's runs once the configuration has loaded HOL's
   module helper. *)
fun module_policy {remote, store, base_state} =
  let
    val configure =
      "Meta.configureTheoryModuleCache {directory = " ^
      HolbuildToolchain.sml_string store ^ ", base_state = " ^
      HolbuildToolchain.sml_string base_state ^ "}"
  in
    (if remote then
       if_structure_has "Meta" ["configureTheoryModuleCache", "theoryModuleWriteLimit"]
         ("val _ = (Meta.theoryModuleWriteLimit := 0; " ^ configure ^ ");")
     else if_structure_has "Meta" ["configureTheoryModuleCache"] ("val _ = " ^ configure ^ ";")) ^ "\n" ^
    unreleased_modules_line ^ "\n" ^
    module_loader_line
      (* Tests make it fail (HOLBUILD_TEST_RELEASE_MODULE_FAILS). *)
      (if OS.Process.getEnv "HOLBUILD_TEST_RELEASE_MODULE_FAILS" = SOME "1"
       then "(fn _ => raise Fail \"releaseModule\")"
       else "PolyML.SaveState.releaseModule")
  end

(* Runs [call] on HOL's trace structure, ignoring an unknown trace.  The
   traces moved from Feedback to HOLFlags; naming the structure at run time
   keeps either HOL from compiling a name it lacks. *)
fun trace_line call =
  "val _ = CompilerSpecific.quietbind (\"val _ = (\" ^ " ^
  "(if Option.isSome (#lookupStruct PolyML.globalNameSpace \"HOLFlags\") then \"HOLFlags\" else \"Feedback\") ^ " ^
  HolbuildToolchain.sml_string ("." ^ call ^ " handle _ => ());") ^ ");"

(* Whether theory children time their source loads (holbuild_runtime.sml's
   source-load timing): set by HOLBUILD_TIMING_SOURCE_LOADS=1 on the client,
   whose exported specs carry it as option source-load-timing, and by that
   option in exec-action. *)
val source_load_timing_option = ref false
fun timing_source_loads () =
  !source_load_timing_option orelse OS.Process.getEnv "HOLBUILD_TIMING_SOURCE_LOADS" = SOME "1"

(* A timed child whose heap already holds the runtime (a resume) starts its
   source-load report here: it may compile no runtime and load nothing.  A
   fresh child has no runtime yet, and starts it when it compiles one. *)
val start_source_load_report_line =
  "val _ = if Option.isSome (#lookupStruct PolyML.globalNameSpace \"HolbuildRuntime\") " ^
  "then CompilerSpecific.quietbind \"val _ = HolbuildRuntime.timing_source_loads ();\" else ();\n"

(* Wraps load and qload, top-level and Meta's, so that one finding no file
   writes HOL's message on a line of its own, when the child's environment
   asks for it (report_missing_loads): HOL writes none for a quiet load, and
   a message after output left unterminated starts no line.  A heap the
   wrapped names were saved in keeps them, so they are wrapped once, and a
   child whose environment doesn't ask writes nothing more than HOL. *)
val missing_loads_line =
  let
    val messages = HolbuildToolchain.sml_list missing_file_messages
    val env = HolbuildToolchain.sml_string report_missing_loads_env
    val code =
      ["structure HolbuildMissingLoads = struct " ^
       "val load = Meta.load val qload = Meta.qload " ^
       "fun reporting f name = f name handle e as Fail msg => " ^
       "((if OS.Process.getEnv " ^ env ^ " = SOME \"1\" andalso " ^
       "List.exists (fn m => String.isPrefix m msg) " ^ messages ^ " " ^
       "then (TextIO.flushOut TextIO.stdOut; TextIO.output (TextIO.stdErr, \"\\n\" ^ msg ^ \"\\n\"); " ^
       "TextIO.flushOut TextIO.stdErr) else ()); PolyML.Exception.reraise e) end",
       "structure Meta = struct open Meta " ^
       "val load = HolbuildMissingLoads.reporting HolbuildMissingLoads.load " ^
       "val qload = HolbuildMissingLoads.reporting HolbuildMissingLoads.qload end",
       "val load = Meta.load",
       "val qload = Meta.qload"]
  in
    "val _ = if Option.isSome (#lookupStruct PolyML.globalNameSpace \"HolbuildMissingLoads\") then () else (" ^
    String.concatWith "; " (map (fn c => "CompilerSpecific.quietbind " ^ HolbuildToolchain.sml_string c) code) ^
    ");\n"
  end

(* HOL with artifact layouts (HOL#2131) writes a directory's products where
   its layout maps that directory.  The layout a child would otherwise take
   from HOLOBJROOT, HOLSRCROOT or a project file could map the stage
   anywhere, so the child maps it to STAGE/.hol, where HOL without layouts
   writes them too: STAGE/.hol/objs holds the exported theory and
   dependencies outside the stage keep their .hol/objs.  A tracing kernel's
   child keeps HOL's legacy layout instead: under a layout, the path a proof
   trace records for a proof exported to its own file is absolute, so the
   theory's trace would differ with the action root.  The child configures
   it after HOL, which configures it at startup and again after loading a
   saved state. *)
fun artifact_layout_line tc stage =
  if_structure_has "HFS_NameMunge" ["configure"]
    ("val _ = HFS_NameMunge.configure " ^
     (if HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc) then "NONE"
      else "(SOME {srcroot = " ^ HolbuildToolchain.sml_string stage ^
           ", objroot = " ^ HolbuildToolchain.sml_string (Path.concat(stage, ".hol")) ^ "})") ^ ";")

(* The policy file PATH of a child run in the stage holding it.  A
   speculative child (pipelined builds) configures no theory module cache,
   so nothing it compiles is published there; a remote one only reads
   it (module_policy). *)
fun write_child_policy_with {module_cache = use_module_cache} tc path =
  let
    val store = module_store tc
    val module_cache =
      module_policy {remote = HolbuildActionSandbox.active (), store = store,
                     base_state = HolbuildToolchain.base_state tc}
  in
    (* The cache sweeps evict the stores used least recently, and reading
       modules leaves a store's time alone. *)
    if use_module_cache then HolbuildCache.touch store else ();
    write_text path
      ("(* HOL discovers sibling stages at startup; they can disappear during a load. *)\n" ^
       "val _ = Meta.loadPath := List.filter (fn dir => not " ^
       "(String.isSubstring \"/.holbuild/stage/\" (dir ^ \"/\"))) (!Meta.loadPath);\n" ^
       artifact_layout_line tc (FS.fullPath (Path.dir path)) ^ "\n" ^
       String.concat
         (map (fn trace => trace_line ("set_trace " ^ HolbuildToolchain.sml_string trace ^ " 0") ^ "\n")
              child_policy_traces) ^ (if use_module_cache then module_cache else "") ^ "\n" ^
       (if !report_missing_loads then missing_loads_line else "") ^
       (if timing_source_loads () then start_source_load_report_line else ""))
  end

fun write_child_policy tc path = write_child_policy_with {module_cache = true} tc path

(* Checkpoints are saved with the child policy in effect.  A `run --from`
   session loads these lines so it exports theories as a plain run does. *)
val child_policy_reset_lines =
  map (fn trace => trace_line ("reset_trace " ^ HolbuildToolchain.sml_string trace))
      child_policy_traces

fun generated_metadata_report_lines {parents_report, mldeps_report} =
  let
    val parent_lines =
      case parents_report of
          NONE => []
        | SOME report_path =>
            ["val _ = HolbuildRuntime.write_parent_report " ^ HolbuildToolchain.sml_string report_path ^ ";"]
    val mldep_lines =
      case mldeps_report of
          NONE => []
        | SOME report_path =>
            ["val _ = HolbuildRuntime.write_mldeps_report " ^ HolbuildToolchain.sml_string report_path ^ ";"]
  in
    parent_lines @ mldep_lines
  end

fun export_theory_if_needed_line sig_path =
  "val _ = HolbuildRuntime.export_theory_if_needed " ^ HolbuildToolchain.sml_string sig_path ^ ";"

(* Export now seals a theory in current HOL versions, so the source child
   captures metadata and exports, but never loads the generated theory module. *)
(* The exporter is the child's last file, so the child's peak resident set
   size is known there: it records /proc/self/status's VmHWM line beside
   itself, where it can, for a remote worker's result record. *)
val peak_rss_report_name = "holbuild-peak-rss.txt"

fun peak_rss_report_line path =
  String.concat
    ["val _ = let fun find s = case TextIO.inputLine s of NONE => \"\" ",
     "| SOME l => if String.isPrefix \"VmHWM:\" l then l else find s; ",
     "val s = TextIO.openIn \"/proc/self/status\"; val l = find s before TextIO.closeIn s; ",
     "val out = TextIO.openOut ", HolbuildToolchain.sml_string path, " ",
     "in TextIO.output (out, l); TextIO.closeOut out end handle _ => ();"]

(* Where a pipelined theory child in STAGE copies its outline, ending with
   the file `ready` (HolbuildDeferred.publish_outline). *)
fun stage_outline_dir stage = Path.concat(stage, "holbuild-outline")

(* The file a pipelined theory child in STAGE writes once it has rewritten
   its theory data with its deferred proofs' dependencies
   (HolbuildDeferred.finalize).  Until then the stage holds the outline's
   data, which no commit may take. *)
fun stage_finalized_marker stage = Path.concat(stage_outline_dir stage, "finalized")

(* Why the pipelined theory child in STAGE published no outline, if it
   withheld it (an oracle in scope). *)
fun withheld_outline stage =
  let val path = Path.concat(stage_outline_dir stage, "withheld")
  in
    if FS.access (path, []) handle OS.SysErr _ => false
    then SOME (String.translate (fn #"\n" => "" | c => String.str c) (read_text path))
    else NONE
  end

(* How many threads a pipelined theory child proves its deferred proofs
   on: HOLBUILD_PROOF_THREADS, or else up to 4 of the build's jobs. *)
val pipeline_proof_threads = ref 1

(* A line of SML printing the time now, in milliseconds since the epoch, as
   phase NAME of a "holbuild hol-phases" line (hol_log_phases).  It binds
   nothing.  The mark starts a line of its own even after output the
   script left unterminated. *)
fun phase_mark_line name =
  "val _ = (TextIO.output (TextIO.stdErr, \"\\nholbuild hol-phases " ^ name ^ "=\" ^ " ^
  "LargeInt.toString (Time.toMilliseconds (Time.now ())) ^ \"\\n\"); TextIO.flushOut TextIO.stdErr);"

(* This stage file runs after the preload, including on checkpoint resume. *)
val script_start_file = "holbuild-script-start.sml"
val generated_script_file = ".hol/holbuild-script.sml"

fun write_theory_script_start path source_file =
  (* QUse checks for parse errors after evaluating the translated declaration.
     A recovered proof can run indefinitely before that check. *)
  write_text path (String.concatWith "\n"
    [phase_mark_line "holscriptstart",
     "val _ = let",
     "  val file = " ^ HolbuildToolchain.sml_string (Path.file source_file),
     "  fun parse_error msg = (TextIO.print msg; OS.Process.exit OS.Process.failure)",
     "  val input = HOLFileSys.openIn " ^ HolbuildToolchain.sml_string generated_script_file,
     "  val {read, fileline, eof} = HOLSource.streamToReader {quietOpen = false, print = parse_error} file input",
     "  fun line () = #line (fileline ()) + 1",
     "in",
     "  while not (eof ()) do (",
     "    PolyML.compiler (read, [PolyML.Compiler.CPFileName file, PolyML.Compiler.CPLineNo line]) ();",
     "    if !QUse.failOnError andalso QUse.hadError () then OS.Process.exit OS.Process.failure else ());",
     "  HOLFileSys.closeIn input",
     "end;", ""])

(* The exporter marks when the script ended (holscriptend) and, unless
   CHECK_ONLY, when the theory was exported (holexportend).
   PIPELINED: whether the child defers its proofs (deferred_source), so it
   publishes its outline after the export and then proves them.  CHECK_ONLY:
   the child exports nothing, and only reports its peak memory. *)
fun write_theory_exporter {sig_path, path, parents_report, mldeps_report, pipelined, check_only} =
  let
    val peak_rss = peak_rss_report_line (Path.concat(Path.dir path, peak_rss_report_name))
    val lines =
      phase_mark_line "holscriptend" ::
      (if check_only then [peak_rss] else
      generated_metadata_report_lines {parents_report = parents_report,
                                       mldeps_report = mldeps_report} @
      [export_theory_if_needed_line sig_path] @
      (if pipelined then
         [phase_mark_line "holexportend",
          "val _ = HolbuildDeferred.publish_outline {sig_path = " ^ HolbuildToolchain.sml_string sig_path ^
          ", outline_dir = " ^ HolbuildToolchain.sml_string (stage_outline_dir (Path.dir path)) ^ "};",
          "val _ = HolbuildDeferred.prove_all " ^ Int.toString (!pipeline_proof_threads) ^ ";",
          "val _ = HolbuildDeferred.finalize " ^ HolbuildToolchain.sml_string sig_path ^ ";",
          "val _ = HolbuildRuntime.write_text " ^
            HolbuildToolchain.sml_string (stage_finalized_marker (Path.dir path)) ^ " \"\";"]
       else
         ["val _ = HolbuildRuntime.normalize_theory_export " ^ HolbuildToolchain.sml_string sig_path ^ ";",
          phase_mark_line "holexportend"]) @
      [peak_rss])
  in
    write_text path (String.concatWith "\n" lines ^ "\n")
  end

fun generated_outputs node =
  let val generated = #generated (source_artifacts node)
  in {sig_path = one_with_suffix ".sig" generated,
      sml_path = one_with_suffix ".sml" generated}
  end

fun theory_outputs node =
  let
    val {sig_path, sml_path, ...} = generated_outputs node
    val data_path = one_with_suffix ".dat" (#theory_data (source_artifacts node))
    val objects = #objects (source_artifacts node)
  in
    {sig_path = sig_path, sml_path = sml_path, data_path = data_path,
     script_uo = one_with_suffix (script_base node ^ ".uo") objects,
     theory_ui = one_with_suffix ".ui" objects,
     theory_uo = one_with_suffix (logical_name node ^ ".uo") objects}
  end

fun project_artifact_root project = HolbuildProject.artifact_root project

datatype extra_output_owner = ExtraOutputOwner of
  {package : string, source : string, logical : string}

fun extra_output_owner node =
  ExtraOutputOwner
    {package = package node,
     source = HolbuildBuildPlan.relative_path node,
     logical = logical_name node}

fun same_extra_output_owner
      (ExtraOutputOwner {package = left_package, source = left_source, ...},
       ExtraOutputOwner {package = right_package, source = right_source, ...}) =
  left_package = right_package andalso left_source = right_source

fun extra_output_owner_text (ExtraOutputOwner {package, source, logical}) =
  package ^ ":" ^ logical ^ " (" ^ source ^ ")"

fun extra_output_registry_path_exists path =
  FS.access(path, []) handle OS.SysErr _ => false

fun extra_output_registry_root project =
  Path.concat(project_artifact_root project, ".holbuild/extra-outputs")

fun extra_output_claim_path project output =
  Path.concat(Path.concat(extra_output_registry_root project, "owners"),
              HolbuildHash.string_sha256 output ^ ".owner")

fun extra_output_action_path project node =
  let
    val ExtraOutputOwner {package, source, ...} = extra_output_owner node
    val identity = package ^ "\000" ^ source
  in
    Path.concat(Path.concat(extra_output_registry_root project, "actions"),
                HolbuildHash.string_sha256 identity ^ ".outputs")
  end

fun extra_output_owner_fields (ExtraOutputOwner {package, source, logical}) =
  [package, source, logical]

fun extra_output_claim_text owner output =
  String.concatWith "\n"
    ["holbuild-extra-output-owner-v1",
     HolbuildAnalysisProtocol.join ("owner" :: extra_output_owner_fields owner),
     HolbuildAnalysisProtocol.join ["path", output]] ^ "\n"

fun parse_extra_output_claim path text =
  case String.tokens (fn c => c = #"\n") text of
      [version, owner_line, path_line] =>
        (case (version, HolbuildAnalysisProtocol.split owner_line,
                HolbuildAnalysisProtocol.split path_line) of
             ("holbuild-extra-output-owner-v1", ["owner", package, source, logical],
              ["path", output]) =>
               (ExtraOutputOwner {package = package, source = source, logical = logical}, output)
           | _ => raise Error ("invalid extra-output ownership record: " ^ path))
    | _ => raise Error ("invalid extra-output ownership record: " ^ path)

fun read_extra_output_claim project output =
  let val path = extra_output_claim_path project output
  in
    if extra_output_registry_path_exists path then
      let val (owner, recorded_output) = parse_extra_output_claim path (read_text path)
      in
        if recorded_output = output then SOME owner
        else raise Error ("extra-output ownership record path mismatch: " ^ path)
      end
    else NONE
  end

fun extra_output_action_text owner outputs =
  String.concatWith "\n"
    (["holbuild-extra-output-action-v1",
      HolbuildAnalysisProtocol.join ("owner" :: extra_output_owner_fields owner)] @
     map (fn output => HolbuildAnalysisProtocol.join ["path", output]) outputs) ^ "\n"

fun parse_extra_output_action path expected_owner text =
  case String.tokens (fn c => c = #"\n") text of
      version :: owner_line :: output_lines =>
        (case (version, HolbuildAnalysisProtocol.split owner_line) of
             ("holbuild-extra-output-action-v1", ["owner", package, source, logical]) =>
               let
                 val owner = ExtraOutputOwner {package = package, source = source, logical = logical}
                 fun output line =
                   case HolbuildAnalysisProtocol.split line of
                       ["path", value] => value
                     | _ => raise Error ("invalid extra-output action record: " ^ path)
               in
                 if same_extra_output_owner (owner, expected_owner) then map output output_lines
                 else raise Error ("extra-output action record owner mismatch: " ^ path)
               end
           | _ => raise Error ("invalid extra-output action record: " ^ path))
    | _ => raise Error ("invalid extra-output action record: " ^ path)

fun recorded_extra_outputs project node =
  let val path = extra_output_action_path project node
  in
    if extra_output_registry_path_exists path then
      parse_extra_output_action path (extra_output_owner node) (read_text path)
    else []
  end

fun member_string value values = List.exists (fn existing => existing = value) values

(* A declared output with no claim is taken over, even if the file exists:
   only this theory declares the path (validate_extra_output_ownership), and
   a file there with no record is one the project's .holbuild no longer
   knows, as after deleting .holbuild or copying the project. *)
fun claim_extra_outputs project node outputs =
  let
    val owner = extra_output_owner node
    val created = ref ([] : string list)
    fun claim output =
      let val path = extra_output_claim_path project output
      in
        case read_extra_output_claim project output of
            NONE => (write_text path (extra_output_claim_text owner output);
                     created := path :: !created)
          | SOME existing =>
              if same_extra_output_owner (owner, existing) then ()
              else raise Error ("extra output is already owned: " ^ output ^ " by " ^
                                extra_output_owner_text existing)
      end
  in
    (List.app claim outputs)
    handle e => (List.app remove_file (!created); raise e)
  end

(* Whether OWNER is a dependency's theory and OUTPUT is outside the project's
   .holbuild/packages, so in the dependency's own sources (a checkout other
   projects may share, an override path, HOL's tree), where 0.14.63 and
   0.14.64 put its extra outputs.  Such a file is not this project's to
   remove: the tree there may since track a file at that path. *)
fun legacy_dependency_output project (ExtraOutputOwner {package, ...}) output =
  package <> HolbuildProject.package_name (HolbuildProject.project_package project) andalso
  not (String.isPrefix
         (Path.concat(Path.concat(project_artifact_root project, ".holbuild/packages"), package ^ "/extra-outputs") ^ "/")
         output)

fun release_extra_output project owner strict output =
  let val claim_path = extra_output_claim_path project output
  in
    case read_extra_output_claim project output of
        SOME existing =>
          if same_extra_output_owner (owner, existing) then
            ((if legacy_dependency_output project owner output then () else remove_file output);
             remove_file claim_path)
          else if strict then
            raise Error ("refusing to remove extra output owned by " ^
                         extra_output_owner_text existing ^ ": " ^ output)
          else ()
      | NONE =>
          if strict andalso not (legacy_dependency_output project owner output) andalso
             extra_output_registry_path_exists output then
            raise Error ("extra output has no ownership record; refusing to remove: " ^ output)
          else ()
  end

fun record_materialized_extra_outputs project node outputs =
  let
    val owner = extra_output_owner node
    val previous = recorded_extra_outputs project node
    val obsolete = List.filter (fn output => not (member_string output outputs)) previous
    val _ = List.app (release_extra_output project owner true) obsolete
    val action_path = extra_output_action_path project node
  in
    if null outputs then remove_file action_path
    else write_text action_path (extra_output_action_text owner outputs)
  end

(* Drops the ownership claims and action records of the theories of
   PACKAGES, whose extra-output roots were just emptied
   (reset_extra_output_roots): they are about files from another source of
   the package. *)
fun drop_extra_output_records project packages =
  let
    fun record_package path =
      case String.tokens (fn c => c = #"\n") (read_text path) of
          _ :: owner_line :: _ =>
            (case HolbuildAnalysisProtocol.split owner_line of
                 "owner" :: package :: _ => SOME package
               | _ => NONE)
        | _ => NONE
    (* A directory that can't be read, or a record, fails the reset, which
       the next locked command then redoes. *)
    fun drop_in dir =
      if not (extra_output_registry_path_exists dir) then ()
      else
        let
          val stream = FS.openDir dir
          fun names acc =
            case FS.readDir stream of
                NONE => acc
              | SOME name => names (Path.concat(dir, name) :: acc)
          val paths = (names [] before FS.closeDir stream)
                      handle e => (FS.closeDir stream handle _ => (); raise e)
          fun drop path =
            case record_package path of
                SOME package =>
                  if member_string package packages then FS.remove path else ()
              | NONE => ()
        in
          List.app drop paths
        end
        handle OS.SysErr (msg, _) => raise Error ("could not drop the extra-output records in " ^ dir ^ ": " ^ msg)
             | IO.Io {name, cause, ...} =>
                 raise Error ("could not read " ^ name ^ ": " ^ General.exnMessage cause)
    val root = extra_output_registry_root project
  in
    drop_in (Path.concat(root, "owners"));
    drop_in (Path.concat(root, "actions"))
  end

(* Under the project lock, before planning: empties each dependency's
   extra-output root that isn't current (HolbuildSourceIndex.extra_output_root_current)
   and drops its theories' ownership records, then records the identity of
   its source, last, so a reset cut short is redone.  The names of the
   packages whose roots it emptied. *)
fun reset_extra_output_roots project graph =
  List.mapPartial
    (fn package =>
       case HolbuildProject.package_extra_output_root package of
           NONE => NONE
         | SOME root =>
             if HolbuildSourceIndex.extra_output_root_current package root then NONE
             else
               let val name = HolbuildProject.package_name package
               in
                 HolbuildRemoveTree.remove root;
                 if extra_output_registry_path_exists root then
                   raise Error ("could not empty the extra-output directory " ^ root)
                 else ();
                 drop_extra_output_records project [name];
                 HolbuildGenerators.ensure_dir root;
                 write_text (HolbuildSourceIndex.extra_output_root_marker root)
                   (HolbuildSourceIndex.extra_output_root_identity package);
                 SOME name
               end)
    (HolbuildProjectGraph.packages graph)

fun clean_registered_extra_outputs project plan node =
  let
    val owner = extra_output_owner node
    val recorded = recorded_extra_outputs project node
    val current = source_extra_output_paths plan node
    val unrecorded = List.filter (fn output => not (member_string output recorded)) current
    val _ = List.app (release_extra_output project owner true) recorded
    val _ = List.app (release_extra_output project owner false) unrecorded
  in
    remove_file (extra_output_action_path project node)
  end

fun stage_root_at root input_key = Path.concat(Path.concat(root, ".holbuild/stage"), input_key)

fun stage_dir (project : HolbuildProject.t) input_key = stage_root_at (project_artifact_root project) input_key

(* A theory's latest child logs, under its action root. *)
fun current_log_dir root package logical =
  Path.concat(Path.concat(Path.concat(Path.concat(root, ".holbuild/logs"), "current"), package), logical)

fun current_build_log dir = Path.concat(dir, "build.log")
fun current_checkpoint_failure_log dir = Path.concat(dir, "instrumented-failure.log")
fun current_proof_trace_log dir = Path.concat(dir, "proof-trace.log")

fun staged_theory_file stage logical ext = Path.concat(Path.concat(stage, ".hol/objs"), logical ^ ext)
fun staged_dat_reference stage logical = Path.concat(stage, logical ^ ".dat")

fun canonical_path path = Path.mkCanonical path handle Path.InvalidArc => path

fun absolute_path path =
  if Path.isAbsolute path then canonical_path path
  else Path.concat(FS.fullPath (Path.dir path), Path.file path) handle _ => path

fun drop_trailing_newline text =
  if size text > 0 andalso String.sub(text, size text - 1) = #"\n" then
    String.substring(text, 0, size text - 1)
  else text

fun has_space text =
  let
    fun loop i = i < size text andalso (Char.isSpace (String.sub(text, i)) orelse loop (i + 1))
  in
    loop 0
  end

fun read_holpath_name dir =
  let
    val path = Path.concat(dir, ".holpath")
    val text = read_text path
    val trimmed = drop_trailing_newline text
  in
    if trimmed = "" orelse has_space trimmed then NONE else SOME trimmed
  end
  handle _ => NONE

fun path_under_dir path dir =
  path <> dir andalso String.isPrefix (dir ^ "/") path

fun holpath_reference path dir name =
  if path_under_dir path dir then
    SOME ("$(" ^ name ^ ")/" ^ String.extract(path, size dir + 1, NONE))
  else NONE

fun holpath_stage_references path =
  let
    val canonical = canonical_path path
    fun loop dir refs =
      let
        val dir' = canonical_path dir
        val refs' =
          case read_holpath_name dir' of
              SOME name =>
                (case holpath_reference canonical dir' name of
                     SOME path_ref => path_ref :: refs
                   | NONE => refs)
            | NONE => refs
        val parent = Path.dir dir'
      in
        if parent = dir' then refs' else loop parent refs'
      end
  in
    loop (Path.dir canonical) []
  end

fun stage_dat_references stage logical =
  let val path = staged_dat_reference stage logical
  in unique_strings (path :: holpath_stage_references path) end

fun stage_dat_replacements stage logical final_dat =
  map (fn path_ref => (path_ref, final_dat)) (stage_dat_references stage logical)

(* A theory's checkpoints live under one base path in a checkpoint root, by
   default the one in its action root; the functions below take that base. *)
fun default_checkpoint_root root = Path.concat(root, ".holbuild/checkpoints")

fun checkpoint_base_in checkpoint_root package relative_path =
  Path.concat(Path.concat(checkpoint_root, package), relative_path)

fun checkpoint_base_at root package relative_path =
  checkpoint_base_in (default_checkpoint_root root) package relative_path

fun checkpoint_base (project : HolbuildProject.t) node =
  checkpoint_base_at (project_artifact_root project) (HolbuildBuildPlan.package node)
    (HolbuildBuildPlan.relative_path node)

fun deps_checkpoint_root base = base ^ ".deps"

fun deps_loaded_path base deps_key =
  Path.concat(Path.concat(deps_checkpoint_root base, deps_key), "deps_loaded.save")

fun theorem_checkpoint_root base = base ^ ".theorems"

fun theorem_checkpoints_for_deps_root base deps_key =
  Path.concat(theorem_checkpoint_root base, deps_key)

fun theorem_checkpoint_dir base deps_key proof_engine prefix_hash =
  Path.concat(Path.concat(theorem_checkpoints_for_deps_root base deps_key, proof_engine), prefix_hash)

fun declaration_checkpoint_root base = base ^ ".decls"

fun declaration_checkpoints_for_deps_root base deps_key =
  Path.concat(declaration_checkpoint_root base, deps_key)

fun declaration_checkpoint_dir base deps_key proof_engine prefix_hash =
  Path.concat(Path.concat(declaration_checkpoints_for_deps_root base deps_key, proof_engine), prefix_hash)

fun remove_legacy_checkpoint_family base =
  let
    val dir = Path.dir base
    val prefix = Path.file base ^ "."
    fun checkpoint_entry name =
      String.isPrefix prefix name andalso
      (has_suffix ".save" name orelse has_suffix ".save.ok" name)
    fun remove_entry name =
      if checkpoint_entry name then remove_file (Path.concat(dir, name)) else ()
    val stream = FS.openDir dir
      handle OS.SysErr _ => raise Fail "holbuild checkpoint directory missing"
    fun close () = FS.closeDir stream handle _ => ()
    fun loop () =
      case FS.readDir stream of
          NONE => ()
        | SOME name => (remove_entry name; loop ())
  in
    (loop (); close ())
    handle e => (close (); raise e)
  end
  handle Fail "holbuild checkpoint directory missing" => ()

fun remove_theorem_checkpoints_for_deps base deps_key =
  remove_tree (theorem_checkpoints_for_deps_root base deps_key)

fun remove_declaration_checkpoints_for_deps base deps_key =
  remove_tree (declaration_checkpoints_for_deps_root base deps_key)

(* Delete these before deleting or replacing the deps parent.  A deps heap path
   is stable for a deps_key, so surviving descendants must never outlive
   deletion of that parent path. *)
fun remove_deps_checkpoint_descendants base deps_key =
  (remove_theorem_checkpoints_for_deps base deps_key;
   remove_declaration_checkpoints_for_deps base deps_key)

val path_exists = HolbuildFileUtil.path_exists

fun children dir =
  if not (path_exists dir) then []
  else
    let
      val stream = FS.openDir dir
      fun loop acc =
        case FS.readDir stream of
            NONE => rev acc
          | SOME name =>
              if name = "." orelse name = ".." then loop acc
              else loop (Path.concat(dir, name) :: acc)
      val result = loop [] handle e => (FS.closeDir stream; raise e)
    in
      FS.closeDir stream;
      result
    end

fun file_size path = FS.fileSize path handle OS.SysErr _ => 0

fun tree_bytes path =
  let val st = Posix.FileSys.lstat path
  in
    if Posix.FileSys.ST.isLink st then 0
    else if Posix.FileSys.ST.isDir st then
      List.foldl (fn (child, total) => total + tree_bytes child) (0 : Position.int) (children path)
    else Posix.FileSys.ST.size st
  end
  handle OS.SysErr _ => 0

fun modified_time path = FS.modTime path handle OS.SysErr _ => Time.zeroTime

fun file_id path =
  let val st = Posix.FileSys.stat path
  in SOME (Posix.FileSys.ST.dev st, Posix.FileSys.ST.ino st) end
  handle OS.SysErr _ => NONE

(* The shared heap and checkpoint store: one family per heap directory,
   used when an action restores from it or adds to it. *)
fun share_store cache = Path.concat(cache, "checkpoint-store")

(* An action holds a shared lease on each store family it uses until it
   exits, so no other container's cap sweep evicts the family meanwhile; a
   build holds one only while it places or adds a heap.  fcntl locks are
   dropped when the process closes any descriptor for the file, so a family
   is leased at most once per process, as toolchains are, with a count of its
   holders. *)
fun store_lease_path dir = dir ^ ".lease"

val store_leases = ref ([] : (string * HolbuildFileLock.t * int ref) list)
(* A build's theory workers lease families from several threads. *)
val store_leases_mutex = Mutex.mutex ()

fun with_store_leases f =
  (Mutex.lock store_leases_mutex;
   (f () handle e => (Mutex.unlock store_leases_mutex; raise e))
   before Mutex.unlock store_leases_mutex)

fun find_store_lease path = List.find (fn (held, _, _) => held = path) (!store_leases)

fun lease_store_family store heap =
  let val path = store_lease_path (Path.concat(store, heap))
  in
    with_store_leases (fn () =>
      case find_store_lease path of
          SOME (_, _, holders) => holders := !holders + 1
        | NONE =>
            store_leases := (path, HolbuildFileLock.acquire_shared_path_wait {path = path}, ref 1) :: !store_leases)
  end

fun release_store_family store heap =
  let val path = store_lease_path (Path.concat(store, heap))
  in
    with_store_leases (fn () =>
      case find_store_lease path of
          SOME (_, lock, holders) =>
            (holders := !holders - 1;
             if !holders > 0 then ()
             else
               (store_leases := List.filter (fn (held, _, _) => held <> path) (!store_leases);
                HolbuildFileLock.release lock))
        | NONE => ())
  end

fun with_store_family_lease store heap f =
  (lease_store_family store heap;
   (f () handle e => (release_store_family store heap; raise e))
   before release_store_family store heap)

(* Removes a store family no process leases when ELIGIBLE () holds under the
   exclusive lease lock; the bytes freed, or NONE if kept. *)
fun evict_store_family_if eligible dir =
  let val lease = store_lease_path dir
  in
    with_store_leases (fn () =>
      if Option.isSome (find_store_lease lease) then NONE
      else
        case HolbuildFileLock.try_acquire_path {path = lease, obsolete_kind = NONE}
             handle HolbuildFileLock.Error _ => NONE of
            NONE => NONE
          | SOME lock =>
              if not (eligible () handle e => (HolbuildFileLock.release lock; raise e)) then
                (HolbuildFileLock.release lock; NONE)
              else
                let val bytes = tree_bytes dir
                in
                  (remove_tree dir handle e => (HolbuildFileLock.release lock; raise e));
                  HolbuildFileLock.release lock;
                  if path_exists dir then NONE else SOME bytes
                end)
  end

fun evict_store_family dir = evict_store_family_if (fn () => true) dir

(* A family that can't be removed stays; the others are still swept. *)
fun try_evict_store_family_if eligible dir =
  evict_store_family_if eligible dir
  handle e => (warn ("could not remove store family " ^ dir ^ ": " ^ General.exnMessage e); NONE)

fun store_families store =
  List.filter (fn path => FS.isDir path handle OS.SysErr _ => false) (HolbuildCache.children store)

(* How many links a host deps heap family's heap has: the store's own, and
   one per tree that holds it.  0 for other families. *)
fun store_heap_links dir =
  Posix.FileSys.ST.nlink (Posix.FileSys.stat (Path.concat(dir, "deps_loaded.save")))
  handle OS.SysErr _ => 0

fun try_evict_unlinked_store_family dir =
  try_evict_store_family_if (fn () => store_heap_links dir = 1) dir

fun shared_file_id path =
  let val st = Posix.FileSys.stat path
  in
    if Posix.FileSys.ST.nlink st >= 2 then
      SOME (Posix.FileSys.ST.dev st, Posix.FileSys.ST.ino st)
    else NONE
  end
  handle OS.SysErr _ => NONE

fun base_deps_loaded_paths base =
  map (fn dir => Path.concat(dir, "deps_loaded.save")) (children (deps_checkpoint_root base))

(* When removing worktree deps_loaded.save files leaves a shared store family
   with only the store's own link (st_nlink = 1) and no active lease, evict
   that store family immediately so checkpoint cleanup frees disk blocks. *)
fun with_unlinked_store_eviction deps_paths remove =
  let
    val shared_ids = List.mapPartial shared_file_id deps_paths
    val () = remove ()
    fun matches_removed dir =
      store_heap_links dir = 1 andalso
      case file_id (Path.concat(dir, "deps_loaded.save")) of
          SOME id => List.exists (fn removed_id => removed_id = id) shared_ids
        | NONE => false
    fun evict_if_orphaned dir =
      if matches_removed dir then
        ignore (try_evict_store_family_if (fn () => matches_removed dir) dir)
      else ()
  in
    if null shared_ids then ()
    else
      (List.app evict_if_orphaned (store_families (share_store (HolbuildCache.cache_root ())))
       handle e => warn ("could not evict unlinked store heap: " ^ General.exnMessage e))
  end

fun remove_deps_checkpoint_family base deps_key deps_loaded =
  with_unlinked_store_eviction [deps_loaded] (fn () =>
    (remove_deps_checkpoint_descendants base deps_key;
     remove_checkpoint deps_loaded))

fun remove_checkpoint_family base =
  with_unlinked_store_eviction (base_deps_loaded_paths base) (fn () =>
    (remove_legacy_checkpoint_family base;
     remove_trees [base ^ ".theorems", base ^ ".decls", base ^ ".deps"]))

fun failed_prefix_ok_artifact path =
  has_suffix "_failed_prefix.save.ok" path andalso path_exists (drop_suffix ".ok" path)

fun contains_failed_prefix_ok path =
  if not (path_exists path) then false
  else if FS.isDir path handle OS.SysErr _ => false then
    List.exists contains_failed_prefix_ok (children path)
  else failed_prefix_ok_artifact path

fun node_has_failed_prefix_checkpoint project node =
  contains_failed_prefix_ok (theorem_checkpoint_root (checkpoint_base project node))

fun stale cutoff path = Time.<(FS.modTime path, cutoff) handle OS.SysErr _ => false

fun retention_cutoff days =
  if days < 0 then raise Error "retention days must be non-negative"
  else Time.-(Time.now(), Time.fromSeconds (IntInf.fromInt (days * 86400)))

fun remove_stale_children cutoff dir =
  List.foldl
    (fn (path, removed) =>
        if stale cutoff path then (remove_tree path; removed + 1) else removed)
    0
    (children dir)

fun env_bool name default =
  case OS.Process.getEnv name of
      SOME "1" => true
    | SOME "true" => true
    | SOME "yes" => true
    | SOME "0" => false
    | SOME "false" => false
    | SOME "no" => false
    | _ => default

fun with_project_lock project command f =
  HolbuildProjectLock.with_lock project command f
  handle HolbuildProjectLock.Error msg => raise Error msg

fun project_state_dir (project : HolbuildProject.t) name =
  Path.concat(Path.concat(project_artifact_root project, ".holbuild"), name)

fun checkpoint_clean_artifact path =
  has_suffix ".save" path orelse has_suffix ".save.ok" path orelse
  has_suffix ".save.tmp" path orelse has_suffix ".save.ok.tmp" path orelse
  has_suffix ".save.bak" path orelse has_suffix ".save.ok.bak" path orelse
  has_suffix ".meta" path orelse has_suffix ".prefix" path orelse
  has_suffix ".steps" path

fun remove_empty_dir path = FS.rmDir path handle OS.SysErr _ => ()

fun remove_empty_dirs dir =
  if not (path_exists dir) orelse not (FS.isDir dir handle OS.SysErr _ => false) then ()
  else
    (List.app remove_empty_dirs (children dir);
     remove_empty_dir dir)

fun checkpoint_save_artifact_base path =
  if has_suffix ".save.ok.tmp" path then SOME (drop_suffix ".ok.tmp" path)
  else if has_suffix ".save.ok.bak" path then SOME (drop_suffix ".ok.bak" path)
  else if has_suffix ".save.ok" path then SOME (drop_suffix ".ok" path)
  else if has_suffix ".save.tmp" path then SOME (drop_suffix ".tmp" path)
  else if has_suffix ".save.bak" path then SOME (drop_suffix ".bak" path)
  else if has_suffix ".meta" path then SOME (drop_suffix ".meta" path)
  else if has_suffix ".prefix" path then SOME (drop_suffix ".prefix" path)
  else if has_suffix ".steps" path then SOME (drop_suffix ".steps" path)
  else if has_suffix ".save" path then SOME path
  else NONE

fun checkpoint_marker_base path =
  let val name = Path.file path
  in
    if has_suffix ".deps" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".deps" name))
    else if has_suffix ".theorems" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".theorems" name))
    else if has_suffix ".decls" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".decls" name))
    (* Older holbuild versions saved a .final_context.save beside each theory
       checkpoint; it still belongs to that family, so cleaning removes it. *)
    else if has_suffix ".final_context.save.ok.tmp" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.ok.tmp" name))
    else if has_suffix ".final_context.save.ok.bak" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.ok.bak" name))
    else if has_suffix ".final_context.save.ok" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.ok" name))
    else if has_suffix ".final_context.save.tmp" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.tmp" name))
    else if has_suffix ".final_context.save.bak" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.bak" name))
    else if has_suffix ".final_context.save.meta" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.meta" name))
    else if has_suffix ".final_context.save.prefix" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.prefix" name))
    else if has_suffix ".final_context.save.steps" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save.steps" name))
    else if has_suffix ".final_context.save" name then
      SOME (Path.concat(Path.dir path, drop_suffix ".final_context.save" name))
    else NONE
  end

fun checkpoint_family_base path =
  let
    fun marker_base current =
      case checkpoint_marker_base current of
          SOME base => SOME base
        | NONE =>
            let val parent = Path.dir current
            in if parent = current then NONE else marker_base parent end
  in
    case marker_base path of
        SOME base => SOME base
      | NONE => checkpoint_save_artifact_base path
  end

fun remove_checkpoint_family_base base =
  with_unlinked_store_eviction (base_deps_loaded_paths base) (fn () =>
    (remove_trees [base ^ ".theorems", base ^ ".decls", base ^ ".deps"];
     remove_checkpoint (base ^ ".final_context.save");
     remove_checkpoint base))

type checkpoint_family = {base : string, mtime : Time.time, bytes : Position.int}

fun max_time (a, b) = if Time.<(a, b) then b else a

fun note_checkpoint_full_scan () =
  case OS.Process.getEnv "HOLBUILD_CHECKPOINT_SCAN_COUNTER" of
      NONE => ()
    | SOME path =>
        let
          val _ = ensure_parent path
          val out = TextIO.openAppend path
        in
          TextIO.output(out, "scan\n");
          TextIO.closeOut out
        end
        handle _ => ()

fun add_checkpoint_family_artifact (base, mtime, size) families =
  case families of
      [] => [{base = base, mtime = mtime, bytes = size}]
    | ({base = family_base, mtime = family_mtime, bytes = family_bytes} : checkpoint_family) :: rest =>
        if family_base = base then
          {base = family_base, mtime = max_time (family_mtime, mtime), bytes = family_bytes + size} :: rest
        else
          {base = family_base, mtime = family_mtime, bytes = family_bytes} ::
          add_checkpoint_family_artifact (base, mtime, size) rest

fun collect_checkpoint_families_from paths =
  let
    fun collect path families =
      if not (path_exists path) then families
      else if FS.isDir path handle OS.SysErr _ => false then
        List.foldl (fn (child, acc) => collect child acc) families (children path)
      else if checkpoint_clean_artifact path then
        case checkpoint_family_base path of
            SOME base => add_checkpoint_family_artifact
                           (base, FS.modTime path handle OS.SysErr _ => Time.zeroTime, file_size path)
                           families
          | NONE => families
      else families
  in
    List.foldl (fn (path, families) => collect path families) [] paths
  end

fun checkpoint_family_artifact_roots base =
  let val final_context = base ^ ".final_context.save"
  in
    [base,
     base ^ ".ok",
     base ^ ".tmp",
     base ^ ".ok.tmp",
     base ^ ".bak",
     base ^ ".ok.bak",
     base ^ ".meta",
     base ^ ".prefix",
     base ^ ".steps",
     base ^ ".theorems",
     base ^ ".decls",
     base ^ ".deps",
     final_context,
     final_context ^ ".ok",
     final_context ^ ".tmp",
     final_context ^ ".ok.tmp",
     final_context ^ ".bak",
     final_context ^ ".ok.bak",
     final_context ^ ".meta",
     final_context ^ ".prefix",
     final_context ^ ".steps"]
  end

fun collect_checkpoint_family base =
  List.find (fn ({base = family_base, ...} : checkpoint_family) => family_base = base)
            (collect_checkpoint_families_from (checkpoint_family_artifact_roots base))

fun collect_checkpoint_families dir =
  (note_checkpoint_full_scan ();
   if not (path_exists dir) then [] else collect_checkpoint_families_from [dir])

fun total_checkpoint_bytes families =
  List.foldl (fn ({bytes, ...} : checkpoint_family, total) => total + bytes) (0 : Position.int) families

type checkpoint_index =
  {dir : string,
   families : checkpoint_family list,
   total_bytes : Position.int}

(* Version two invalidates indexes written by builds predating the dirty-marker
   persistence fixes.  Such an index can look syntactically valid while naming
   families that were already evicted and omitting all of the current families. *)
val checkpoint_index_header = "holbuild-checkpoint-index-v2"

fun checkpoint_index_path dir = Path.concat(dir, ".index-v2")

fun checkpoint_index_tmp_path dir = Path.concat(dir, ".index-v2.tmp")

fun legacy_checkpoint_index_path dir = Path.concat(dir, ".index-v1")

fun legacy_checkpoint_index_tmp_path dir = Path.concat(dir, ".index-v1.tmp")

fun checkpoint_index_dirty_path dir = Path.concat(dir, ".index-dirty")

fun checkpoint_index_with_families dir families =
  {dir = dir, families = families, total_bytes = total_checkpoint_bytes families}

fun family_base_exists base families =
  List.exists (fn ({base = family_base, ...} : checkpoint_family) => family_base = base) families

fun sorted_families_by_base families =
  let
    fun insert x [] = [x]
      | insert (x as {base = x_base, ...} : checkpoint_family)
               ((y as {base = y_base, ...} : checkpoint_family) :: rest) =
          if x_base <= y_base then x :: y :: rest else y :: insert x rest
  in
    List.foldl (fn (family, sorted) => insert family sorted) [] families
  end

fun remove_index_family ({dir, families, ...} : checkpoint_index) base =
  checkpoint_index_with_families
    dir
    (List.filter (fn ({base = family_base, ...} : checkpoint_family) => family_base <> base) families)

fun insert_index_family ({dir, families, ...} : checkpoint_index)
                        (family as {base, ...} : checkpoint_family) =
  checkpoint_index_with_families
    dir
    (family :: List.filter (fn ({base = family_base, ...} : checkpoint_family) => family_base <> base) families)

fun checkpoint_family_root_exists base =
  List.exists path_exists (checkpoint_family_artifact_roots base)

(* Discover checkpoint family topology without measuring artifact sizes.  Marker
   directories can contain thousands of heap segments, so stop as soon as one
   checkpoint artifact proves that the family is non-empty.  Ordinary save
   files and sidecars outside marker directories must also be included: older
   holbuild versions can leave either layout behind. *)
fun checkpoint_tree_has_artifact path =
  if not (path_exists path) then false
  else if FS.isDir path handle OS.SysErr _ => false then
    List.exists checkpoint_tree_has_artifact (children path)
  else checkpoint_clean_artifact path

fun checkpoint_family_bases_on_disk root =
  let
    fun add_base base bases = Binaryset.add (bases, base)
    fun walk path bases =
      if not (path_exists path) then bases
      else
        case checkpoint_marker_base path of
            SOME base =>
              if checkpoint_tree_has_artifact path then add_base base bases else bases
          | NONE =>
              if FS.isDir path handle OS.SysErr _ => false then
                List.foldl (fn (child, acc) => walk child acc) bases (children path)
              else
                (case checkpoint_save_artifact_base path of
                     SOME base => add_base base bases
                   | NONE => bases)
  in
    Binaryset.listItems (walk root (Binaryset.empty String.compare))
  end

fun merge_checkpoint_family_measurements index measurements =
  List.foldl
    (fn ((base, family_opt), acc) =>
        case family_opt of
            NONE => remove_index_family acc base
          | SOME family =>
              if checkpoint_family_root_exists base then insert_index_family acc family
              else remove_index_family acc base)
    index
    measurements

fun parse_index_root line =
  let val prefix = "root="
  in
    if String.isPrefix prefix line then
      String.fromString (String.extract(line, size prefix, NONE))
    else NONE
  end

fun parse_index_family_line line =
  case String.fields (fn c => c = #"\t") line of
      ["family", base_text, mtime_text, bytes_text] =>
        (case (String.fromString base_text,
               IntInf.fromString mtime_text,
               IntInf.fromString bytes_text) of
             (SOME base, SOME mtime_nanos, SOME bytes) =>
               if bytes < 0 then NONE
               else SOME ({base = base, mtime = Time.fromNanoseconds mtime_nanos, bytes = bytes} : checkpoint_family)
           | _ => NONE)
    | _ => NONE

fun read_checkpoint_index dir =
  let
    val lines = String.tokens (fn c => c = #"\n") (read_text (checkpoint_index_path dir))
    fun parse_families rows families =
      case rows of
          [] => SOME (rev families)
        | line :: rest =>
            (case parse_index_family_line line of
                 SOME (family as {base, ...} : checkpoint_family) =>
                   if path_under_dir base dir andalso not (family_base_exists base families) then
                     parse_families rest (family :: families)
                   else NONE
               | NONE => NONE)
  in
    case lines of
        header :: root_line :: rest =>
          if header <> checkpoint_index_header then NONE
          else
            (case parse_index_root root_line of
                 SOME root =>
                   if root <> dir then NONE
                   else
                     let
                       val rows =
                         case rest of
                             created_by :: family_rows =>
                               if String.isPrefix "created_by=" created_by then family_rows else rest
                           | [] => []
                     in
                       Option.map (checkpoint_index_with_families dir) (parse_families rows [])
                     end
               | NONE => NONE)
      | _ => NONE
  end
  handle _ => NONE

fun checkpoint_index_text ({dir, families, ...} : checkpoint_index) =
  let
    fun family_line ({base, mtime, bytes} : checkpoint_family) =
      String.concat
        ["family\t", String.toString base, "\t",
         IntInf.toString (Time.toNanoseconds mtime), "\t",
         IntInf.toString bytes]
  in
    String.concatWith "\n"
      ([checkpoint_index_header,
        "root=" ^ String.toString dir,
        "created_by=holbuild"] @ map family_line (sorted_families_by_base families)) ^ "\n"
  end

fun write_checkpoint_index_atomically (index as {dir, ...} : checkpoint_index) =
  let
    val path = checkpoint_index_path dir
    val tmp = checkpoint_index_tmp_path dir
    val _ = ensure_parent path
    val output = TextIO.openOut tmp
      handle e => raise Error ("could not write " ^ path ^ ": " ^ General.exnMessage e)
    fun close_output () = TextIO.closeOut output handle _ => ()
  in
    (HolbuildBoundedOutput.text (output, checkpoint_index_text index);
     TextIO.closeOut output;
     rename_replace {old = tmp, new = path};
     remove_file (legacy_checkpoint_index_tmp_path dir);
     remove_file (legacy_checkpoint_index_path dir))
    handle e => (close_output (); remove_file tmp; raise e)
  end

fun rebuild_checkpoint_index dir =
  checkpoint_index_with_families dir (collect_checkpoint_families dir)

fun checkpoint_index_roots_exist ({families, ...} : checkpoint_index) =
  List.all (fn ({base, ...} : checkpoint_family) => checkpoint_family_root_exists base)
           families

fun checkpoint_index_covers_disk
      ({dir, families, ...} : checkpoint_index) =
  let
    val indexed =
      List.foldl
        (fn ({base, ...} : checkpoint_family, bases) => Binaryset.add (bases, base))
        (Binaryset.empty String.compare)
        families
  in
    List.all (fn base => Binaryset.member (indexed, base))
             (checkpoint_family_bases_on_disk dir)
  end

fun load_or_rebuild_checkpoint_index dir =
  case read_checkpoint_index dir of
      SOME index => if checkpoint_index_roots_exist index andalso
                       checkpoint_index_covers_disk index then index
                    else rebuild_checkpoint_index dir
    | NONE => rebuild_checkpoint_index dir

fun checkpoint_bytes dir = total_checkpoint_bytes (collect_checkpoint_families dir)

fun bytes_text bytes = IntInf.toString bytes

fun gb_decimal_text bytes =
  let
    val tenths = (bytes * 10 + 536870912) div 1073741824
    val whole = tenths div 10
    val frac = tenths mod 10
  in
    IntInf.toString whole ^ "." ^ IntInf.toString frac
  end

(* Oldest first. *)
fun sort_by_mtime_ascending (mtime_of : 'a -> Time.time) families =
  let
    fun split xs =
      let
        fun loop left right rest =
          case rest of
              [] => (left, right)
            | [x] => (x :: left, right)
            | x :: y :: more => loop (x :: left) (y :: right) more
      in
        loop [] [] xs
      end
    fun merge left right =
      case (left, right) of
          ([], _) => right
        | (_, []) => left
        | (x :: xs, y :: ys) =>
            if Time.<=(mtime_of x, mtime_of y) then x :: merge xs right
            else y :: merge left ys
    fun sort xs =
      case xs of
          [] => []
        | [_] => xs
        | _ =>
            let val (left, right) = split xs
            in merge (sort left) (sort right) end
  in
    sort families
  end

fun sort_families_by_mtime_ascending families =
  sort_by_mtime_ascending (fn ({mtime, ...} : checkpoint_family) => mtime) families

fun remove_stale_checkpoint_families cutoff dir =
  if not (path_exists dir) then 0
  else
    let
      fun remove_if_stale ({base, mtime, ...} : checkpoint_family, removed) =
        if Time.<(mtime, cutoff) then
          (remove_checkpoint_family_base base; removed + 1)
        else removed
      val removed = List.foldl remove_if_stale 0 (collect_checkpoint_families dir)
      val _ = remove_empty_dirs dir
    in
      removed
    end

val default_max_checkpoints_gb = 5

fun gb_to_bytes gb = IntInf.fromInt gb * 1073741824

fun string_member x xs = List.exists (fn y => x = y) xs

type checkpoint_eviction =
  {before_bytes : IntInf.int, after_bytes : IntInf.int,
   max_bytes : IntInf.int, evicted : int}

fun evict_from_index_excluding (index as {dir, families, total_bytes} : checkpoint_index)
                               max_bytes protected_bases =
  let
    val before_bytes = total_bytes
    val evictable = List.filter (fn ({base, ...} : checkpoint_family) =>
                                    not (string_member base protected_bases)) families
    val sorted = sort_families_by_mtime_ascending evictable
    fun evict remaining freed removed removed_bases =
      case remaining of
          [] => (freed, removed, removed_bases)
        | ({base, bytes, ...} : checkpoint_family) :: rest =>
            let
              val _ = remove_checkpoint_family_base base
            in
              if checkpoint_family_root_exists base then
                (warn ("could not completely evict checkpoint family: " ^ base);
                 evict rest freed removed removed_bases)
              else
                let
                  val freed' = freed + bytes
                  val removed' = removed + 1
                  val removed_bases' = base :: removed_bases
                in
                  if before_bytes - freed' <= max_bytes then
                    (freed', removed', removed_bases')
                  else evict rest freed' removed' removed_bases'
                end
            end
    val over_budget = not (max_bytes <= 0 orelse before_bytes <= max_bytes)
    val (freed, evicted, removed_bases) =
      if over_budget then evict sorted 0 0 [] else (0 : Position.int, 0, [])
    val families' =
      List.filter (fn ({base, ...} : checkpoint_family) => not (string_member base removed_bases)) families
    val after_bytes = before_bytes - freed
    val index' = {dir = dir, families = families', total_bytes = after_bytes}
  in
    (index', {before_bytes = before_bytes, after_bytes = after_bytes,
              max_bytes = max_bytes, evicted = evicted})
  end

fun evict_oldest_checkpoints_with_stats_excluding dir max_bytes protected_bases =
  let
    val (_, eviction) =
      evict_from_index_excluding (rebuild_checkpoint_index dir) max_bytes protected_bases
  in
    eviction
  end

fun evict_oldest_checkpoints_with_stats dir max_bytes =
  evict_oldest_checkpoints_with_stats_excluding dir max_bytes []

fun checkpoint_eviction_text ({before_bytes, after_bytes, max_bytes, evicted} : checkpoint_eviction) =
  "checkpoint_gb_before=" ^ gb_decimal_text before_bytes ^
  " checkpoint_gb_after=" ^ gb_decimal_text after_bytes ^
  " checkpoint_max_gb=" ^ gb_decimal_text max_bytes ^
  " checkpoint_bytes_before=" ^ bytes_text before_bytes ^
  " checkpoint_bytes_after=" ^ bytes_text after_bytes ^
  " checkpoint_max_bytes=" ^ bytes_text max_bytes ^
  " evicted=" ^ Int.toString evicted

fun gc_state_path project = project_state_dir project "gc.state"

type project_gc_counts =
  {stage : int, logs : int, action_specs : int, run_specs : int, checkpoints : int,
   checkpoint_bytes_initial : Position.int, eviction : checkpoint_eviction}

(* One full project collection; the caller holds the project lock. Work done
   while it runs counts towards the next automatic GC. *)
fun collect_project project days max_checkpoints_gb : project_gc_counts =
  let
    val _ = write_text (gc_state_path project) "0\n"
    val cutoff = retention_cutoff days
    val checkpoint_dir = project_state_dir project "checkpoints"
    val checkpoint_bytes_initial = checkpoint_bytes checkpoint_dir
    val stage = remove_stale_children cutoff (project_state_dir project "stage")
    val logs = remove_stale_children cutoff (project_state_dir project "logs")
    (* Specs left by action-spec, run-action --export-only, an interrupted
       remote build, or a holbuild that kept every spec it uploaded. *)
    val action_specs = remove_stale_children cutoff (project_state_dir project "action-specs")
    val run_specs = remove_stale_children cutoff (project_state_dir project "run-specs")
    val checkpoints = remove_stale_checkpoint_families cutoff checkpoint_dir
    val eviction = evict_oldest_checkpoints_with_stats checkpoint_dir (gb_to_bytes max_checkpoints_gb)
    val _ = write_checkpoint_index_atomically (rebuild_checkpoint_index checkpoint_dir)
    val _ = remove_file (checkpoint_index_dirty_path checkpoint_dir)
  in
    {stage = stage, logs = logs, action_specs = action_specs, run_specs = run_specs, checkpoints = checkpoints,
     checkpoint_bytes_initial = checkpoint_bytes_initial, eviction = eviction}
  end

fun project_gc_text ({stage, logs, action_specs, run_specs, checkpoints, checkpoint_bytes_initial, eviction}
                     : project_gc_counts) =
  "removed stage=" ^ Int.toString stage ^
  " logs=" ^ Int.toString logs ^
  " action_specs=" ^ Int.toString action_specs ^
  " run_specs=" ^ Int.toString run_specs ^
  " checkpoints=" ^ Int.toString checkpoints ^
  " checkpoint_gb_initial=" ^ gb_decimal_text checkpoint_bytes_initial ^
  " checkpoint_bytes_initial=" ^ bytes_text checkpoint_bytes_initial ^
  " " ^ checkpoint_eviction_text eviction

fun clean_project project days max_checkpoints_gb =
  print ("project clean: " ^ project_gc_text (collect_project project days max_checkpoints_gb) ^ "\n")

fun file_exists path = FS.access(path, [FS.A_READ]) handle OS.SysErr _ => false

fun checkpoint_exists path = file_exists path andalso file_exists (checkpoint_ok_path path)

fun file_hash path = HolbuildStatCache.file_sha256 (HolbuildStatCache.current_instance ()) path

fun hol_file_sha1 path =
  if HolbuildHash.large_file path then
    case HolbuildHash.external_hash "sha1sum" (HolbuildHash.valid_hex 40) path of
        SOME hash => hash
      | NONE => SHA1_ML.sha1_file {filename = path}
  else SHA1_ML.sha1_file {filename = path}

fun hol_files_sha1 paths =
  HolbuildHash.files_hash {command = "sha1sum", digits = 40, fallback = hol_file_sha1} paths

(* The hash literal of a generated Theory.sml: `hash =` and a quoted
   SHA-1, the only such literal in the file. *)
fun theory_sml_hash_literal text =
  let
    val (_, rest) = Substring.position "hash =" (Substring.full text)
    val quoted = Substring.dropl Char.isSpace (Substring.triml (size "hash =") rest)
  in
    if Substring.isEmpty rest then NONE
    else if Substring.size quoted > 41 andalso Substring.sub (quoted, 0) = #"\"" andalso
            Substring.sub (quoted, 41) = #"\"" andalso
            HolbuildTheoryCacheManifest.valid_sha1_text
              (Substring.string (Substring.slice (quoted, 1, SOME 40)))
    then SOME (Substring.string (Substring.slice (quoted, 1, SOME 40)))
    else NONE
  end

(* A theory's .dat is known by the hash its Theory.sml carries, which is
   what its children record for it and what HOL's link_parents compares:
   the digest of the data without its proof-dependent parts (the runtime's
   normalize_theory_export), or the file's SHA-1 for a theory exported
   without it.  Any other file hashes as it is. *)
fun hol_dat_hash path =
  let
    val literal =
      if has_suffix ".dat" path then
        theory_sml_hash_literal
          (read_prefix (Option.isSome o theory_sml_hash_literal) (drop_suffix ".dat" path ^ ".sml"))
        handle IO.Io _ => NONE
      else NONE
  in
    case literal of SOME hash => hash | NONE => hol_file_sha1 path
  end

(* hol_dat_hash of the .dat at PATH, given its Theory.sml's text. *)
fun written_dat_hash path sml_text =
  case theory_sml_hash_literal sml_text of SOME hash => hash | NONE => hol_file_sha1 path

type file_hash_cache = {entries : (string, string) Binarymap.dict ref, mutex : Mutex.mutex}

fun new_file_hash_cache () =
  {entries = ref (Binarymap.mkDict String.compare), mutex = Mutex.mutex ()}

fun with_file_hash_cache_lock (cache : file_hash_cache) f =
  (Mutex.lock (#mutex cache); f () before Mutex.unlock (#mutex cache))
  handle e => (Mutex.unlock (#mutex cache); raise e)

(* Only successful hashes are memoized.  A failed hash (missing/unreadable file)
   returns NONE but is not stored, so a transient failure is retried on the next
   lookup rather than poisoning every later up-to-date check of the same path. *)
fun cached_file_hash (cache : file_hash_cache) path =
  case with_file_hash_cache_lock cache
         (fn () => Binarymap.peek (!(#entries cache), path)) of
      SOME hash => SOME hash
    | NONE =>
        (case (SOME (hol_dat_hash path) handle _ => NONE) of
             NONE => NONE
           | SOME hash =>
               with_file_hash_cache_lock cache
                 (fn () =>
                     case Binarymap.peek (!(#entries cache), path) of
                         SOME existing => SOME existing
                       | NONE =>
                           (#entries cache := Binarymap.insert (!(#entries cache), path, hash);
                            SOME hash)))

fun invalidate_cached_file_hash (cache : file_hash_cache) path =
  with_file_hash_cache_lock cache
    (fn () =>
        case Binarymap.peek (!(#entries cache), path) of
            NONE => ()
          | SOME _ => #entries cache := #1 (Binarymap.remove (!(#entries cache), path)))

fun sort_strings xs =
  let
    fun insert x [] = [x]
      | insert x (y :: ys) =
          if String.compare(x, y) = LESS then x :: y :: ys else y :: insert x ys
  in
    List.foldl (fn (x, acc) => insert x acc) [] xs
  end

fun expand_extra_dep base decl =
  HolbuildBuildPlan.expand_extra_dep base decl
  handle HolbuildBuildPlan.Error msg => raise Error msg

fun expand_input plan node decl =
  #files (HolbuildBuildPlan.expand_input plan node decl)
  handle HolbuildBuildPlan.Error msg => raise Error msg

fun extra_dep_lines plan node (decl as (label, _, name)) =
  let val expanded = sort_strings (map (fn (rel, abs) => rel ^ "@" ^ file_hash abs) (expand_input plan node decl))
  in (label ^ "_decl=" ^ name) :: map (fn s => label ^ "=" ^ s) expanded end

fun current_metadata path = SOME (read_text path) handle IO.Io _ => NONE

datatype hol_context = HolState of string

fun hol_context_path (HolState path) = path

fun hol_context_args (HolState path) = ["--holstate", path]

fun validate_hol_context context =
  let val path = hol_context_path context
  in
    if file_exists path then ()
    else
      raise Error
        (String.concat
           ["selected HOL base-state checkpoint is missing\n",
            "checkpoint: ", path, "\n",
            "checkpoint metadata is stale or the checkpoint family was partially removed; remove .holbuild/checkpoints and retry.\n"])
  end

fun tail_text path =
  if not (file_exists path) then ""
  else
    let
      val tmp = HolbuildTempPath.temporary "log-tail"
      val _ = OS.Process.system ("tail -c 65536 " ^ HolbuildToolchain.quote path ^
                                 " 2>/dev/null | tail -n 80 > " ^ HolbuildToolchain.quote tmp)
      val text = read_text tmp handle _ => ""
      val _ = remove_file tmp
    in
      text
    end

fun current_logs_enabled () = not (HolbuildStatus.json_mode ())

fun create_current_log_link src NONE = ()
  | create_current_log_link src (SOME dst) =
      if HolbuildActionSandbox.active () orelse not (current_logs_enabled ()) then ()
      else
        (ensure_parent dst;
         remove_file dst;
         ignore (OS.Process.system
           ("ln -s " ^ HolbuildToolchain.quote (absolute_path src) ^ " " ^ HolbuildToolchain.quote dst)))
        handle _ => ()

fun finalize_current_log src NONE = src
  | finalize_current_log src (SOME dst) =
      if not (current_logs_enabled ()) then src
      else (copy_binary src dst; dst) handle _ => src

fun child_log_detail path =
  if file_exists path then
    if HolbuildStatus.json_mode () then
      String.concatWith "\n"
        ["--- child log tail ---",
         tail_text path,
         "--- end child log tail ---"]
    else
      String.concatWith "\n"
        ["--- child log tail ---",
         tail_text path,
         "--- end child log tail ---",
         "child log: " ^ path]
  else if HolbuildStatus.json_mode () then
    "child log was not created"
  else
    "child log was not created: " ^ path

fun echo_child_logs () = env_bool "HOLBUILD_ECHO_CHILD_LOGS" false
val cache_trace = HolbuildStatus.cache_trace

fun hol_run_file_arg stage file =
  if canonical_path (Path.dir file) = canonical_path stage then Path.file file else file

(* The exit status of the latest HOL child, NONE while one is starting.
   exec-action tells a failure of the HOL run itself from an error around
   it, and an OOM kill from another failure, by this. *)
val last_child_status : OS.Process.status option ref = ref NONE

(* When the latest HOL child of run_hol_files_to_log started (ms since the
   epoch), for its holload: when its machine memory reservation was granted,
   so a wait for memory is not HOL's; NONE for a child started otherwise.  A
   load ahead's join moves it past the child's waits for late parents. *)
val last_child_start : LargeInt.int option ref = ref NONE

(* When that child ended, as its parent saw it; NONE until it has. *)
val last_child_end : LargeInt.int option ref = ref NONE

(* How long the children run_hol_files_to_log started have run in all, for
   exec-action's holdriver; NONE once a load ahead's child, started before
   the hol phase, has joined it. *)
val hol_children_ms : LargeInt.int option ref = ref (SOME 0)

(* How many of those children were admitted under machine memory
   reservations, and the milliseconds they waited for it, which their
   holload leaves out: exec-action's holadmit. *)
val hol_children_admitted = ref 0
val hol_children_admission_ms = ref (0 : LargeInt.int)

(* HOL's `use` remembers a source parse error in the heap and, with
   failOnError set as `hol run` sets it, exits with failure after the next
   top-level declaration.  A checkpoint saved after such an error (holbuild
   before 0.13.7 saved them) carries it, so a run from it exits on its first
   declaration before printing anything.
   A failure exit with an empty log is reported with this marker; a death by
   signal (the shell's 128 + n) is not. *)
val hol_silent_exit_marker = "HOL exited without output"

(* A child that dies by signal prints nothing about it, and an OOM kill or a
   kill from outside often leaves a log with nothing after the preload.  The
   failure says how it died, with this marker. *)
val hol_signal_marker = "HOL was killed by signal"

(* The shell running the child reports its death by signal n as 128 + n. *)
fun death_signal status =
  case Posix.Process.fromStatus status of
      Posix.Process.W_SIGNALED s => SOME s
    | Posix.Process.W_EXITSTATUS w =>
        if w > 0w128 then SOME (Posix.Signal.fromWord (SysWord.fromInt (Word8.toInt w - 128))) else NONE
    | _ => NONE

fun signal_text s =
  let
    val names = [(Posix.Signal.kill, "SIGKILL"), (Posix.Signal.term, "SIGTERM"),
                 (Posix.Signal.int, "SIGINT"), (Posix.Signal.segv, "SIGSEGV"),
                 (Posix.Signal.abrt, "SIGABRT"), (Posix.Signal.bus, "SIGBUS")]
    val number = SysWord.fmt StringCvt.DEC (Posix.Signal.toWord s)
  in
    case List.find (fn (signal, _) => signal = s) names of
        SOME (_, name) => number ^ " (" ^ name ^ ")"
      | NONE => number
  end

fun exit_detail status log =
  case death_signal status of
      SOME s => [hol_signal_marker ^ " " ^ signal_text s]
    | NONE =>
        case Posix.Process.fromStatus status of
            Posix.Process.W_EXITSTATUS w =>
              if file_size log = 0 then
                [hol_silent_exit_marker ^ " (exit status " ^ Word8.fmt StringCvt.DEC w ^ ")"]
              else []
          | _ => []

(* build --tool-cache NAME: the name, which exported specs carry, and the
   directory theory children see as HOLBUILD_TOOL_CACHE_DIR, where a tool
   keeps files that live longer than one build. *)
val tool_cache_name : string option ref = ref NONE
val tool_cache_dir : string option ref = ref NONE

(* build --scratch-input FILE, given once or more: files theory children
   read through HOLBUILD_SCRATCH_INPUT, their paths in order, separated by
   ":".  The client's FILEs, which exported specs name by their SHA-256, and
   the paths children see (on a worker, the staged copies).  Nothing keys
   them: what they hold must not change what a build produces. *)
val scratch_input_files : string list ref = ref []
val scratch_input_paths : string list ref = ref []

(* A theory child's source-load context: whether it is a checkpoint target,
   and whether it starts from the base state (cold), the deps heap (deps)
   or a script prefix's checkpoint (prefix). *)
fun source_load_context policy_target start =
  (if policy_target then "target-" else "nontarget-") ^ start

(* A name safe as one path component: a tool cache's, or a file's in it. *)
fun plain_file_name name =
  name <> "" andalso name <> "." andalso name <> ".." andalso
  CharVector.all (fn c => Char.isAlphaNum c orelse c = #"." orelse c = #"_" orelse c = #"-") name

(* The oom_score_adj of theory children (HolbuildToolchain.oom_score_setup),
   best effort: when a host runs out of memory, these bias the kernel, which
   also weighs each process's size, to kill a child loading ahead, which holds
   its loaded heap while it waits, before another theory child, and either
   before exec-action or the worker, which report the kill and retry the
   action. *)
val theory_child_oom_score = 200
val ahead_child_oom_score = 700

fun admission_totals () = (!HolbuildMachineMemory.admissions, !HolbuildMachineMemory.admission_ms)

fun admission_since (count_before, ms_before) =
  let val (count, ms) = admission_totals ()
  in (count - count_before, ms - ms_before) end

fun run_hol_files_to_log_with_failure ready tc load_context oom_score stage workdir context files log_name current_log error_message =
  let
    val log = Path.concat(stage, log_name)
    val file_args = map (hol_run_file_arg workdir) files
    val _ = ensure_parent log
    val _ = create_current_log_link log current_log
    val _ = last_child_status := NONE
    val started = Time.toMilliseconds (Time.now ())
    val _ = last_child_start := SOME started
    val _ = last_child_end := NONE
    (* The child is the only one this process admits meanwhile: a load
       ahead's driver starts none while its child runs. *)
    val before_run = admission_totals ()
    fun start_at_admission () =
      let val (count, ms) = admission_since before_run
      in
        last_child_start := Option.map (fn start => start + ms) (!last_child_start);
        hol_children_admitted := !hol_children_admitted + count;
        hol_children_admission_ms := !hol_children_admission_ms + ms
      end
    val failure_env = "HOLBUILD_EARLY_FAILURE"
    val clear_failure =
      if isSome ready orelse not (isSome (OS.Process.getEnv failure_env)) then []
      else ["-u", failure_env]
    val tool_env =
      clear_failure @
      (case !tool_cache_dir of SOME dir => ["HOLBUILD_TOOL_CACHE_DIR=" ^ dir] | NONE => []) @
      (case !scratch_input_paths of
           [] => []
         | paths => ["HOLBUILD_SCRATCH_INPUT=" ^ String.concatWith ":" paths]) @
      (if timing_source_loads ()
       then ["HOLBUILD_TIMING_SOURCE_LOADS=1", "HOLBUILD_SOURCE_LOAD_CONTEXT=" ^ load_context]
       else []) @
      (if !report_missing_loads then [report_missing_loads_env ^ "=1"] else []) @
      (case ready of SOME path => [failure_env ^ "=" ^ path] | NONE => [])
    val status =
      HolbuildToolchain.run_scored_in_dir_to_file (SOME oom_score) workdir
        ((if null tool_env then [] else "env" :: tool_env) @
         HolbuildToolchain.theory_run_argv tc @ ["--noconfig"] @
         hol_context_args context @ file_args)
        log
      before start_at_admission ()
      handle HolbuildToolchain.Error msg =>
        (start_at_admission ();
         if HolbuildActionSandbox.active () andalso not (!HolbuildActionSandbox.child_completed) then
           raise HolbuildActionSandbox.Error msg
         else raise Error msg)
    val _ = last_child_status := SOME status
    val ended = Time.toMilliseconds (Time.now ())
    val _ = last_child_end := SOME ended
    val _ = hol_children_ms := Option.map (fn ms => ms + (ended - started)) (!hol_children_ms)
    val detail_log = finalize_current_log log current_log
  in
    if HolbuildToolchain.success status then
      if echo_child_logs () then HolbuildStatus.message_stdout (read_text log handle _ => "") else ()
    else
      raise Error (String.concatWith "\n"
        ([error_message] @ exit_detail status log @ [child_log_detail detail_log]))
  end

val run_hol_files_to_log = run_hol_files_to_log_with_failure NONE

fun toolchain_base_context tc = HolState (HolbuildToolchain.base_state tc)

val cache_sml_token = "__HOLBUILD_THEORY_DAT_LOAD__"

fun first_some f values =
  case values of
      [] => NONE
    | x :: xs =>
        case f x of
            SOME y => SOME y
          | NONE => first_some f xs

fun find_substring needle haystack =
  let
    val n = size needle
    val h = size haystack
    fun at i = i + n <= h andalso String.substring(haystack, i, n) = needle
    fun loop i = if i + n > h then NONE else if at i then SOME i else loop (i + 1)
  in
    if n = 0 then NONE else loop 0
  end

fun hol_state_load_failure text =
  Option.isSome (find_substring "Couldn't load HOL base-state" text)

fun selected_hol_state_missing_failure text =
  Option.isSome (find_substring "selected HOL base-state checkpoint is missing" text)

fun holbuild_runtime_missing_failure text =
  Option.isSome (find_substring "Structure (HolbuildRuntime) has not been declared" text)

(* The markers are on the line after the first, where run_hol_files_to_log
   puts them; the child's own output comes later, after
   "--- child log tail ---". *)
fun hol_exit_line marker text =
  case String.fields (fn c => c = #"\n") text of
      _ :: second :: _ =>
        if String.isPrefix marker second then SOME second else NONE
    | _ => NONE

val hol_silent_exit_line = hol_exit_line hol_silent_exit_marker

fun hol_silent_exit_failure text = Option.isSome (hol_silent_exit_line text)

(* Defensive recovery for already-invalid checkpoint artifacts. Holbuild should
   preserve parent/child heap families atomically; this path is not a substitute
   for that invariant. It keeps old/manual/interrupted artifacts from surfacing
   as source proof failures.  A stale/manual checkpoint can load as a valid
   PolyML heap while still missing holbuild's runtime prelude; retry that case
   from a fresh dependency context too.  Other ML static errors are not retried:
   they come from the source run after the checkpoint, and retrying from earlier
   contexts repeats them after discarding valid checkpoints. *)
fun invalid_checkpoint_retryable base_context run_context msg =
  (hol_state_load_failure msg orelse selected_hol_state_missing_failure msg orelse
   holbuild_runtime_missing_failure msg) andalso
  hol_context_path run_context <> hol_context_path base_context

fun theorem_context_path_matches path
      ({context_path, ...} : HolbuildTheoryCheckpoints.checkpoint) =
  path = context_path

fun theorem_failed_prefix_path path
      ({failed_prefix_path, ...} : HolbuildTheoryCheckpoints.checkpoint) =
  path = failed_prefix_path

fun declaration_context_path_matches path ({context_path, ...} : HolbuildTheoryCheckpoints.declaration_checkpoint) =
  path = context_path

fun remove_source_checkpoints_for_deps base deps_key =
  (remove_theorem_checkpoints_for_deps base deps_key;
   remove_declaration_checkpoints_for_deps base deps_key)

fun remove_loaded_checkpoint_descendants base deps_key deps_loaded theorem_checkpoints declaration_checkpoints loaded_path =
  if loaded_path = deps_loaded then
    remove_deps_checkpoint_family base deps_key deps_loaded
  else
    case List.find (theorem_failed_prefix_path loaded_path) theorem_checkpoints of
        SOME checkpoint => remove_checkpoint (#failed_prefix_path checkpoint)
      | NONE =>
          case List.find (theorem_context_path_matches loaded_path) theorem_checkpoints of
              SOME _ => remove_source_checkpoints_for_deps base deps_key
            | NONE =>
                case List.find (declaration_context_path_matches loaded_path) declaration_checkpoints of
                    SOME _ => remove_source_checkpoints_for_deps base deps_key
                  | NONE => remove_checkpoint loaded_path

fun preserve_log src dst =
  if file_exists src then
    (ensure_parent dst; copy_binary src dst; SOME dst)
    handle _ => SOME src
  else NONE

fun preserve_debug_log src dst =
  if file_exists src then
    (ensure_parent dst; copy_binary src dst; SOME dst)
    handle _ => NONE
  else NONE

datatype captured_output = RetainedLog of string | EphemeralSpool of string

fun captured_output_path (RetainedLog path) = path
  | captured_output_path (EphemeralSpool path) = path

fun captured_output_retained (RetainedLog _) = true
  | captured_output_retained (EphemeralSpool _) = false

fun stage_build_output stage = Path.concat(stage, "holbuild-build.log")

fun available_output path = if file_exists path then SOME path else NONE

fun retained_or_ephemeral_output retain src dst =
  if HolbuildStatus.json_mode () then
    if retain then
      case preserve_debug_log src dst of
          SOME path => SOME (RetainedLog path)
        | NONE => Option.map EphemeralSpool (available_output src)
    else Option.map EphemeralSpool (available_output src)
  else Option.map RetainedLog (preserve_log src dst)

fun checkpoint_failure_output log_dir stage =
  retained_or_ephemeral_output
    (HolbuildStatus.retain_debug_artifacts ())
    (stage_build_output stage)
    (current_checkpoint_failure_log log_dir)

fun proof_trace_output log_dir stage =
  retained_or_ephemeral_output
    (HolbuildStatus.retain_debug_artifacts ())
    (stage_build_output stage)
    (current_proof_trace_log log_dir)

val large_log_warning_threshold = 65536

fun retained_log_is_large path = file_size path > Position.fromInt large_log_warning_threshold

fun retained_log_warning path =
  String.concat ["instrumented log warning: log is ", Position.toString (file_size path),
                 " bytes (>64 KiB); do not read the whole log. Use the summary above; ",
                 "only read targeted ranges if explicitly needed.\n"]

(* An action's root is emptied when it ends, and its log goes back as the
   action's log, so a path inside it means nothing to the reader. *)
fun retained_log_reference output =
  if HolbuildStatus.json_mode () orelse HolbuildActionSandbox.active () then ""
  else
    case output of
        SOME (RetainedLog path) =>
          if retained_log_is_large path then
            String.concat [retained_log_warning path, "instrumented log: ", path, "\n"]
          else
            String.concat ["instrumented log: ", path, "\n"]
      | _ => ""

fun captured_output_path_option output = Option.map captured_output_path output

fun captured_output_has_retained_log output =
  not (HolbuildStatus.json_mode ()) andalso
  (case output of SOME captured => captured_output_retained captured | NONE => false)

fun captured_output_debug_artifacts output =
  if not (HolbuildStatus.json_mode () andalso HolbuildStatus.retain_debug_artifacts ()) then
    HolbuildStatus.no_debug_artifacts
  else
    case output of
        SOME (RetainedLog path) => {log = SOME path}
      | _ => HolbuildStatus.no_debug_artifacts

fun error_with_captured_output message output =
  let val artifacts = captured_output_debug_artifacts output
  in
    if HolbuildStatus.debug_artifacts_empty artifacts then Error message
    else ErrorWithDebugArtifacts (message, artifacts)
  end

fun cleanup_json_stage stage =
  if HolbuildStatus.json_mode () then remove_tree stage else ()

fun cache_root () = HolbuildCache.cache_root ()

fun timeout_text NONE = "none"
  | timeout_text (SOME seconds) = Real.toString seconds

val parse_timeout_text = HolbuildTheoryCacheManifest.parse_timeout_text
val timeout_satisfies = HolbuildTheoryCacheManifest.timeout_satisfies

fun cache_timeout_satisfies allow_discrepancy requested built =
  allow_discrepancy orelse timeout_satisfies requested built

fun timeout_min (NONE, timeout) = timeout
  | timeout_min (timeout, NONE) = timeout
  | timeout_min (SOME a, SOME b) = SOME (Real.min(a, b))

fun timeout_equal (NONE, NONE) = true
  | timeout_equal (SOME a, SOME b) = Real.== (a, b)
  | timeout_equal _ = false

val legacy_default_proof_timeout = HolbuildTheoryCacheManifest.legacy_default_proof_timeout

datatype proof_timeout_field =
    ProofTimeoutAbsent
  | ProofTimeoutPresent of real option
  | ProofTimeoutInvalid

fun parse_present_proof_timeout_field prefix line =
  if String.isPrefix prefix line then
    case parse_timeout_text (String.extract(line, size prefix, NONE)) of
        SOME timeout => ProofTimeoutPresent timeout
      | NONE => ProofTimeoutInvalid
  else ProofTimeoutInvalid

fun parse_proof_timeout_field lines field_name =
  let
    val prefix = field_name ^ "="
    val matching_lines = List.filter (String.isPrefix field_name) lines
  in
    case matching_lines of
        [] => ProofTimeoutAbsent
      | [line] => parse_present_proof_timeout_field prefix line
      | _ => ProofTimeoutInvalid
  end

fun proof_timeout_field_satisfies allow_discrepancy requested field =
  case field of
      ProofTimeoutAbsent =>
        cache_timeout_satisfies allow_discrepancy requested legacy_default_proof_timeout
    | ProofTimeoutPresent built =>
        cache_timeout_satisfies allow_discrepancy requested built
    | ProofTimeoutInvalid => false

fun file_hash_matches path hash =
  file_exists path andalso file_hash path = hash
  handle _ => false

fun cache_blob root path =
  let
    val hash = file_hash path
  in
    case HolbuildCache.publish_blob root {hash = hash, src = path} of
        HolbuildCacheBackend.Published => hash
      | HolbuildCacheBackend.AlreadyPresent => hash
      | HolbuildCacheBackend.Conflict detail => raise Error ("could not publish cache blob " ^ hash ^ ": " ^ detail)
      | HolbuildCacheBackend.Skipped => hash
  end

fun extra_blob_role path = "extra:" ^ HolbuildAnalysisProtocol.escape path

fun cache_manifest_text {input_key, sig_hash, sml_hash, dat_hash, trace_hash, extra_hashes,
                         parents, mldeps, proof_timeout} =
  String.concatWith "\n"
    (["holbuild-cache-action-v4",
      "input_key=" ^ input_key,
      "kind=theory",
      "proof-timeout=" ^ timeout_text proof_timeout,
      "load-metadata-v1"] @
     map (fn parent => "parent " ^ parent) parents @
     map (fn dep => "mldep " ^ dep) mldeps @
     ["blob sig " ^ sig_hash,
      "blob sml " ^ sml_hash,
      "blob dat " ^ dat_hash] @
     (case trace_hash of NONE => [] | SOME hash => ["blob trace " ^ hash]) @
     map (fn (path, hash) => "blob " ^ extra_blob_role path ^ " " ^ hash) extra_hashes) ^ "\n"

val cache_manifest_lines = HolbuildTheoryCacheManifest.cache_manifest_lines
val valid_sha1_text = HolbuildTheoryCacheManifest.valid_sha1_text
val transient_stage_mldep = HolbuildTheoryCacheManifest.transient_stage_mldep
val valid_mldep_name = HolbuildTheoryCacheManifest.valid_mldep_name

fun cache_manifest_blobs_from_lines key lines =
  HolbuildTheoryCacheManifest.cache_manifest_blobs_from_lines key lines
  handle HolbuildTheoryCacheManifest.Error msg => raise Error msg

val is_run_manifest = HolbuildTheoryCacheManifest.is_run_manifest
val run_manifest_text = HolbuildTheoryCacheManifest.run_manifest_text

fun run_manifest_outputs key text =
  HolbuildTheoryCacheManifest.run_manifest_outputs key text
  handle HolbuildTheoryCacheManifest.Error msg => raise Error msg

fun transient_stage_mldep_in_manifest text =
  first_some
    (fn line =>
        case String.tokens Char.isSpace line of
            ["mldep", dep] => if transient_stage_mldep dep then SOME dep else NONE
          | _ => NONE)
    (cache_manifest_lines text)

fun drop_cache_manifest_if_unchanged root input_key old_text =
  let
    val dropped = ref false
    fun drop () =
      case HolbuildCache.get_action root input_key of
          SOME current =>
            if current = old_text then
              (HolbuildCache.remove_action root input_key; dropped := true)
            else ()
        | NONE => ()
    val _ = HolbuildCache.with_action_publish_lock_wait root input_key drop
  in
    !dropped
  end

fun transient_cache_manifest_error root input_key manifest manifest_text dep =
  let
    val dropped = drop_cache_manifest_if_unchanged root input_key manifest_text
    val action = if dropped then "; deleted cache manifest" else "; cache manifest not deleted because manifest changed"
  in
    raise Error ("cache manifest contains transient stage mldep: " ^ dep ^ action)
  end

fun cache_manifest_proof_timeout lines =
  HolbuildTheoryCacheManifest.cache_manifest_proof_timeout lines
  handle HolbuildTheoryCacheManifest.Error msg => raise Error msg

fun cache_manifest_proof_timeout_text key text =
  HolbuildTheoryCacheManifest.cache_manifest_proof_timeout_text key text
  handle HolbuildTheoryCacheManifest.Error msg => raise Error msg

(* For picking a remote replica: an entry whose timeout contract cannot be
   read is left to the checks that restore it. *)
fun manifest_timeout_satisfies allow_discrepancy requested text =
  cache_timeout_satisfies allow_discrepancy requested (cache_manifest_proof_timeout (cache_manifest_lines text))
  handle _ => true

fun cache_manifest_contract key text =
  HolbuildTheoryCacheManifest.cache_manifest_contract key text
  handle HolbuildTheoryCacheManifest.Error msg => raise Error msg

val timeout_at_least_as_strong = HolbuildTheoryCacheManifest.timeout_at_least_as_strong

(* A run's entry (kind=run) is compared by its declared outputs. *)
fun cache_manifest_outputs_equal input_key left right =
  if is_run_manifest left orelse is_run_manifest right then
    run_manifest_outputs input_key left = run_manifest_outputs input_key right
  else
    let
      val left_blobs = cache_manifest_blobs_from_lines input_key (cache_manifest_lines left)
      val right_blobs = cache_manifest_blobs_from_lines input_key (cache_manifest_lines right)
    in
      #sig_hash left_blobs = #sig_hash right_blobs andalso
      #sml_hash left_blobs = #sml_hash right_blobs andalso
      #dat_hash left_blobs = #dat_hash right_blobs andalso
      #trace_hash left_blobs = #trace_hash right_blobs andalso
      #extra_hashes left_blobs = #extra_hashes right_blobs
    end

fun cache_manifest_outputs_equal_but_dat input_key left right =
  HolbuildTheoryCacheManifest.cache_manifest_outputs_equal_but_dat input_key left right
  handle HolbuildTheoryCacheManifest.Error msg => raise Error msg

val stronger_but_for_dat = HolbuildTheoryCacheManifest.stronger_but_for_dat

fun cache_entry_usable root input_key text =
  let
    val lines = cache_manifest_lines text
    val _ = cache_manifest_proof_timeout lines
    val {sig_hash, sml_hash, dat_hash, trace_hash, extra_hashes, ...} =
      cache_manifest_blobs_from_lines input_key lines
  in
    HolbuildCache.verify_blob root sig_hash andalso
    HolbuildCache.verify_blob root sml_hash andalso
    HolbuildCache.verify_blob root dat_hash andalso
    (case trace_hash of NONE => true | SOME hash => HolbuildCache.verify_blob root hash) andalso
    List.all (fn (_, hash) => HolbuildCache.verify_blob root hash) extra_hashes
  end
  handle _ => false

fun cache_manifest_output_summary {sig_hash, sml_hash, dat_hash, trace_hash, extra_hashes,
                                   parents, mldeps} =
  String.concat
    ["sig=", sig_hash,
     " sml=", sml_hash,
     " dat=", dat_hash,
     " trace=", Option.getOpt(trace_hash, "none"),
     " extras=", Int.toString (length extra_hashes),
     String.concat (map (fn (path, hash) => " " ^ extra_blob_role path ^ "=" ^ hash) extra_hashes),
     " parents=", Int.toString (length parents),
     " mldeps=", Int.toString (length mldeps)]

fun cache_conflict_warning cache_key manifest_path subject old_manifest new_manifest =
  let
    val old_outputs =
      cache_manifest_blobs_from_lines cache_key (cache_manifest_lines old_manifest)
    val new_outputs =
      cache_manifest_blobs_from_lines cache_key (cache_manifest_lines new_manifest)
  in
    warn (String.concat
      ["cache entry already exists with different outputs for ", subject, ": ", cache_key,
       "\n  existing cache entry: ", manifest_path,
       "\n  existing outputs: ", cache_manifest_output_summary old_outputs,
       "\n  new outputs: ", cache_manifest_output_summary new_outputs])
  end
  handle _ =>
    warn ("cache entry already exists with different outputs for " ^ subject ^ ": " ^ cache_key ^
          "\n  existing cache entry: " ^ manifest_path)

(* The filesystem cache backend verifies the source blob and its materialized
   destination before reporting Hit.  Do not repeat those full-file hashes here:
   cache restoration can otherwise hash each blob four times. *)
fun copy_blob _ root hash dst =
  case HolbuildCache.fetch_blob root {hash = hash, dst = dst} of
      HolbuildCacheBackend.Hit => ()
    | HolbuildCacheBackend.Miss => raise Error ("cache blob missing: " ^ hash)
    | HolbuildCacheBackend.Corrupt detail => raise Error ("cache blob missing or corrupt: " ^ hash ^ " (" ^ detail ^ ")")

fun fs_cache_source cache : HolbuildCacheTransfer.source =
  {get_action = HolbuildFSCacheBackend.get_action cache,
   fetch_blob = HolbuildFSCacheBackend.fetch_blob cache}

(* FITS: as HolbuildFSCacheBackend.put_action_if. *)
fun fs_cache_destination_if fits cache : HolbuildCacheTransfer.destination =
  {has_blob = HolbuildFSCacheBackend.verify_blob cache,
   put_action = HolbuildFSCacheBackend.put_action_if fits cache,
   publish_blob = HolbuildFSCacheBackend.consume_verified_blob cache}

fun fs_cache_destination cache = fs_cache_destination_if (fn () => true) cache

(* The HTTP cache has no compare-and-swap operation.  Re-read after each
   authorized replacement and retry a weaker observation, but retain the
   restore-time compatibility check as the correctness boundary. *)
val remote_theory_publish_attempts = 3

(* Publishes request over the remote's entry for its key as last read, held
   in SEEN, and leaves the entry it reads last there.  A miss is followed by
   a PUT, without another read before it.  FITS_REMOTE_PARENTS says the
   request's .dat records the parents the remote cache holds, as a worker's
   does: then an entry that differs from it only in the .dat is the same
   entry, ranked by its timeout contract.  A client's may record parents it
   built itself, so its .dat is never put over another. *)
fun publish_theory_action_seen fits_remote_parents seen remote (request as {key, text}) =
  let
    val incoming = cache_manifest_contract key text
    val initial_resident = !seen
    fun read () = (seen := HolbuildRemoteCache.get_action remote key; !seen)
    fun conflict detail = HolbuildCacheBackend.Conflict ("remote theory action " ^ key ^ ": " ^ detail)
    fun compatible_contract resident_text =
      let val resident = cache_manifest_contract key resident_text
      in
        if #non_timeout_text resident = #non_timeout_text incoming orelse
           (fits_remote_parents andalso cache_manifest_outputs_equal_but_dat key text resident_text) then
          resident
        else raise Error "resident manifest differs outside proof-timeout"
      end
    fun attempt attempts resident =
      let
        fun retry detail =
          if attempts > 1 then attempt (attempts - 1) (read ())
          else conflict detail
        (* After a write, which may have gone to a later node. *)
        fun verify result =
          case HolbuildRemoteCache.required read of
              NONE => retry "action missing after publication"
            | SOME observed_text =>
                let val observed = compatible_contract observed_text
                in
                  if timeout_at_least_as_strong (#proof_timeout observed) (#proof_timeout incoming) then result
                  else retry "weaker proof-timeout observed after publication"
                end
        fun publish_missing () =
          case HolbuildRemoteCache.publish_action remote request of
              result as HolbuildCacheBackend.Published => verify result
            | result as HolbuildCacheBackend.AlreadyPresent => verify result
            | HolbuildCacheBackend.Conflict detail => retry detail
            | HolbuildCacheBackend.Skipped => HolbuildCacheBackend.Skipped
        fun replace_weaker () =
          case HolbuildRemoteCache.replace_action_unconditionally remote request of
              result as HolbuildCacheBackend.Published => verify result
            | HolbuildCacheBackend.Conflict detail => retry detail
            | result as HolbuildCacheBackend.AlreadyPresent => verify result
            | HolbuildCacheBackend.Skipped => HolbuildCacheBackend.Skipped
      in
        case resident of
            NONE => publish_missing ()
          | SOME resident_text =>
              let val resident = compatible_contract resident_text
              in
                if timeout_at_least_as_strong (#proof_timeout resident) (#proof_timeout incoming) then
                  HolbuildCacheBackend.AlreadyPresent
                else if timeout_at_least_as_strong (#proof_timeout incoming) (#proof_timeout resident) then
                  replace_weaker ()
                else
                  conflict "proof-timeout contracts are incomparable"
              end
      end
    val result = attempt remote_theory_publish_attempts initial_resident
    fun weaker resident_text =
      let val resident = compatible_contract resident_text
      in not (timeout_at_least_as_strong (#proof_timeout resident) (#proof_timeout incoming)) end
      handle Error detail => raise HolbuildRemoteCache.Error detail
           | HolbuildTheoryCacheManifest.Error detail => raise HolbuildRemoteCache.Error detail
    val _ =
      if Option.isSome initial_resident andalso Option.isSome (#proof_timeout incoming) andalso
         (case result of HolbuildCacheBackend.Published => true
                       | HolbuildCacheBackend.AlreadyPresent => true | _ => false) then
        HolbuildRemoteCache.repair_action_replicas remote
          {key = key, text = text, attempts = remote_theory_publish_attempts, should_replace = weaker}
      else ()
  in
    result
  end
  handle e as HolbuildRemoteCache.Unavailable _ => raise e
       | e => HolbuildCacheBackend.Conflict (General.exnMessage e)

(* The result, and, when RESIDENT was NONE, the remote's entry for the key as
   last read, after the PUT.  Over a resident entry, publication may end
   without reading again, and replica repair writes after its last read, so
   then the caller reads itself. *)
fun publish_theory_action fits_remote_parents remote resident request =
  let
    val seen = ref resident
    val result = publish_theory_action_seen fits_remote_parents seen remote request
  in (result, if Option.isSome resident then NONE else !seen) end

fun put_remote_theory_action remote _ (request as {key, ...}) =
  #1 (publish_theory_action false remote (HolbuildRemoteCache.get_action remote key) request)

fun remote_cache_destination remote : HolbuildCacheTransfer.destination =
  (* Publishing also records the blob size needed by action metadata.  A
     remote HEAD alone cannot replace that step. *)
  {has_blob = fn _ => false,
   put_action = put_remote_theory_action remote,
   publish_blob = HolbuildRemoteCache.publish_hashed_blob remote}

(* The blobs an entry names are read as required: the entry can reach the
   backing store before them, leaving them on the writer's node only. *)
fun remote_cache_source_with_action remote key manifest : HolbuildCacheTransfer.source =
  {get_action = fn requested => if requested = key then SOME manifest else HolbuildRemoteCache.get_action remote requested,
   fetch_blob = fn request => HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.fetch_blob remote request)}

(* The keys whose entries this process copied from the remote cache, so that
   restoring one counts as a remote hit. *)
val remote_copied_keys = ref (Redblackset.empty String.compare)
val remote_copied_mutex = Mutex.mutex ()

fun note_remote_copy key =
  (Mutex.lock remote_copied_mutex;
   remote_copied_keys := Redblackset.add (!remote_copied_keys, key);
   Mutex.unlock remote_copied_mutex)

fun copied_from_remote key =
  (Mutex.lock remote_copied_mutex;
   Redblackset.member (!remote_copied_keys, key)
   before Mutex.unlock remote_copied_mutex)

(* The keys of the actions a remote batch this process follows reported
   done: their entries must be in the remote cache, maybe on the finishing
   worker's node only, so they are read as required (HolbuildRemoteCache.
   required).  Kept here, as the threads that restore or prefetch them don't
   carry the caller's intent. *)
val expected_remote_keys = ref (Redblackset.empty String.compare)
val expected_remote_mutex = Mutex.mutex ()

fun expect_remote_entry key =
  (Mutex.lock expected_remote_mutex;
   expected_remote_keys := Redblackset.add (!expected_remote_keys, key);
   Mutex.unlock expected_remote_mutex)

fun remote_entry_expected key =
  (Mutex.lock expected_remote_mutex;
   Redblackset.member (!expected_remote_keys, key)
   before Mutex.unlock expected_remote_mutex)

(* The input keys of the check-only theories this process found to pass:
   those a remote batch it follows reported done, which left no entry to
   restore, and those a check passed here without building, which wrote
   nothing for a later export to find. *)
val checked_verdict_keys = ref (Redblackset.empty String.compare)

fun note_checked_verdict key =
  (Mutex.lock expected_remote_mutex;
   checked_verdict_keys := Redblackset.add (!checked_verdict_keys, key);
   Mutex.unlock expected_remote_mutex)

fun checked_verdict key =
  (Mutex.lock expected_remote_mutex;
   Redblackset.member (!checked_verdict_keys, key)
   before Mutex.unlock expected_remote_mutex)

fun forget_checked_verdicts () =
  (Mutex.lock expected_remote_mutex;
   checked_verdict_keys := Redblackset.empty String.compare;
   Mutex.unlock expected_remote_mutex)

(* The keys of the theories build workers are restoring or building.  A
   prefetch asks before it puts an entry into the local cache, under the
   action publication lock, the lock a restore drops an entry not fitting
   its parents under: a dropped entry put back by a prefetch still in flight
   would stand in the way of the copy the restore takes instead. *)
val demand_keys = ref (Redblackset.empty String.compare)
val demand_keys_mutex = Mutex.mutex ()

fun demand_owns key =
  (Mutex.lock demand_keys_mutex;
   Redblackset.member (!demand_keys, key)
   before Mutex.unlock demand_keys_mutex)

fun with_demand_key key f =
  let
    fun update g = (Mutex.lock demand_keys_mutex; demand_keys := g (!demand_keys); Mutex.unlock demand_keys_mutex)
    fun release () =
      update (fn keys => if Redblackset.member (keys, key) then Redblackset.delete (keys, key) else keys)
  in
    update (fn keys => Redblackset.add (keys, key));
    (f () before release ()) handle e => (release (); raise e)
  end

(* Copies the remote entry for key into the local cache, from the first node
   whose manifest passes `usable`, if FITS () when it puts the manifest (as
   HolbuildFSCacheBackend.put_action_if).  Returns false on a remote miss or
   a skipped put, and raises if the entry is unusable. *)
fun copy_remote_cache_entry_if fits usable root url key =
  let
    val remote = HolbuildRemoteCache.remote url
    val local_cache = HolbuildFSCacheBackend.filesystem root
    fun copy () =
      case HolbuildRemoteCache.get_action_using usable remote key of
          NONE => false
        | SOME manifest =>
            (HolbuildFSCacheBackend.ensure_layout local_cache;
             (* Before the copy, which a build worker may restore as soon as
                its manifest lands. *)
             note_remote_copy key;
             case #action (HolbuildCacheTransfer.copy_entry
                             {source = remote_cache_source_with_action remote key manifest,
                              destination = fs_cache_destination_if fits local_cache,
                              stage_dir = HolbuildFSCacheBackend.blobs_dir local_cache}
                             key) of
                 HolbuildCacheBackend.Skipped => false
               | _ => true)
  in
    if remote_entry_expected key then HolbuildRemoteCache.required copy else copy ()
  end

fun copy_remote_cache_entry_using usable root url key =
  copy_remote_cache_entry_if (fn () => true) usable root url key

fun copy_remote_cache_entry root url key = copy_remote_cache_entry_using (fn _ => true) root url key

fun hydrate_remote_cache_key_using usable root key =
  case HolbuildRemoteCacheConfig.url () of
      NONE => false
    | SOME url =>
        (if copy_remote_cache_entry_using usable root url key then
           (cache_trace ("remote cache hydrated: " ^ key); true)
         else
           (cache_trace ("remote cache miss: " ^ key); false))
        handle e as HolbuildRemoteCache.Unavailable _ => raise e
             | e =>
          (* A full disk is not a miss: the entry would be unusable for any
             key, and a rebuild needs the space too. *)
          if String.isSubstring "No space left on device" (General.exnMessage e) then raise e
          else
            (warn ("remote cache entry unusable for " ^ key ^ ": " ^ General.exnMessage e);
             false)

(* Copies the first replica whose manifest passes USABLE, as a restore would
   take: a weaker one copied here would stand in the restore's way.  A key a
   build worker restores (demand_keys) is left to it. *)
fun prefetch_remote_cache_key usable root url key =
  if demand_owns key orelse Option.isSome (HolbuildCache.get_action root key) then ()
  else if copy_remote_cache_entry_if (fn () => not (demand_owns key)) usable root url key then
    cache_trace ("remote cache prefetched: " ^ key)
  else ()

fun ensure_local_cache_entry_using usable root key =
  case HolbuildCache.get_action root key of
      SOME text =>
        if usable text then SOME text
        else if hydrate_remote_cache_key_using usable root key then HolbuildCache.get_action root key
        else SOME text
    | NONE => if hydrate_remote_cache_key_using usable root key then HolbuildCache.get_action root key else NONE

fun publish_remote_cache_key root key =
  case HolbuildRemoteCacheConfig.url () of
      NONE => ()
    | SOME url =>
        let
          val local_cache = HolbuildFSCacheBackend.filesystem root
          val remote = HolbuildRemoteCache.remote url
          val _ = HolbuildCacheTransfer.copy_entry
                    {source = fs_cache_source local_cache,
                     destination = remote_cache_destination remote,
                     stage_dir = HolbuildFSCacheBackend.blobs_dir local_cache}
                    key
        in
          cache_trace ("remote cache published: " ^ key)
        end
        handle e => warn ("could not publish remote cache entry " ^ key ^ ": " ^ General.exnMessage e)

fun publish_remote_cache_key_if_usable root key =
  case HolbuildCache.get_action root key of
      SOME manifest => if cache_entry_usable root key manifest then publish_remote_cache_key root key else ()
    | NONE => ()

fun cache_warning_subject logical source_file =
  String.concat [logical, " (", source_file, ")"]

(* The caller holds the action publication lock, including for a new entry. *)
fun publish_cache_manifest root cache_key subject staged_sig published_sml staged_dat staged_trace
                           staged_extras cache_parents cache_mldeps proof_timeout =
  let
    val manifest_path = HolbuildCache.action_manifest root cache_key
    val sig_hash = cache_blob root staged_sig
    val sml_hash = cache_blob root published_sml
    val dat_hash = cache_blob root staged_dat
    val trace_hash = Option.map (cache_blob root) staged_trace
    val extra_hashes = map (fn (path, staged) => (path, cache_blob root staged)) staged_extras
    fun manifest_with timeout =
      cache_manifest_text {input_key = cache_key, sig_hash = sig_hash,
                           sml_hash = sml_hash,
                           dat_hash = dat_hash,
                           trace_hash = trace_hash,
                           extra_hashes = extra_hashes,
                           parents = cache_parents,
                           mldeps = cache_mldeps,
                           proof_timeout = timeout}
    val manifest = manifest_with proof_timeout
    val existing = HolbuildCache.get_action root cache_key
    fun write_manifest text = HolbuildCache.write_action root {key = cache_key, text = text}
    fun publish_same_outputs old =
      let val old_timeout = cache_manifest_proof_timeout_text cache_key old
          val best_timeout = timeout_min (old_timeout, proof_timeout)
      in
        if timeout_equal (old_timeout, best_timeout) then HolbuildCache.touch_action root cache_key
        else write_manifest (manifest_with best_timeout)
      end
  in
    case existing of
        SOME old =>
          if old = manifest then HolbuildCache.touch_action root cache_key
          else if cache_entry_usable root cache_key old then
            if cache_manifest_outputs_equal cache_key old manifest then publish_same_outputs old
            else if stronger_but_for_dat cache_key manifest old then write_manifest manifest
            else cache_conflict_warning cache_key manifest_path subject old manifest
          else
            write_manifest manifest
      | NONE => write_manifest manifest
  end

(* False in exec-action, which publishes a build's entry to the remote cache
   itself once it has checked it. *)
val publish_builds_remotely = ref true

fun publish_theory_cache subject input_key proof_timeout staged_sig published_sml staged_dat
                         staged_trace staged_extras {parents, mldeps} =
  let
    val root = cache_root ()
    val _ = HolbuildCache.ensure_layout root
    val cache_mldeps = List.filter (not o transient_stage_mldep) mldeps
    fun publish () =
      publish_cache_manifest root input_key subject staged_sig published_sml staged_dat staged_trace
                             staged_extras parents cache_mldeps proof_timeout
    fun skip_locked_publish () = ()
  in
    (HolbuildCache.with_action_publish_lock root input_key publish skip_locked_publish;
     if !publish_builds_remotely then publish_remote_cache_key_if_usable root input_key else ())
    handle e => warn ("could not publish cache entry: " ^ General.exnMessage e)
  end

(* A generated theory's parents and ML dependencies are names; a resolver
   maps the project's to their object stems and load orders, and the rest stay
   names for HOL to find in its sigobj. *)
fun plan_load_stem plan name =
  Option.map (fn node => (load_stem node, HolbuildBuildPlan.load_order plan node))
             (HolbuildBuildPlan.node_named plan name)

fun stable_generated_mldeps mldeps =
  List.filter (not o transient_stage_mldep) mldeps

fun read_name_report kind path =
  let
    val names = String.tokens (fn c => c = #"\n") (read_text path)
    val _ =
      List.app
        (fn name => if valid_mldep_name name then ()
                    else raise Error ("invalid generated theory " ^ kind ^ ": " ^ name))
        names
  in
    unique_strings names
  end

fun read_generated_load_metadata {parents_report, mldeps_report} =
  {parents = read_name_report "parent" parents_report,
   mldeps = read_name_report "ML dependency" mldeps_report}

fun generated_theory_loads resolve {parents, mldeps} =
  let
    fun load name =
      case resolve name of
          SOME (stem, order) => (order, stem)
        | NONE => (HolbuildBuildPlan.external_load_order name, name)
    val names = map (fn parent => parent ^ "Theory") parents @ stable_generated_mldeps mldeps
  in
    map #2 (HolbuildBuildPlan.sort_by_load_order #1 (unique_by #2 (map load names)))
  end

fun write_local_theory_manifests plan node generated_metadata =
  let
    val {sig_path, sml_path, script_uo, theory_ui, theory_uo, ...} = theory_outputs node
    val theory_loads = generated_theory_loads (plan_load_stem plan) generated_metadata
    val script_loads = manifest_loads plan node
  in
    write_object_manifest theory_ui [sig_path];
    write_object_manifest theory_uo (theory_loads @ [sml_path]);
    write_object_manifest script_uo (script_loads @ [source_file node])
  end

(* Also the theory's checkpoints, unless KEEP_CHECKPOINTS (build
   --no-checkpoint-saves). *)
fun remove_failed_cache_outputs keep_checkpoints project node =
  let
    val {sig_path, sml_path, data_path, script_uo, theory_ui, theory_uo} = theory_outputs node
    val trace_path = drop_suffix ".dat" data_path ^ ".tr.gz"
    (* Invalidate HOL load manifests before removing their targets.  If another
       reader observes the artifact directory while we discard a bad cache entry,
       it should see the theory as unavailable, not a .uo that still points at a
       now-missing generated Theory.sml. *)
    val manifest_paths =
      [script_uo, hfs_remapped_path script_uo,
       theory_ui, hfs_remapped_path theory_ui,
       theory_uo, hfs_remapped_path theory_uo]
    val payload_paths =
      [data_path, hfs_remapped_path data_path,
       sig_path, hfs_remapped_path sig_path,
       sml_path, hfs_remapped_path sml_path,
       trace_path, hfs_remapped_path trace_path]
  in
    List.app remove_file (manifest_paths @ payload_paths);
    if keep_checkpoints then () else remove_checkpoint_family (checkpoint_base project node)
  end

datatype theory_cache_restore = CacheMiss | CacheRestored of real option

val cache_key_role = "source/dependency key"

(* A cache entry's manifest, checked for a restore: no transient stage mldep,
   the declared extra outputs (any, given NONE), a trace when one is required, and a timeout
   contract at least as strict as the one requested.  Raises
   `Error "cache entry not found"` on a miss. *)
fun checked_cache_entry allow_timeout_discrepancy {root, input_key, subject, expected_extra_outputs,
                                                  requested_timeout, require_trace} =
  let
    val manifest = HolbuildCache.action_manifest root input_key
    val manifest_text =
      case ensure_local_cache_entry_using
             (manifest_timeout_satisfies allow_timeout_discrepancy requested_timeout) root input_key of
          SOME text => text
        | NONE => (cache_trace ("cache miss: " ^ subject ^ " " ^ cache_key_role ^ "=" ^ input_key ^ " (no manifest)");
                   raise Error "cache entry not found")
    val _ =
      case transient_stage_mldep_in_manifest manifest_text of
          SOME dep => transient_cache_manifest_error root input_key manifest manifest_text dep
        | NONE => ()
    val manifest_lines = cache_manifest_lines manifest_text
    val blobs as {extra_hashes, trace_hash, ...} = cache_manifest_blobs_from_lines input_key manifest_lines
    val _ =
      case expected_extra_outputs of
          NONE => ()
        | SOME expected =>
            if map #1 extra_hashes = expected then ()
            else raise Error "cache manifest extra outputs do not match the action declaration"
    val _ =
      if require_trace andalso not (Option.isSome trace_hash) then
        raise Error "cache manifest missing blob role: trace"
      else ()
    val proof_timeout = cache_manifest_proof_timeout manifest_lines
    val _ =
      if cache_timeout_satisfies allow_timeout_discrepancy requested_timeout proof_timeout then ()
      else raise Error ("cache entry built with insufficient tactic-timeout contract: built " ^
                        timeout_text proof_timeout ^ ", requested " ^ timeout_text requested_timeout)
  in
    {blobs = blobs, proof_timeout = proof_timeout, manifest_text = manifest_text}
  end

(* Installs a checked cache entry's outputs at the given paths, its extra
   outputs where `extra_destination` puts each declaration, and its load
   manifests with `write_manifests`.  COPY puts a blob at a path, SML_TEXT
   gives the text of the .sml blob, which DST may hold after, OBJECT puts
   an installed file's .hol/objs copy, and REFRESH marks the entry used
   once its blobs are in place.  Returns the entry's proof timeout and the
   .sml text written. *)
fun install_cache_entry {copy, sml_text, object, refresh} input_key subject
                        {blobs = {sig_hash, sml_hash, dat_hash, trace_hash, extra_hashes, parents, mldeps},
                         proof_timeout, manifest_text = _}
                        {outputs = {sig_path, sml_path, data_path}, extra_destination, write_manifests} =
  let
    val trace_path = drop_suffix ".dat" data_path ^ ".tr.gz"
    val _ = copy dat_hash data_path
    val _ = object data_path
    val _ = copy sig_hash sig_path
    val _ = object sig_path
    val text = replace_all cache_sml_token data_path (sml_text sml_hash sml_path)
  in
    write_text sml_path text;
    object sml_path;
    (case trace_hash of
         NONE => ()
       | SOME hash =>
           (copy hash trace_path;
            object trace_path));
    List.app
      (fn (declaration, hash) =>
          let val destination = extra_destination declaration
          in ensure_parent destination; copy hash destination end)
      extra_hashes;
    write_manifests {parents = parents, mldeps = mldeps};
    refresh ();
    cache_trace ("cache hit: " ^ subject ^ " " ^ cache_key_role ^ "=" ^ input_key);
    {proof_timeout = proof_timeout, sml_text = text}
  end

fun materialize_theory_cache keep_checkpoints verify_cache allow_timeout_discrepancy project plan input_key requested_timeout require_trace node =
  let
    val root = cache_root ()
    val subject = logical_name node
    val entry =
      checked_cache_entry allow_timeout_discrepancy
        {root = root, input_key = input_key, subject = subject,
         expected_extra_outputs = SOME (source_extra_output_declarations plan node),
         requested_timeout = requested_timeout, require_trace = require_trace}
    val {sig_path, sml_path, data_path, ...} = theory_outputs node
    val extra_output_paths = source_extra_output_paths plan node
    val _ = claim_extra_outputs project node extra_output_paths
    fun write_manifests metadata =
      (record_materialized_extra_outputs project node extra_output_paths;
       write_local_theory_manifests plan node metadata)
  in
    CacheRestored
      (#proof_timeout
        (install_cache_entry
           {copy = copy_blob verify_cache root,
            sml_text = fn hash => fn dst => (copy_blob verify_cache root hash dst; read_text dst),
            object = fn path => link_or_copy_file path (hfs_remapped_path path),
            (* copy_blob doesn't refresh the blobs it copies. *)
            refresh = fn () => HolbuildCache.touch_action root input_key}
           input_key subject entry
           {outputs = {sig_path = sig_path, sml_path = sml_path, data_path = data_path},
            extra_destination = HolbuildBuildPlan.extra_output_path node,
            write_manifests = write_manifests}))
  end
  handle Error "cache entry not found" => CacheMiss
       | e => (remove_failed_cache_outputs keep_checkpoints project node;
               cache_trace ("cache miss: " ^ logical_name node ^ " " ^
                            cache_key_role ^ "=" ^ input_key ^
                            " (" ^ General.exnMessage e ^ ")");
               warn ("cache entry unusable for " ^ logical_name node ^ ": " ^ General.exnMessage e);
               CacheMiss)

fun metadata_path (project : HolbuildProject.t) node =
  let
    val source = HolbuildBuildPlan.source_of node
    val base = Path.concat(Path.concat(project_artifact_root project, ".holbuild/dep"), #package source)
  in
    Path.concat(base, #relative_path source ^ ".key")
  end

fun clean_theory_node project plan node =
  (clean_registered_extra_outputs project plan node;
   remove_failed_cache_outputs false project node;
   remove_file (metadata_path project node);
   remove_file (HolbuildBuildPlan.dependency_cache_path (HolbuildBuildPlan.source_of node)))

fun theorem_context_path base deps_key proof_engine prefix_hash safe_name =
  Path.concat(theorem_checkpoint_dir base deps_key proof_engine prefix_hash,
              safe_name ^ "_context.save")

val failed_prefix_dir_name = ".failed"

fun failed_prefix_checkpoint_dir base deps_key proof_engine =
  Path.concat(theorem_checkpoint_root base, Path.concat(Path.concat(deps_key, proof_engine), failed_prefix_dir_name))

fun theorem_failed_prefix_path base deps_key proof_engine safe_name =
  Path.concat(failed_prefix_checkpoint_dir base deps_key proof_engine,
              safe_name ^ "_failed_prefix.save")

fun declaration_context_path base deps_key proof_engine prefix_hash safe_name =
  Path.concat(declaration_checkpoint_dir base deps_key proof_engine prefix_hash,
              safe_name ^ "_context.save")

fun discover_theorem_boundaries source_path source_text =
  HolbuildTheorySpans.scan source_path source_text

fun discover_theorem_boundaries_recovering source_path source_text =
  HolbuildTheorySpans.scan_with_recovery source_path source_text
  handle HolbuildTheoryCheckpoints.Error msg => raise Error msg

fun discover_theorem_boundaries_strict source_path source_text =
  HolbuildTheorySpans.scan_strict source_path source_text
  handle HolbuildTheoryCheckpoints.Error msg => raise Error msg

fun discover_termination_diagnostics_strict source_path source_text =
  HolbuildTheorySpans.scan_terminations_strict source_path source_text
  handle HolbuildTheoryCheckpoints.Error msg => raise Error msg

fun discover_boundaries_and_terminations source_path source_text =
  HolbuildTheorySpans.scan_boundaries_and_terminations_recovering_strict source_path source_text
  handle HolbuildTheoryCheckpoints.Error msg => raise Error msg

(* Context checkpoints hold the theorems saved so far, with their recorded
   locations; this names how those were recorded, so that states saved before
   staged scripts carried location pragmas are not resumed. *)
val theorem_location_schema = "source_pragmas_v1"

(* The holbuild sources compiled into a deps_loaded heap: those its preload
   uses before the save (write_preload), with ahead_load_runtime.sml for a
   child that loads ahead (write_ahead_preload).  A resume from the heap
   doesn't compile them again, so its key covers them and only them, and a
   release that changes only other runtime sources keeps every deps heap.
   The preload's and child policy's generated text isn't in a hashed file:
   changing what it leaves in the heap needs a version bump of the
   dependency context keys and of shared_heap_key, whose deps-key a worker
   with early cutoff takes from the remote dependency context. *)
val heap_runtime_source_files =
  HolbuildToolchain.runtime_files @ ["sml/checkpoint_save_runtime.sml", "sml/ahead_load_runtime.sml"]

(* The holbuild sources a theory child loads, directly or through the HOL
   analyser that instruments its script.  Checkpoints above the deps heap
   hold them, so their keys include them, and a worker runs only specs
   exported by holbuild with the same sources. *)
val runtime_source_files =
  heap_runtime_source_files @
  ["sml/proof_runtime.sml", "sml/tactic_compat_runtime.sml", "sml/diagnostic_limits.sml", "sml/deferred_proofs_runtime.sml"] @
  map (fn file => normalize_path (Path.concat("sml/analyser", file)))
      HolbuildHolSharedCache.analyser_source_files

fun runtime_files_identity header files =
  let
    fun line rel =
      rel ^ " " ^ HolbuildHash.file_sha256 (Path.concat(HolbuildRuntimePaths.runtime_root (), rel))
  in
    HolbuildToolchain.hash_text
      (String.concatWith "\n" (header :: map line (sort_strings (unique_strings files))) ^ "\n")
  end

val runtime_identity_memo : string option ref = ref NONE

fun runtime_identity () =
  case !runtime_identity_memo of
      SOME identity => identity
    | NONE =>
        let val identity = runtime_files_identity "holbuild-runtime-v1" runtime_source_files
        in runtime_identity_memo := SOME identity; identity end

val heap_runtime_identity_memo : string option ref = ref NONE

fun heap_runtime_identity () =
  case !heap_runtime_identity_memo of
      SOME identity => identity
    | NONE =>
        let val identity = runtime_files_identity "holbuild-heap-runtime-v5" heap_runtime_source_files
        in heap_runtime_identity_memo := SOME identity; identity end

(* Context checkpoints also hold the theorem numbering HOL assigned so far.
   States saved while termination goals were derived by a second Hol_defn
   carry advanced numbering, so they are not resumed. *)
val termination_goal_schema = "in_tactic_v1"

fun theorem_checkpoint_key {kind, name, safe_name, boundary, deps_key, proof_engine, prefix_hash} =
  HolbuildToolchain.hash_text
    (String.concatWith "\n"
       ["holbuild-theorem-checkpoint-key-v2",
        "kind=" ^ kind,
        "name=" ^ name,
        "safe_name=" ^ safe_name,
        "boundary=" ^ Int.toString boundary,
        "deps_key=" ^ deps_key,
        "proof_engine=" ^ proof_engine,
        "prefix_key=" ^ prefix_hash,
        "theorem_locations=" ^ theorem_location_schema,
        "termination_goals=" ^ termination_goal_schema,
        "runtime=" ^ runtime_identity ()] ^ "\n")

fun declaration_checkpoint_key {name, safe_name, boundary, deps_key, proof_engine, prefix_hash} =
  HolbuildToolchain.hash_text
    (String.concatWith "\n"
       ["holbuild-declaration-checkpoint-key-v1",
        "name=" ^ name,
        "safe_name=" ^ safe_name,
        "boundary=" ^ Int.toString boundary,
        "deps_key=" ^ deps_key,
        "proof_engine=" ^ proof_engine,
        "prefix_key=" ^ prefix_hash,
        "theorem_locations=" ^ theorem_location_schema,
        "termination_goals=" ^ termination_goal_schema,
        "runtime=" ^ runtime_identity ()] ^ "\n")

fun proof_timeout_field proof_timeout = ("proof_timeout", timeout_text proof_timeout)

fun checkpoint_context_ok kind deps_key proof_engine proof_timeout prefix_hash checkpoint_key =
  checkpoint_ok_text kind
    [("deps_key", deps_key),
     ("proof_engine", proof_engine),
     proof_timeout_field proof_timeout,
     ("prefix_key", prefix_hash),
     ("checkpoint_key", checkpoint_key)]

fun theorem_checkpoint_ok kind deps_key proof_engine proof_timeout prefix_hash checkpoint_key =
  checkpoint_context_ok kind deps_key proof_engine proof_timeout prefix_hash checkpoint_key

fun theorem_header_hash source theorem_start tactic_start =
  HolbuildToolchain.hash_text (String.substring(source, theorem_start, tactic_start - theorem_start))

(* Checkpoints save state from running the script up to a boundary.  Besides
   the source prefix, that run may have read the node's extra inputs, so
   their contents are part of the prefix identity, and the theorems it saved
   carry the script's recorded path, so a path other than the package default
   is too.  Without either the key is the plain source prefix hash. *)
fun script_prefix_key NONE NONE source_prefix_hash = source_prefix_hash
  | script_prefix_key inputs_key source_name source_prefix_hash =
      HolbuildToolchain.hash_text
        (String.concat
           (["holbuild-script-prefix-v1\nsource_prefix=", source_prefix_hash, "\n"] @
            (case inputs_key of SOME key => ["extra_inputs=", key, "\n"] | NONE => []) @
            (case source_name of SOME name => ["source_name=", name, "\n"] | NONE => [])))

fun failed_prefix_diagnostic_key proof_engine = proof_engine ^ ":finish_goal_state_v3"
(* Failed-prefix heaps retain the proof runtime and its compiled tactic refs. *)
fun failed_prefix_resume_schema_key proof_engine = proof_engine ^ ":dependency_prefix_history_v4"

fun failed_prefix_ok proof_engine proof_timeout deps_key safe_name pre_hash header_hash =
  checkpoint_ok_text "failed_prefix"
    [("deps_key", deps_key),
     ("proof_engine", proof_engine),
     proof_timeout_field proof_timeout,
     ("safe_name", safe_name),
     ("pre_theorem_key", pre_hash),
     ("header_key", header_hash),
     ("failure_diagnostic_key", failed_prefix_diagnostic_key proof_engine),
     ("resume_schema_key", failed_prefix_resume_schema_key proof_engine),
     ("theorem_locations", theorem_location_schema),
     ("termination_goals", termination_goal_schema),
     ("runtime", runtime_identity ())]

fun nondefault_source_name (action : theory_action) =
  if #source_name action = HolbuildBuildPlan.default_source_name (#package action) (#relative_path action)
  then NONE
  else SOME (#source_name action)

fun theorem_checkpoint_specs proof_engine proof_timeout base deps_key inputs_key source_name source proof_ir_plans (boundaries : HolbuildTheoryCheckpoints.boundary list) =
  let
    (* The hash of the source before each theorem, in one pass over it. *)
    val pre_theorem_hashes =
      HolbuildHash.prefix_sha256s source
        (map (fn ({theorem_start, ...} : HolbuildTheoryCheckpoints.boundary) => theorem_start) boundaries)
    fun pair ((boundary, proof_ir_plan), pre_theorem_hash) =
      let
        val {kind, name, safe_name, theorem_start, theorem_stop, boundary = boundary_pos, tactic_start,
             tactic_end, tactic_text, proof_attrs, prefix_hash = source_prefix_hash} = boundary
        val prefix_hash = script_prefix_key inputs_key source_name source_prefix_hash
        val checkpoint_key = theorem_checkpoint_key {kind = kind, name = name, safe_name = safe_name,
                                                     boundary = boundary_pos, deps_key = deps_key,
                                                     proof_engine = proof_engine,
                                                     prefix_hash = prefix_hash}
        val header_hash = theorem_header_hash source theorem_start tactic_start
        val pre_hash = script_prefix_key inputs_key source_name pre_theorem_hash
      in
        {kind = kind, name = name, safe_name = safe_name, theorem_start = theorem_start,
         theorem_stop = theorem_stop, boundary = boundary_pos,
         tactic_start = tactic_start, tactic_end = tactic_end,
         tactic_text = tactic_text, proof_attrs = proof_attrs,
         prefix_hash = prefix_hash,
         context_path = theorem_context_path base deps_key proof_engine prefix_hash safe_name,
         context_ok = theorem_checkpoint_ok "theorem_context" deps_key proof_engine proof_timeout prefix_hash checkpoint_key,
         failed_prefix_path = theorem_failed_prefix_path base deps_key proof_engine safe_name,
         failed_prefix_ok = failed_prefix_ok proof_engine proof_timeout deps_key safe_name pre_hash header_hash,
         deps_key = deps_key,
         checkpoint_key = checkpoint_key,
         proof_ir_plan = Option.map #1 proof_ir_plan,
         proof_ir_factories = Option.map #2 proof_ir_plan}
      end
  in
    if length proof_ir_plans = length boundaries
    then ListPair.map pair (ListPair.zip (boundaries, proof_ir_plans), pre_theorem_hashes)
    else raise Error "internal error: proof-IR plan count does not match theorem boundary count"
  end

fun declaration_checkpoint_specs proof_engine proof_timeout base deps_key inputs_key source_name source terminations =
  ListPair.map (fn (({name, safe_name, definition_start, boundary, ...} : HolbuildTheoryCheckpoints.termination),
                    source_prefix_hash) =>
          let
            val prefix_hash = script_prefix_key inputs_key source_name source_prefix_hash
            val checkpoint_key = declaration_checkpoint_key {name = name, safe_name = safe_name,
                                                             boundary = boundary, deps_key = deps_key,
                                                             proof_engine = proof_engine,
                                                             prefix_hash = prefix_hash}
          in
            {name = name, safe_name = safe_name,
             definition_start = definition_start, boundary = boundary,
             prefix_hash = prefix_hash,
             context_path = declaration_context_path base deps_key proof_engine prefix_hash safe_name,
             context_ok = checkpoint_context_ok "definition_context" deps_key proof_engine proof_timeout prefix_hash checkpoint_key,
             deps_key = deps_key,
             checkpoint_key = checkpoint_key}
          end)
      (terminations,
       HolbuildHash.prefix_sha256s source
         (map (fn ({boundary, ...} : HolbuildTheoryCheckpoints.termination) => boundary) terminations))

(* What a theory's preload loads, in order, named the same wherever the
   project is checked out. *)
fun preload_order_lines plan node =
  map (fn LoadTheory name => "external_theory " ^ name
        | LoadLibrary name => "external_lib " ^ name
        | LoadObject name => "project_load " ^ name)
      (ordered_loads plan node (fn dep => package dep ^ ":" ^ HolbuildBuildPlan.relative_path dep)
                     (project_preload_deps plan node))

(* The dependency context keyed on the dependencies' input keys.  Remote
   action specs and key dumps use this one: it is known before anything is
   built. *)
fun dependency_input_context_key toolchain_key plan keys node =
  let
    val project_deps = HolbuildBuildPlan.transitive_project_deps plan node
    val project_lines = map (fn dep => "project " ^ HolbuildBuildPlan.key dep ^ " " ^
                                       HolbuildBuildPlan.input_key_for keys dep)
                            project_deps
    (* The plan may be reused with a different input-key map.  Include the
       relevant map entries in the memo discriminator, not just the toolchain:
       their hash, since the plan keeps the discriminator of every node and
       their text lists the node's whole closure. *)
    val context_id = HolbuildToolchain.hash_text (String.concatWith "\n" (toolchain_key :: project_lines))
  in
    case HolbuildBuildPlan.cached_dependency_context_key plan node context_id of
        SOME key => key
      | NONE =>
          let
            val key =
              HolbuildToolchain.hash_text
                (String.concatWith "\n"
                   (* Deps heaps contain the heap runtime, so they are keyed
                      on it.  Artifact action keys don't depend on it. *)
                   (["holbuild-dependency-context-v4",
                     "toolchain_key=" ^ toolchain_key,
                     "runtime=" ^ heap_runtime_identity ()] @ project_lines @ preload_order_lines plan node) ^ "\n")
          in
            HolbuildBuildPlan.remember_dependency_context_key plan node context_id key;
            key
          end
  end

fun metadata_lines text = String.tokens (fn c => c = #"\n") text

fun metadata_value key lines =
  let val prefix = key ^ "="
  in
    first_some (fn line =>
                  if String.isPrefix prefix line then
                    SOME (String.extract(line, size prefix, NONE))
                  else NONE)
               lines
  end

fun checkpoint_ok_matches path fields = HolbuildCheckpointStore.ok_matches warn path fields

fun deps_checkpoint_ok_text deps_key =
  checkpoint_ok_text "deps_loaded" [("deps_key", deps_key)]

fun deps_checkpoint_exists path deps_key =
  checkpoint_ok_matches path [("kind", "deps_loaded"), ("deps_key", deps_key)]

fun checkpoint_timeout_satisfies requested_timeout path =
  case current_metadata (path ^ ".ok") of
      NONE => timeout_satisfies requested_timeout legacy_default_proof_timeout
    | SOME text =>
        proof_timeout_field_satisfies false requested_timeout
          (parse_proof_timeout_field (metadata_lines text) "proof_timeout")

fun theorem_context_checkpoint_exists requested_timeout base checkpoint =
  let val deps_loaded = deps_loaded_path base (#deps_key checkpoint)
  in
    deps_checkpoint_exists deps_loaded (#deps_key checkpoint) andalso
    checkpoint_ok_matches (#context_path checkpoint)
      [("kind", "theorem_context"),
       ("deps_key", #deps_key checkpoint),
       ("prefix_key", #prefix_hash checkpoint),
       ("checkpoint_key", #checkpoint_key checkpoint)] andalso
    checkpoint_timeout_satisfies requested_timeout (#context_path checkpoint)
  end

fun declaration_context_checkpoint_exists requested_timeout base checkpoint =
  let val deps_loaded = deps_loaded_path base (#deps_key checkpoint)
  in
    deps_checkpoint_exists deps_loaded (#deps_key checkpoint) andalso
    checkpoint_ok_matches (#context_path checkpoint)
      [("kind", "definition_context"),
       ("deps_key", #deps_key checkpoint),
       ("prefix_key", #prefix_hash checkpoint),
       ("checkpoint_key", #checkpoint_key checkpoint)] andalso
    checkpoint_timeout_satisfies requested_timeout (#context_path checkpoint)
  end

fun theorem_replay_candidates requested_timeout base checkpoints =
  List.mapPartial
    (fn checkpoint =>
        if theorem_context_checkpoint_exists requested_timeout base checkpoint then
          SOME {boundary = #boundary checkpoint, path = #context_path checkpoint,
                safe_name = #safe_name checkpoint, kind = "theorem-context",
                failure_checkpoints = [#context_path checkpoint]}
        else NONE)
    checkpoints

fun declaration_replay_candidates requested_timeout base checkpoints =
  List.mapPartial
    (fn checkpoint =>
        if declaration_context_checkpoint_exists requested_timeout base checkpoint then
          SOME {boundary = #boundary checkpoint, path = #context_path checkpoint,
                safe_name = #safe_name checkpoint, kind = "definition-context",
                failure_checkpoints = [#context_path checkpoint]}
        else NONE)
    checkpoints

fun replay_candidates requested_timeout base theorem_checkpoints declaration_checkpoints =
  theorem_replay_candidates requested_timeout base theorem_checkpoints @
  declaration_replay_candidates requested_timeout base declaration_checkpoints

fun later_candidate (a, b) = if #boundary a >= #boundary b then a else b

fun best_replay_candidate requested_timeout base theorem_checkpoints declaration_checkpoints =
  case replay_candidates requested_timeout base theorem_checkpoints declaration_checkpoints of
      [] => NONE
    | first :: rest => SOME (List.foldl later_candidate first rest)

fun strict_nonnegative_int_text text =
  size text > 0 andalso List.all Char.isDigit (String.explode text)

fun strict_nonnegative_int text =
  if strict_nonnegative_int_text text then Int.fromString text else NONE

fun failed_prefix_metadata path =
  case current_metadata (path ^ ".meta") of
      NONE => NONE
    | SOME text =>
        let val lines = String.tokens (fn c => c = #"\n") text
            fun value key =
              let val prefix = key ^ "="
              in first_some (fn line =>
                   if String.isPrefix prefix line then SOME (String.extract(line, size prefix, NONE)) else NONE)
                   lines
              end
        in
          case (value "proof_ir_failed_prefix_version", value "step_count", value "prefix_end",
                value "path", value "focus", value "prefix_signature", value "history_count") of
              (SOME version, SOME step_count_text, SOME _, SOME _, SOME _, prefix_signature, SOME _) =>
                if version = "5" then
                  Option.mapPartial
                    (fn step_count =>
                       if step_count = 0 orelse Option.isSome prefix_signature then SOME step_count
                       else NONE)
                    (strict_nonnegative_int step_count_text)
                else NONE
            | _ => NONE
        end

fun without_proof_timeout text =
  String.concatWith "\n"
    (List.filter (fn line => not (String.isPrefix "proof_timeout=" line))
                 (metadata_lines text)) ^ "\n"

fun checkpoint_ok_text_matches_ordered requested_timeout path expected_text =
  checkpoint_exists path andalso
  (case current_metadata (path ^ ".ok") of
       SOME text => without_proof_timeout text = without_proof_timeout expected_text andalso
                    checkpoint_timeout_satisfies requested_timeout path
     | NONE => false)

fun failed_prefix_checkpoint requested_timeout (checkpoint : HolbuildTheoryCheckpoints.checkpoint) =
  if not (null (#proof_attrs checkpoint)) then NONE
  else if checkpoint_ok_text_matches_ordered requested_timeout (#failed_prefix_path checkpoint) (#failed_prefix_ok checkpoint) then
    case failed_prefix_metadata (#failed_prefix_path checkpoint) of
        SOME step_count => SOME {checkpoint = checkpoint, step_count = step_count}
      | NONE => NONE
  else NONE

fun remove_failed_prefix_checkpoint ({failed_prefix_path, ...} : HolbuildTheoryCheckpoints.checkpoint) =
  remove_checkpoint failed_prefix_path

fun remove_failed_prefix_checkpoints checkpoints =
  List.app remove_failed_prefix_checkpoint checkpoints

fun later_failed_prefix_candidate (a, b) =
  if #boundary (#checkpoint a) >= #boundary (#checkpoint b) then a else b

fun best_failed_prefix_checkpoint requested_timeout checkpoints =
  case List.mapPartial (failed_prefix_checkpoint requested_timeout) checkpoints of
      [] => NONE
    | first :: rest => SOME (List.foldl later_failed_prefix_candidate first rest)

datatype force_level = ForceNone | ForceTargets | ForceProject | ForceAll

type build_options = {use_cache : bool, verify_cache : bool, force : force_level, force_targets : string list, checkpoint_targets : string list, check_only_targets : string list, skip_checkpoints : bool, no_checkpoint_saves : bool, checkpoint_seconds : real, proof_steps : bool, new_ir : bool, proof_scope : HolbuildTacticTimeoutPolicy.proof_scope, node_tactic_timeouts : HolbuildTacticTimeoutPolicy.timeouts, heavy_tactic_timeout : real option option, trace_steps : bool, repl_on_failure : bool, emit_output_hashes : bool, allow_cache_timeout_discrepancy : bool, trknl : bool, restore_only : bool, fail_fast : bool, all_checkpoints : bool, promote_preload : bool}

(* checkpoint: the theory restores checkpoints and saves them at all.
   theorem_checkpoints: it also saves them per theorem and definition, and
   on a failed proof.  checkpoint_target: it is one of the build's targets
   (any theory under --all-checkpoints or --repl-on-failure), which saves
   its deps_loaded state and its theorem and definition contexts as it
   runs; any other theory saves only a failed proof's prefix, so a passing
   dependency pays for no checkpoint.  checkpoint_seconds: build's
   --checkpoint-seconds, the least time between two context saves.
   promote_preload: a theory without checkpoints moves a large preload out
   of the heap --max-heap limits (write_plain_preload); only check's
   prebuild asks for it.  check_only: build --check-only runs the theory
   for its verdict alone; it exports nothing, and installs, caches and
   publishes no outputs.  checkpoint_saves: false under build
   --no-checkpoint-saves, which restores checkpoints as checkpoint says but
   saves, removes and publishes none. *)
datatype checkpoint_policy =
  CheckpointPolicy of {checkpoint : bool, theorem_checkpoints : bool, checkpoint_saves : bool, checkpoint_target : bool, checkpoint_seconds : real, proof_steps : bool, new_ir : bool, tactic_timeout : real option, heavy_tactic_timeout : real option, trace_steps : bool, repl_on_failure : bool, trknl : bool, promote_preload : bool, check_only : bool}

val default_checkpoint_seconds = 2.0

val no_checkpoint_policy =
  CheckpointPolicy {checkpoint = false, theorem_checkpoints = false, checkpoint_saves = true, checkpoint_target = false, checkpoint_seconds = default_checkpoint_seconds, proof_steps = false, new_ir = false, tactic_timeout = NONE, heavy_tactic_timeout = NONE, trace_steps = false, repl_on_failure = false, trknl = false, promote_preload = false, check_only = false}

fun checkpoint_enabled (CheckpointPolicy {checkpoint, ...}) = checkpoint
fun theorem_checkpoints_enabled (CheckpointPolicy {theorem_checkpoints, ...}) = theorem_checkpoints
fun checkpoint_saves_enabled (CheckpointPolicy {checkpoint_saves, ...}) = checkpoint_saves
(* Whether the theory saves a failed proof's prefix. *)
fun theorem_saves_enabled policy = theorem_checkpoints_enabled policy andalso checkpoint_saves_enabled policy
(* Whether the theory saves its deps_loaded state, and its theorem and
   definition contexts, as it runs. *)
fun checkpoint_target_enabled (CheckpointPolicy {checkpoint_target, ...}) = checkpoint_target
fun saves_progress policy =
  checkpoint_enabled policy andalso checkpoint_target_enabled policy andalso checkpoint_saves_enabled policy
fun context_checkpoints_enabled policy = theorem_checkpoints_enabled policy andalso saves_progress policy
fun checkpoint_seconds (CheckpointPolicy {checkpoint_seconds, ...}) = checkpoint_seconds
fun proof_steps_enabled (CheckpointPolicy {proof_steps, ...}) = proof_steps
fun proof_ir_enabled (CheckpointPolicy {new_ir, ...}) = new_ir
fun tactic_timeout (CheckpointPolicy {tactic_timeout, ...}) = tactic_timeout
(* The budget of steps naming a heavy automation tactic such as metis_tac
   (proof_runtime.sml's step_budget). *)
fun heavy_tactic_timeout (CheckpointPolicy {heavy_tactic_timeout, ...}) = heavy_tactic_timeout
fun trace_steps (CheckpointPolicy {trace_steps, ...}) = trace_steps
fun repl_on_failure (CheckpointPolicy {repl_on_failure, ...}) = repl_on_failure
fun trknl_enabled (CheckpointPolicy {trknl, ...}) = trknl
fun promotes_preload (CheckpointPolicy {promote_preload, ...}) = promote_preload
fun checks_only (CheckpointPolicy {check_only, ...}) = check_only

(* POLICY restoring and saving no checkpoints. *)
fun without_checkpoints (CheckpointPolicy {checkpoint_saves, checkpoint_target, checkpoint_seconds, proof_steps, new_ir, tactic_timeout, heavy_tactic_timeout, trace_steps, repl_on_failure, trknl, promote_preload, check_only, ...}) =
  CheckpointPolicy {checkpoint = false, theorem_checkpoints = false, checkpoint_saves = checkpoint_saves,
                    checkpoint_target = checkpoint_target, checkpoint_seconds = checkpoint_seconds,
                    proof_steps = proof_steps, new_ir = new_ir, tactic_timeout = tactic_timeout,
                    heavy_tactic_timeout = heavy_tactic_timeout, trace_steps = trace_steps,
                    repl_on_failure = repl_on_failure, trknl = trknl,
                    promote_preload = promote_preload, check_only = check_only}

fun bool_text true = "true"
  | bool_text false = "false"

(* 2: before 0.13.11 a theory's .dat listed its parents in load order, so one
   key could name several outputs, and a cached child could disagree with the
   cached parent under its parent's key.
   3: the hash literal in Theory.sml, which children record for the parent,
   is the digest of the .dat without its proof-dependent parts, not the
   file's SHA-1, so an entry from before disagrees with every child built
   after.
   4: a theory's generated .uo lists its parents and ML dependencies in
   Holmake's load order, not parents by name and then ML dependencies, so a
   dependent's entry from before was built loading them in another order.
   5: 0.14.100 merged DISK_THM into the oracles of a proved theorem that
   uses no theorem from disk, in the hash literal, so an entry from before
   carries another literal than a rebuild of its key: a child restored
   against one misfits the other, and a stronger rebuild can't publish over
   it.  tests/cases/theory-dat-reproducible pins the literal of such a
   theorem with this version, so a digest change must bump it. *)
val theory_manifest_version = "5"

(* Final theory artifacts are semantic products of source bytes, resolved deps,
   toolchain, and declared action policy. Execution strategy is deliberately not
   part of this key: proof_steps/checkpoint/tactic-timeout affect inspectability and
   replay/debug behavior, not the identity of the generated .uo/.ui/.dat bundle.
   Checkpoint files carry their own validity in the filesystem and .ok metadata. *)
fun policy_config_lines _ =
  ["theory_manifest_version=" ^ theory_manifest_version]

(* Runs `work` on each item added, on up to `limit` background threads, in
   the order added; an item added while fewer than `limit` run starts at
   once.  Returns {add, drain, stop}: drain waits for all added work; stop drops
   the items not yet started and waits for those in flight.  Failures are
   silent: for a prefetch, the demand restore of the same key retries and
   reports. *)
fun start_background_pool limit work =
  let
    val front = ref [] and back = ref []
    val active = ref 0
    val stopped = ref false
    val mutex = Mutex.mutex ()
    (* Signalled when the last thread ends. *)
    val idle = ConditionVar.conditionVar ()
    fun with_lock f =
      (Mutex.lock mutex; f () before Mutex.unlock mutex)
      handle e => (Mutex.unlock mutex; raise e)
    fun pop () =
      case !front of
          item :: rest => (front := rest; SOME item)
        | [] =>
            case rev (!back) of
                [] => NONE
              | item :: rest => (front := rest; back := []; SOME item)
    (* A thread ends only once nothing is queued, under the lock add takes,
       so no added item is left behind. *)
    fun worker item =
      ((work item handle _ => ());
       case with_lock (fn () => case pop () of
                                    NONE => (active := !active - 1;
                                             if !active = 0 then ConditionVar.broadcast idle else ();
                                             NONE)
                                  | next => next) of
           SOME next => worker next
         | NONE => ())
    fun add item =
      if with_lock (fn () =>
           if !stopped then false
           else if !active < limit then (active := !active + 1; true)
           else (back := item :: !back; false))
      then ignore (Thread.fork (fn () => worker item, []))
           handle e => (with_lock (fn () => (active := !active - 1;
                                             if !active = 0 then ConditionVar.broadcast idle else ()));
                        raise e)
      else ()
    fun wait_locked () =
      if !active > 0 then (ConditionVar.wait (idle, mutex); wait_locked ()) else ()
    fun wait () = with_lock wait_locked
    fun stop () =
      (with_lock (fn () => (stopped := true; front := []; back := [])); wait ())
  in
    {add = add, drain = wait, stop = stop}
  end

(* Runs work on each of items, up to width at a time, and raises what a
   serial loop would: the failure of the first item that fails.  Items after
   a failed one are skipped if not yet started. *)
fun parallel_all width work items =
  case items of
      [] => ()
    | [item] => work item
    | _ =>
        let
          val failure = ref NONE
          val mutex = Mutex.mutex ()
          fun with_lock f = (Mutex.lock mutex; f () before Mutex.unlock mutex)
          fun after_failure i =
            with_lock (fn () => case !failure of SOME (j, _) => j < i | NONE => false)
          fun note i e =
            with_lock (fn () =>
              case !failure of
                  SOME (j, _) => if j < i then () else failure := SOME (i, e)
                | NONE => failure := SOME (i, e))
          fun run (i, item) = if after_failure i then () else work item handle e => note i e
          val {add, drain, stop} = start_background_pool width run
        in
          (List.app add (ListPair.zip (List.tabulate (length items, fn i => i), items)); drain ())
          handle e => (stop (); raise e);
          case !failure of SOME (_, e) => raise e | NONE => ()
        end

(* The files a node hands its dependents, by role, plus a line for what they
   don't show.  A theory hands over its generated files, its load manifests
   (which carry its ML dependencies), its kernel trace if it has one, and its
   extra outputs.  An ML library's load manifest only names its source, so a
   library's own inputs stand in for its content.  What a dependency loads in
   turn is in the dependent's closure too, with its own digest. *)
fun output_digest_parts toolchain_key plan node =
  let
    (* HOL's loader reads the remapped copies, which are separate files. *)
    fun with_remapped files =
      files @ map (fn (role, path) => ("remapped " ^ role, hfs_remapped_path path)) files
    val extras =
      ListPair.zip (map (fn declaration => "extra " ^ declaration)
                        (source_extra_output_declarations plan node),
                    source_extra_output_paths plan node)
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.TheoryScript =>
          let
            val {sig_path, sml_path, data_path, theory_ui, theory_uo, ...} = theory_outputs node
            val trace_path = drop_suffix ".dat" data_path ^ ".tr.gz"
          in
            ([], with_remapped
                   ([("dat", data_path), ("sig", sig_path), ("sml", sml_path),
                     ("ui", theory_ui), ("uo", theory_uo)] @
                    (if file_exists trace_path then [("trace", trace_path)] else [])) @
                 extras)
          end
      | _ =>
          (["self " ^ HolbuildBuildPlan.self_input_key plan
                        (fn _ => policy_config_lines no_checkpoint_policy) toolchain_key node],
           with_remapped (map (fn path => ("object", path)) (#objects (source_artifacts node))) @
           extras)
  end

(* The SHA-256 of each of PATHS, hashed in chunks run side by side: the
   files are often out of the page cache, and a single process would wait for
   each read in turn. *)
fun files_sha256_in_parallel paths =
  let
    fun chunks [] = []
      | chunks paths =
          let val n = Int.min (256, length paths)
          in List.take (paths, n) :: chunks (List.drop (paths, n)) end
    val chunks = chunks paths
    val hashes = Array.array (length chunks, [])
  in
    parallel_all 8 (fn (i, chunk) => Array.update (hashes, i, HolbuildHash.files_sha256 chunk))
      (ListPair.zip (List.tabulate (length chunks, fn i => i), chunks));
    List.concat (Array.foldr op:: [] hashes)
  end

(* The output digests of NODES, hashing all their files in one batch.  A node
   with a missing output gets none. *)
fun output_digests toolchain_key plan nodes =
  let
    val parts =
      List.mapPartial
        (fn node =>
            let val (lines, files) = output_digest_parts toolchain_key plan node
            in
              if List.all (fn (_, path) => file_exists path) files
              then SOME (node, lines, files)
              else NONE
            end
            handle _ => NONE)
        nodes
    (* A .dat by the hash its children record (hol_dat_hash), the rest by content. *)
    fun is_dat (role, _) = role = "dat" orelse role = "remapped dat"
    val hashes =
      files_sha256_in_parallel
        (List.concat (map (fn (_, _, files) => map #2 (List.filter (not o is_dat) files)) parts))
    fun file_lines [] hashes = ([], hashes)
      | file_lines ((file as (role, path)) :: files) hashes =
          let
            val (hash, hashes) =
              if is_dat file then (hol_dat_hash path, hashes)
              else (hd hashes, tl hashes)
            val (lines, hashes) = file_lines files hashes
          in
            ((role ^ " " ^ hash) :: lines, hashes)
          end
    fun digest [] _ = []
      | digest ((node, lines, files) :: rest) hashes =
          let
            val (file_lines, hashes) = file_lines files hashes
          in
            (node,
             HolbuildToolchain.hash_text
               (String.concatWith "\n" ("holbuild-output-digest-v1" :: lines @ file_lines) ^ "\n")) ::
            digest rest hashes
          end
  in
    digest parts hashes
  end
  handle _ => []

(* Computes and remembers the output digests of NODES; returns them. *)
fun remember_output_digests toolchain_key plan nodes =
  let val digests = output_digests toolchain_key plan nodes
  in
    List.app (fn (node, digest) => HolbuildBuildPlan.remember_output_digest plan node digest) digests;
    digests
  end

(* deps_output_key, with FRESH computing the digests the memo lacks. *)
fun deps_output_key_with fresh plan node =
  let
    val deps = HolbuildBuildPlan.transitive_project_deps plan node
    fun cached dep = HolbuildBuildPlan.cached_output_digest plan dep
    val computed =
      case List.filter (fn dep => not (Option.isSome (cached dep))) deps of
          [] => []
        | missing => fresh missing
    fun digest dep =
      case cached dep of
          SOME digest => SOME digest
        | NONE =>
            Option.map #2
              (List.find (fn (node, _) => HolbuildBuildPlan.key node = HolbuildBuildPlan.key dep) computed)
    fun line dep = Option.map (fn digest => HolbuildBuildPlan.key dep ^ " " ^ digest) (digest dep)
    val lines = map line deps
  in
    if List.all Option.isSome lines then
      SOME (HolbuildToolchain.hash_text
              (String.concatWith "\n" ("holbuild-deps-output-v1" :: map valOf lines) ^ "\n"))
    else NONE
  end

(* A hash of everything NODE loads from its project dependencies: the output
   digest of each node in its closure.  NONE when an output is missing.
   Digests are memoized for the build; build_one forgets a node's digest when
   it finishes, since only then are its outputs final. *)
fun deps_output_key toolchain_key plan node =
  deps_output_key_with (remember_output_digests toolchain_key plan) plan node

(* deps_output_key while some dependencies may still build: their outputs can
   change under it, so it remembers nothing build_one would have to forget. *)
fun probe_deps_output_key toolchain_key plan node =
  deps_output_key_with (output_digests toolchain_key plan) plan node

(* The key of a theory's loaded dependencies (deps_loaded.save and the
   checkpoints above it).  Keyed on what the dependencies produced, so an edit
   that leaves their outputs unchanged keeps the dependents' checkpoints; on
   their input keys when an output is missing. *)
fun dependency_context_key toolchain_key plan keys node =
  case deps_output_key toolchain_key plan node of
      NONE => dependency_input_context_key toolchain_key plan keys node
    | SOME outputs_key =>
        let
          val context_id = "outputs " ^ toolchain_key ^ " " ^ outputs_key
        in
          case HolbuildBuildPlan.cached_dependency_context_key plan node context_id of
              SOME key => key
            | NONE =>
                let
                  val key =
                    HolbuildToolchain.hash_text
                      (String.concatWith "\n"
                         (["holbuild-dependency-context-v5",
                           "toolchain_key=" ^ toolchain_key,
                           "runtime=" ^ heap_runtime_identity (),
                           "deps_output_key=" ^ outputs_key] @ preload_order_lines plan node) ^ "\n")
                in
                  HolbuildBuildPlan.remember_dependency_context_key plan node context_id key;
                  key
                end
        end

fun plain_source_from_checkpoint source_name source_text start_offset =
  String.concat
    [if start_offset <= 0 then ""
     else HolbuildTheoryCheckpoints.generated_code_pragma source_text ^
          checkpoint_save_runtime_line () ^ "\n" ^
          "val _ = HolbuildRuntime.restore_prover();\n",
     HolbuildTheoryCheckpoints.file_pragma source_name,
     HolbuildTheoryCheckpoints.source_line_pragma source_text start_offset,
     String.extract(source_text, Int.max(0, start_offset), NONE)]

fun mentions_at_identifier_start text word =
  let
    fun identifier c = Char.isAlphaNum c orelse c = #"_" orelse c = #"'"
    fun search start =
      let val (prefix, rest) = Substring.position word (Substring.extract (text, start, NONE))
      in
        if Substring.isEmpty rest then false
        else
          let val i = start + Substring.size prefix
          in (i = 0 orelse not (identifier (String.sub (text, i - 1)))) orelse search (i + 1) end
      end
  in
    search 0
  end

(* The base names of the theorems that `Resume` blocks, of KIND and NAME
   each, resume. *)
fun resumed_theorems kinds_names =
  List.mapPartial
    (fn (kind, name) =>
        if kind = "resume" then SOME (Substring.string (#1 (Substring.splitl (fn c => c <> #"[") (Substring.full name))))
        else NONE)
    kinds_names

(* Whether the header of the `Resume` block that starts at THEORY_START in
   SOURCE_TEXT, up to its tactic at TACTIC_START, names `smlname` among its
   attributes, which follow the first `[`.  (The boundary's and the
   checkpoint's name has the attributes stripped, so the header is read
   here.)  A label that merely contains the word counts too, which only
   keeps that proof in place. *)
fun resume_header_names_smlname source_text theorem_start tactic_start =
  tactic_start < theorem_start orelse tactic_start > size source_text orelse
  let
    val header = String.substring (source_text, theorem_start, tactic_start - theorem_start)
  in
    case CharVector.findi (fn (_, c) => c = #"[") header of
        NONE => false
      | SOME (i, _) => mentions_at_identifier_start (String.extract (header, i + 1, NONE)) "smlname"
  end

(* Whether a pipelined build defers the proof TACTIC of a theorem or
   `Resume` block (KIND) named NAME on its own, given the theorems RESUMED
   in the script: see deferred_source.  NAMES_SMLNAME says the block's
   header names `smlname` (resume_header_names_smlname).

   A `Resume` block whose header names `smlname` stays in place, since its
   deferred stub would give `smlname` a theorem the real proof doesn't:
   the stub is an oracle theorem of the goal, whose assumptions include
   the subgoal's, while a proof that doesn't use them has none.  That is
   the only way the stub's extra hypotheses reach the script.  The theorem
   markerLib.resume proves goes to exactly three places: the check that no
   suspendlabel hypothesis of it belongs to a still-suspended theorem
   (which looks only at those hypotheses); build_suspendlabel_thms, which
   discharges the goal's assumptions (so a stub `p |- T` and a real
   `|- T` record the same resumption); and the value of the declaration,
   which the expansion of `Resume` binds to the `smlname` name, or to `_`
   without one.  So without `smlname` the stub's extra hypotheses go no
   further, and HolbuildDeferred accepts a deferred proof whose theorem
   has fewer hypotheses than its goal's assumptions.  Only that Resume
   block stays in place; the other proofs of the theory stay deferred. *)
fun deferrable_proof resumed kind name names_smlname tactic =
  (kind = "resume" orelse (kind = "theorem" andalso not (List.exists (fn r => r = name) resumed))) andalso
  not (kind = "resume" andalso names_smlname) andalso
  not (mentions_at_identifier_start tactic "cheat") andalso
  not (mentions_at_identifier_start tactic "suspend")

fun identifier_char c = Char.isAlphaNum c orelse c = #"_" orelse c = #"'"

(* The offsets in TEXT of the whole identifier WORD, in order. *)
fun identifier_positions text word =
  let
    val n = size word
    fun search start acc =
      let val (prefix, rest) = Substring.position word (Substring.extract (text, start, NONE))
      in
        if Substring.isEmpty rest then rev acc
        else
          let
            val i = start + Substring.size prefix
            val whole =
              (i = 0 orelse not (identifier_char (String.sub (text, i - 1)))) andalso
              (i + n >= size text orelse not (identifier_char (String.sub (text, i + n))))
          in
            search (i + 1) (if whole then i :: acc else acc)
          end
      end
  in
    if n = 0 then [] else search 0 []
  end

fun mentions_identifier text word = not (null (identifier_positions text word))

(* The offset just past the first `Finalise NAME` at the start of a line
   (where HOL's lexer reads one) at or after START in BLANKED
   (HolbuildDependencies.blank_comments_and_strings), if there is one. *)
fun finalise_end blanked name start =
  let
    val word = "Finalise"
    val n = size blanked
    fun skip_space i = if i < n andalso Char.isSpace (String.sub (blanked, i)) then skip_space (i + 1) else i
    fun search start =
      let val (prefix, rest) = Substring.position word (Substring.extract (blanked, start, NONE))
      in
        if Substring.isEmpty rest then NONE
        else
          let
            val i = start + Substring.size prefix
            val j = skip_space (i + size word)
            val stop = j + size name
          in
            if (i = 0 orelse String.sub (blanked, i - 1) = #"\n") andalso
               j > i + size word andalso stop <= n andalso String.substring (blanked, j, size name) = name andalso
               (stop = n orelse not (identifier_char (String.sub (blanked, stop))))
            then SOME stop
            else search (i + 1)
          end
      end
  in
    search start
  end

(* The top-level helpers of SOURCE_TEXT that MENTIONS: each `fun`, `val` or
   `and` at the start of a line whose body, up to the next line that starts
   a declaration, MENTIONS holds of (blanked by
   HolbuildDependencies.blank_comments_and_strings) or mentions such a
   helper. *)
fun top_level_helpers mentions source_text =
  let
    val lines = String.fields (fn c => c = #"\n") (HolbuildDependencies.blank_comments_and_strings source_text)
    fun name_of tok = Substring.string (Substring.takel identifier_char (Substring.full tok))
    fun first_token line =
      if line = "" orelse Char.isSpace (String.sub (line, 0)) then "" else name_of line
    val declarations =
      ["fun", "val", "and", "local", "in", "end", "open", "structure", "signature", "functor",
       "type", "datatype", "exception", "infix", "infixl", "infixr", "nonfix",
       "Theorem", "Triviality", "Resume", "Finalise", "Definition", "Datatype", "Inductive",
       "CoInductive", "Overload", "Type", "Proof", "QED", "Termination", "End"]
    fun starts_declaration line = List.exists (fn d => d = first_token line) declarations
    fun helper_name body =
      case String.tokens Char.isSpace body of
          _ :: "rec" :: name :: _ => name_of name
        | _ :: name :: _ => name_of name
        | _ => ""
    fun defs [] acc = rev acc
      | defs (line :: rest) acc =
          if List.exists (fn k => k = first_token line) ["fun", "val", "and"] then
            let
              fun body [] lines = (rev lines, [])
                | body (l :: ls) lines = if starts_declaration l then (rev lines, l :: ls) else body ls (l :: lines)
              val (bodylines, rest') = body rest [line]
              val text = String.concatWith "\n" bodylines
              val name = helper_name text
            in
              defs rest' (if name = "" orelse name = "_" then acc else (name, text) :: acc)
            end
          else defs rest acc
    val defs = defs lines []
    fun grow found =
      let
        val more =
          List.mapPartial
            (fn (name, body) =>
                if List.exists (fn f => f = name) found then NONE
                else if mentions body orelse List.exists (mentions_identifier body) found then SOME name
                else NONE)
            defs
      in
        if null more then found else grow (more @ found)
      end
  in
    grow []
  end

(* The top-level helpers of SOURCE_TEXT that may suspend a goal or cheat
   (top_level_helpers). *)
fun suspending_helpers source_text =
  top_level_helpers
    (fn body => mentions_at_identifier_start body "suspend" orelse mentions_at_identifier_start body "cheat")
    source_text

(* The markerLib calls that read a suspended theorem or resume one. *)
val lookup_names =
  ["lookup_suspension", "lookup_resumption", "resume", "prim_resume", "set_suspended_goal",
   "prim_set_suspended_goal", "finalise_suspended_thm"]

(* Whether TC's markerLib drops, when a theory is exported, the
   suspensions the theory itself finalised, which deferring a suspend
   and `Resume` group needs (proof_deferrals). *)
fun has_suspension_pruning (tc : HolbuildToolchain.t) =
  String.isSubstring "susp_uptodate" (read_text (Path.concat(#holdir tc, "src/marker/markerLib.sml")))
  handle IO.Io _ => false

(* For a pipelined build of the script SOURCE_TEXT, with BLOCKS its theorem
   and `Resume` blocks in order (OK: whether the block may be deferred at
   all), how each block's proof runs, by the block's theorem_start: see
   deferred_source.

   With GROUPS (the toolchain's markerLib drops the suspensions a theory
   finalises when it exports, so a group's dummy suspensions never reach
   its outline's export), a theorem that the script's `Resume` blocks
   resume and its `Finalise` saves defers with those blocks, as one group:
   if the theorem has one block, every one of its `Resume` blocks names a
   label and lies between the theorem and its `Finalise`, none of the
   blocks mentions `cheat` or names `smlname`, and the source from the
   theorem to its `Finalise` doesn't call markerLib to read or resume a
   suspension (lookup_names), itself or through a top-level helper
   (top_level_helpers), which would see the group's dummies, nor names the
   theorem outside its header, those blocks' headers and the `Finalise`
   (its value there is the stub, which suspends the dummies).  A group's suspended goals are only known once
   it is proved, so outside the proofs of groups that span may not mention
   `suspend` or a helper that may suspend, nor hold a theorem the script
   resumes: a goal suspended there could be one of the group's, under the
   same label, which a build in place rejects.  (HolbuildDeferred fails
   two groups that suspend the same goal.)  Otherwise the theorem stays in place, and its `Resume`
   blocks defer alone (deferrable_proof) unless they mention a helper
   that may suspend (suspending_helpers), whose suspension a deferred
   block would lose. *)
fun proof_deferrals groups source_text
      (blocks : {kind : string, name : string, theorem_start : int, tactic_start : int,
                 tactic_text : string, ok : bool} list) =
  let
    val resumed = resumed_theorems (map (fn {kind, name, ...} => (kind, name)) blocks)
    fun names_smlname {kind, theorem_start, tactic_start, ...} =
      kind = "resume" andalso resume_header_names_smlname source_text theorem_start tactic_start
    fun base name = Substring.string (#1 (Substring.splitl (fn c => c <> #"[") (Substring.full name)))
    fun label name =
      let val (_, rest) = Substring.splitl (fn c => c <> #"[") (Substring.full name)
      in
        if Substring.size rest < 2 then NONE
        else SOME (Substring.string (Substring.slice (rest, 1, SOME (Substring.size rest - 2))))
      end
    val blanked = HolbuildDependencies.blank_comments_and_strings source_text
    val lookup_helpers =
      top_level_helpers (fn body => List.exists (mentions_identifier body) lookup_names) source_text
    fun group (theorem as {theorem_start, name, ...}) =
      let
        (* Whether the source from the theorem to STOP, its `Finalise`,
           names it only in its header, in its `Resume` blocks' HEADERS and
           in the `Finalise`. *)
        fun named_in_headers_only headers stop =
          case map (fn i => theorem_start + i)
                   (identifier_positions (String.substring (blanked, theorem_start, stop - theorem_start)) name) of
              [] => false
            | _ :: rest =>
                List.all (fn p => p = stop - size name orelse
                                  List.exists (fn (a, z) => a <= p andalso p < z) headers) rest
        val resumes = List.filter (fn b => #kind b = "resume" andalso base (#name b) = name) blocks
        val all = theorem :: resumes
        val labels =
          List.foldl (fn (b, acc) =>
                        case label (#name b) of
                            SOME l => if List.exists (fn x => x = l) acc then acc else acc @ [l]
                          | NONE => acc)
                     [] resumes
      in
        case finalise_end blanked name theorem_start of
            NONE => NONE
          | SOME stop =>
              let
                val blanked_span = String.substring (blanked, theorem_start, stop - theorem_start)
              in
                if length (List.filter (fn b => #kind b = "theorem" andalso #name b = name) blocks) = 1 andalso
                   List.all (fn b => #ok b andalso not (names_smlname b) andalso
                                     not (mentions_at_identifier_start (#tactic_text b) "cheat")) all andalso
                   List.all (fn b => Option.isSome (label (#name b)) andalso
                                     #theorem_start b > theorem_start andalso #theorem_start b < stop) resumes andalso
                   not (List.exists (mentions_identifier blanked_span) (lookup_names @ lookup_helpers)) andalso
                   named_in_headers_only (map (fn b => (#theorem_start b, #tactic_start b)) resumes) stop
                then SOME {name = name, labels = labels, resumes = length resumes,
                           start = theorem_start, stop = stop}
                else NONE
              end
      end
    val helpers = suspending_helpers source_text
    fun theorem_of {kind, name, ...} = if kind = "resume" then base name else name
    (* Drops the groups whose span, outside the proofs of the groups kept,
       mentions `suspend` or a helper that may suspend, or holds a theorem
       the script resumes, until none does. *)
    fun separate gs =
      let
        fun grouped b = List.exists (fn g => #name g = theorem_of b) gs
        val proofs =
          List.mapPartial
            (fn b as {tactic_start, tactic_text, ...} =>
                if grouped b then SOME (tactic_start, tactic_start + size tactic_text) else NONE)
            blocks
        fun outside start stop =
          CharVector.tabulate (stop - start, fn i =>
            let val p = start + i
            in if List.exists (fn (a, z) => a <= p andalso p < z) proofs then #" " else String.sub (blanked, p) end)
        fun clear {start, stop, ...} =
          let val text = outside start stop
          in
            not (mentions_at_identifier_start text "suspend") andalso
            not (List.exists (mentions_identifier text) helpers) andalso
            not (List.exists (fn b => #kind b = "theorem" andalso #theorem_start b > start andalso
                                      #theorem_start b < stop andalso not (grouped b) andalso
                                      List.exists (fn r => r = #name b) resumed) blocks)
          end
        val kept = List.filter clear gs
      in
        if length kept = length gs then gs else separate kept
      end
    val grouped =
      if not groups then []
      else separate (List.mapPartial (fn b => if #kind b = "theorem" andalso List.exists (fn r => r = #name b) resumed then group b else NONE) blocks)
    fun deferral (b as {kind, name, tactic_text, ok, ...}) =
      case List.find (fn g => #name g = theorem_of b) grouped of
          SOME {name = g, labels, resumes, ...} =>
            if kind = "theorem" then HolbuildTheoryCheckpoints.DeferGroup {labels = labels, resumes = resumes}
            else HolbuildTheoryCheckpoints.DeferResume {theorem = g, label = valOf (label name)}
        | NONE =>
            if ok andalso deferrable_proof resumed kind name (names_smlname b) tactic_text andalso
               not (kind = "resume" andalso List.exists (mentions_identifier tactic_text) helpers)
            then HolbuildTheoryCheckpoints.Defer
            else HolbuildTheoryCheckpoints.Inline
    val decided = map (fn b => (#theorem_start b, deferral b)) blocks
  in
    fn theorem_start =>
      case List.find (fn (s, _) => s = theorem_start) decided of
          SOME (_, d) => d
        | NONE => HolbuildTheoryCheckpoints.Inline
  end

(* For a pipelined build with GROUPS (proof_deferrals), how the
   instrumented script runs each of CHECKPOINTS, of the script SOURCE_TEXT
   (HolbuildTheoryCheckpoints.instrument).  Only a block with precompiled
   steps defers. *)
fun checkpoint_deferral groups source_text (checkpoints : HolbuildTheoryCheckpoints.checkpoint list) =
  let
    val deferral =
      proof_deferrals groups source_text
        (map (fn {kind, name, theorem_start, tactic_start, tactic_text, proof_ir_factories, ...} =>
                 {kind = kind, name = name, theorem_start = theorem_start, tactic_start = tactic_start,
                  tactic_text = tactic_text, ok = Option.isSome proof_ir_factories})
             checkpoints)
  in
    fn ({theorem_start, ...} : HolbuildTheoryCheckpoints.checkpoint) => deferral theorem_start
  end

(* DEFER_PROOFS: SOME GROUPS when the script is a pipelined build's,
   which defers what proofs it can (proof_deferrals). *)
(* SHARE_FAILED_PREFIX: the script runs from the toolchain's base state with
   no deps heap (proof_runtime.sml). *)
fun instrumented_source defer_proofs policy share_failed_prefix timeout_marker source_name source_text start_offset checkpoints declaration_checkpoints terminations =
  if proof_steps_enabled policy then
    HolbuildTheoryCheckpoints.instrument
      {source = source_text, source_name = source_name, start_offset = start_offset, checkpoints = checkpoints,
       declaration_checkpoints = if context_checkpoints_enabled policy then declaration_checkpoints else [],
       terminations = terminations,
       save_checkpoints = theorem_saves_enabled policy,
       context_checkpoints = context_checkpoints_enabled policy,
       share_failed_prefix = share_failed_prefix,
       checkpoint_seconds = checkpoint_seconds policy,
       tactic_timeout = tactic_timeout policy,
       heavy_tactic_timeout = heavy_tactic_timeout policy,
       timeout_marker = timeout_marker,
       trace_all = trace_steps policy,
       new_ir = proof_ir_enabled policy,
       runtime_installed = false,
       defer = case defer_proofs of
                   SOME groups => checkpoint_deferral groups source_text checkpoints
                 | NONE => (fn _ => HolbuildTheoryCheckpoints.Inline)}
  else plain_source_from_checkpoint source_name source_text start_offset

fun replay_candidate policy base theorem_checkpoints declaration_checkpoints =
  best_replay_candidate (tactic_timeout policy) base theorem_checkpoints declaration_checkpoints

fun source_location_text source_path source_text offset =
  let
    val bounded = Int.min(size source_text, Int.max(0, offset))
    val line = HolbuildTheoryDiagnostics.line_number_at source_text bounded
    val col = HolbuildTheoryDiagnostics.column_number_at source_text bounded
  in
    String.concat [source_path, ":", Int.toString line, ":", Int.toString col]
  end

fun checkpoint_resume_message logical lines =
  HolbuildStatus.message_stdout
    (String.concat ("resuming " ^ logical ^ "\n" :: map (fn line => "  " ^ line ^ "\n") lines))

fun deps_loaded_resume_message logical =
  checkpoint_resume_message logical ["from: deps-loaded checkpoint"]

fun source_context_resume_message logical source_file source_text kind safe_name boundary =
  checkpoint_resume_message logical
    ["from: " ^ kind ^ " checkpoint after " ^ safe_name,
     "continuing at: " ^ source_location_text source_file source_text boundary]

fun failed_prefix_resume_message logical checkpoint step_count =
  checkpoint_resume_message logical
    ["from: failed-prefix checkpoint in " ^ #safe_name checkpoint,
     "restoring proof-ir prefix with " ^ Int.toString step_count ^ " successful leaf steps"]

(* CONTEXTS: whether the resumed run saves theorem and definition contexts:
   not on a failed prefix with no deps_loaded under it, since a context is
   reused only on a current deps_loaded. *)
fun failed_prefix_resume_source policy contexts timeout_marker source_name source checkpoints declaration_checkpoints terminations checkpoint =
  let
    val runtime_config =
      {checkpoint_enabled = theorem_saves_enabled policy,
       context_checkpoints = (contexts andalso context_checkpoints_enabled policy),
       share_failed_prefix = false,
       checkpoint_seconds = checkpoint_seconds policy,
       tactic_timeout = tactic_timeout policy,
       heavy_tactic_timeout = heavy_tactic_timeout policy,
       timeout_marker = SOME timeout_marker,
       trace_all = trace_steps policy,
       new_ir = proof_ir_enabled policy}
    val prelude = HolbuildTheoryCheckpoints.runtime_reinstall_prelude runtime_config
    fun source_slice start stop = String.substring(source, start, stop - start)
    val finish_failed_prefix_call =
      String.concat
        ["HolbuildProofRuntime.finish_failed_prefix ",
         HolbuildToolchain.sml_string (#name checkpoint), " ",
         HolbuildToolchain.sml_string (#tactic_text checkpoint),
         " " ^ HolbuildToolchain.sml_string (#failed_prefix_path checkpoint) ^
         " " ^ HolbuildToolchain.sml_string (#failed_prefix_ok checkpoint)]
    (* "Theorem name[attrs]", "Triviality name": the source up to the colon
       that ends the theorem's header, outside comments and its attribute
       list. *)
    fun header_end i depth =
      if i >= #tactic_start checkpoint then
        raise Error ("no header colon in theorem " ^ #name checkpoint)
      else if HolbuildTheoryCheckpoints.starts_with source i "(*" then
        header_end (HolbuildTheoryCheckpoints.skip_comment source i) depth
      else
        case String.sub(source, i) of
            #"[" => header_end (i + 1) (depth + 1)
          | #"]" => header_end (i + 1) (depth - 1)
          | #":" => if depth = 0 then i else header_end (i + 1) depth
          | _ => header_end (i + 1) depth
    (* A theorem binds the resumed proof through HOL's own `Theorem name[attrs]
       = thm` form, which keeps its attributes ([simp], [local], ...) without
       parsing the statement again after the proof prefix has run. *)
    fun theorem_replay () =
      String.concat
        [HolbuildTheoryCheckpoints.source_line_pragma source (#theorem_start checkpoint),
         source_slice (#theorem_start checkpoint) (header_end (#theorem_start checkpoint) 0),
         " =\n  (", finish_failed_prefix_call, ");\n"]
    fun resume_replay () =
      String.concat
        [HolbuildTheoryCheckpoints.source_line_pragma source (#theorem_start checkpoint),
         source_slice (#theorem_start checkpoint) (#tactic_start checkpoint),
         "(ACCEPT_TAC (", finish_failed_prefix_call, "))",
         source_slice (#tactic_end checkpoint) (#boundary checkpoint),
         "\n"]
    val plan_line =
      case #proof_ir_plan checkpoint of
          SOME expr => "val _ = HolbuildProofRuntime.set_theorem_plan (SOME (" ^ expr ^ "));\n"
        | NONE => "val _ = HolbuildProofRuntime.set_theorem_plan NONE;\n"
    (* The time from the runtime's install to here is the plan's (holplan). *)
    val plan_line = plan_line ^ "val _ = HolbuildProofRuntime.end_gap \"holplan\";\n"
    val replay_block =
      plan_line ^ (if #kind checkpoint = "resume" then resume_replay () else theorem_replay ())
    val suffix =
      HolbuildTheoryCheckpoints.instrument
        {source = source,
         source_name = source_name,
         start_offset = #boundary checkpoint,
         checkpoints = checkpoints,
         declaration_checkpoints = if (contexts andalso context_checkpoints_enabled policy) then declaration_checkpoints else [],
         terminations = terminations,
         save_checkpoints = theorem_saves_enabled policy,
         context_checkpoints = (contexts andalso context_checkpoints_enabled policy),
         share_failed_prefix = false,
         checkpoint_seconds = checkpoint_seconds policy,
         tactic_timeout = tactic_timeout policy,
         heavy_tactic_timeout = heavy_tactic_timeout policy,
         timeout_marker = SOME timeout_marker,
         trace_all = trace_steps policy,
         new_ir = proof_ir_enabled policy,
         (* The prelude installed the proof runtime; the suffix's theorems
            share it with the resumed one. *)
         runtime_installed = true,
         defer = fn _ => HolbuildTheoryCheckpoints.Inline}
  in
    String.concat
      [HolbuildTheoryCheckpoints.generated_code_pragma source, prelude,
       HolbuildTheoryCheckpoints.file_pragma source_name, replay_block, suffix]
  end

datatype failure_repl_checkpoint =
  FailedPrefixRepl of HolbuildTheoryCheckpoints.checkpoint * string
| OtherReplCheckpoint of string * string

fun failure_repl_checkpoint policy theorem_checkpoints failure_checkpoints deps_loaded =
  case best_failed_prefix_checkpoint (tactic_timeout policy) theorem_checkpoints of
      SOME {checkpoint, ...} => SOME (FailedPrefixRepl (checkpoint, #failed_prefix_path checkpoint))
    | NONE =>
        case List.find checkpoint_exists failure_checkpoints of
            SOME path => SOME (OtherReplCheckpoint ("checkpoint", path))
          | NONE => if checkpoint_exists deps_loaded then SOME (OtherReplCheckpoint ("deps-loaded", deps_loaded)) else NONE

fun failure_repl_checkpoint_kind (FailedPrefixRepl _) = "failed-prefix"
  | failure_repl_checkpoint_kind (OtherReplCheckpoint (kind, _)) = kind

fun failure_repl_checkpoint_path (FailedPrefixRepl (_, path)) = path
  | failure_repl_checkpoint_path (OtherReplCheckpoint (_, path)) = path

fun proof_ir_failed_prefix_repl_bootstrap () =
  String.concatWith "\n"
    ["val _ =",
     "  (HolbuildProofRuntime.install_repl_proof_state();",
     "   HolbuildRuntime.print \"holbuild: failed proof state loaded; run p(); or proofManagerLib.p(); to inspect it.\\n\")",
     "  handle e =>",
     "    HolbuildRuntime.print (\"holbuild: could not install failed proof state in proof manager: \" ^ General.exnMessage e ^ \"\\n\");"] ^ "\n"

fun failure_repl_bootstrap_source policy checkpoint =
  case checkpoint of
      FailedPrefixRepl _ => proof_ir_failed_prefix_repl_bootstrap ()
    | OtherReplCheckpoint _ =>
        "val _ = HolbuildRuntime.print \"holbuild: loaded checkpoint has no active proof state.\\n\";\n"

fun write_failure_repl_bootstrap stage policy checkpoint =
  let val path = Path.concat(stage, "holbuild-failure-repl.sml")
  in
    write_text path (failure_repl_bootstrap_source policy checkpoint);
    path
  end

fun run_failure_repl tc policy theorem_checkpoints failure_checkpoints deps_loaded stage =
  if not (repl_on_failure policy) then ()
  else
    case failure_repl_checkpoint policy theorem_checkpoints failure_checkpoints deps_loaded of
        NONE => HolbuildStatus.message_stderr "holbuild: --repl-on-failure requested, but no valid checkpoint is available\n"
      | SOME checkpoint =>
          let
            val kind = failure_repl_checkpoint_kind checkpoint
            val path = failure_repl_checkpoint_path checkpoint
            val bootstrap = write_failure_repl_bootstrap stage policy checkpoint
            val argv = HolbuildToolchain.hol_subcommand_argv tc "repl" @ ["--noconfig", "--holstate", path, bootstrap]
            val _ = HolbuildStatus.message_stderr
                      (String.concat ["holbuild: starting HOL repl from ", kind,
                                      " checkpoint\ncheckpoint: ", path, "\n"])
          in
            ignore (HolbuildToolchain.run_interactive argv)
          end

(* The directory `node`'s script runs from in its action's stage, and the
   extra inputs the action stages, each with its stage path and its file. *)
fun theory_inputs plan node =
  let
    val package_root = #package_root (HolbuildBuildPlan.source_of node)
    (* Where the script is in its package: a script a dependency generates is
       read from the extra-output root, but runs where the package has it. *)
    val relative = HolbuildBuildPlan.relative_path node
    val script_dir =
      if String.isPrefix (normalize_path package_root ^ "/") (normalize_path (source_file node)) orelse
         Path.isAbsolute relative orelse String.isPrefix ".." relative
      then Path.dir (source_file node)
      else Path.dir (Path.concat(package_root, relative))
    val script_rel_dir =
      Path.mkRelative {path = normalize_path script_dir, relativeTo = normalize_path package_root}
    (* The stage mirrors the package layout, and the script runs from its own
       directory in it, so inputs it reaches through ../ stay in the stage. *)
    val stage_script_dir = if String.isPrefix ".." script_rel_dir then "" else script_rel_dir
    fun staged base (rel, abs) =
      {path = if Path.isAbsolute rel then rel
              else normalize_path (if base = "" then rel else Path.concat(base, rel)),
       from = abs}
    (* Manifest inputs are relative to the package root, source ones to the
       script's directory. *)
    fun stage_inputs (decl as (label, _, _)) =
      map (staged (if label = "extra_dep" then "" else stage_script_dir)) (expand_input plan node decl)
    val decls = HolbuildBuildPlan.extra_input_decls plan node
    val manifest_inputs = List.concat (map stage_inputs (List.filter (fn (label, _, _) => label = "extra_dep") decls))
    val source_inputs = List.concat (map stage_inputs (List.filter (fn (label, _, _) => label <> "extra_dep") decls))
  in
    {script_dir = stage_script_dir, inputs = source_inputs @ manifest_inputs}
  end

(* The theory action that builds `node` in action root `root`. *)
fun theory_action root plan keys toolchain_key deps_key node : theory_action =
  let
    val {script_dir = stage_script_dir, inputs} = theory_inputs plan node
    val {sig_path, sml_path, data_path, ...} = theory_outputs node
  in
    {input_key = HolbuildBuildPlan.input_key_for keys node,
     deps_key = deps_key,
     inputs_key = HolbuildBuildPlan.extra_inputs_key plan node,
     package = package node,
     logical = logical_name node,
     relative_path = HolbuildBuildPlan.relative_path node,
     source_file = source_file node,
     source_name = HolbuildBuildPlan.source_name plan node,
     script_dir = stage_script_dir,
     inputs = inputs,
     loads = preload_loads root plan node,
     outputs = {sig_path = root_relative root sig_path,
                sml_path = root_relative root sml_path,
                data_path = root_relative root data_path},
     extra_outputs = source_extra_output_declarations plan node}
  end

fun action_stage root (action : theory_action) =
  let val stage_root = stage_root_at root (#input_key action)
  in
    if #script_dir action = "" then stage_root
    else normalize_path (Path.concat(stage_root, #script_dir action))
  end

fun action_checkpoint_base checkpoint_root (action : theory_action) =
  checkpoint_base_in checkpoint_root (#package action) (#relative_path action)

fun action_outputs root ({outputs = {sig_path, sml_path, data_path}, ...} : theory_action) =
  {sig_path = in_root root sig_path, sml_path = in_root root sml_path,
   data_path = in_root root data_path}

fun store_path store heap sha = Path.concat(Path.concat(store, heap), sha)

(* A name no process, in this container or another, also picks. *)
fun store_temp path =
  HolbuildTempPath.near path ("." ^ LargeInt.toString (Time.toNanoseconds (Time.now ())) ^ ".tmp")

fun touch_dir dir = Posix.FileSys.utime (dir, NONE) handle OS.SysErr _ => ()

(* Only Poly/ML states are linked: the run writes a failed prefix's .meta and
   .prefix in place. *)
fun share_file save src dst = if save then link_or_copy_file src dst else copy_binary src dst

fun store_add store heap {sha, src, save} =
  let
    val _ = lease_store_family store heap
    val dst = store_path store heap sha
  in
    if file_exists dst then ()
    else
      let val tmp = store_temp dst
      in
        (ensure_parent tmp; share_file save src tmp; FS.rename {old = tmp, new = dst})
        handle e => (remove_file tmp; raise e)
      end
  end

val noted_store_mount = ref false

(* A Poly/ML state from the store, hard-linked; across file systems, where a
   store on its own mount puts it, symbolically linked, which is safe while
   this process leases the state's family. *)
fun place_state stored dst =
  (remove_file dst;
   Posix.FileSys.link {old = stored, new = dst}
   handle OS.SysErr (_, err) =>
     if err <> SOME Posix.Error.xdev then copy_binary stored dst
     else
       (if !noted_store_mount then ()
        else (noted_store_mount := true;
              HolbuildStatus.message_stderr
                "holbuild: the checkpoint store is on another file system; linking its states symbolically\n");
        Posix.FileSys.symlink {old = Path.mkAbsolute {path = stored, relativeTo = FS.getDir ()}, new = dst}))

fun saved_parent path = PolyML.SaveState.showParent path handle _ => NONE

(* The theory modules a deps heap saved with saveChildWithModules loads
   (save_deps_checkpoint), by path; none where holbuild can't read them. *)
(* A module file a shared heap may list: not one of a store's control
   files (module_store_unsupported, module_store_base_theories). *)
fun heap_module_name file = plain_file_name file andalso String.isSuffix ".pmo" file

(* Whether PATH is a regular module file directly in STORE. *)
fun store_module_file store path =
  Path.dir path = store andalso heap_module_name (Path.file path) andalso
  (Posix.FileSys.ST.isReg (Posix.FileSys.lstat path) handle OS.SysErr _ => false)

(* Each module with the id the heap requires of it. *)
fun saved_module_ids path =
  case show_module_dependencies of
      NONE => []
    | SOME show => show path

fun saved_modules path = map #2 (saved_module_ids path)

(* The id in a module file's header, which Poly/ML compares with the id a
   heap requires when it opens the file: bytes 36..44 of the version 4
   header (savestate.cpp's ModuleHeader).  One module path can hold modules
   of different ids, written on different hosts.  NONE for any other
   header, which holbuild can't check. *)
val module_header_prefix = "POLYMODU\004\000\000\000\104\000\000\000"

fun module_file_id path =
  let
    val input = BinIO.openIn path
    val header = Byte.bytesToString (BinIO.inputN (input, 44)) before BinIO.closeIn input
                 handle e => (BinIO.closeIn input; raise e)
  in
    if size header = 44 andalso String.isPrefix module_header_prefix header
    then SOME (String.substring (header, 36, 8))
    else NONE
  end
  handle IO.Io _ => NONE

fun module_file_has_id (id, path) =
  case module_file_id path of
      SOME found => found = id
    | NONE => file_exists path

(* The local heap store checks for missing modules and module ids. The
   shared store also has a digest for each module in its heap manifest. *)
fun missing_saved_modules path =
  map #2 (List.filter (not o module_file_has_id) (saved_module_ids path))
  handle e => (warn ("could not list the theory modules of " ^ path ^ ": " ^ General.exnMessage e); [])

(* Whether a run may start from a context or failed-prefix checkpoint.  Saved
   ML state does not include files written by the script, so a theory with
   declared outputs replays the whole script to recreate them in the fresh
   stage; a traced run replays it too. *)
fun resumes_from_checkpoints policy (action : theory_action) =
  null (#extra_outputs action) andalso not (trace_steps policy)

(* What the last theory script written resumes from, as result phases: a
   count of 1 for its kind (failed prefix, theorem or definition context,
   deps heap; none for a fresh preload), the failed prefix's step count,
   the resume point's source offset and, for a failed prefix, a bound on
   the first source byte the edit changed. *)
val resume_steps = ref ([] : (string * LargeInt.int) list)

(* resbyten: the source offset of the first byte where the theorem's tactic
   differs from the prefix the failed-prefix checkpoint at PATH ran (its
   .prefix), or of the prefix's end when the tactic still starts with it,
   so no byte before it changed.  Nothing without a readable .prefix. *)
fun first_changed_byte path (checkpoint : HolbuildTheoryCheckpoints.checkpoint) =
  let
    val ran = read_text (path ^ ".prefix")
    val now = #tactic_text checkpoint
    fun same i = i < size ran andalso i < size now andalso String.sub (ran, i) = String.sub (now, i)
    fun differ i = if same i then differ (i + 1) else i
  in
    [("resbyten", LargeInt.fromInt (#tactic_start checkpoint + differ 0))]
  end
  handle IO.Io _ => []

(* Checkpoints dropped because loading or resuming them failed in the
   child, since the build started: exec-action's rstdropn. *)
val dropped_checkpoints = ref 0

(* Shared checkpoint entries this exec-action published, since the build
   started: a failed action's pubckptn, as it publishes before its result. *)
val published_checkpoints = ref 0

(* What this exec-action's publish did with the host's failed-prefix record
   (record_prefix), reported for a failed action as pubrecwhy: 1 recorded
   the prefix the cache took, 2 recorded the prefix restored unchanged, 3
   removed it as the run passed, 4 removed it as the newest checkpoint is
   no failed prefix, 5 removed it as the cache took no prefix and none was
   restored unchanged, 6 could not write it, 7 recorded the prefix staged
   for an upload after the result, 8 left the record of a run that started
   after this one.  0: no record was considered. *)
val published_record = ref 0

(* When this exec-action started, which every host record it writes says
   (run=): a record written by a run that started later stays. *)
val run_started = ref Time.zeroTime
fun run_stamp t = StringCvt.padLeft #"0" 24 (LargeInt.toString (Time.toNanoseconds t))
(* Whether record TEXT was written by a run that started after this one. *)
fun later_run text =
  List.exists (fn line => String.isPrefix "run=" line andalso
                          String.extract (line, size "run=", NONE) > run_stamp (!run_started))
              (String.tokens (fn c => c = #"\n") text)

(* The blobs a restore took from this host's record (try_record): another
   action's upload of them may have failed, so they count as in the remote
   cache only once a read or a put there says so. *)
val record_blobs = ref ([] : string list)

(* The attempt that record named, if any (a check that answered before its
   upload), whose upload may have been skipped or cut short: the files it
   restored are then published again unless the cache's entry holds them,
   and a record rewritten for them without an upload still names it. *)
val record_attempt = ref (NONE : string option)

(* Whether an upload after the result (PublishStaged) left the staged
   failed prefix's entry in the remote cache: what the worker reports to
   the coordinator as the publication's end. *)
val staged_prefix_published = ref false

(* Entries this exec-action's publish of shared checkpoints read from the
   remote cache, since the build started: a failed action's pubgetn, as it
   publishes before its result.  A passing action publishes after it, off
   the client's path, so its record has none. *)
val publish_remote_reads = ref 0
val publish_remote_reads_mutex = Mutex.mutex ()

(* How often the child, since the build started, failed to load the deps
   heap for a theory module it loads that is missing or has another id:
   exec-action's rstmodrejn. *)
val rejected_heap_modules = ref 0

(* Whether the child, since the action started, gave up the deps heap
   after failing to load it or a module it loads: the retry doesn't run
   on it. *)
val discarded_deps_heap = ref false

fun write_theory_script capture defer_proofs policy root checkpoint_root base_context (action : theory_action) source_text checkpoints declaration_checkpoints terminations script_start preload timeout_marker =
  let
    val _ = resume_steps := []
    val source_name = #source_name action
    val logical = #logical action
    val generated_script = Path.concat (Path.dir script_start, generated_script_file)
    val load_lines = map (theory_load_line root) (#loads action)
  in
  if not (checkpoint_enabled policy) then
    ((if promotes_preload policy then write_promoting_preload else write_plain_preload) load_lines preload;
     write_text generated_script (instrumented_source defer_proofs policy false (SOME timeout_marker) source_name source_text 0 checkpoints [] terminations);
     {context = base_context, files = [preload, script_start], failure_checkpoints = [], failed_prefix_context = NONE})
  else
    let
      val base = action_checkpoint_base checkpoint_root action
      val deps_key = #deps_key action
      val deps_loaded = deps_loaded_path base deps_key
      val deps_ok = deps_checkpoint_ok_text deps_key
      fun ensure_source_checkpoint_parents () =
        if not (theorem_saves_enabled policy) then ()
        else
          (List.app (fn {context_path, failed_prefix_path, ...} =>
                       (ensure_parent context_path; ensure_parent failed_prefix_path))
                    checkpoints;
           List.app (fn {context_path, ...} => ensure_parent context_path) declaration_checkpoints)
      fun run_from_deps_checkpoint () =
        (ensure_source_checkpoint_parents ();
         write_text generated_script (instrumented_source NONE policy false (SOME timeout_marker) source_name source_text 0 checkpoints declaration_checkpoints terminations);
         deps_loaded_resume_message logical;
         resume_steps := [("resdepsn", 1)];
         {context = HolState deps_loaded, files = [script_start], failure_checkpoints = [deps_loaded], failed_prefix_context = NONE})
      (* A theory that isn't a target saves no deps heap: its failed
         prefix, if any, is then a child of the base state. *)
      fun run_from_fresh_preload () =
        ((if checkpoint_saves_enabled policy then remove_deps_checkpoint_descendants base deps_key else ());
         ensure_source_checkpoint_parents ();
         if saves_progress policy then write_preload capture load_lines deps_loaded deps_ok preload
         else write_plain_preload load_lines preload;
         write_text generated_script (instrumented_source NONE policy (not (saves_progress policy)) (SOME timeout_marker) source_name source_text 0 checkpoints declaration_checkpoints terminations);
         {context = base_context, files = [preload, script_start], failure_checkpoints = [], failed_prefix_context = NONE})
      fun run_from_failed_prefix {checkpoint, step_count} =
        let
          val path = #failed_prefix_path checkpoint
          val _ = ensure_source_checkpoint_parents ()
          val contexts = deps_checkpoint_exists deps_loaded deps_key
          val _ = write_text generated_script (failed_prefix_resume_source policy contexts timeout_marker source_name source_text checkpoints declaration_checkpoints terminations checkpoint)
          val _ = failed_prefix_resume_message logical checkpoint step_count
          val _ = resume_steps := [("resfpn", 1), ("resstepn", LargeInt.fromInt step_count),
                                   ("resboundary", LargeInt.fromInt (#boundary checkpoint))] @
                                  first_changed_byte path checkpoint
        in
          {context = HolState path, files = [script_start], failure_checkpoints = [path, deps_loaded], failed_prefix_context = SOME (path, step_count)}
        end
      fun run_from_replay {boundary, path, safe_name, kind, failure_checkpoints} =
        let
          val _ = ensure_source_checkpoint_parents ()
          val _ = write_text generated_script (instrumented_source NONE policy false (SOME timeout_marker) source_name source_text boundary checkpoints declaration_checkpoints terminations)
          val _ = source_context_resume_message logical (#source_file action) source_text kind safe_name boundary
          val _ = resume_steps := [("resctxn", 1), ("resboundary", LargeInt.fromInt boundary)]
        in
          {context = HolState path, files = [script_start], failure_checkpoints = failure_checkpoints @ [deps_loaded], failed_prefix_context = NONE}
        end
      fun failed_prefix_at_least_as_late failed NONE = true
        | failed_prefix_at_least_as_late failed (SOME replay) =
            #boundary (#checkpoint failed) >= #boundary replay
      val resumes = resumes_from_checkpoints policy action
      val failed_prefix =
        if resumes andalso proof_steps_enabled policy then
          best_failed_prefix_checkpoint (tactic_timeout policy) checkpoints
        else NONE
      val replay = if resumes then replay_candidate policy base checkpoints declaration_checkpoints else NONE
    in
      case failed_prefix of
          SOME failed =>
            if failed_prefix_at_least_as_late failed replay then run_from_failed_prefix failed
            else (case replay of SOME replay' => run_from_replay replay' | NONE => run_from_failed_prefix failed)
        | NONE =>
            case replay of
                SOME replay' => run_from_replay replay'
              | NONE =>
                  if deps_checkpoint_exists deps_loaded deps_key then run_from_deps_checkpoint ()
                  else run_from_fresh_preload ()
    end
  end

(* The diagnostic of a theory script that failed, from its build's output:
   where in the script it failed, the goal state, and what HOL said.
   BOUNDARIES are where the script's theorems are. *)
fun failure_detail policy source_file source_text boundaries termination_diagnostics failure_output msg =
  let
    val failure_output_path = captured_output_path_option failure_output
    val goal_state =
      Option.mapPartial
        (HolbuildTheoryDiagnostics.summarize_goal_state_with_log_reference
           (captured_output_has_retained_log failure_output))
        failure_output_path
    val plan_position = Option.mapPartial HolbuildTheoryDiagnostics.plan_position_summary failure_output_path
    val trace_context = if trace_steps policy then Option.mapPartial HolbuildTheoryDiagnostics.summarize_trace_steps failure_output_path else NONE
    val static_error = Option.mapPartial (fn path => HolbuildTheoryDiagnostics.static_error_summary source_file source_text (String.fields (fn c => c = #"\n") (read_text path))) failure_output_path
    val source_context = Option.mapPartial
      (HolbuildTheoryDiagnostics.summarize_failed_fragment_source
         source_file source_text boundaries termination_diagnostics)
      failure_output_path
    val termination_context =
      Option.mapPartial
        (HolbuildTheoryDiagnostics.summarize_termination_goal_source
           source_file source_text termination_diagnostics)
        failure_output_path
    val child_failure =
      if Option.isSome static_error then NONE
      else Option.mapPartial HolbuildTheoryDiagnostics.child_failure_summary failure_output_path
    val fallback =
      if Option.isSome child_failure then ""
      else
        case String.fields (fn c => c = #"\n") msg of
            [] => "hol run failed while building theory script\n"
          | first :: _ =>
              first ^ "\n" ^
              (case hol_silent_exit_line msg of SOME line => line ^ "\n" | NONE => "")
  in
    String.concat
      [case trace_context of NONE => "" | SOME text => text,
       case static_error of NONE => "" | SOME text => text,
       case source_context of NONE => "" | SOME text => text,
       case termination_context of NONE => "" | SOME text => text,
       case plan_position of NONE => "" | SOME text => text,
       case goal_state of NONE => "" | SOME text => text,
       case child_failure of NONE => fallback | SOME text => text,
       case hol_exit_line hol_signal_marker msg of NONE => "" | SOME line => line ^ "\n",
       retained_log_reference failure_output]
  end

(* Runs a theory action in action root `root`: stages its inputs, runs HOL,
   installs the theory's outputs under `root` and, when `cache_allowed`,
   publishes them to the cache.  Returns the generated theory's load metadata,
   and leaves the stage, which holds the declared extra outputs, to the
   caller. *)
(* Puts a theory build's outputs, staged in STAGE, where the build plan
   wants them, and publishes them to the cache when CACHE_ALLOWED. *)
fun install_theory_stage check_cancelled cache_allowed policy {stage, logical, source_file, input_key, outputs,
                                                              staged_extra_outputs, generated_metadata, log_dir} =
  let
    val {sig_path, sml_path, data_path} = outputs
    val staged_sig = staged_theory_file stage logical ".sig"
    val staged_sml = staged_theory_file stage logical ".sml"
    val staged_dat = staged_theory_file stage logical ".dat"
    val staged_trace = staged_theory_file stage logical ".tr.gz"
    val trace_path = drop_suffix ".dat" data_path ^ ".tr.gz"
    val _ =
      if trknl_enabled policy then
        if file_exists staged_trace then
          (copy_binary staged_trace trace_path;
           link_or_copy_file trace_path (hfs_remapped_path trace_path))
        else raise Error ("tracing kernel did not produce expected proof trace: " ^ staged_trace)
      else ()
    val _ = copy_binary staged_dat data_path
    val _ = link_or_copy_file data_path (hfs_remapped_path data_path)
    val _ = copy_binary staged_sig sig_path
    val _ = link_or_copy_file sig_path (hfs_remapped_path sig_path)
    val dat_replacements = stage_dat_replacements stage logical data_path
    val _ = copy_rewriting_path {src = staged_sml, dst = sml_path,
                                 replacements = dat_replacements}
    val _ = link_or_copy_file sml_path (hfs_remapped_path sml_path)
    val _ = check_cancelled ()
    val _ =
      if cache_allowed then
        detail_time_phase "build.exec.publish_cache"
          (fn () => publish_theory_cache (cache_warning_subject logical source_file)
                                      input_key
                                      (tactic_timeout policy)
                                      staged_sig sml_path staged_dat
                                      (if trknl_enabled policy then SOME staged_trace else NONE)
                                      staged_extra_outputs generated_metadata)
      else ()
  in
    remove_file (current_checkpoint_failure_log log_dir)
  end

(* The files of a theory child's stage that don't depend on its parents'
   outputs: the extra inputs, the child policy, the script's start mark and
   the theory exporter. *)
fun prepare_theory_stage speculative check_only tc root (action : theory_action) =
  let
    val stage_root = stage_root_at root (#input_key action)
    val stage = action_stage root action
    fun stage_input {path, from} =
      let val dst = normalize_path (in_root stage_root path)
      in ensure_parent dst; copy_binary from dst end
  in
    remove_tree stage_root;
    ensure_dir stage;
    (* HOL exports the theory into .hol/objs and reports any failure to
       create that directory, a full disk included, as a path that "already
       exists but is not a directory"; created here, a full disk fails the
       export's own writes, which name it.  Unlike ensure_dir, mkDir raises
       what stops it, and the stage was just emptied. *)
    FS.mkDir (Path.concat(stage, ".hol"));
    FS.mkDir (Path.concat(stage, ".hol/objs"));
    (* Extra inputs go in first, so holbuild's own files overwrite any
       input staged at the same path. *)
    List.app stage_input (#inputs action);
    write_child_policy_with {module_cache = not speculative orelse HolbuildActionSandbox.active ()} tc
      (Path.concat(stage, "holbuild-child-policy.sml"));
    write_theory_script_start (Path.concat(stage, script_start_file)) (#source_file action);
    write_theory_exporter
      {sig_path = staged_theory_file stage (#logical action) ".sig",
       path = Path.concat(stage, "holbuild-export-theory.sml"),
       parents_report = SOME (Path.concat(stage, "holbuild-theory-parents.txt")),
       mldeps_report = SOME (Path.concat(stage, "holbuild-theory-mldeps.txt")),
       pipelined = speculative, check_only = check_only}
  end

(* Set for the next run_theory_action on the same thread: the theory child
   exec-action or a local pipelined build started ahead of the action's
   parents, which the run joins instead of starting one, once it has written
   the preload and the script the child evaluates next.  Per thread, as a
   local build runs several. *)
val attached_child_tag : (unit -> unit) option Universal.tag = Universal.tag ()

fun set_attached_child join = Thread.setLocal (attached_child_tag, join)

fun take_attached_child () =
  Option.join (Thread.getLocal attached_child_tag) before set_attached_child NONE

(* Set by a local build (build_theory) for its theory's runs on the same
   thread: what to do before a child that preloads the theory's
   dependencies afresh, its first run's or a retry's. *)
val fresh_preload_fill_tag : (unit -> unit) option Universal.tag = Universal.tag ()

fun fill_before_fresh_preload () =
  Option.app (fn fill => fill ()) (Option.join (Thread.getLocal fresh_preload_fill_tag))

(* exec-action --share-heaps: whether a theory run's preload hands the deps
   heap it saves to the parent before the script runs, and the SHA-256 the
   parent took, the only deps heap of the action's own it publishes. *)
val capture_deps_heap = ref false
val captured_deps_heap = ref (NONE : string option)

(* Whether a preload of the action saved a deps heap and asked for its
   capture, whether or not the capture then succeeded. *)
val preloaded_deps_heap = ref false

(* The theory modules the captured heap loads, linked from the host's store
   into a private directory when the preload saved it, with the ids it
   requires: the publication uploads these, as a restore may later replace
   a module in the store (fetch_heap_modules). *)
val captured_heap_modules = ref (NONE : {dir : string, modules : (string * string) list} option)

fun drop_heap_snapshot () =
  case !captured_heap_modules of
      SOME {dir, ...} => (captured_heap_modules := NONE; HolbuildRemoveTree.remove_untrusted dir)
    | NONE => ()

(* Links the modules of HEAP, all in STORE, into a new directory there; NONE
   if the heap names a file outside the store, which isn't published, or
   one the store no longer has with the id the heap requires. *)
fun snapshot_heap_modules store heap =
  let val modules = saved_module_ids heap
  in
    case List.find (fn (_, path) => not (store_module_file store path)) modules of
        SOME (_, path) =>
          (warn ("not sharing the deps-loaded heap: " ^
                 (if Path.dir path = store andalso heap_module_name (Path.file path)
                  then "its theory module " ^ Path.file path ^ " is gone"
                  else "it loads " ^ path ^ ", outside the theory module store"));
           NONE)
      | NONE =>
      let
        val dir = store_temp (Path.concat (store, ".heap-snapshot"))
        val linked =
          (ensure_dir dir;
           map (fn (id, path) =>
                  let val copy = Path.concat (dir, Path.file path)
                  in Posix.FileSys.link {old = path, new = copy}; (id, copy) end)
               modules)
          handle e => (HolbuildRemoveTree.remove_untrusted dir; raise e)
      in
        case List.find (not o module_file_has_id) linked of
            NONE => SOME {dir = dir, modules = linked}
          | SOME (_, copy) =>
              (warn ("not sharing the deps-loaded heap: its theory module " ^ Path.file copy ^
                     " was replaced by one of another id");
               HolbuildRemoveTree.remove_untrusted dir;
               NONE)
      end
  end

(* Tests hold a step at a point while the environment variable VAR names
   a directory: its "reached" is written, then its "release" awaited. *)
fun test_pause var =
  case OS.Process.getEnv var of
      NONE => ()
    | SOME dir =>
        let
          val release = Path.concat (dir, "release")
          fun wait () =
            if file_exists release then () else (OS.Process.sleep (Time.fromMilliseconds 10); wait ())
        in
          write_text (Path.concat (dir, "reached")) ""; wait ()
        end

(* A module id as the preload lists it (write_preload). *)
fun module_id_hex id =
  String.concat (map (fn c => StringCvt.padLeft #"0" 2 (Int.fmt StringCvt.HEX (ord c))) (explode id))

(* Runs F, the theory child's run, taking the deps heap when the preload
   asks (write_preload): its SHA-256, if it is a plain file, goes in
   captured_deps_heap, its modules in STORE in captured_heap_modules, and
   removing the request lets the child go on.  Only the first request
   counts: script code could write the next. *)
fun with_deps_heap_capture store deps_loaded f =
  let
    val request = deps_heap_capture_request deps_loaded
    val mutex = Mutex.mutex ()
    val finished = ref false
    fun locked g = (Mutex.lock mutex; g () before Mutex.unlock mutex)
    fun requested () = FS.access (request, []) handle OS.SysErr _ => false
    fun plain_file path = Posix.FileSys.ST.isReg (Posix.FileSys.lstat path) handle OS.SysErr _ => false
    fun heap_sha () =
      if plain_file deps_loaded then SOME (HolbuildHash.file_sha256 deps_loaded) else NONE
      handle e => (warn ("could not hash the deps-loaded heap: " ^ General.exnMessage e); NONE)
    fun snapshot () =
      snapshot_heap_modules store deps_loaded
      handle e => (warn ("could not link the deps-loaded heap's theory modules: " ^ General.exnMessage e); NONE)
    val refused = deps_heap_refused_modules deps_loaded
    (* A heap that requires a module HOL refused isn't shared: its
       theory's module in the store is another, or will be. *)
    fun requires_refused () =
      file_exists refused andalso
      let val ids = String.tokens Char.isSpace (read_text refused)
      in List.exists (fn (id, _) => List.exists (fn r => r = module_id_hex id) ids) (saved_module_ids deps_loaded)
      end
    (* Whatever fails, the request goes, so the child goes on.  Tests hold
       it (HOLBUILD_TEST_CAPTURE_PAUSE) to change the heap's modules after
       the preload saved it. *)
    fun take () =
      ((preloaded_deps_heap := true;
        test_pause "HOLBUILD_TEST_CAPTURE_PAUSE";
        if requires_refused () then
          warn "not sharing the deps-loaded heap: it requires a theory module HOL refused"
        else
          (captured_deps_heap := heap_sha ();
           if Option.isSome (!captured_deps_heap) then
             (captured_heap_modules := snapshot ();
              if Option.isSome (!captured_heap_modules) then ()
              else captured_deps_heap := NONE)
           else ()))
       handle e =>
         (warn ("not sharing the deps-loaded heap: " ^ General.exnMessage e);
          captured_deps_heap := NONE;
          drop_heap_snapshot () handle _ => ());
      remove_file refused handle _ => ();
      remove_file request handle _ => ())
    fun watch () =
      if locked (fn () => !finished) then ()
      else if requested () then take ()
      else (OS.Process.sleep (Time.fromMilliseconds 10); watch ())
    val _ = captured_deps_heap := NONE
    val _ = drop_heap_snapshot ()
    val watcher = Thread.fork (watch, [])
    (* A child that stops between writing its refused list and its request
       leaves them for nobody to take. *)
    fun stop () =
      (locked (fn () => finished := true);
       while Thread.isActive watcher do OS.Process.sleep (Time.fromMilliseconds 10);
       remove_file refused handle _ => ();
       remove_file request handle _ => ())
  in
    (f () handle e => (stop (); raise e)) before stop ()
  end

(* Runs F on a thread of its own.  WAIT waits for F's value and the time F
   took, raising what F raised; STOP stops the processes F runs, for a value
   nobody will wait for.  F's processes register themselves only once they
   launch, so a stop can come before them: it keeps stopping the thread's
   children until F has returned, from a thread of its own, and an F not yet
   begun doesn't run. *)
fun start_in_background f =
  let
    val mutex = Mutex.mutex ()
    val finished = ConditionVar.conditionVar ()
    val outcome = ref NONE
    val stopped = ref false
    fun locked g = (Mutex.lock mutex; g () before Mutex.unlock mutex)
    fun run () =
      let
        val t0 = Time.now ()
        val value =
          (if locked (fn () => !stopped) then raise Thread.Interrupt else HolbuildDependencies.Done (f ()))
          handle e => HolbuildDependencies.Failed e
      in
        locked (fn () => (outcome := SOME (value, Time.- (Time.now (), t0)); ConditionVar.broadcast finished))
      end
    val thread = Thread.fork (run, [])
    fun wait () =
      let
        fun loop () =
          case !outcome of
              SOME result => result
            | NONE => (ConditionVar.wait (finished, mutex); loop ())
        val _ = Mutex.lock mutex
        val (value, took) = loop ()
        val _ = Mutex.unlock mutex
      in
        (HolbuildDependencies.outcome_value value, took)
      end
    fun stop () =
      let
        fun until_returned () =
          if isSome (locked (fn () => !outcome)) then ()
          else (HolbuildProcessGroup.kill_thread_children thread;
                OS.Process.sleep (Time.fromMilliseconds 50);
                until_returned ())
      in
        locked (fn () => stopped := true);
        ignore (Thread.fork (until_returned, []))
      end
  in
    {wait = wait, stop = stop, done = fn () => isSome (locked (fn () => !outcome))}
  end

(* SPECULATIVE_LOG: the run is a pipelined build's speculative one (an
   outline, or a proof on outlined parents), which logs there, produces no
   theory module, and leaves its outputs in the stage for the caller to
   install or drop. *)
fun run_theory_action check_cancelled early_failure speculative_log cache_allowed policy tc root checkpoint_root base_context (action : theory_action)
      {original_source, script_source = source_text} theorem_checkpoints declaration_checkpoints termination_diagnostics =
  let
    val _ = check_cancelled ()
    val speculative = Option.isSome speculative_log
    val input_key = #input_key action
    val logical = #logical action
    val source_file = #source_file action
    val stage_root = stage_root_at root input_key
    val stage = action_stage root action
    val staged_source = Path.concat(stage, Path.file source_file)
    val child_policy = Path.concat(stage, "holbuild-child-policy.sml")
    val preload = Path.concat(stage, "holbuild-preload.sml")
    val theory_exporter = Path.concat(stage, "holbuild-export-theory.sml")
    val script_start = Path.concat(stage, script_start_file)
    val parents_report = Path.concat(stage, "holbuild-theory-parents.txt")
    val mldeps_report = Path.concat(stage, "holbuild-theory-mldeps.txt")
    val timeout_marker = Path.concat(stage, "holbuild-tactic-timeout.txt")
    val log_dir = getOpt (speculative_log, current_log_dir root (#package action) logical)
    val checkpoint_base = action_checkpoint_base checkpoint_root action
    val deps_key = #deps_key action
    val deps_loaded = deps_loaded_path checkpoint_base deps_key
    val {sig_path, sml_path, data_path} = action_outputs root action
    val staged_extra_outputs =
      map (fn declaration => (declaration, staged_extra_output_path stage declaration))
          (#extra_outputs action)
    (* A child started ahead of its parents runs in the stage already. *)
    val attached = take_attached_child ()
    val _ = if Option.isSome attached then () else prepare_theory_stage speculative (checks_only policy) tc root action
    (* A script can read its own source even when the child runs only a suffix. *)
    val _ = write_text staged_source original_source
    val _ = if checkpoint_enabled policy andalso checkpoint_saves_enabled policy then ensure_parent deps_loaded else ()
    val _ =
      if theorem_saves_enabled policy then
        List.app (fn {context_path, failed_prefix_path, ...} =>
                    (ensure_parent context_path; ensure_parent failed_prefix_path))
                 theorem_checkpoints
      else ()
    val _ = remove_file timeout_marker
    val _ = List.app (ensure_parent o #2) staged_extra_outputs
    val capture = !capture_deps_heap andalso checkpoint_enabled policy andalso saves_progress policy
    val run_spec = write_theory_script capture (if speculative andalso proof_steps_enabled policy then SOME (has_suspension_pruning tc) else NONE) policy root checkpoint_root base_context action source_text
                                    theorem_checkpoints declaration_checkpoints termination_diagnostics script_start preload timeout_marker
    val fresh_preload = #files run_spec = [preload, script_start]
    val _ =
      if not (Option.isSome attached) andalso fresh_preload then
        (!before_fresh_preload (); fill_before_fresh_preload ())
      else ()
    (* A speculative child runs no checkpoints, so it starts from the
       preload, which then also loads the runtime its deferred proofs use. *)
    val _ =
      if speculative then
        write_text preload
          (read_text preload ^ "val _ = HolbuildRuntime.use " ^
           HolbuildToolchain.sml_string
             (Path.concat(HolbuildRuntimePaths.runtime_root (), "sml/deferred_proofs_runtime.sml")) ^ ";\n")
      else ()
    fun tactic_timeout_error () =
      let
        val words = String.tokens Char.isSpace (read_text timeout_marker)
        val failure_output = checkpoint_failure_output log_dir stage
        val failure_output_path = captured_output_path_option failure_output
        val source_context =
          Option.mapPartial
            (HolbuildTheoryDiagnostics.summarize_failed_fragment_source
               source_file source_text (map HolbuildTheoryCheckpoints.checkpoint_boundary theorem_checkpoints)
               termination_diagnostics)
            failure_output_path
        val goal_state =
          Option.mapPartial
            (HolbuildTheoryDiagnostics.summarize_goal_state_with_log_reference
               (captured_output_has_retained_log failure_output))
            failure_output_path
        val plan_position = Option.mapPartial HolbuildTheoryDiagnostics.plan_position_summary failure_output_path
        val child_failure = Option.mapPartial HolbuildTheoryDiagnostics.child_failure_summary failure_output_path
        val detail =
          String.concat
            [case source_context of NONE => "" | SOME text => text,
             case plan_position of NONE => "" | SOME text => text,
             case goal_state of NONE => "" | SOME text => text,
             case child_failure of NONE => "" | SOME text => text,
             retained_log_reference failure_output]
        fun with_detail heading = heading ^ (if detail = "" then "" else "\n" ^ detail)
      in
        case rev words of
            seconds :: rev_label_words =>
              error_with_captured_output
                (with_detail ("tactic timed out after " ^ seconds ^ "s while building " ^
                              logical ^ ": " ^ String.concatWith " " (rev rev_label_words)))
                failure_output
          | [] =>
              error_with_captured_output
                (with_detail ("tactic timed out while building " ^ logical))
                failure_output
      end
    (* Under --no-checkpoint-saves a checkpoint that can't be resumed stays,
       and the retry restores none (run_theory_action_checkpoints). *)
    val discards = checkpoint_saves_enabled policy
    val discarding = if discards then "discarding" else "not resuming from"
    (* A theory module that a deps heap loads is missing or has another id
       (the store was swept, or written again): that heap and every state
       saved on it are discarded, and the retry preloads afresh. *)
    fun discard_loaded_checkpoint_after_load_failure msg =
      if Option.isSome (find_substring "Required module missing or changed" msg) then
        (rejected_heap_modules := !rejected_heap_modules + 1;
         discarded_deps_heap := true;
         if discards then remove_deps_checkpoint_family checkpoint_base deps_key deps_loaded else ())
      else
        let val loaded = hol_context_path (#context run_spec)
        in
          if loaded = deps_loaded then discarded_deps_heap := true else ();
          if discards then
            remove_loaded_checkpoint_descendants checkpoint_base deps_key deps_loaded theorem_checkpoints
              declaration_checkpoints loaded
          else ()
        end
    fun failed_prefix_to_discard msg =
      case #failed_prefix_context run_spec of
          NONE => NONE
        | SOME (path, _) =>
            let
              val failure_output = checkpoint_failure_output log_dir stage
              val output_text =
                case captured_output_path_option failure_output of
                    NONE => ""
                  | SOME output_path => read_text output_path handle _ => ""
              val failure_text = msg ^ "\n" ^ output_text
            in
              (* A silent exit means a checkpoint saved after a source parse
                 error, which holbuild before 0.13.7 wrote. *)
              if hol_silent_exit_failure msg orelse
                 List.exists (fn marker => String.isSubstring marker failure_text)
                   ["failed-prefix checkpoint cannot rewind",
                    "failed-prefix checkpoint history does not match metadata",
                    "failed-prefix proof path is not present in current proof-ir plan",
                    "invalid proof-ir failed-prefix metadata",
                    "proof-ir dynamic replay mismatch"]
              then SOME path else NONE
            end
    fun discard_failed_prefix_after_resume_failure msg =
      case failed_prefix_to_discard msg of
          NONE => false
        | SOME path =>
            (if discards then remove_checkpoint path else ();
             dropped_checkpoints := !dropped_checkpoints + 1;
             warn (discarding ^ " failed-prefix checkpoint after failed resume: " ^ path);
             true)
    fun checkpoint_failure_error msg =
      let val failure_output = checkpoint_failure_output log_dir stage
      in
        error_with_captured_output
          (failure_detail policy source_file source_text
             (map HolbuildTheoryCheckpoints.checkpoint_boundary theorem_checkpoints) termination_diagnostics
             failure_output msg)
          failure_output
      end
    val build_log = Path.concat(stage, "holbuild-build.log")
    val failure_message = "hol run failed while building theory script"
    fun describe_failure msg =
      if file_exists timeout_marker then tactic_timeout_error ()
      else if null theorem_checkpoints andalso null termination_diagnostics andalso
              not (HolbuildTheoryDiagnostics.has_child_parse_error source_file msg)
      then Error msg
      else checkpoint_failure_error msg
    (* Only a normal child on a checkpoint is eligible. A cold child can
       be waiting for the deps-heap capture during the same run. *)
    val on_ready =
      if fresh_preload orelse speculative orelse repl_on_failure policy orelse not (checkpoint_saves_enabled policy)
      then NONE
      else early_failure
    fun observe_failure ready report run =
      let
        val _ = (remove_file ready; remove_file (ready ^ ".reported"))
        val before_run = admission_totals ()
        val admitted_before = !hol_children_admitted
        val admitted_ms_before = !hol_children_admission_ms
        val child = start_in_background run
        fun observe () =
          if #done child () then ()
          else if file_exists ready then
            let
              fun resume () = remove_file ready
              fun report_if_final () =
                let val msg = failure_message ^ "\n" ^ child_log_detail build_log
                in
                  if invalid_checkpoint_retryable base_context (#context run_spec) msg orelse
                     Option.isSome (failed_prefix_to_discard msg) then ()
                  else
                    case describe_failure msg of
                        Error detail =>
                          let val (count, ms) = admission_since before_run
                          in
                            report {ready = ready, log = build_log, resume = resume, detail = detail,
                                    timed_out = file_exists timeout_marker, admission_ms = ms,
                                    admission = (admitted_before + count, admitted_ms_before + ms)}
                          end
                      | _ => ()
                end
              val _ = report_if_final () handle e =>
                warn ("could not report the proof failure early: " ^ General.exnMessage e)
            in resume () end
          else (ignore (Posix.Process.sleep (Time.fromMilliseconds 1)); observe ())
      in
        observe ();
        ignore (#wait child ())
      end
    (* A promoting child removes its transient heap itself, unless it
       ended while saving it. *)
    fun remove_promote_scratch () =
      if promotes_preload policy then remove_file (promote_scratch_path preload) else ()
    fun run_child () =
      case attached of
          SOME join =>
            if fresh_preload then join ()
            else raise Error "a child loading ahead needs a fresh preload"
        | NONE =>
          let
            fun run ready =
              run_hol_files_to_log_with_failure ready tc
              (source_load_context (checkpoint_target_enabled policy)
                 (if List.exists (fn file => file = preload) (#files run_spec) then "cold"
                  else if hol_context_path (#context run_spec) = deps_loaded then "deps"
                  else "prefix"))
              theory_child_oom_score stage stage
              (#context run_spec)
              (child_policy :: (#files run_spec @ [theory_exporter]))
              "holbuild-build.log"
              (SOME (current_build_log log_dir))
              failure_message
          in
            case on_ready of
                SOME report =>
                  let val ready = temp_near (Path.concat (stage, "holbuild-failure-ready"))
                  in observe_failure ready report (fn () => run (SOME ready)) end
              | NONE => run NONE
          end
    (* Only a fresh preload saves the deps heap, and waits to hand it over. *)
    val captures = capture andalso fresh_preload
    val _ =
      (check_cancelled ();
       validate_hol_context (#context run_spec);
       detail_time_phase "build.exec.node.child_run"
         (fn () =>
             ((if captures then with_deps_heap_capture (module_store tc) deps_loaded run_child else run_child ())
              before remove_promote_scratch ())
             handle e => (remove_promote_scratch (); raise e)))
      handle Error msg =>
        (check_cancelled ();
        if invalid_checkpoint_retryable base_context (#context run_spec) msg then
          let
            val invalid = hol_context_path (#context run_spec)
            val _ = discard_loaded_checkpoint_after_load_failure msg
            val _ = dropped_checkpoints := !dropped_checkpoints + 1
            val module_error =
              List.find (String.isSubstring "Required module missing or changed") (String.tokens (fn c => c = #"\n") msg)
            val _ = warn (discarding ^ " invalid checkpoint after HOL state load failure: " ^ invalid ^
                          (case module_error of SOME line => " (" ^ line ^ ")" | NONE => ""))
          in
            raise RetryInvalidCheckpoint
          end
        else if discard_failed_prefix_after_resume_failure msg then
          raise RetryInvalidCheckpoint
        else
          let
            val failure_error = describe_failure msg
            val _ = run_failure_repl tc policy theorem_checkpoints (#failure_checkpoints run_spec) deps_loaded stage
            val _ = cleanup_json_stage stage_root
          in
            raise failure_error
          end)
    val _ = check_cancelled ()
    val _ = !after_child_passed build_log
    val _ =
      if trace_steps policy then
        if HolbuildStatus.json_mode () then
          HolbuildStatus.message_stdout (read_text build_log handle _ => "")
        else
          (case proof_trace_output log_dir stage of
               NONE => ()
             | SOME output => HolbuildStatus.message_stdout ("proof step trace log: " ^ captured_output_path output ^ "\n"))
      else ()
  in
    (* A check-only child exported nothing to check or install. *)
    if checks_only policy then
      (remove_file (current_checkpoint_failure_log log_dir); {parents = [], mldeps = []})
    else
      let
        val _ =
          List.app
            (fn (declaration, staged) =>
                if not (file_exists staged) then
                  raise Error ("theory " ^ logical ^
                               " did not produce declared extra output: " ^ declaration)
                else if OS.FileSys.isDir staged then
                  raise Error ("declared extra output is not a file: " ^ declaration)
                else ())
            staged_extra_outputs
        val generated_metadata =
          read_generated_load_metadata {parents_report = parents_report,
                                        mldeps_report = mldeps_report}
        val _ =
          if speculative then ()
          else
            install_theory_stage check_cancelled cache_allowed policy
              {stage = stage, logical = logical, source_file = source_file, input_key = input_key,
               outputs = {sig_path = sig_path, sml_path = sml_path, data_path = data_path},
               staged_extra_outputs = staged_extra_outputs,
               generated_metadata = generated_metadata, log_dir = log_dir}
      in
        generated_metadata
      end
  end

fun same_package_logical a b =
  HolbuildBuildPlan.package a = HolbuildBuildPlan.package b andalso
  HolbuildBuildPlan.logical_name a = HolbuildBuildPlan.logical_name b

fun has_signature_companion plan node =
  List.exists
    (fn candidate => same_package_logical candidate node andalso
                     #kind (HolbuildBuildPlan.source_of candidate) = HolbuildSourceIndex.Sig)
    (HolbuildBuildPlan.lookup plan (HolbuildBuildPlan.logical_name node))

fun write_empty_ui_if_needed plan node =
  if has_signature_companion plan node then ()
  else write_object_manifest (one_with_suffix ".ui" (#objects (source_artifacts node))) []

(* The lines of the load manifest of an ML library or signature, naming each
   project dependency by STEM of its load stem. *)
fun sml_like_manifest_lines plan node stem =
  map load_name (ordered_loads plan node (stem o load_stem) (HolbuildBuildPlan.direct_project_deps plan node)) @
  [source_file node]

(* The load manifest of an ML library or signature, at PLACE of its path,
   naming each project dependency by STEM of its load stem. *)
fun write_sml_like_manifest plan node output_suffix place stem =
  write_object_manifest (place (one_with_suffix output_suffix (#objects (source_artifacts node))))
    (sml_like_manifest_lines plan node stem)

(* Whether ML node NODE's installed load manifests are what build_sml_like
   would write now.  They name absolute paths (the source, which for HOL's own
   libraries lies in the toolchain's directory, and project objects) that the
   input key doesn't cover, so a toolchain or project that moved leaves them
   naming the old paths under a matching key. *)
fun sml_like_manifests_current plan node =
  let
    fun current output_suffix =
      let
        val path = one_with_suffix output_suffix (#objects (source_artifacts node))
        val text = manifest_text (sml_like_manifest_lines plan node (fn stem => stem))
      in
        List.all (fn path => read_text path = text handle IO.Io _ => false)
                 [path, hfs_remapped_path path]
      end
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.Sml => current ".uo"
      | HolbuildSourceIndex.Sig => current ".ui"
      | HolbuildSourceIndex.TheoryScript => true
  end

fun build_sml_like plan node output_suffix =
  (write_sml_like_manifest plan node output_suffix (fn path => path) (fn stem => stem);
   if output_suffix = ".uo" then write_empty_ui_if_needed plan node else ())

fun trace_paths checkpoint_policy data_paths =
  if trknl_enabled checkpoint_policy then
    map (fn path => drop_suffix ".dat" path ^ ".tr.gz") data_paths
  else []

fun output_paths checkpoint_policy _ node =
  let
    val artifacts = source_artifacts node
    val generated_paths = #generated artifacts
    val object_paths = #objects artifacts
    val data_paths = #theory_data artifacts
    val trace_paths = trace_paths checkpoint_policy data_paths
  in
    generated_paths @ map hfs_remapped_path generated_paths @
    object_paths @ map hfs_remapped_path object_paths @
    data_paths @ map hfs_remapped_path data_paths @
    trace_paths @ map hfs_remapped_path trace_paths
  end

fun output_hash_line path hash = "output-sha256=" ^ path ^ " " ^ hash

fun output_hash_lines_for_paths paths =
  (* Remapped artifacts can be replaced independently of their canonical
     counterparts. Hash each emitted path rather than trusting their link. *)
  map (fn path => output_hash_line path (file_hash path))
      (paths @ map hfs_remapped_path paths)

fun output_hash_lines checkpoint_policy plan node =
  let
    val artifacts = source_artifacts node
    val data_paths = #theory_data artifacts
  in
    output_hash_lines_for_paths (#generated artifacts) @
    output_hash_lines_for_paths (#objects artifacts) @
    output_hash_lines_for_paths data_paths @
    output_hash_lines_for_paths (trace_paths checkpoint_policy data_paths) @
    map (fn path => output_hash_line path (file_hash path))
        (source_extra_output_paths plan node)
  end

fun theory_name_from_logical logical =
  if has_suffix "Theory" logical then drop_suffix "Theory" logical else logical

(* The whole closure, since a theory parent can be reached through an ML
   library.  Callers keep only the deps the child's .dat records as parents,
   which drops ordering-only deps. *)
fun project_theory_deps plan node =
  List.filter
    (fn dep => #kind (HolbuildBuildPlan.source_of dep) = HolbuildSourceIndex.TheoryScript)
    (HolbuildBuildPlan.transitive_project_deps plan node)

fun insert_first_string_dict (dict, key, value) =
  case Binarymap.peek (dict, key) of
      SOME _ => dict
    | NONE => Binarymap.insert (dict, key, value)

fun parse_dat_parent_hashes dat_text =
  let
    val n = size dat_text
    val empty = Binarymap.mkDict String.compare
    fun whitespace c = c = #" " orelse c = #"\n" orelse c = #"\t" orelse c = #"\r"
    fun skip_ws i = if i < n andalso whitespace (String.sub(dat_text, i)) then skip_ws (i + 1) else i
    fun scan_quote i =
      if i >= n then NONE
      else if String.sub(dat_text, i) = #"\"" then SOME i
      else scan_quote (i + 1)
    fun parse_pair start dict =
      let
        val key_start = start + 2
      in
        case scan_quote key_start of
            NONE => (dict, n)
          | SOME key_end =>
              let
                val dot = skip_ws (key_end + 1)
                val quote = skip_ws (dot + 1)
                val next = key_end + 1
              in
                if dot < n andalso String.sub(dat_text, dot) = #"." andalso
                   quote < n andalso String.sub(dat_text, quote) = #"\"" andalso
                   quote + 41 <= n then
                  let
                    val hash = String.substring(dat_text, quote + 1, 40)
                    val valid_hash = valid_sha1_text hash
                    val dict' =
                      if valid_hash then
                        insert_first_string_dict
                          (dict,
                           String.substring(dat_text, key_start, key_end - key_start),
                           hash)
                      else dict
                  in
                    (dict', if valid_hash then quote + 41 else quote + 1)
                  end
                else
                  (dict, next)
              end
      end
    fun loop i dict =
      if i + 1 >= n then dict
      else if String.sub(dat_text, i) = #"(" andalso String.sub(dat_text, i + 1) = #"\"" then
        let val (dict', next) = parse_pair i dict
        in loop next dict' end
      else
        loop (i + 1) dict
  in
    loop 0 empty
  end

(* The header of the .dat at PATH, which records its parents' hashes: the
   text before its core data, without reading the rest. *)
fun read_dat_header path =
  let val text = read_prefix (String.isSubstring "(core-data") path
  in Substring.string (#1 (Substring.position "(core-data" (Substring.full text))) end

fun parent_hash_metadata_lines plan node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        let
          val parent_hashes = parse_dat_parent_hashes (read_dat_header (#data_path (theory_outputs node)))
          fun parent_line dep =
            let val parent_name = theory_name_from_logical (logical_name dep)
            in
              case Binarymap.peek (parent_hashes, parent_name) of
                  NONE => NONE
                | SOME hash => SOME ("parent_dat=" ^ parent_name ^ " " ^ hash)
            end
        in
          "parent_hashes=v1" :: List.mapPartial parent_line (project_theory_deps plan node)
        end
    | _ => []

fun checkpoint_lines _ _ _ = []

fun dependency_context_lines plan keys toolchain_key node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        ["dependency_context_key=" ^ dependency_context_key toolchain_key plan keys node]
    | _ => []

fun node_self_input_key checkpoint_policy plan toolchain_key node =
  HolbuildBuildPlan.self_input_key plan (fn _ => policy_config_lines checkpoint_policy)
    toolchain_key node

(* What early cutoff compares on a later key miss: the theory's own inputs and
   what its dependencies produced when it was built. *)
fun early_cutoff_lines checkpoint_policy plan toolchain_key node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        ("self_input_key=" ^ node_self_input_key checkpoint_policy plan toolchain_key node) ::
        (case deps_output_key toolchain_key plan node of
             SOME key => ["deps_output_key=" ^ key]
           | NONE => [])
    | _ => []

fun action_policy_lines plan node =
  let
    val policy = source_policy node
    val declared_dep_lines =
      map (fn dep => "declared_dep=" ^ dep) (HolbuildProject.action_deps policy)
    val declared_load_lines =
      map (fn dep => "declared_load=" ^ dep) (HolbuildProject.action_loads policy)
    val extra_input_lines =
      List.concat (map (extra_dep_lines plan node) (HolbuildBuildPlan.extra_input_decls plan node))
    val source_extra_output_lines =
      map (fn output => "source_extra_output=" ^ output)
          (source_extra_output_declarations plan node)
  in
    ["cache=" ^ bool_text (HolbuildProject.action_cache_enabled policy),
     "always_reexecute=" ^ bool_text (HolbuildProject.action_always_reexecute policy)] @
    declared_dep_lines @
    declared_load_lines @
    extra_input_lines @
    source_extra_output_lines
  end

fun proof_timeout_lines proof_timeout node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => ["proof_timeout=" ^ timeout_text proof_timeout]
    | _ => []

fun metadata_core_lines checkpoint_policy proof_timeout project plan keys input_key toolchain_key node =
  let
    val source = HolbuildBuildPlan.source_of node
  in
    ["holbuild-action-metadata-v1",
     "input_key=" ^ input_key,
     "toolchain_key=" ^ toolchain_key,
     "kind=" ^ HolbuildSourceIndex.kind_string (#kind source),
     "package=" ^ #package source,
     "logical=" ^ #logical_name source,
     "source=" ^ #relative_path source] @
    dependency_context_lines plan keys toolchain_key node @
    early_cutoff_lines checkpoint_policy plan toolchain_key node @
    parent_hash_metadata_lines plan node @
    proof_timeout_lines proof_timeout node @
    action_policy_lines plan node @
    checkpoint_lines checkpoint_policy project node
  end

fun lines_text lines = String.concatWith "\n" lines ^ "\n"

fun metadata_text emit_output_hashes checkpoint_policy proof_timeout project plan keys input_key toolchain_key node =
  lines_text
    (metadata_core_lines checkpoint_policy proof_timeout project plan keys input_key toolchain_key node @
     (if emit_output_hashes then output_hash_lines checkpoint_policy plan node else []))

(* Reject installed outputs left by the removed unchecked proof-reuse mode. *)
fun metadata_serves text = metadata_value "proofs" (metadata_lines text) <> SOME "cached"

fun metadata_input_key_matches input_key text =
  case metadata_value "input_key" (metadata_lines text) of
      SOME old_key => old_key = input_key andalso metadata_serves text
    | NONE => false

fun metadata_proof_timeout text =
  case parse_proof_timeout_field (metadata_lines text) "proof_timeout" of
      ProofTimeoutAbsent => legacy_default_proof_timeout
    | ProofTimeoutPresent timeout => timeout
    | ProofTimeoutInvalid => raise Error "metadata invalid proof_timeout"

fun metadata_timeout_satisfies allow_discrepancy policy node text =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript =>
        proof_timeout_field_satisfies allow_discrepancy (tactic_timeout policy)
          (parse_proof_timeout_field (metadata_lines text) "proof_timeout")
    | _ => true

(* Up-to-date is intentionally a cheap semantic check. The input_key already
   commits to source hash, dependency keys, toolchain key, and declared action
   policy, so do not rebuild full diagnostic metadata here; doing so recomputes
   dependency-context closures for every unchanged node. *)
fun file_nonempty path = file_exists path andalso OS.FileSys.fileSize path > 0

fun output_exists_for_node node path =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => file_nonempty path
    | _ => file_exists path

fun write_metadata emit_output_hashes checkpoint_policy proof_timeout project plan keys input_key toolchain_key node =
  write_text (metadata_path project node)
             (metadata_text emit_output_hashes checkpoint_policy proof_timeout project plan keys input_key toolchain_key node)

fun metadata_has_parent_hashes lines =
  metadata_value "parent_hashes" lines = SOME "v1"

fun theory_parent_metadata_needs_refresh node text =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => not (metadata_has_parent_hashes (metadata_lines text))
    | _ => false

fun parse_parent_dat_metadata_line line =
  let val prefix = "parent_dat="
  in
    if String.isPrefix prefix line then
      case String.tokens (fn c => c = #" ") (String.extract(line, size prefix, NONE)) of
          [parent_name, hash] =>
            if valid_sha1_text hash then SOME (parent_name, hash) else NONE
        | _ => NONE
    else NONE
  end

fun metadata_parent_hashes lines =
  List.foldl
    (fn (line, dict) =>
        case parse_parent_dat_metadata_line line of
            NONE => dict
          | SOME (parent_name, hash) => insert_first_string_dict (dict, parent_name, hash))
    (Binarymap.mkDict String.compare)
    lines

fun theory_parent_hash_recorded parent_hashes dep =
  Binarymap.peek (parent_hashes, theory_name_from_logical (logical_name dep)) <> NONE

(* Action dependencies also express build ordering.  A theory dependency is a
   parent only when the exported .dat records it, so do not make an ordering-only
   edge invalidate an otherwise valid artifact. *)
fun project_theory_parent_deps parent_hashes theory_deps =
  List.filter (theory_parent_hash_recorded parent_hashes) theory_deps

fun same_theory_parent_deps left right =
  let
    fun contains node nodes =
      List.exists (fn candidate => logical_name candidate = logical_name node)
                  nodes
  in
    List.all (fn node => contains node right) left andalso
    List.all (fn node => contains node left) right
  end

fun theory_parent_hash_matches dat_hash_cache parent_hashes dep =
  let
    val parent_name = theory_name_from_logical (logical_name dep)
  in
    (* Every selected exported theory parent must be represented by a valid hash.
       Treating a missing entry as a match lets truncated metadata or a
       malformed child .dat suppress a necessary rebuild. *)
    case cached_file_hash dat_hash_cache (#data_path (theory_outputs dep)) of
        NONE => false
      | SOME parent_hash =>
          (case Binarymap.peek (parent_hashes, parent_name) of
               NONE => false
             | SOME recorded_hash => recorded_hash = parent_hash)
  end

fun dat_parent_hashes_match dat_hash_cache plan node dat_path =
  let
    val parent_hashes = parse_dat_parent_hashes (read_dat_header dat_path)
  in List.all (theory_parent_hash_matches dat_hash_cache parent_hashes)
              (project_theory_parent_deps parent_hashes (project_theory_deps plan node))
  end

fun child_dat_parent_hashes_match dat_hash_cache plan node =
  dat_parent_hashes_match dat_hash_cache plan node (#data_path (theory_outputs node))

fun metadata_parent_hashes_match dat_hash_cache plan node text =
  let
    val lines = metadata_lines text
    val child_parent_hashes = parse_dat_parent_hashes (read_dat_header (#data_path (theory_outputs node)))
    val theory_deps = project_theory_deps plan node
    val child_parent_deps = project_theory_parent_deps child_parent_hashes theory_deps
  in
    if metadata_has_parent_hashes lines then
      let
        val recorded_parent_hashes = metadata_parent_hashes lines
        val recorded_parent_deps = project_theory_parent_deps recorded_parent_hashes theory_deps
      in
        (* Metadata is a cache for this check, not an authority on the current
           child artifact.  The two parent tables must name the same project
           theories: otherwise either metadata or the child .dat was truncated.
           Filtering through each table still admits ordering-only action deps,
           which appear in neither table. *)
        same_theory_parent_deps child_parent_deps recorded_parent_deps andalso
        List.all (theory_parent_hash_matches dat_hash_cache recorded_parent_hashes)
                 child_parent_deps andalso
        List.all (theory_parent_hash_matches dat_hash_cache child_parent_hashes)
                 child_parent_deps
      end
    else
      List.all (theory_parent_hash_matches dat_hash_cache child_parent_hashes)
               child_parent_deps
  end

fun theory_parent_hashes_match dat_hash_cache plan node metadata_text =
  detail_time_phase "build.exec.node.parent_hash_check"
    (fn () =>
        (case #kind (HolbuildBuildPlan.source_of node) of
             HolbuildSourceIndex.TheoryScript =>
               (case metadata_text of
                    SOME text => metadata_parent_hashes_match dat_hash_cache plan node text
                  | NONE => child_dat_parent_hashes_match dat_hash_cache plan node)
           | _ => true)
        handle _ => false)

(* The checks of up_to_date, which writes nothing: NODE's current metadata
   when its outputs are up to date. *)
fun up_to_date_metadata dat_hash_cache allow_timeout_discrepancy checkpoint_policy project plan input_key node =
  if List.all (output_exists_for_node node) (output_paths checkpoint_policy plan node) andalso
     List.all file_exists (source_extra_output_paths plan node) andalso
     sml_like_manifests_current plan node then
    case current_metadata (metadata_path project node) of
        SOME text =>
          if metadata_input_key_matches input_key text andalso
             metadata_timeout_satisfies allow_timeout_discrepancy checkpoint_policy node text andalso
             theory_parent_hashes_match dat_hash_cache plan node (SOME text)
          then SOME text
          else NONE
      | NONE => NONE
  else NONE

(* Whether up_to_date rewrites up-to-date metadata TEXT. *)
fun metadata_needs_rewrite emit_output_hashes node text =
  theory_parent_metadata_needs_refresh node text orelse
  emit_output_hashes orelse
  List.exists (String.isPrefix "output-sha256=") (metadata_lines text)

fun up_to_date dat_hash_cache emit_output_hashes allow_timeout_discrepancy checkpoint_policy project plan keys input_key toolchain_key node =
  detail_time_phase "build.exec.node.up_to_date"
    (fn () =>
        case up_to_date_metadata dat_hash_cache allow_timeout_discrepancy checkpoint_policy project plan input_key node of
            SOME text =>
              (if metadata_needs_rewrite emit_output_hashes node text then
                 write_metadata emit_output_hashes checkpoint_policy
                   (if allow_timeout_discrepancy then metadata_proof_timeout text
                    else tactic_timeout checkpoint_policy)
                   project plan keys input_key toolchain_key node
               else ();
               true)
          | NONE => false)

fun root_package_name project =
  HolbuildProject.package_name (HolbuildProject.project_package project)

fun root_package_node project node =
  HolbuildBuildPlan.package node = root_package_name project

fun force_target_node targets node =
  List.exists (fn target => target = HolbuildBuildPlan.logical_name node) targets

fun force_node ({force, force_targets, ...} : build_options) project node =
  case force of
      ForceNone => false
    | ForceTargets => force_target_node force_targets node
    | ForceProject => root_package_node project node
    | ForceAll => true

fun effective_tactic_timeout proof_steps node_timeout =
  if proof_steps then node_timeout else NONE

(* The budget of heavy steps (heavy_tactic_timeout) given the effective tactic
   timeout and --heavy-tactic-timeout (NONE when not given): twice the tactic
   timeout by default (untimed if that overflows), the option's value when
   given, and untimed wherever steps are untimed. *)
fun heavy_budget explicit tactic_timeout =
  case (tactic_timeout, explicit) of
      (NONE, _) => NONE
    | (SOME seconds, NONE) =>
        let val doubled = 2.0 * seconds
        in if Real.isFinite doubled then SOME doubled else NONE end
    | (SOME _, SOME heavy) => heavy

(* Whether build --check-only runs NODE for its verdict alone: a theory
   among the targets no other target depends on. *)
fun check_only_node ({check_only_targets, ...} : build_options) node =
  #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript andalso
  force_target_node check_only_targets node

(* Whether NODE saves checkpoints as it runs (checkpoint_policy): it is one
   of the build's checkpoint targets (its targets, or every root-package
   theory when it has none), or every theory is under --all-checkpoints, or
   under --repl-on-failure, whose REPL starts from wherever a build fails.
   A check-only theory saves only a failed proof's prefix, as a passing
   dependency does: nothing builds on it. *)
fun checkpoint_target_node (options as {all_checkpoints, repl_on_failure, checkpoint_targets, ...} : build_options) node =
  (all_checkpoints orelse repl_on_failure orelse force_target_node checkpoint_targets node) andalso
  not (check_only_node options node)

(* An impure action never replays checkpoints: its script may compute
   different values on each run (a timestamp, a version string), and
   resuming past that code would restore the values of an earlier run. *)
fun checkpoint_policy_for_node (options as {skip_checkpoints, no_checkpoint_saves, checkpoint_seconds, proof_steps, new_ir, proof_scope, node_tactic_timeouts, heavy_tactic_timeout, trace_steps, repl_on_failure, trknl, promote_preload, ...} : build_options) project node =
  if HolbuildTacticTimeoutPolicy.includes_node proof_scope project node then
    let val timeout = effective_tactic_timeout proof_steps
                        (HolbuildTacticTimeoutPolicy.timeout_of node_tactic_timeouts (HolbuildBuildPlan.key node))
    in
    CheckpointPolicy {checkpoint = not skip_checkpoints andalso not (impure node),
                      theorem_checkpoints = not skip_checkpoints andalso not (impure node),
                      checkpoint_saves = not no_checkpoint_saves,
                      checkpoint_target = checkpoint_target_node options node,
                      checkpoint_seconds = checkpoint_seconds,
                      proof_steps = proof_steps,
                      new_ir = new_ir,
                      tactic_timeout = timeout,
                      heavy_tactic_timeout = heavy_budget heavy_tactic_timeout timeout,
                      trace_steps = proof_steps andalso trace_steps,
                      repl_on_failure = repl_on_failure,
                      trknl = trknl,
                      promote_preload = promote_preload,
                      check_only = check_only_node options node}
    end
  else
    CheckpointPolicy {checkpoint = false,
                      theorem_checkpoints = false,
                      checkpoint_saves = not no_checkpoint_saves,
                      checkpoint_target = checkpoint_target_node options node,
                      checkpoint_seconds = default_checkpoint_seconds,
                      proof_steps = false,
                      new_ir = false,
                      tactic_timeout = NONE,
                      heavy_tactic_timeout = NONE,
                      trace_steps = false,
                      repl_on_failure = false,
                      trknl = trknl,
                      promote_preload = promote_preload,
                      check_only = check_only_node options node}

(* Whether a cache entry's timeout contract serves NODE in this build. *)
fun node_cache_usable (options : build_options) project node =
  manifest_timeout_satisfies (#allow_cache_timeout_discrepancy options)
    (tactic_timeout (checkpoint_policy_for_node options project node))

fun proof_engine (CheckpointPolicy {proof_steps = false, ...}) = "plain_v1"
  | proof_engine (CheckpointPolicy {new_ir = true, ...}) = "proof_ir_v3"
  | proof_engine _ = "proof_steps_failed_fragment_span_v6"

(* The same for every node: action keys carry no proof policy. *)
fun build_config_lines_for_node _ _ _ = policy_config_lines no_checkpoint_policy

(* The saved HOL state `run --from` starts from, or why there is none.
   deps_loaded has THEORY's ancestors loaded; LOAD is THEORY's generated module
   when its built outputs are for its current source, so the session loads it
   on top. *)
datatype run_from_state =
  DepsLoadedState of {path : string, load : string option}
| NoRunFromState of string

(* Whether NODE's last build here was for INPUT_KEY. *)
fun built_here_for project node input_key =
  case current_metadata (metadata_path project node) of
      SOME text => metadata_input_key_matches input_key text
    | NONE => false

(* Whether every project dependency of NODE is built here for its current
   source, rather than older than it or not built. *)
fun deps_built_for_current_sources project plan keys node =
  List.all (fn dep => built_here_for project dep (HolbuildBuildPlan.input_key_for keys dep))
           (HolbuildBuildPlan.transitive_project_deps plan node)

(* The key of NODE's dependency context as things stand, before anything is
   built: the dependencies' outputs on disk can be older than their sources,
   so key on them only when every one is built for its current source. *)
fun current_dependency_context_key toolchain_key project plan keys node =
  if deps_built_for_current_sources project plan keys node
  then dependency_context_key toolchain_key plan keys node
  else dependency_input_context_key toolchain_key plan keys node

(* Checkpoints are current only for the keys a build of NODE would use now.
   Run holds no project lock, so this only reads checkpoint files; a build, gc
   or eviction that removes the chosen checkpoint before HOL loads it makes
   the run fail rather than start from a wrong state. *)
fun run_from_state tc project plan keys node =
  let
    val name = logical_name node
    val toolchain_key = HolbuildToolchain.toolchain_key tc
    val deps_key = current_dependency_context_key toolchain_key project plan keys node
    val base = checkpoint_base project node
    fun deps_loaded_current dir =
      HolbuildCheckpointStore.ok_current (Path.concat(dir, "deps_loaded.save"))
        [("kind", "deps_loaded"), ("deps_key", Path.file dir)]
    val deps_dir = Path.concat(deps_checkpoint_root base, deps_key)
    fun theory_built () =
      case current_metadata (metadata_path project node) of
          SOME text => metadata_input_key_matches (HolbuildBuildPlan.input_key_for keys node) text
        | NONE => false
    fun deps_changed () =
      List.exists (fn dir => dir <> deps_dir andalso deps_loaded_current dir)
        (children (deps_checkpoint_root base))
  in
    if not (root_package_node project node) then
      NoRunFromState (name ^ " is in dependency package " ^ package node ^
                      "; holbuild keeps checkpoints only for root-package theories")
    else if deps_loaded_current deps_dir then
      DepsLoadedState {path = deps_loaded_path base deps_key,
                       load = if theory_built () then SOME (load_stem node) else NONE}
    else if deps_changed () then
      NoRunFromState ("the dependencies or HOL toolchain of " ^ name ^
                      " changed since its checkpoints were saved")
    else
      NoRunFromState (name ^ " has no current checkpoint (not built yet, restored from the cache " ^
                      "without a local build, " ^
                      "built with --skip-checkpoints, or removed by gc)")
  end

type proof_ir_input = {name : string, tactic_start : int, tactic_end : int, tactic_text : string}

fun analyser_proof_ir_plan_sml (inputs : proof_ir_input list) =
  case HolbuildDependencies.current_analyser_path () of
      NONE => raise Error "internal error: HOL analyser is not configured"
    | SOME analyser =>
        let
          fun proof_line (i, {name, tactic_start, tactic_end, tactic_text} : proof_ir_input) =
            HolbuildAnalysisProtocol.join ["theorem", Int.toString i, name,
                                           Int.toString tactic_start, Int.toString tactic_end, tactic_text]
          val request = String.concatWith "\n"
            ([HolbuildAnalysisProtocol.join ["version", HolbuildAnalysisProtocol.protocol_version],
              HolbuildAnalysisProtocol.join ["command", "proof-ir-plan"]] @
             map proof_line (ListPair.zip (List.tabulate(length inputs, fn i => i), inputs)) @
             [HolbuildAnalysisProtocol.join ["end"]]) ^ "\n"
          val text = case HolbuildDependencies.analyser_response analyser request of
                         SOME text => text
                       | NONE => raise Error "holbuild-hol-analyser failed"
          val expected = length inputs
          val result = Array.array(expected, NONE : (string * string) option)
          fun store id expr =
            case Int.fromString id of
                SOME i => if i >= 0 andalso i < expected then Array.update(result, i, SOME expr)
                          else raise Error ("bad proof-IR response id: " ^ id)
              | NONE => raise Error ("bad proof-IR response id: " ^ id)
          fun loop rest =
            case rest of
                [] => ()
              | line :: more =>
                  (case HolbuildAnalysisProtocol.split line of
                       ["begin-proof-ir", id, _, _, _, expr, factories] => (store id (expr, factories); loop more)
                     | _ => loop more)
          val _ = loop (String.tokens (fn c => c = #"\n") text)
          fun require i =
            case Array.sub(result, i) of
                SOME expr => SOME expr
              | NONE => raise Error ("missing proof-IR plan for theorem boundary " ^ Int.toString i)
        in List.tabulate(expected, require) end

fun reject_unenforced_tactic_timeout policy (action : theory_action) detail =
  case tactic_timeout policy of
      NONE => ()
    | SOME seconds =>
        raise Error ("cannot enforce requested tactic timeout of " ^
                     timeout_text (SOME seconds) ^ "s while building " ^
                     #logical action ^ " because theorem instrumentation is unavailable\n" ^
                     detail)

fun source_boundaries_for_action policy (action : theory_action) source_text =
  SOME (detail_time_phase "build.exec.node.analyse_boundaries"
          (fn () => discover_theorem_boundaries_recovering (#source_file action) source_text))
  handle Error msg =>
    (reject_unenforced_tactic_timeout policy action msg;
     warn ("could not safely instrument theorem boundaries for " ^ #logical action ^
           "; building without proof steps/checkpoints for this theory\n" ^ msg);
     NONE)

fun fallback_theory_checkpoints (action : theory_action) msg =
  (warn ("could not safely instrument theorem boundaries for " ^ #logical action ^
         "; building without proof steps/checkpoints for this theory\n" ^ msg);
   [])

(* PLANS is the boundaries' proof-IR plans, if the analyser already gave them. *)
fun theory_checkpoints_for_action policy checkpoint_root (action : theory_action) source_text boundaries errors plans =
  if not (proof_steps_enabled policy) andalso not (checkpoint_enabled policy) then []
  else
    let
      val proof_ir_plans =
        if null boundaries then []
        else if proof_ir_enabled policy then
          case plans of
              SOME plans => plans
            | NONE =>
                detail_time_phase "build.exec.node.proof_ir_plan"
                  (fn () => analyser_proof_ir_plan_sml
                    (map (fn {name, tactic_start, tactic_end, tactic_text, ...} =>
                             {name = name, tactic_start = tactic_start,
                              tactic_end = tactic_end, tactic_text = tactic_text})
                         boundaries))
        else map (fn _ => NONE) boundaries
      val _ =
        case errors of
            [] => ()
          | _ => warn ("HOL source parser recovered while instrumenting theorem boundaries for " ^
                       #logical action ^ "; using recovered theorem boundaries\n" ^
                       String.concatWith "\n" errors)
    in
      detail_time_phase "build.exec.node.checkpoint_specs" (fn () =>
        theorem_checkpoint_specs (proof_engine policy) (tactic_timeout policy)
          (action_checkpoint_base checkpoint_root action) (#deps_key action)
          (#inputs_key action) (nondefault_source_name action) source_text proof_ir_plans boundaries)
    end
    handle Error msg =>
      (reject_unenforced_tactic_timeout policy action msg;
       if proof_ir_enabled policy then raise Error msg
       else fallback_theory_checkpoints action msg)

(* PLANS is the terminations' proof-IR plans, if the analyser already gave them. *)
fun termination_proof_plans_for_action policy (action : theory_action) plans terminations =
  if null terminations orelse not (proof_ir_enabled policy) then terminations
  else
    let
      val plans =
        case plans of
            SOME plans => plans
          | NONE =>
              detail_time_phase "build.exec.node.proof_ir_plan_terminations"
                (fn () => analyser_proof_ir_plan_sml
                  (map (fn ({name, tactic_start, tactic_end, tactic_text, ...} : HolbuildTheoryCheckpoints.termination) =>
                           {name = name, tactic_start = tactic_start,
                            tactic_end = tactic_end, tactic_text = tactic_text})
                       terminations))
      fun attach (termination, plan) =
        let
          val {name, safe_name, definition_start, definition_stop, boundary,
               quote_start, quote_end, quote_text, tactic_start, tactic_end,
               tactic_text, ...} = termination
        in
          {name = name, safe_name = safe_name,
           definition_start = definition_start, definition_stop = definition_stop,
           boundary = boundary, quote_start = quote_start, quote_end = quote_end,
           quote_text = quote_text, tactic_start = tactic_start,
           tactic_end = tactic_end, tactic_text = tactic_text,
           proof_ir_plan = Option.map #1 plan}
        end
    in
      if length plans = length terminations then ListPair.map attach (terminations, plans)
      else raise Error "internal error: proof-IR plan count does not match termination count"
    end
    handle Error msg =>
      (reject_unenforced_tactic_timeout policy action msg;
       raise Error ("could not create termination proof plans for " ^ #logical action ^ "\n" ^ msg))

(* The analyser's span request failed, or was killed: build the theory
   without proof steps rather than run the analyser over the whole source
   again, which would fail or be killed the same way. *)
fun source_spans_unavailable policy (action : theory_action) msg =
  (reject_unenforced_tactic_timeout policy action msg;
   warn ("could not safely instrument theorem boundaries for " ^ #logical action ^
         "; building without proof steps/checkpoints for this theory\n" ^ msg);
   {source_boundaries = NONE, termination_diagnostics = []})

fun without_termination_diagnostics (action : theory_action) NONE terminations = terminations
  | without_termination_diagnostics action (SOME msg) _ =
      (warn ("could not safely instrument termination diagnostics for " ^ #logical action ^
             "; building without termination goal diagnostics for this theory\n" ^ msg);
       [])

fun source_spans_for_action policy (action : theory_action) source_text =
  if proof_steps_enabled policy then
    let
      val combined =
        detail_time_phase "build.exec.node.analyse_boundaries"
          (fn () =>
              detail_time_phase "build.exec.node.analyse_terminations"
                (fn () => discover_boundaries_and_terminations (#source_file action) source_text))
    in
      {source_boundaries = SOME {boundaries = #boundaries combined, errors = #errors combined},
       termination_diagnostics =
         without_termination_diagnostics action (#termination_error combined) (#terminations combined)}
    end
    handle Error msg => source_spans_unavailable policy action msg
  else
    {source_boundaries = source_boundaries_for_action policy action source_text,
     termination_diagnostics = []}

fun declaration_checkpoints_for_action policy checkpoint_root (action : theory_action) source_text terminations =
  if not (checkpoint_enabled policy) orelse not (theorem_checkpoints_enabled policy) orelse
     not (proof_steps_enabled policy) then []
  else
    declaration_checkpoint_specs (proof_engine policy) (tactic_timeout policy)
      (action_checkpoint_base checkpoint_root action) (#deps_key action)
      (#inputs_key action) (nondefault_source_name action) source_text terminations
    handle Error msg =>
      (warn ("could not safely create termination-definition checkpoints for " ^ #logical action ^
             "; building without termination-definition checkpoints for this theory\n" ^ msg);
       [])

(* Whether action_checkpoints scans the script with one analyser process
   (scan_with_proof_ir_plans), the scan that can be started early. *)
fun scans_with_proof_ir_plans policy = proof_steps_enabled policy andalso proof_ir_enabled policy

(* The theory's proof-step and checkpoint plan, from its script.  EARLY, if
   given, waits for a scan_with_proof_ir_plans of this source that was
   started before (exec-action starts it alongside its cache lookups). *)
fun action_checkpoints_with early policy checkpoint_root (action : theory_action) source_text =
  let
    (* One analyser process finds the spans and plans their proofs, rather
       than one for each.  It reads the whole source, so when it fails no
       other request over the source is made: one would most likely fail
       the same way, and the theory builds without proof steps. *)
    val (scanned, source_spans) =
      if scans_with_proof_ir_plans policy then
        let
          val scanned as {boundaries, errors, terminations, termination_error, ...} =
            detail_time_phase "build.exec.node.analyse_boundaries"
              (fn () =>
                  detail_time_phase "build.exec.node.analyse_terminations"
                    (fn () =>
                        detail_time_phase "build.exec.node.proof_ir_plan"
                          (fn () =>
                              case early of
                                  SOME wait => wait ()
                                | NONE => HolbuildTheorySpans.scan_with_proof_ir_plans (#source_file action) source_text)))
        in
          (SOME scanned,
           {source_boundaries = SOME {boundaries = boundaries, errors = errors},
            termination_diagnostics = without_termination_diagnostics action termination_error terminations})
        end
        handle HolbuildTheoryCheckpoints.Error msg => (NONE, source_spans_unavailable policy action msg)
      else (NONE, source_spans_for_action policy action source_text)
    val theorem_checkpoints =
      case #source_boundaries source_spans of
          NONE => []
        | SOME {boundaries, errors} =>
            theory_checkpoints_for_action policy checkpoint_root action source_text boundaries errors
              (Option.map #boundary_plans scanned)
    val termination_diagnostics =
      termination_proof_plans_for_action policy action (Option.map #termination_plans scanned)
        (#termination_diagnostics source_spans)
    val declaration_checkpoints =
      declaration_checkpoints_for_action policy checkpoint_root action source_text termination_diagnostics
  in
    {theorem_checkpoints = theorem_checkpoints,
     declaration_checkpoints = declaration_checkpoints,
     termination_diagnostics = termination_diagnostics}
  end

fun action_checkpoints policy checkpoint_root action source_text =
  action_checkpoints_with NONE policy checkpoint_root action source_text

(* Runs a theory action in action root `root` with the plan above, keeping
   its checkpoints in checkpoint root `checkpoint_root`, again after
   discarding a checkpoint HOL could not resume from (under
   --no-checkpoint-saves, which discards none, once more restoring no
   checkpoint).  Returns the generated
   theory's load metadata, and leaves the stage to the caller, as
   `run_theory_action`, and the failed-prefix checkpoints a successful run
   made obsolete too: checkpoints saved after resuming from one are its
   children. *)
fun run_theory_action_checkpoints check_cancelled early_failure speculative_log cache_allowed policy tc root checkpoint_root base_context (action : theory_action) sources
      {theorem_checkpoints, declaration_checkpoints, termination_diagnostics} =
  let
    fun run retries_left =
      run_theory_action check_cancelled early_failure speculative_log cache_allowed policy tc root checkpoint_root base_context action sources
                        theorem_checkpoints declaration_checkpoints termination_diagnostics
      handle RetryInvalidCheckpoint =>
        if not (checkpoint_saves_enabled policy) then
          run_theory_action check_cancelled NONE speculative_log cache_allowed (without_checkpoints policy) tc root
                            checkpoint_root base_context action sources
                            theorem_checkpoints declaration_checkpoints termination_diagnostics
        else if retries_left <= 0 then raise RetryInvalidCheckpoint
        else run (retries_left - 1)
  in
    run (length theorem_checkpoints + length declaration_checkpoints + 1)
  end

fun build_theory_action cache_allowed policy tc root checkpoint_root base_context (action : theory_action) =
  let
    val source_text = read_text (#source_file action)
    val checkpoints = action_checkpoints policy checkpoint_root action source_text
    val generated_metadata =
      run_theory_action_checkpoints (fn () => ()) NONE NONE cache_allowed policy tc root checkpoint_root base_context action
        {original_source = source_text, script_source = source_text} checkpoints
  in
    if checkpoint_saves_enabled policy then remove_failed_prefix_checkpoints (#theorem_checkpoints checkpoints) else ();
    generated_metadata
  end

(* The host's deps heaps.  A theory's deps_loaded state is a child of the
   toolchain's base state with its dependencies loaded: it depends on its
   dependencies' input keys and their theories' .dat and generated .sml
   files (a theory build need not be reproducible, and the .sml names the
   theory's ML dependencies, which the .dat doesn't), its loads (by root-relative path), the toolchain and
   the holbuild runtime, but not on the project root, so one copy in the host
   store, CACHE/checkpoint-store/<key>/deps_loaded.save, serves every
   worktree of a project, hard-linked into each.  (The deps key won't do: it
   hashes the dependencies' load manifests, which name their files by
   absolute path.)  Anything wrong with a stored heap falls back to loading
   the dependencies afresh, as without the store. *)
fun local_heap_context dat_hash_cache toolchain_key plan keys node =
  let
    fun is_theory dep = #kind (HolbuildBuildPlan.source_of dep) = HolbuildSourceIndex.TheoryScript
    fun line dep =
      let val {data_path, sml_path, ...} = theory_outputs dep
      in
        case (cached_file_hash dat_hash_cache data_path, cached_file_hash dat_hash_cache sml_path) of
            (SOME dat, SOME sml) => SOME (HolbuildBuildPlan.key dep ^ " " ^ dat ^ " " ^ sml)
          | _ => NONE
      end
    val lines = map line (List.filter is_theory (HolbuildBuildPlan.transitive_project_deps plan node))
  in
    if List.all Option.isSome lines then
      SOME (String.concatWith "\n"
              (("inputs " ^ dependency_input_context_key toolchain_key plan keys node) :: map valOf lines))
    else NONE
  end

fun local_heap_key tc heap_context (action : theory_action) =
  let
    fun load_line (LoadTheory name) = "theory " ^ name
      | load_line (LoadLibrary name) = "library " ^ name
      | load_line (LoadObject stem) = "object " ^ stem
  in
    HolbuildHash.string_sha256
      (String.concatWith "\n"
         ["holbuild-local-heap-v1",
          "deps=" ^ HolbuildHash.string_sha256 heap_context,
          "loads=" ^ HolbuildHash.string_sha256 (String.concatWith "\n" (map load_line (#loads action)) ^ "\n"),
          "toolchain-exact=" ^ HolbuildToolchain.toolchain_key tc,
          "holdir=" ^ FS.fullPath (#holdir tc),
          "runtime=" ^ heap_runtime_identity ()] ^ "\n")
  end

fun local_heap_location tc heap_context action =
  let
    val store = share_store (HolbuildCache.cache_root ())
    val heap = local_heap_key tc heap_context action
  in
    {store = store, heap = heap, stored = store_path store heap "deps_loaded.save"}
  end

(* A file's identity and modification time: a file saved where a discarded
   one was can reuse its inode number.  Not its change time, which links made
   by other trees change. *)
fun file_stamp path =
  let val st = Posix.FileSys.stat path
  in SOME (Posix.FileSys.ST.dev st, Posix.FileSys.ST.ino st, Posix.FileSys.ST.mtime st) end
  handle OS.SysErr _ => NONE

fun stamp_id stamp = Option.map (fn (dev, ino, _) => (dev, ino)) stamp

(* After a theory runs, given its deps_loaded's file prior the run and the
   store file the restore placed, if any: a heap the run saved goes into the
   store, replacing what is there; if the run discarded the heap it started
   from and saved none, the store loses that heap too.  A heap the run didn't
   touch stays as it is: it may hold an earlier runtime than the key says. *)
fun publish_local_heap tc heap_context (action : theory_action) deps_loaded prior placed =
  let
    val now = file_stamp deps_loaded
    val {store, heap, stored} = local_heap_location tc heap_context action
  in
    if now = prior orelse stamp_id now = file_id stored then ()
    else if deps_checkpoint_exists deps_loaded (#deps_key action) then
      let val tmp = store_temp stored
      in
        (* rename leaves tmp in place when both name one file. *)
        with_store_family_lease store heap (fn () =>
          (ensure_parent tmp; link_or_copy_file deps_loaded tmp; FS.rename {old = tmp, new = stored};
           remove_file tmp)
          handle e => (remove_file tmp; raise e))
      end
    else if List.exists (fn id => Option.isSome id andalso file_id stored = id) [stamp_id prior, placed] then
      remove_file stored
    else ()
  end
  handle e => warn ("could not add a deps heap to the host store: " ^ General.exnMessage e)

(* The store keeps a deps heap while a tree links it, or while unlinked heaps
   used within a day fit within default_max_checkpoints_gb.  A tree's
   checkpoint budget or clean evicts its store link immediately when no other
   tree links it; this removes any older than a day or past the budget, such
   as heaps left when a worktree was deleted directly. *)
fun sweep_local_heap_store () =
  let
    val cutoff = Time.-(Time.now (), Time.fromSeconds 86400)
    val max_bytes = gb_to_bytes default_max_checkpoints_gb
    fun step (dir, remaining) =
      if store_heap_links dir <> 1 then remaining
      else
        let val mtime = modified_time dir
        in
          if Time.<(modified_time dir, cutoff) andalso Option.isSome (try_evict_unlinked_store_family dir) then
            remaining
          else if store_heap_links dir = 1 then
            {dir = dir, mtime = mtime, bytes = tree_bytes dir} :: remaining
          else remaining
        end
    val remaining =
      List.foldl step [] (store_families (share_store (HolbuildCache.cache_root ())))
    val total =
      List.foldl (fn ({bytes, ...}, sum) => sum + bytes) (0 : Position.int) remaining
    fun evict_to_cap [] _ = ()
      | evict_to_cap ({dir, ...} :: rest) current =
          if current <= max_bytes then ()
          else
            case try_evict_unlinked_store_family dir of
                SOME freed => evict_to_cap rest (current - freed)
              | NONE => evict_to_cap rest current
  in
    if total <= max_bytes then ()
    else evict_to_cap (sort_by_mtime_ascending #mtime remaining) total
  end
  handle e => warn ("could not sweep the host deps heap store: " ^ General.exnMessage e)

(* Before a theory runs: a missing deps_loaded comes from the store, if it
   holds one whose parent is this build's base state.  The store file placed,
   identified as it was: a copy has an identity of its own. *)
fun restore_local_heap tc heap_context base_context checkpoint_root (action : theory_action) =
  let
    val base = action_checkpoint_base checkpoint_root action
    val deps_key = #deps_key action
    val deps_loaded = deps_loaded_path base deps_key
    fun parent_ok () =
      case saved_parent deps_loaded of
          SOME parent =>
            (FS.fullPath parent = FS.fullPath (hol_context_path base_context) handle OS.SysErr _ => false)
        | NONE => false
    val module_missing = ref false
    (* The store heap placed and then rejected for a missing module. *)
    val rejected = ref NONE
    fun modules_ok () =
      case missing_saved_modules deps_loaded of
          [] => true
        | module :: _ =>
            (warn ("the host store's deps heap needs a missing or changed theory module: " ^ module);
             module_missing := true;
             false)
    fun place_leased {store, heap, stored} =
      ((* Checkpoints on an earlier deps_loaded aren't children of this one. *)
       remove_deps_checkpoint_descendants base deps_key;
       with_store_family_lease store heap (fn () =>
         let val placed = file_id stored
         in
           (* A copy across file systems: a symbolic link would follow the
              store entry when another tree replaces it, under this tree's .ok. *)
           link_or_copy_file stored deps_loaded;
           if parent_ok () andalso modules_ok () then
             (write_text (checkpoint_ok_path deps_loaded) (deps_checkpoint_ok_text deps_key);
              touch_dir (Path.concat(store, heap));
              placed)
           else
             (if !module_missing then rejected := placed else ();
              remove_checkpoint deps_loaded;
              NONE)
         end))
      handle e =>
        (remove_checkpoint deps_loaded;
         warn ("could not restore a deps heap from the host store: " ^ General.exnMessage e);
         NONE)
    (* A store heap whose module is gone stays unusable until the module
       comes back: evicted, unless another tree holds it or replaced it
       since, so that later builds don't place it again. *)
    fun place location =
      let val dir = Path.concat(#store location, #heap location)
      in
        place_leased location before
        (case !rejected of
             SOME id =>
               ignore (try_evict_store_family_if
                         (fn () => store_heap_links dir = 1 andalso
                                   file_id (Path.concat(dir, "deps_loaded.save")) = SOME id)
                         dir)
           | NONE => ())
      end
  in
    (* Placing a heap removes the theorem checkpoints on this deps_key, among
       them a failed prefix the theory saved with no deps_loaded (while not
       a target), which resumes later than the heap would. *)
    if deps_checkpoint_exists deps_loaded deps_key orelse
       contains_failed_prefix_ok (theorem_checkpoints_for_deps_root base deps_key) then NONE
    else
      case (SOME (local_heap_location tc heap_context action)
            handle e => (warn ("could not find the host store's deps heap: " ^ General.exnMessage e); NONE)) of
          SOME location => if file_exists (#stored location) then place location else NONE
        | NONE => NONE
  end

(* Fills the toolchain's theory module store for the theories a child
   loads (WANTED, as an action spec gives them), before a local build's
   child that preloads them afresh (fill_module_store_before_child, set
   once fill_module_store is defined). *)
val fill_modules_before_child =
  ref (fn (_ : {root : string, tc : HolbuildToolchain.t,
                wanted : {deps : {target : string, stem : string, key : string} list,
                          loads : theory_load list}}) => ())

(* Builds a theory from its source in the project: runs its theory action with
   the project's artifact root as action root, then puts the extra outputs in
   the source tree and writes the theory's local load manifests. *)
fun build_theory dat_hash_cache cache_allowed policy tc project base_context plan keys toolchain_key node =
  let
    val root = project_artifact_root project
    val action = theory_action root plan keys toolchain_key
                   (dependency_context_key toolchain_key plan keys node) node
    val checkpoint_root = default_checkpoint_root root
    (* Placing a stored heap writes the checkpoint tree, and publishing
       one replaces the store's: neither under --no-checkpoint-saves. *)
    val heap_context =
      if cache_allowed andalso checkpoint_enabled policy andalso checkpoint_saves_enabled policy then
        local_heap_context dat_hash_cache toolchain_key plan keys node
      else NONE
    val placed =
      Option.mapPartial
        (fn heap_context => restore_local_heap tc heap_context base_context checkpoint_root action)
        heap_context
    (* A child that loads its dependencies afresh loads them from their
       theory modules, not into its own heap from their .dat files. *)
    fun fill () =
      !fill_modules_before_child
        {root = root, tc = tc,
         wanted = {deps = map (fn dep => {target = package dep ^ ":" ^ logical_name dep, stem = load_stem dep,
                                          key = HolbuildBuildPlan.input_key_for keys dep})
                              (project_theory_deps plan node),
                   loads = #loads action}}
    fun run_action () =
      (Thread.setLocal (fresh_preload_fill_tag, if cache_allowed then SOME fill else NONE);
       build_theory_action cache_allowed policy tc root checkpoint_root base_context action
       before Thread.setLocal (fresh_preload_fill_tag, NONE))
      handle e => (Thread.setLocal (fresh_preload_fill_tag, NONE); raise e)
    val deps_loaded = deps_loaded_path (action_checkpoint_base checkpoint_root action) (#deps_key action)
    val prior = file_stamp deps_loaded
    (* Also after a failure: a stored heap HOL couldn't resume from was
       replaced here by a fresh one, which the store takes in its place. *)
    fun publish_heap () =
      Option.app (fn heap_context => publish_local_heap tc heap_context action deps_loaded prior placed)
                 heap_context
    val generated_metadata = run_action () handle e => (publish_heap (); raise e)
    val _ = publish_heap ()
    val stage = action_stage root action
    val extra_output_paths = source_extra_output_paths plan node
  in
    if checks_only policy then remove_tree (stage_root_at root (#input_key action)) else
    (claim_extra_outputs project node extra_output_paths;
    List.app
      (fn declaration =>
          let val destination = HolbuildBuildPlan.extra_output_path node declaration
          in ensure_parent destination;
             copy_binary (staged_extra_output_path stage declaration) destination
          end)
      (#extra_outputs action);
    record_materialized_extra_outputs project node extra_output_paths;
    write_local_theory_manifests plan node generated_metadata;
    remove_tree (stage_root_at root (#input_key action)))
  end

(* Whether an alias goes to the remote cache at once.  Settling deferred
   theories turns it off: the next export publishes their entries, checking
   them all in parallel. *)
val publish_aliases = ref true

(* After early cutoff, the theory's cache entry under its old input key also
   describes its outputs for the new one, so the entry is copied to the new
   key, where commands that read the cache by current key (export) find it,
   and published to the remote cache as a build would (see
   publish_aliases).  Only a usable entry is copied, and only where the
   new key has none. *)
fun alias_cache_entry old_key new_key =
  let
    val root = cache_root ()
    fun alias () =
      case (HolbuildCache.get_action root new_key, HolbuildCache.get_action root old_key) of
          (NONE, SOME old_text) =>
            if cache_entry_usable root old_key old_text then
              (HolbuildCache.write_action root
                 {key = new_key,
                  text = replace_all ("\ninput_key=" ^ old_key ^ "\n") ("\ninput_key=" ^ new_key ^ "\n")
                                     old_text};
               true)
            else false
        | _ => false
  in
    if HolbuildCache.with_action_publish_lock root new_key alias (fn () => false) andalso !publish_aliases
    then publish_remote_cache_key_if_usable root new_key
    else ()
  end
  handle e => warn ("could not alias cache entry: " ^ General.exnMessage e)

type speculative_result =
  {stage_root : string, stage : string, log_dir : string,
   generated_metadata : {parents : string list, mldeps : string list}}

(* Installs a speculative proof of theory NODE (see "Pipelined builds"
   below) whose parents have all built and passed the gate, as building it
   from source would. *)
fun commit_speculative dat_hash_cache (options : build_options) project plan keys toolchain_key node
      ({stage_root, stage, log_dir, generated_metadata} : speculative_result) =
  let
    val policy = checkpoint_policy_for_node options project node
    val input_key = HolbuildBuildPlan.input_key_for keys node
    val root = project_artifact_root project
    val logical = logical_name node
    val current_log = current_log_dir root (package node) logical
    val {sig_path, sml_path, data_path, ...} = theory_outputs node
  in
    install_theory_stage (fn () => ()) (#use_cache options andalso cache_enabled node) policy
      {stage = stage, logical = logical, source_file = source_file node, input_key = input_key,
       outputs = {sig_path = sig_path, sml_path = sml_path, data_path = data_path},
       staged_extra_outputs = [], generated_metadata = generated_metadata, log_dir = current_log};
    if file_exists (current_build_log log_dir) then
      (ensure_dir current_log; copy_binary (current_build_log log_dir) (current_build_log current_log))
    else ();
    write_local_theory_manifests plan node generated_metadata;
    remove_tree stage_root;
    invalidate_cached_file_hash dat_hash_cache data_path;
    write_metadata (#emit_output_hashes options) policy (tactic_timeout policy) project plan keys
      input_key toolchain_key node;
    cache_trace ("pipeline: committed: " ^ logical)
  end

(* The metadata of NODE's last build when its outputs, its own inputs and its
   timeout still allow early cutoff: what early cutoff checks before it looks
   at what NODE's dependencies produced. *)
fun early_cutoff_own_metadata allow_timeout_discrepancy policy project plan toolchain_key node =
  if List.all (output_exists_for_node node) (output_paths policy plan node) andalso
     List.all file_exists (source_extra_output_paths plan node) then
    case current_metadata (metadata_path project node) of
        NONE => NONE
      | SOME text =>
          if metadata_serves text andalso
             metadata_value "self_input_key" (metadata_lines text) =
               SOME (node_self_input_key policy plan toolchain_key node) andalso
             metadata_timeout_satisfies allow_timeout_discrepancy policy node text
          then SOME text
          else NONE
  else NONE

(* Early cutoff: on an input-key miss, the outputs on disk are still the
   ones a build would produce when the theory's own inputs and everything
   its dependencies produced are as they were at its last build.  Returns
   that build's metadata.  DEPS_KEY is deps_output_key or a variant. *)
fun early_cutoff_metadata deps_key dat_hash_cache allow_timeout_discrepancy policy project plan toolchain_key node =
  case early_cutoff_own_metadata allow_timeout_discrepancy policy project plan toolchain_key node of
      NONE => NONE
    | SOME text =>
        if (case deps_key toolchain_key plan node of
                SOME key => metadata_value "deps_output_key" (metadata_lines text) = SOME key
              | NONE => false) andalso
           theory_parent_hashes_match dat_hash_cache plan node (SOME text)
        then SOME text
        else NONE

(* Whether a cache's entry is one this build would restore: usable, and with
   a timeout contract at least as strict as the one requested, whose blobs
   the cache still holds. *)
fun entry_satisfies (options : build_options) project plan node input_key blob_present text =
  let
    val lines = cache_manifest_lines text
    val {extra_hashes, ...} = cache_manifest_blobs_from_lines input_key lines
    val requested = tactic_timeout (checkpoint_policy_for_node options project node)
  in
    not (Option.isSome (transient_stage_mldep_in_manifest text)) andalso
    map #1 extra_hashes = source_extra_output_declarations plan node andalso
    cache_timeout_satisfies (#allow_cache_timeout_discrepancy options) requested
      (cache_manifest_proof_timeout lines) andalso
    List.all blob_present (HolbuildCacheTransfer.unique_blobs text)
  end
  handle _ => false

(* Whether the local cache holds such an entry, its blobs intact. *)
fun local_entry_satisfies options project plan node input_key =
  let val root = cache_root ()
  in
    case HolbuildCache.get_action root input_key of
        NONE => false
      | SOME text => entry_satisfies options project plan node input_key (HolbuildCache.verify_blob root) text
  end

(* The theories a build that only restores couldn't restore, since it last
   took them: each input key, and whether its entry didn't fit the parent
   outputs here rather than missing. *)
val restore_misses = ref ([] : (string * bool) list)
val restore_misses_mutex = Mutex.mutex ()

fun not_in_remote_cache name = name ^ " is not in the remote cache, and --remote-only builds nothing locally"

fun take_restore_misses () =
  (Mutex.lock restore_misses_mutex;
   (!restore_misses before (restore_misses := []; Mutex.unlock restore_misses_mutex)))

fun build_theory_node speculated dat_hash_cache (options : build_options) tc project base_context plan keys toolchain_key node input_key =
  let
    val policy = checkpoint_policy_for_node options project node
    val stage = stage_dir project input_key
    val forced = force_node options project node orelse trace_steps policy
    val cache_allowed = #use_cache options andalso cache_enabled node
    val cache_restore_allowed = cache_allowed andalso not forced
    val allow_timeout_discrepancy = #allow_cache_timeout_discrepancy options
    val _ = if checks_only policy then () else claim_extra_outputs project node (source_extra_output_paths plan node)
    fun invalidate_node_dat_hash () =
      invalidate_cached_file_hash dat_hash_cache (#data_path (theory_outputs node))
    val parents_differ = ref false
    fun materialize_valid_cache () =
      let
        val root = cache_root ()
        fun cached_parents_differ text =
          let
            val {dat_hash, ...} = cache_manifest_blobs_from_lines input_key (cache_manifest_lines text)
          in
            HolbuildCache.verify_blob root dat_hash andalso
            not (dat_parent_hashes_match dat_hash_cache plan node (HolbuildCache.blob_path root dat_hash))
          end
          handle _ => false
        (* A local entry built against other parent outputs can sit beside a
           remote entry built against these, so once the local one is dropped
           the remote one gets a try, the remote cache asked to check its copy
           with its origin first: the local one may have come from there, and
           the cache may still hold it after its origin replaced it.  An entry
           another build published meanwhile gets the try instead.  Only one
           retry either way. *)
        (* Passes over replicas whose timeout contract is too weak for this build. *)
        val usable = manifest_timeout_satisfies allow_timeout_discrepancy (tactic_timeout policy)
        fun materialize retry existing =
          let
            fun hydrate_remote () = hydrate_remote_cache_key_using usable root input_key
            fun hydrate () =
              let
                val hydrated = hydrate_remote ()
              in
                (* The manifest can stay identical while hydration repairs its blobs. *)
                case HolbuildCache.get_action root input_key of
                    SOME text => if hydrated orelse text <> existing then materialize false text else CacheMiss
                  | NONE => CacheMiss
              end
            (* A failed copy may have met an entry another build just published. *)
            fun from_remote () =
              (ignore (HolbuildRemoteCache.revalidating hydrate_remote);
               case HolbuildCache.get_action root input_key of
                   SOME text => if text <> existing then materialize false text else CacheMiss
                 | NONE => CacheMiss)
            fun reject_parents () =
              (cache_trace ("cache miss: " ^ logical_name node ^ " " ^ cache_key_role ^ "=" ^
                            input_key ^ " (parent outputs differ)");
               parents_differ := true;
               remove_failed_cache_outputs (#no_checkpoint_saves options) project node;
               ignore (drop_cache_manifest_if_unchanged root input_key existing);
               if not retry then CacheMiss
               else
                 case HolbuildCache.get_action root input_key of
                     NONE => from_remote ()
                   | SOME text => if text = existing then CacheMiss else materialize false text)
          in
            case materialize_theory_cache (#no_checkpoint_saves options) (#verify_cache options) allow_timeout_discrepancy
                   project plan input_key (tactic_timeout policy) (trknl_enabled policy) node of
                (* A worker may have strengthened the remote timeout contract,
                   or another replica may hold a stronger one, also when the
                   weaker local entry was copied from the remote cache.
                   Refresh without dropping the usable weaker local entry. *)
                CacheMiss =>
                  if cached_parents_differ existing then reject_parents ()
                  (* For an entry too weak for this build, the first lookup
                     already asked the remote for a usable one. *)
                  else if retry andalso usable existing then hydrate () else CacheMiss
              | restored as CacheRestored _ =>
                  if theory_parent_hashes_match dat_hash_cache plan node NONE then restored
                  else reject_parents ()
          end
      in
        case ensure_local_cache_entry_using usable root input_key of
            NONE => (cache_trace ("cache miss: " ^ logical_name node ^ " " ^ cache_key_role ^ "=" ^
                                  input_key ^ " (no manifest)"); CacheMiss)
          | SOME text => materialize true text
      end
    fun restore_from_cache built_timeout =
      (remove_tree stage;
       invalidate_node_dat_hash ();
       write_metadata (#emit_output_hashes options) policy
         (if allow_timeout_discrepancy then built_timeout else tactic_timeout policy)
         project plan keys input_key toolchain_key node;
       if copied_from_remote input_key then HolbuildStatus.RestoredRemote else HolbuildStatus.Restored)
    fun build_from_source () =
      if #restore_only options then
        (HolbuildHolSharedCache.local_build_needed := true;
         raise Error (not_in_remote_cache (logical_name node)))
      else
      case speculated of
          SOME result =>
            (commit_speculative dat_hash_cache options project plan keys toolchain_key node result;
             HolbuildStatus.Built)
        | NONE =>
      (build_theory dat_hash_cache cache_allowed policy tc project base_context plan keys toolchain_key node;
       invalidate_node_dat_hash ();
       write_metadata (#emit_output_hashes options) policy (tactic_timeout policy) project plan keys input_key toolchain_key node;
       HolbuildStatus.Built)
    (* The metadata goes before the outputs are replaced, so outputs of an
       interrupted restore or build are never taken for those of the last one
       (by the up-to-date check or early cutoff). *)
    fun restore_or_build () =
      with_demand_key input_key (fn () =>
      (remove_file (metadata_path project node);
       if not cache_restore_allowed then build_from_source ()
       else
         case materialize_valid_cache () of
             CacheRestored built_timeout => restore_from_cache built_timeout
           | CacheMiss =>
               (if #restore_only options then
                  (Mutex.lock restore_misses_mutex;
                   restore_misses := (input_key, !parents_differ) :: !restore_misses;
                   Mutex.unlock restore_misses_mutex)
                else ();
                build_from_source ())))
    fun reuse_outputs text =
      (remove_tree stage;
       if cache_allowed then
         case metadata_value "input_key" (metadata_lines text) of
             SOME old_key => alias_cache_entry old_key input_key
           | NONE => ()
       else ();
       write_metadata (#emit_output_hashes options) policy
         (if allow_timeout_discrepancy then metadata_proof_timeout text else tactic_timeout policy)
         project plan keys input_key toolchain_key node;
       cache_trace ("early cutoff: " ^ logical_name node ^ " (dependency outputs unchanged)");
       HolbuildStatus.UpToDate)
    (* build --check-only: the verdict alone, from a pass this build already
       has (a remote worker's, or an earlier check's), outputs that are up to
       date or would be cut off, a local cache entry that fits the parent
       outputs, or else a build that installs nothing.  The outputs and their
       metadata stay as they are.  An entry only the remote cache holds isn't
       fetched for it: with --remote-exec a worker checks that one. *)
    fun check_only_verdict () =
      let
        (* A local entry whose .dat records the parent outputs installed
           here: what a restore would check, without installing anything. *)
        fun cached_entry_fits () =
          let val root = cache_root ()
          in
            local_entry_satisfies options project plan node input_key andalso
            (case HolbuildCache.get_action root input_key of
                 SOME text =>
                   dat_parent_hashes_match dat_hash_cache plan node
                     (HolbuildCache.blob_path root
                        (#dat_hash (cache_manifest_blobs_from_lines input_key (cache_manifest_lines text))))
               | NONE => false)
          end
          handle _ => false
      in
      if checked_verdict input_key then HolbuildStatus.Built
      else if not forced andalso not (always_reexecute node) andalso
         (Option.isSome (up_to_date_metadata dat_hash_cache allow_timeout_discrepancy policy project plan
                           input_key node) orelse
          Option.isSome (early_cutoff_metadata deps_output_key dat_hash_cache allow_timeout_discrepancy policy
                           project plan toolchain_key node))
      then (note_checked_verdict input_key; HolbuildStatus.UpToDate)
      else if cache_restore_allowed andalso cached_entry_fits () then HolbuildStatus.Restored
      else if #restore_only options then
        (Mutex.lock restore_misses_mutex;
         restore_misses := (input_key, false) :: !restore_misses;
         Mutex.unlock restore_misses_mutex;
         HolbuildHolSharedCache.local_build_needed := true;
         raise Error (not_in_remote_cache (logical_name node)))
      else
        (build_theory dat_hash_cache cache_allowed policy tc project base_context plan keys toolchain_key node;
         HolbuildStatus.Built)
      end
  in
    if checks_only policy then (remove_tree stage; check_only_verdict ())
    else if forced orelse always_reexecute node then restore_or_build ()
    else if up_to_date dat_hash_cache (#emit_output_hashes options) allow_timeout_discrepancy
              policy project plan keys input_key toolchain_key node then
      (remove_tree stage;
       HolbuildStatus.UpToDate)
    else
      case early_cutoff_metadata deps_output_key dat_hash_cache allow_timeout_discrepancy policy project plan
             toolchain_key node of
          SOME text => reuse_outputs text
        | NONE => restore_or_build ()
  end

(* SPECULATED: a speculative proof of the theory NODE to install in place of
   building it from source. *)
fun build_node speculated dat_hash_cache options tc project base_context plan keys toolchain_key node =
  let val input_key = HolbuildBuildPlan.input_key_for keys node
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.TheoryScript =>
          build_theory_node speculated dat_hash_cache options tc project base_context plan keys toolchain_key node input_key
      | HolbuildSourceIndex.Sml =>
          if not (force_node options project node) andalso not (always_reexecute node) andalso
             up_to_date dat_hash_cache (#emit_output_hashes options) (#allow_cache_timeout_discrepancy options)
               no_checkpoint_policy project plan keys input_key toolchain_key node then
            HolbuildStatus.UpToDate
          else (build_sml_like plan node ".uo";
                write_metadata (#emit_output_hashes options) no_checkpoint_policy (tactic_timeout no_checkpoint_policy) project plan keys input_key toolchain_key node;
                HolbuildStatus.Built)
      | HolbuildSourceIndex.Sig =>
          if not (force_node options project node) andalso not (always_reexecute node) andalso
             up_to_date dat_hash_cache (#emit_output_hashes options) (#allow_cache_timeout_discrepancy options)
               no_checkpoint_policy project plan keys input_key toolchain_key node then
            HolbuildStatus.UpToDate
          else (build_sml_like plan node ".ui";
                write_metadata (#emit_output_hashes options) no_checkpoint_policy (tactic_timeout no_checkpoint_policy) project plan keys input_key toolchain_key node;
                HolbuildStatus.Built)
  end

fun node_policy options project node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => checkpoint_policy_for_node options project node
    | HolbuildSourceIndex.Sml => no_checkpoint_policy
    | HolbuildSourceIndex.Sig => no_checkpoint_policy

fun node_is_up_to_date options project plan keys toolchain_key node =
  not (force_node options project node) andalso not (always_reexecute node) andalso
  not (trace_steps (node_policy options project node)) andalso
  up_to_date (new_file_hash_cache ()) (#emit_output_hashes options) (#allow_cache_timeout_discrepancy options)
             (node_policy options project node) project plan keys (HolbuildBuildPlan.input_key_for keys node)
             toolchain_key node

fun report_up_to_date_node status project keys node =
  let
    val input_key = HolbuildBuildPlan.input_key_for keys node
    val key = HolbuildBuildPlan.key node
    val label = HolbuildBuildPlan.logical_name node
  in
    HolbuildStatus.start_node status key label;
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.TheoryScript => remove_tree (stage_dir project input_key)
      | _ => ();
    HolbuildStatus.finish_node status key label HolbuildStatus.UpToDate
  end

(* IS_SETTLED says whether a check during the batch found NODE up to date,
   as build_node would: then it is reported so, keeping its output digest.
   IS_FAILED says whether a remote worker failed it: then it fails, without
   a lookup of an entry the remote cache can't hold, and its dependents are
   skipped; the caller reports that failure, so the build doesn't raise it. *)
fun build_one is_settled is_failed speculated dat_hash_cache status options tc project base_context plan keys toolchain_key node =
  if is_failed node then raise Error (HolbuildBuildPlan.logical_name node ^ " failed on a remote worker")
  else if is_settled node then
    ((case #kind (HolbuildBuildPlan.source_of node) of
          HolbuildSourceIndex.TheoryScript => claim_extra_outputs project node (source_extra_output_paths plan node)
        | _ => ());
     report_up_to_date_node status project keys node;
     HolbuildStatus.UpToDate)
  else
    let
      val key = HolbuildBuildPlan.key node
      val label = HolbuildBuildPlan.logical_name node
      val _ = HolbuildStatus.start_node status key label
      val outcome = build_node speculated dat_hash_cache options tc project base_context plan keys toolchain_key node
    in
      (* Its outputs are final now; a digest taken earlier may be stale. *)
      HolbuildBuildPlan.forget_output_digest plan node;
      HolbuildStatus.finish_node status key label outcome;
      outcome
    end

fun outcome_may_create_checkpoints options project node outcome =
  case outcome of
      HolbuildStatus.Built =>
        (case #kind (HolbuildBuildPlan.source_of node) of
             HolbuildSourceIndex.TheoryScript =>
               let val policy = checkpoint_policy_for_node options project node
               in checkpoint_enabled policy andalso checkpoint_saves_enabled policy end
           | _ => false)
    | _ => false

fun project_checkpoint_limit_gb project =
  Option.getOpt(HolbuildProject.checkpoint_limit_gb project, default_max_checkpoints_gb)

type checkpoint_watch = (string, Time.time option) Binarymap.dict

type checkpoint_budget_state =
  {checkpoint_dir : string,
   checkpoint_limit_gb : int,
   max_bytes : Position.int,
   index : checkpoint_index ref,
   watch : checkpoint_watch ref,
   watch_paths : string list ref,
   index_bases : (string, unit) Binarymap.dict ref,
   index_finalized : bool ref,
   refreshed : bool ref,
   mutex : Mutex.mutex}

fun checkpoint_dir_mtime path = SOME (FS.modTime path) handle OS.SysErr _ => NONE

fun same_mtime pair =
    case pair of
        (NONE, NONE) => true
      | (SOME a, SOME b) =>
          (case Time.compare(a, b) of
               EQUAL => true
             | _ => false)
      | _ => false

fun family_base_ancestors dir base =
  let
    val start = Path.dir base
    fun loop current acc =
      if current = dir then current :: acc
      else if path_under_dir current dir then
        let val parent = Path.dir current
        in if parent = current then acc else loop parent (current :: acc) end
      else acc
  in
    loop start []
  end

fun binarymap_in_domain (dict, key) =
  case Binarymap.peek (dict, key) of
      SOME _ => true
    | NONE => false

fun watch_insert_dir path watch =
  if binarymap_in_domain (watch, path) then watch
  else Binarymap.insert (watch, path, checkpoint_dir_mtime path)

(* Watch the checkpoint root and the ancestor closure of indexed family bases.
   Creating a new family normally bumps one of these directories.  A family
   planted under a pre-existing family-less deep directory can be missed until
   the end-of-build full rebuild; real theory layouts create families at member
   granularity, and generated top-level/member dirs still bump a watched
   ancestor. *)
fun watch_from_families dir families =
  let
    val empty = Binarymap.mkDict String.compare
    val with_root = watch_insert_dir dir empty
    fun add_family ({base, ...} : checkpoint_family, watch) =
      List.foldl (fn (path, acc) => watch_insert_dir path acc) watch (family_base_ancestors dir base)
  in
    List.foldl add_family with_root families
  end

fun watch_with_paths paths dir families =
  List.foldl (fn (path, watch) => watch_insert_dir path watch)
             (watch_from_families dir families)
             paths

fun bases_set_of families =
  List.foldl
    (fn ({base, ...} : checkpoint_family, acc) => Binarymap.insert (acc, base, ()))
    (Binarymap.mkDict String.compare)
    families

fun changed_watch_dirs (watch : checkpoint_watch) =
  Binarymap.foldl
    (fn (path, previous, changed) =>
        if same_mtime (previous, checkpoint_dir_mtime path) then changed else path :: changed)
    []
    watch

(* Mid-build discovery and startup index validation use the same artifact-aware,
   size-free topology walk. *)
fun shallow_family_bases root = checkpoint_family_bases_on_disk root

fun checkpoint_budget_warnings checkpoint_limit_gb
      (eviction as {before_bytes, after_bytes, max_bytes, evicted} : checkpoint_eviction) =
  (if before_bytes > max_bytes orelse evicted > 0 then
     warn ("checkpoint budget: " ^ checkpoint_eviction_text eviction ^
           " checkpoint_limit_gb=" ^ Int.toString checkpoint_limit_gb)
   else ();
   if after_bytes > max_bytes then
     warn ("checkpoint budget still exceeds limit after eviction; check permissions or oversized live families")
   else ())

fun create_checkpoint_budget_state project =
  let
    val checkpoint_dir = project_state_dir project "checkpoints"
    val checkpoint_limit_gb = project_checkpoint_limit_gb project
    val dirty_path = checkpoint_index_dirty_path checkpoint_dir
    (* If the previous build was hard-killed mid-flight the marker is still
       present and the persisted index may under-count on-disk families; rebuild
       from disk in that case so the budget is enforced against ground truth. *)
    val index =
      if path_exists dirty_path then rebuild_checkpoint_index checkpoint_dir
      else load_or_rebuild_checkpoint_index checkpoint_dir
    (* If the dirty marker cannot be installed, discard the trusted index.  A
       crash during this build must make the next process rescan rather than
       accept state that this process could not mark as in-flight. *)
    val _ =
      (ensure_parent dirty_path; write_text dirty_path "building\n")
      handle e =>
        (warn ("could not mark checkpoint index dirty: " ^ General.exnMessage e);
         remove_file (checkpoint_index_path checkpoint_dir))
  in
    {checkpoint_dir = checkpoint_dir,
     checkpoint_limit_gb = checkpoint_limit_gb,
     max_bytes = gb_to_bytes checkpoint_limit_gb,
     index = ref index,
     watch_paths = ref [checkpoint_dir],
     watch = ref (watch_with_paths [checkpoint_dir] checkpoint_dir (#families index)),
     index_bases = ref (bases_set_of (#families index)),
     index_finalized = ref false,
     refreshed = ref false,
     mutex = Mutex.mutex ()}
  end

fun clear_checkpoint_index_dirty (state : checkpoint_budget_state) =
  if !(#index_finalized state) then
    remove_file (checkpoint_index_dirty_path (#checkpoint_dir state))
  else ()

fun warn_checkpoint_budget_error e =
  warn ("checkpoint budget maintenance failed: " ^ General.exnMessage e)

fun with_checkpoint_budget_lock (state : checkpoint_budget_state) f =
  (Mutex.lock (#mutex state); f () before Mutex.unlock (#mutex state))
  handle e => (Mutex.unlock (#mutex state); raise e)

(* Generated source trees commonly already exist before their checkpoint
   families are created.  Watching only ancestors of existing families then
   misses their mtime changes, postponing eviction until the final recovery
   scan.  Register every scheduled checkpoint base up front so such families
   are discovered after the node that creates them, without a byte scan. *)
fun register_checkpoint_budget_bases state bases =
  with_checkpoint_budget_lock state
    (fn () =>
        let
          val dir = #checkpoint_dir state
          val paths = unique_strings
                        (!(#watch_paths state) @
                         List.concat (map (family_base_ancestors dir) bases))
        in
          #watch_paths state := paths;
          #watch state := watch_with_paths paths dir (#families (!(#index state)))
        end)

fun enforce_checkpoint_index_locked (state : checkpoint_budget_state) index protected_bases =
  let
    val (evicted_index, eviction) =
      evict_from_index_excluding index (#max_bytes state) protected_bases
    val _ = checkpoint_budget_warnings (#checkpoint_limit_gb state) eviction
    val {after_bytes, max_bytes, evicted, ...} = eviction
    val final_index =
      if evicted > 0 andalso after_bytes > max_bytes then
        rebuild_checkpoint_index (#checkpoint_dir state)
      else evicted_index
  in
    final_index
  end

fun install_checkpoint_index_locked (state : checkpoint_budget_state) final_index =
  (#index state := final_index;
   #index_bases state := bases_set_of (#families final_index);
   #watch state := watch_with_paths (!(#watch_paths state))
                                     (#checkpoint_dir state) (#families final_index))

fun enforce_checkpoint_budget_state_excluding state protected_bases =
  detail_time_phase "build.exec.checkpoint_budget"
    (fn () =>
        (with_checkpoint_budget_lock state
          (fn () =>
              let
                val final_index = enforce_checkpoint_index_locked state (!(#index state)) protected_bases
              in
                install_checkpoint_index_locked state final_index
              end))
        handle e => warn_checkpoint_budget_error e)

(* Mid-build passes update only the in-memory index.  The dirty marker already
   guarantees a recovery scan after a crash, so rewriting the full index after
   every completed theory provides no safety and is expensive on large graphs.
   Only this final pass may authorize removal of the dirty marker. *)
fun finalize_checkpoint_budget_state_excluding state rebuild protected_bases =
  detail_time_phase "build.exec.checkpoint_budget"
    (fn () =>
        (with_checkpoint_budget_lock state
          (fn () =>
              let
                val _ = #index_finalized state := false
                val index' =
                  if rebuild then rebuild_checkpoint_index (#checkpoint_dir state)
                  else !(#index state)
                val final_index = enforce_checkpoint_index_locked state index' protected_bases
                val _ = install_checkpoint_index_locked state final_index
                val _ = write_checkpoint_index_atomically final_index
              in
                #index_finalized state := true
              end))
        handle e => warn ("could not finalize checkpoint index: " ^ General.exnMessage e))

fun mark_checkpoint_budget_refresh_needed state =
  with_checkpoint_budget_lock state (fn () => #refreshed state := true)

(* Tests can hold a refresh at its entry to make scheduler/maintenance ordering
   observable without relying on the speed of a filesystem scan. *)
fun checkpoint_budget_test_gate () =
  case OS.Process.getEnv "HOLBUILD_TEST_CHECKPOINT_BUDGET_GATE" of
      NONE => ()
    | SOME base =>
        let
          val active = base ^ ".active"
          val release = base ^ ".release"
          fun wait 0 = warn "checkpoint budget test gate timed out"
            | wait remaining =
                if path_exists release then ()
                else
                  (OS.Process.sleep (Time.fromReal 0.01);
                   wait (remaining - 1))
          val _ = write_text active "active\n"
          val _ = wait 3000
        in
          remove_file active
        end

fun refresh_checkpoint_budget_after_node state project node protected_bases =
  detail_time_phase "build.exec.checkpoint_budget"
    (fn () =>
        (let
           (* Mark this before any filesystem operation.  If discovery fails,
              finalization must rebuild rather than persist the old in-memory
              index and clear the dirty marker. *)
           val _ = mark_checkpoint_budget_refresh_needed state
           val _ = checkpoint_budget_test_gate ()
           val dir = #checkpoint_dir state
           val base = checkpoint_base project node
           val changed = changed_watch_dirs (!(#watch state))
           val known = !(#index_bases state)
           val discovered =
             List.filter
               (fn candidate =>
                   not (binarymap_in_domain (known, candidate)) orelse
                   string_member candidate protected_bases)
               (List.concat (map shallow_family_bases changed))
           val measure_bases = unique_strings (base :: discovered)
           val measurements = map (fn candidate => (candidate, collect_checkpoint_family candidate)) measure_bases
         in
           with_checkpoint_budget_lock state
             (fn () =>
                 let
                   val index' = merge_checkpoint_family_measurements (!(#index state)) measurements
                   val final_index = enforce_checkpoint_index_locked state index' protected_bases
                 in
                   install_checkpoint_index_locked state final_index
                 end)
         end)
        handle e => warn_checkpoint_budget_error e)

(* Pipelined builds (on unless HOLBUILD_PIPELINE=off), for cold theories
   (see speculable for which).  A theory's children need its
   declarations, not its proofs.  So a cold theory builds in one HOL
   process that defers its plain `Theorem ... Proof ... QED` proofs
   (deferred_source), exports, publishes that export as the theory's
   *outline*, and then proves the deferred goals on several threads and
   writes the theory data with their dependencies and oracles.  Its cold
   children start on the outline at once.  Such a build loads its
   dependencies' outlines where they aren't built yet, so it publishes
   nothing itself: it is a *speculative attempt*.  Once every theory whose
   outline it loaded has built for real and passed the *gate* (the outline
   and the real export have the same digest, theorem numbering and theorem
   data), its outputs are those a build on the real parents makes, and its
   *commit* installs them, and publishes them to the local and remote
   caches, as that build would.  A failed attempt or gate
   costs only time: the theory, or what loaded the outline, builds again
   without pipelining, and the theory's input key goes on a skip list.

   Pipelining costs CPU, so it goes where it shortens the build's longest
   chain.  Workers take ready nodes and queued attempts alike by rank: the
   longest chain of dependents below a node first, then its count of
   descendants.  A theory whose parents are all built is pipelined only if
   a child of it could start on its outline (one whose other parents are
   available or being built), and a worker is still left over once every
   ready node ranked as high has one; otherwise it builds plain.

   A cold theory whose parents are each available or being built, some of
   them not yet outlined, may start its attempt ahead of those late
   parents (load_ahead_locally): its child loads everything else while
   they run, and the late parents' outlines or outputs once they come.  At
   most min(6, jobs div 3) such attempts wait for parents at once, and one
   starts only while another worker is idle; none for a theory that would
   cut off on its dependencies' outputs on disk.  One whose late parent stops
   coming (its build was dropped, or will build plain again) or whose load
   differs from what the parents' manifests name is abandoned: it is
   considered again as if it had never started, and starts no further
   attempt ahead of its parents in this build. *)

fun pipeline_trace line = cache_trace ("pipeline: " ^ line)

fun pipeline_switched_on () = OS.Process.getEnv "HOLBUILD_PIPELINE" <> SOME "off"

fun pipeline_enabled (options : build_options) =
  pipeline_switched_on () andalso
  not (#restore_only options) andalso not (#trknl options) andalso not (#trace_steps options) andalso
  not (#repl_on_failure options)

(* Whether NODE's options let it build pipelined, locally or on remote
   workers: a pipelined build saves no checkpoints and writes no proof
   trace, and runs proof steps only through the proof IR, so a theory that
   needs more builds plain.  Of the theories that save checkpoints by
   default, only those the build doesn't name as targets are pipelined,
   and none with --all-checkpoints.  A check-only theory builds plain: its
   outline would be an output. *)
fun pipelinable (options : build_options) project plan node =
  let val policy = checkpoint_policy_for_node options project node
  in
    (not (theorem_checkpoints_enabled policy) orelse
     not (#all_checkpoints options orelse force_target_node (#force_targets options) node)) andalso
    (not (proof_steps_enabled policy) orelse proof_ir_enabled policy) andalso
    not (trace_steps policy) andalso
    not (repl_on_failure policy) andalso not (trknl_enabled policy) andalso not (checks_only policy) andalso
    null (source_extra_output_declarations plan node) andalso not (always_reexecute node)
  end

(* Deferred proofs run in the context their goal was stated in, which needs
   the context-taking tactics of TC's HOL. *)
fun has_context_tactics tc =
  String.isSubstring "val TAC_PROOF_in" (read_text (Path.concat(#holdir tc, "src/1/Tactical.sig")))
  handle IO.Io _ => false

fun outline_skip_path root = Path.concat(root, ".holbuild/plan/outline-skip")

fun read_outline_skips root =
  String.tokens Char.isSpace (read_text (outline_skip_path root))
  handle IO.Io _ => []

fun add_outline_skip root input_key =
  let
    val path = outline_skip_path root
    val _ = ensure_parent path
    val out = TextIO.openAppend path
  in
    TextIO.output (out, input_key ^ "\n") before TextIO.closeOut out
    handle e => (TextIO.closeOut out; raise e)
  end

(* An outline that builds under BASE puts each file where the build plan
   puts it under the action root ROOT. *)
fun outline_path root base path = Path.concat(base, root_relative root path)

(* The inverse of outline_path for any outline of the run in RUN_DIR. *)
fun unoutline_path root run_dir path =
  let val prefix = run_dir ^ "/"
  in
    if not (String.isPrefix prefix path) then path
    else
      case String.fields (fn c => c = #"/") (String.extract (path, size prefix, NONE)) of
          _ :: rest => Path.concat(root, String.concatWith "/" rest)
        | [] => path
  end

(* The theory script SOURCE_TEXT, with BOUNDARIES its theorem spans, for a
   pipelined build: each proof proof_deferrals defers (given GROUPS) goes
   to HolbuildDeferred (sml/deferred_proofs_runtime.sml), which accepts its
   goal at once and proves it after the theory is exported.  A proof that
   mentions `cheat` stays, so its oracle is there when the theory decides
   whether to publish its outline (HolbuildDeferred.publish_outline).  A
   theorem that suspends goals for `Resume` blocks defers with them as one
   group (HolbuildDeferred.defer_group), its outline suspending a dummy
   goal per label, so the script's `Resume` and `Finalise` still run, on
   those dummies; when it can't, it stays in place, and so does any other
   proof that names `suspend`, so the goals it suspends are there for the
   `Resume` blocks that prove them and its `Finalise` saves the theorem
   where the real build does.  HolbuildDeferred fails any other deferred
   proof that suspends.  A `Resume` block that names `smlname` stays too
   (deferrable_proof). *)
fun deferred_source groups source_text boundaries =
  let
    val deferral =
      proof_deferrals groups source_text
        (map (fn {kind, name, theorem_start, tactic_start, tactic_text, ...} =>
                 {kind = kind, name = name, theorem_start = theorem_start, tactic_start = tactic_start,
                  tactic_text = tactic_text, ok = true})
             boundaries)
    fun str s = HolbuildToolchain.sml_string s
    fun splice [] _ pos acc = String.concat (rev (String.extract (source_text, pos, NONE) :: acc))
      | splice ({name, theorem_start, tactic_start, tactic_end, ...} :: rest) k pos acc =
          if tactic_start < pos orelse tactic_end < tactic_start then
            raise Error "theorem spans out of order"
          else
            let
              val tactic = String.substring (source_text, tactic_start, tactic_end - tactic_start)
              fun wrap k' call =
                splice rest k' tactic_end
                  (String.concat [call, " (fn () => (", tactic, "))"] ::
                   String.substring (source_text, pos, tactic_start - pos) :: acc)
            in
              case deferral theorem_start of
                  HolbuildTheoryCheckpoints.Inline => splice rest k pos acc
                | HolbuildTheoryCheckpoints.Defer =>
                    wrap (k + 1) (String.concat ["HolbuildDeferred.defer ", Int.toString k, " ", str name])
                | HolbuildTheoryCheckpoints.DeferGroup {labels, resumes} =>
                    wrap (k + 1)
                      (String.concat ["HolbuildDeferred.defer_group ", Int.toString k, " ", str name, " ",
                                      HolbuildToolchain.sml_list labels, " ", Int.toString resumes])
                | HolbuildTheoryCheckpoints.DeferResume {theorem, label} =>
                    wrap k (String.concat ["HolbuildDeferred.defer_resume ", str theorem, " ", str label])
            end
  in
    splice boundaries 0 0 []
  end

(* Theory data as HOLsexp prints it: symbols, strings (as written, escapes
   included), integers, and lists, dotted or not, as Cons cells ending in
   the symbol nil. *)
datatype sexp = SSymbol of string | SString of string | SInteger of string | SCons of sexp * sexp

exception BadTheoryData

fun parse_sexp text =
  let
    val n = size text
    fun sub i = String.sub (text, i)
    fun skip i = if i < n andalso Char.isSpace (sub i) then skip (i + 1) else i
    fun atom_end i =
      if i < n andalso not (Char.isSpace (sub i)) andalso sub i <> #"(" andalso sub i <> #")"
      then atom_end (i + 1) else i
    fun string_end i =
      if i >= n then raise BadTheoryData
      else if sub i = #"\\" then string_end (i + 2)
      else if sub i = #"\"" then i
      else string_end (i + 1)
    fun symbol_end i =
      if i >= n then raise BadTheoryData
      else if sub i = #"\\" then symbol_end (i + 2)
      else if sub i = #"|" then i
      else symbol_end (i + 1)
    fun close tail items = List.foldl SCons tail items
    fun item i =
      let val i = skip i
      in
        if i >= n then raise BadTheoryData
        else
          case sub i of
              #"(" => list (i + 1) []
            | #")" => raise BadTheoryData
            | #"\"" =>
                let val j = string_end (i + 1)
                in (SString (String.substring (text, i + 1, j - i - 1)), j + 1) end
            | #"|" =>
                (* Keep the printed spelling, as with escaped strings. *)
                let val j = symbol_end (i + 1)
                in (SSymbol (String.substring (text, i, j - i + 1)), j + 1) end
            | c =>
                let val j = atom_end i
                    val atom = String.substring (text, i, j - i)
                in (if Char.isDigit c orelse (c = #"-" andalso size atom > 1) then SInteger atom
                    else SSymbol atom, j)
                end
      end
    and list i items =
      let val i = skip i
      in
        if i >= n then raise BadTheoryData
        else if sub i = #")" then (close (SSymbol "nil") items, i + 1)
        else if sub i = #"." andalso i + 1 < n andalso Char.isSpace (sub (i + 1)) then
          let
            val (tail, j) = item (i + 1)
            val j = skip j
          in
            if j < n andalso sub j = #")" then (close tail items, j + 1) else raise BadTheoryData
          end
        else
          let val (x, j) = item i in list j (x :: items) end
      end
  in
    #1 (item 0)
  end

fun sexp_text (SSymbol s) = s
  | sexp_text (SString s) = "\"" ^ s ^ "\""
  | sexp_text (SInteger i) = i
  | sexp_text (SCons (a, b)) = "(" ^ sexp_text a ^ " . " ^ sexp_text b ^ ")"

(* What the gate compares beyond the digest, from theory data DATA: each
   exported theorem's name and save index, and each theorem in the loadable
   data's (theory, save index, saved name, anonymous index), in order. *)
fun theory_numbering data =
  let
    fun items (SSymbol "nil") = []
      | items (SCons (a, b)) = a :: items b
      | items _ = raise BadTheoryData
    fun tagged tag (SCons (SSymbol t, rest)) = if t = tag then rest else raise BadTheoryData
      | tagged _ _ = raise BadTheoryData
    val (core, loadable) =
      case items data of
          [SSymbol "theory", _, core, _, loadable] => (core, loadable)
        | _ => raise BadTheoryData
    val (tables, exports) =
      case tagged "core-data" core of SCons (tables, exports) => (tables, exports) | _ => raise BadTheoryData
    val strings =
      case items (tagged "tables" tables) of
          table :: _ => Vector.fromList (items (tagged "string-table" table))
        | [] => raise BadTheoryData
    fun str (SInteger i) =
          (case Int.fromString i of
               SOME k => sexp_text (Vector.sub (strings, k))
             | NONE => raise BadTheoryData)
      | str _ = raise BadTheoryData
    val theorems =
      case items (tagged "exports" exports) of [_, _, theorems] => items theorems | _ => raise BadTheoryData
    (* (name ((theory self-index) dependencies...) oracles...) info terms) *)
    fun theorem (SCons (name, SCons (SCons (SCons (SCons (thy, SCons (SInteger self, _)), _), _), _))) =
          String.concatWith " " ["thm", str name, str thy, self]
      | theorem _ = raise BadTheoryData
    (* (tag-th (theory save-index dependencies oracles) terms saved anonymous-index) *)
    fun tagged_theorems (SCons (SSymbol "tag-th",
                                SCons (SCons (thy, SCons (SInteger save, _)),
                                       SCons (_, SCons (saved, SCons (SInteger anon, _)))))) acc =
          String.concatWith " " ["tag-th", sexp_text thy, save, sexp_text saved, anon] :: acc
      | tagged_theorems (SCons (a, b)) acc = tagged_theorems b (tagged_theorems a acc)
      | tagged_theorems _ acc = acc
  in
    map theorem theorems @ rev (tagged_theorems loadable [])
  end
  handle Subscript => raise BadTheoryData

fun lines_of text = String.tokens (fn c => c = #"\n") text

(* The gate's comparison of a theory's real export REAL with its outline
   OUTLINE, each its files and its .uo's lines as loaded: NONE when they
   agree, else what differs. *)
fun export_mismatch (real : {sig_path : string, sml_path : string, data_path : string, uo_lines : unit -> string list})
                    (outline : {sig_path : string, sml_path : string, data_path : string, uo_lines : unit -> string list}) =
  let val digest = theory_sml_hash_literal (read_text (#sml_path real))
  in
    if not (Option.isSome digest) orelse digest <> theory_sml_hash_literal (read_text (#sml_path outline)) then
      SOME "digest differs"
    else if read_text (#sig_path real) <> read_text (#sig_path outline) then SOME "signature differs"
    else if #uo_lines real () <> #uo_lines outline () then SOME "load manifest differs"
    else if theory_numbering (parse_sexp (read_text (#data_path real))) <>
            theory_numbering (parse_sexp (read_text (#data_path outline))) then
      SOME "theorem numbering differs"
    else NONE
  end
  handle BadTheoryData => SOME "theory data unreadable"
       | IO.Io {name, ...} => SOME ("cannot read " ^ name)

(* The gate: whether the outline of theory NODE under BASE exports what
   its real build in the action root ROOT does, as its children see it.
   NONE when it does, else what differs. *)
fun outline_mismatch root run_dir base node =
  let
    val {sig_path, sml_path, data_path, theory_uo, ...} = theory_outputs node
    fun outlined path = outline_path root base path
  in
    export_mismatch {sig_path = sig_path, sml_path = sml_path, data_path = data_path,
                     uo_lines = fn () => lines_of (read_text theory_uo)}
      {sig_path = outlined sig_path, sml_path = outlined sml_path, data_path = outlined data_path,
       uo_lines = fn () => map (unoutline_path root run_dir) (lines_of (read_text (outlined theory_uo)))}
  end

(* Whether a theory would build from source: outlining one that a cache or
   an earlier build provides wastes a run. *)
fun builds_from_source (options : build_options) project keys node =
  let val input_key = HolbuildBuildPlan.input_key_for keys node
  in
    force_node options project node orelse
    (not (built_here_for project node input_key) andalso
     not (#use_cache options andalso cache_enabled node andalso
          let val usable = node_cache_usable options project node
          in
            (* A weak local entry no replica could replace leaves the theory
               to build. *)
            case ensure_local_cache_entry_using usable (cache_root ()) input_key of
                SOME text => usable text
              | NONE => false
          end))
  end

(* VIEW maps the load stem of each project library or theory a speculative
   run loads from an outline to that outline's. *)
fun view_stem view stem = getOpt (view stem, stem)

fun outline_view root (outlined : (HolbuildBuildPlan.node * string) list) =
  let
    (* A signature shares its library's load stem, and the library's
       outline has both manifests. *)
    fun is_signature (node, _) = #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.Sig
    val (signatures, others) = List.partition is_signature outlined
    val table =
      map (fn (node, base) => (load_stem node, outline_path root base (load_stem node)))
          (others @ signatures)
  in
    fn stem => Option.map #2 (List.find (fn (s, _) => s = stem) table)
  end

fun ahead_runtime_path () = Path.concat (HolbuildRuntimePaths.runtime_root (), "sml/ahead_load_runtime.sml")

(* The ML modules a script adds by a literal add_ML_dependency call; others
   it may add are seen only once it has run. *)
fun literal_ml_dependencies text =
  let
    val call = "add_ML_dependency"
    fun scan rest names =
      let val (_, found) = Substring.position call rest
      in
        if Substring.isEmpty found then rev names
        else
          let val after = Substring.dropl Char.isSpace (Substring.triml (size call) found)
          in
            if Substring.first after = SOME #"\"" then
              let val (name, _) = Substring.splitl (fn c => c <> #"\"") (Substring.triml 1 after)
              in scan after (Substring.string name :: names) end
            else scan after names
          end
      end
  in
    unique_strings (scan (Substring.full text) [])
  end

(* The parent theories a .dat records, read from its header only. *)
fun dat_parent_names path =
  map #1 (Binarymap.listItems (parse_dat_parent_hashes (read_dat_header path)))

(* The manifest lines a late parent's entry will have, predicted from its
   loads before it is built: the theories its preload loads that no other of
   them has as an ancestor, and the ML modules its script adds literally,
   ordered as restore_spec_theory orders them.  The walk follows the loader
   from BASE, the modules the child had loaded at its start, through the
   manifests on disk (the action root's, the toolchain's and the parent's
   libraries', LIB_MANIFESTS: those not on disk yet, each its path and
   lines), as the child's working directory CWD and load path find
   them.  PARENTS memoizes each theory's recorded parents across calls; it
   gets the parent's own predicted ones, for a later late parent whose walk
   finds this one's stand-in, which has no .dat. *)
fun predicted_theory_loads {root, cwd, holdir, base = {loaded, path}, resolve, parents_memo,
                            parent : {logical : string, loads : theory_load list,
                                      lib_manifests : (string * string list) list},
                            source_text} =
  let
    fun subst entry =
      if String.isPrefix "$(HOLDIR)" entry then holdir ^ String.extract (entry, size "$(HOLDIR)", NONE) else entry
    val lib_manifests = #lib_manifests parent
    (* HOL's loader reads <dir>/x.ui from <dir>/.hol/objs/x.ui (HOL's
       HFS_NameMunge); a toolchain built by recent HOL has it only there. *)
    fun find module ext =
      let
        fun at dir =
          let val file = Path.mkAbsolute {path = module ^ ext, relativeTo = Path.mkAbsolute {path = dir, relativeTo = cwd}}
          in List.find file_exists [file, hfs_remapped_path file] end
        fun first [] = NONE
          | first (dir :: dirs) = case at dir of SOME file => SOME file | NONE => first dirs
      in
        if Path.isAbsolute module then at "." else first ("." :: path)
      end
    fun manifest module ext =
      case List.find (fn (file, _) => file = module ^ ext) lib_manifests of
          SOME (_, lines) => lines
        | NONE =>
            case find module ext of
                SOME file => String.tokens (fn c => c = #"\n") (read_text file)
              | NONE => raise Error ("no load manifest " ^ module ^ ext)
    fun is_file entry = has_suffix ".sml" entry orelse has_suffix ".sig" entry
    val base = Binaryset.addList (Binaryset.empty String.compare, loaded)
    val visited = ref (Binarymap.mkDict String.compare)
    fun visit entry =
      if is_file entry then ()
      else
        let
          val module = subst entry
          val name = Path.file module
        in
          if Binaryset.member (base, name) orelse Option.isSome (Binarymap.peek (!visited, name)) then ()
          else (visited := Binarymap.insert (!visited, name, module);
                List.app visit (manifest module ".ui" @ manifest module ".uo"))
        end
    fun load_arg (LoadTheory name) = name
      | load_arg (LoadLibrary name) = name
      | load_arg (LoadObject stem) = in_root root stem
    val _ = List.app (visit o load_arg) (#loads parent)
    fun parents name =
      case Binarymap.peek (!parents_memo, name) of
          SOME known => known
        | NONE =>
            let
              val module = Option.getOpt (Binarymap.peek (!visited, name), name)
              val found =
                if not (has_suffix "Theory" name) then []
                else
                  case find module ".uo" of
                      NONE => []
                    | SOME uo =>
                        let val dat = Path.base (FS.realPath uo) ^ ".dat"
                        in if file_exists dat then map (fn p => p ^ "Theory") (dat_parent_names dat) else [] end
            in
              parents_memo := Binarymap.insert (!parents_memo, name, found);
              found
            end
    val ancestors_memo = ref (Binarymap.mkDict String.compare)
    fun ancestors name =
      case Binarymap.peek (!ancestors_memo, name) of
          SOME known => known
        | NONE =>
            let
              val ps = parents name
              val all = List.foldl (fn (p, set) => Binaryset.union (set, ancestors p))
                                   (Binaryset.addList (Binaryset.empty String.compare, ps)) ps
            in
              ancestors_memo := Binarymap.insert (!ancestors_memo, name, all);
              all
            end
    val theories =
      List.filter (fn name => has_suffix "Theory" name andalso not (null (parents name)))
                  (loaded @ map #1 (Binarymap.listItems (!visited)))
    val inherited =
      List.foldl (fn (name, set) => Binaryset.union (set, ancestors name)) (Binaryset.empty String.compare) theories
    val fringe = List.filter (fn name => not (Binaryset.member (inherited, name))) theories
    val _ = parents_memo := Binarymap.insert (!parents_memo, #logical parent, fringe)
  in
    generated_theory_loads resolve
      {parents = map (drop_suffix "Theory") fringe, mldeps = literal_ml_dependencies source_text}
  end

(* The child's report of what its base context loaded and where it looks. *)
fun read_base_report path =
  let
    val lines = String.tokens (fn c => c = #"\n") (read_text path)
    fun field prefix = List.mapPartial (fn line => if String.isPrefix prefix line then SOME (String.extract (line, size prefix, NONE)) else NONE) lines
  in
    {loaded = field "loaded ", path = field "path "}
  end

(* The file the child evaluates first: the runtime, the recording loader and
   LOAD_LINES under it, which pass through the stand-ins, and a last step
   that waits for exec-action to write the files the child evaluates next. *)
(* Writes the stand-in for late parent NAME at load stem STEM: its .uo
   loads PREDICTED, its predicted manifest, between the runtime's enter and
   wait steps, which keep their files in DIR. *)
fun write_stand_in {dir, name, stem, predicted} =
  let
    fun marker file = Path.concat (dir, file)
    val enter = marker (name ^ "-enter.sml")
    val wait = marker (name ^ "-wait.sml")
  in
    write_text enter ("val _ = HolbuildAheadLoad.enter " ^ HolbuildToolchain.sml_string name ^ ";\n");
    write_text wait
      ("val _ = HolbuildAheadLoad.wait {parent = " ^ HolbuildToolchain.sml_string name ^
       ", ui = " ^ HolbuildToolchain.sml_string (marker (name ^ ".ui")) ^
       ", uo = " ^ HolbuildToolchain.sml_string (marker (name ^ ".uo")) ^ "};\n");
    ensure_dir (Path.dir (hfs_remapped_path stem));
    write_object_manifest (stem ^ ".ui") [];
    write_object_manifest (stem ^ ".uo") (enter :: predicted @ [wait])
  end

fun write_ahead_preload {load_lines, dir, share, path} =
  let
    val no_loader = HolbuildToolchain.sml_string "this toolchain's HOL has no Meta.loadPlan"
    val lines =
      runtime_line () ::
      "val _ = if (case #lookupStruct PolyML.globalNameSpace \"Meta\" of NONE => false | SOME meta => " ^
        "Option.isSome (#lookupVal (PolyML.NameSpace.Structures.contents meta) \"loadPlan\")) then () " ^
        "else (HolbuildRuntime.write_text " ^ HolbuildToolchain.sml_string (Path.concat (dir, "abandoned")) ^
        " " ^ no_loader ^ "; OS.Process.exit OS.Process.failure);" ::
      "HolbuildRuntime.use " ^ HolbuildToolchain.sml_string (ahead_runtime_path ()) ^ ";" ::
      if_structure_has "Meta" ["moduleSourceLoader"]
        ("val _ = let val loader = !Meta.moduleSourceLoader in " ^
         "Meta.moduleSourceLoader := (fn use => fn file => (HolbuildAheadLoad.record file; loader use file)); " ^
         "HolbuildAheadLoad.loader := HolbuildRuntime.load; " ^
         "HolbuildAheadLoad.restore := (fn () => Meta.moduleSourceLoader := loader) end;") ::
      (* HOL put every directory of the project on the load path, the
         thousands under holbuild's checkpoints and logs too; none holds a
         module, and predicting a load manifest searches the path. *)
      "val _ = Meta.loadPath := List.filter (fn dir => not (String.isSubstring \"/.holbuild/checkpoints/\" (dir ^ \"/\") " ^
        "orelse String.isSubstring \"/.holbuild/logs/\" (dir ^ \"/\"))) (!Meta.loadPath);" ::
      "val _ = HolbuildAheadLoad.start " ^ HolbuildToolchain.sml_string dir ^ " " ^ Bool.toString share ^ " " ^
        Bool.toString module_heaps_read ^ ";" ::
      "structure HolbuildAheadPlainRuntime = HolbuildRuntime;" ::
      "structure HolbuildRuntime = struct open HolbuildRuntime val load = HolbuildAheadLoad.load end;" ::
      (load_lines @
       ["val _ = HolbuildAheadLoad.finish ();",
        (* The plain preload saves the heap later actions resume from. *)
        "structure HolbuildRuntime = HolbuildAheadPlainRuntime;"])
  in
    write_text path (String.concatWith "\n" lines ^ "\n")
  end

(* The theory action of a speculative run of NODE: staged under its own
   KEY, loading its dependencies through VIEW. *)
fun speculative_action root plan keys toolchain_key view key node : theory_action =
  let
    val action = theory_action root plan keys toolchain_key
                   (dependency_input_context_key toolchain_key plan keys node) node
    fun load (LoadObject stem) = LoadObject (view_stem view (in_root root stem))
      | load other = other
  in
    {input_key = key, deps_key = #deps_key action, inputs_key = #inputs_key action,
     package = #package action, logical = #logical action, relative_path = #relative_path action,
     source_file = #source_file action, source_name = #source_name action,
     script_dir = #script_dir action, inputs = #inputs action, loads = map load (#loads action),
     outputs = #outputs action, extra_outputs = #extra_outputs action}
  end

(* A pipelined attempt keeps promote_preload: under check, a theory built
   ahead or outlined first loads the same ancestors as its plain build. *)
fun speculative_policy (CheckpointPolicy {proof_steps, new_ir, tactic_timeout, heavy_tactic_timeout, promote_preload, checkpoint_saves, ...}) =
  CheckpointPolicy {checkpoint = false, theorem_checkpoints = false, checkpoint_saves = checkpoint_saves, checkpoint_target = false,
                    checkpoint_seconds = default_checkpoint_seconds, proof_steps = proof_steps,
                    new_ir = new_ir, tactic_timeout = tactic_timeout,
                    heavy_tactic_timeout = heavy_tactic_timeout,
                    trace_steps = false, repl_on_failure = false, trknl = false,
                    promote_preload = promote_preload, check_only = false}

(* An exec-action's checkpoint tree starts empty and is emptied after it,
   so a checkpoint nothing shares would only cost the child time: under
   --share-deps-heap it saves the deps heap alone (SAVE_HEAP), and without
   sharing nothing.  Proof steps and their timeouts stay as the spec says. *)
fun unshared_checkpoints_policy save_heap (CheckpointPolicy {checkpoint, checkpoint_saves, checkpoint_target, checkpoint_seconds, proof_steps, new_ir, tactic_timeout, heavy_tactic_timeout, trace_steps, repl_on_failure, trknl, promote_preload, check_only, ...}) =
  CheckpointPolicy {checkpoint = checkpoint andalso save_heap, theorem_checkpoints = false, checkpoint_saves = checkpoint_saves, checkpoint_target = checkpoint_target,
                    checkpoint_seconds = checkpoint_seconds, proof_steps = proof_steps,
                    new_ir = new_ir, tactic_timeout = tactic_timeout,
                    heavy_tactic_timeout = heavy_tactic_timeout,
                    trace_steps = trace_steps, repl_on_failure = repl_on_failure, trknl = trknl,
                    promote_preload = promote_preload, check_only = check_only}

fun signature_companion plan node =
  List.find
    (fn candidate => same_package_logical candidate node andalso
                     #kind (HolbuildBuildPlan.source_of candidate) = HolbuildSourceIndex.Sig)
    (HolbuildBuildPlan.lookup plan (HolbuildBuildPlan.logical_name node))

(* Builds the outline of library or signature NODE under BASE: its load
   manifests, its dependencies loaded through VIEW.  A theory's outline
   comes from its pipelined build (install_theory_outline). *)
fun build_outline project plan view base node =
  let
    val place = outline_path (project_artifact_root project) base
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.Sig => write_sml_like_manifest plan node ".ui" place (view_stem view)
      | HolbuildSourceIndex.Sml =>
          (write_sml_like_manifest plan node ".uo" place (view_stem view);
           case signature_companion plan node of
               NONE => write_object_manifest (place (one_with_suffix ".ui" (#objects (source_artifacts node)))) []
             | SOME companion =>
                 let val ui = one_with_suffix ".ui" (#objects (source_artifacts companion))
                     val from = view_stem view (drop_suffix ".ui" ui) ^ ".ui"
                 in write_object_manifest (place ui) (lines_of (read_text from)) end)
      | HolbuildSourceIndex.TheoryScript =>
          raise Error ("internal error: theory " ^ logical_name node ^ " outlined on its own")
  end

(* Installs the outline of theory NODE, which its pipelined build in STAGE
   published, under BASE, its dependencies loaded through VIEW. *)
fun install_theory_outline root plan view stage base node =
  let
    val place = outline_path root base
    val logical = logical_name node
    val published = stage_outline_dir stage
    val {sig_path, sml_path, data_path, theory_ui, theory_uo, ...} = theory_outputs node
    fun install ext path =
      (ensure_parent (place path);
       copy_binary (Path.concat(published, logical ^ ext)) (place path);
       link_or_copy_file (place path) (hfs_remapped_path (place path)))
    val metadata =
      read_generated_load_metadata
        {parents_report = Path.concat(stage, "holbuild-theory-parents.txt"),
         mldeps_report = Path.concat(stage, "holbuild-theory-mldeps.txt")}
  in
    install ".dat" data_path;
    install ".sig" sig_path;
    copy_rewriting_path {src = Path.concat(published, logical ^ ".sml"), dst = place sml_path,
                         replacements = stage_dat_replacements stage logical (place data_path)};
    link_or_copy_file (place sml_path) (hfs_remapped_path (place sml_path));
    write_object_manifest (place theory_ui) [place sig_path];
    write_object_manifest (place theory_uo)
      (map (view_stem view) (generated_theory_loads (plan_load_stem plan) metadata) @ [place sml_path])
  end

(* Runs F, calling ON_OUTLINE once the pipelined theory child in STAGE
   has published its outline, if it does: from a thread that watches for
   it while F runs, or after F if that thread didn't see it. *)
fun with_outline_watch stage on_outline f =
  let
    val ready = Path.concat(stage_outline_dir stage, "ready")
    val mutex = Mutex.mutex ()
    val finished = ref false
    val seen = ref false
    fun locked g = (Mutex.lock mutex; g () before Mutex.unlock mutex)
    fun published () = FS.access (ready, []) handle OS.SysErr _ => false
    fun claim () = locked (fn () => if !seen then false else (seen := true; true))
    fun watch () =
      if locked (fn () => !finished) then ()
      else if published () then (if claim () then on_outline () else ())
      else (OS.Process.sleep (Time.fromMilliseconds 30); watch ())
    val watcher = Thread.fork (watch, [])
    fun stop () =
      (locked (fn () => finished := true);
       while Thread.isActive watcher do OS.Process.sleep (Time.fromMilliseconds 10))
    val result = f () handle e => (stop (); raise e)
  in
    stop ();
    if published () andalso claim () then on_outline () else ();
    result
  end

exception AheadAbandoned of string

(* Starts the theory child of a pipelined build in STAGE ahead of LATE, its
   parents still being built, as exec-action --ahead-parent does: the child
   loads its other ancestors at once, and in each late parent's place its
   stand-in at STAND_IN (the parent's predicted manifest between an enter and
   a wait step), whose wait step lets the load go on once ARRIVED, polled,
   gives the parent's load stem.  Then RUN builds the theory, joining the
   child, which logs to LOG_DIR as RUN would.  The markers go in DIR.  Raises AheadAbandoned when ARRIVED raises
   it or the child's load differs from what the parents' manifests name.
   The child runs on this thread, so stopping this thread's children stops
   it; RUN runs on another. *)
fun load_ahead_locally {tc, root, plan, base_context, view, dir, late, stand_in, arrived}
                       (action : theory_action) stage log_dir run =
  let
    val _ = (prepare_theory_stage true false tc root action; remove_tree dir; ensure_dir dir)
    fun marker name = Path.concat (dir, name)
    fun drop name = write_text (marker name) ""
    val _ =
      write_ahead_preload
        {load_lines = map (theory_load_line root) (#loads action), dir = dir, share = false,
         path = Path.concat (stage, "holbuild-ahead-preload.sml")}
    val files =
      map (fn name => Path.concat (stage, name))
        ["holbuild-child-policy.sml", "holbuild-ahead-preload.sml", "holbuild-preload.sml",
         script_start_file, "holbuild-export-theory.sml"]
    val child : exn option option ref = ref NONE
    val result = ref NONE
    val owner = Thread.self ()
    fun child_done () = Option.isSome (!child)
    fun pause () = OS.Process.sleep (Time.fromMilliseconds 50)
    fun await_child () = if child_done () then () else (pause (); await_child ())
    fun stop_child () =
      if child_done () then () else (HolbuildProcessGroup.kill_thread_children owner; pause (); stop_child ())
    fun abandoned () = if file_exists (marker "abandoned") then SOME (read_text (marker "abandoned")) else NONE
    fun abandon_stopped what =
      raise AheadAbandoned
        (case (abandoned (), !child) of
             (SOME reason, _) => reason
           | (NONE, SOME (SOME e)) => "the child stopped " ^ what ^ ": " ^ General.exnMessage e
           | _ => "the child stopped " ^ what)
    fun wait_until ready =
      if ready () then ()
      else if child_done () then abandon_stopped "before its parents arrived"
      else (pause (); wait_until ready)
    fun resolve name = Option.map (fn (stem, order) => (view_stem view stem, order)) (plan_load_stem plan name)
    fun load (LoadObject stem) = LoadObject (view_stem view (in_root root stem))
      | load other = other
    fun write_parent_stand_in base parents_memo parent =
      let
        val stem = stand_in parent
        val predicted =
          predicted_theory_loads
            {root = root, cwd = FS.fullPath stage, holdir = FS.fullPath (#holdir tc), base = base,
             resolve = resolve, parents_memo = parents_memo,
             parent = {logical = logical_name parent, loads = map load (preload_loads root plan parent),
                       lib_manifests = []},
             source_text = read_text (source_file parent)}
      in
        write_stand_in {dir = dir, name = Path.file stem, stem = stem, predicted = predicted}
      end
      handle e as AheadAbandoned _ => raise e
           | e => raise AheadAbandoned ("cannot predict the load manifest of " ^ logical_name parent ^ ": " ^
                                        General.exnMessage e)
    fun arrive (parent, from) =
      let val name = Path.file (stand_in parent)
      in
        copy_binary (from ^ ".ui") (marker (name ^ ".ui"));
        copy_binary (from ^ ".uo") (marker (name ^ ".uo"));
        drop ("arrived-" ^ name)
      end
    (* A late parent's child has reached its stand-in's wait step. *)
    val seen_waiting = ref ([] : string list)
    fun note_waiting parent =
      let val name = Path.file (stand_in parent)
      in
        if List.exists (fn n => n = name) (!seen_waiting) orelse not (file_exists (marker ("waiting-" ^ name))) then ()
        else (seen_waiting := name :: !seen_waiting;
              pipeline_trace ("ahead waiting: " ^ #logical action ^ " for " ^ logical_name parent))
      end
    fun poll [] = ()
      | poll pending =
          let
            val came = List.mapPartial (fn parent => Option.map (fn from => (parent, from)) (arrived parent)) pending
            fun has_come parent = List.exists (fn (p, _) => HolbuildBuildPlan.key p = HolbuildBuildPlan.key parent) came
          in
            List.app arrive came;
            if not (null came) then ()
            else if child_done () then abandon_stopped "before its parents arrived"
            else (List.app note_waiting pending; pause ());
            poll (List.filter (not o has_come) pending)
          end
    (* The late parents' own manifests in place of their stand-ins, for a
       script that loads one itself. *)
    fun replace_stand_ins () =
      List.app
        (fn parent =>
            let val stem = stand_in parent and name = Path.file (stand_in parent)
            in
              List.app (fn suffix => write_object_manifest (stem ^ suffix) (lines_of (read_text (marker (name ^ suffix)))))
                [".ui", ".uo"]
            end)
        late
    fun join () =
      (wait_until (fn () => file_exists (marker "finishing"));
       replace_stand_ins ();
       drop "ready";
       await_child ();
       case (abandoned (), !child) of
           (SOME reason, _) => raise AheadAbandoned reason
         | (NONE, SOME (SOME e)) => raise e
         | _ => ())
    fun ahead () =
      (wait_until (fn () => file_exists (marker "base-loaded"));
       List.app (write_parent_stand_in (read_base_report (marker "base-loaded")) (ref (Binarymap.mkDict String.compare))) late;
       drop "stand-ins";
       poll late;
       set_attached_child (SOME join);
       run ())
    val _ =
      Thread.fork
        (fn () =>
            let val value = ahead ()
            in result := SOME (fn () => value) end
            handle e => (stop_child (); result := SOME (fn () => raise e)),
         [])
    val _ =
      child :=
        (* Only a speculative child, whose policy has no checkpoint target,
           loads ahead here. *)
        SOME ((run_hol_files_to_log tc (source_load_context false "cold") ahead_child_oom_score stage stage base_context
                 files "holbuild-build.log"
                 (SOME (current_build_log log_dir))
                 "hol run failed while building theory script";
               NONE)
              handle e => SOME e)
    fun await_result () = case !result of SOME value => value () | NONE => (pause (); await_result ())
  in
    await_result ()
  end

(* Proves theory NODE with its dependencies loaded through VIEW, staged
   under run name NAME, and leaves its outputs in the stage: in one HOL
   process that defers its proofs, publishes its outline once the script
   has run (ON_OUTLINE is then called with the stage), and proves them on
   several threads.  AHEAD, if given, starts the child ahead of the theory's
   late parents (load_ahead_locally). *)
fun build_speculative options tc project base_context plan keys toolchain_key run_dir view name on_outline ahead node =
  let
    val root = project_artifact_root project
    val policy = speculative_policy (checkpoint_policy_for_node options project node)
    val key = HolbuildBuildPlan.input_key_for keys node ^ ".spec" ^ name
    val action = speculative_action root plan keys toolchain_key view key node
    val stage = action_stage root action
    val checkpoint_root = Path.concat(run_dir, "checkpoints/" ^ name)
    val log_dir = Path.concat(run_dir, "logs/" ^ name)
    val source = source_file node
    val source_text = read_text source
    (* With proof steps on, the instrumented script defers the proofs. *)
    val deferred =
      if proof_steps_enabled policy then source_text
      else deferred_source (has_suspension_pruning tc) source_text (discover_theorem_boundaries_strict source source_text)
    fun run () =
      let
        val generated_metadata =
          with_outline_watch stage (fn () => on_outline stage)
            (fn () =>
                run_theory_action_checkpoints (fn () => ()) NONE (SOME log_dir) false policy tc root checkpoint_root base_context
                  action {original_source = source_text, script_source = deferred}
                  (action_checkpoints policy checkpoint_root action deferred))
        val _ =
          if path_exists (stage_finalized_marker stage) then ()
          else raise Error (logical_name node ^ ": the pipelined build ended before its deferred proofs were finalized")
      in
        {stage_root = stage_root_at root key, stage = stage, log_dir = log_dir,
         generated_metadata = generated_metadata}
      end
  in
    (case ahead of
         NONE => run ()
       | SOME start => start action stage log_dir run)
    handle e => (remove_tree (stage_root_at root key); raise e)
  end

fun build_error_message e =
  case e of
      Error msg => msg
    | ErrorWithDebugArtifacts (msg, _) => msg
    | _ => General.exnMessage e

fun build_error_debug_artifacts e =
  case e of
      ErrorWithDebugArtifacts (_, artifacts) => artifacts
    | _ => HolbuildStatus.no_debug_artifacts

(* E once fail_with_debug_artifacts has reported it: when that printed its
   diagnostic in full, the error names it in one line, so that the diagnostic
   is printed once, as for a theory that failed on a remote worker. *)
fun reported_failure e =
  if HolbuildStatus.failure_printed () then
    case e of
        Error msg => Error (HolbuildStatus.failure_brief msg)
      | ErrorWithDebugArtifacts (msg, artifacts) => ErrorWithDebugArtifacts (HolbuildStatus.failure_brief msg, artifacts)
      | _ => e
  else e

fun raise_build_failures failures =
  case failures of
      [] => ()
    | [(_, e)] => raise e
    | (_, first) :: _ =>
        let
          val msg = Int.toString (length failures) ^ " build failures:\n\n" ^
                    String.concatWith "\n\n" (map (fn (name, e) => name ^ ": " ^ build_error_message e) failures)
          val artifacts = build_error_debug_artifacts first
        in
          if HolbuildStatus.debug_artifacts_empty artifacts then raise Error msg
          else raise ErrorWithDebugArtifacts (msg, artifacts)
        end

fun build_serial is_settled is_failed dat_hash_cache status (options : build_options) tc project base_context plan keys toolchain_key budget_state =
  let
    val blocked = ref (Redblackmap.mkDict String.compare)
    val failures = ref []
    fun one node =
      let
        val key = HolbuildBuildPlan.key node
        val name = HolbuildBuildPlan.logical_name node
        val reason = List.mapPartial (fn dep => Redblackmap.peek (!blocked, HolbuildBuildPlan.key dep))
                       (HolbuildBuildPlan.direct_project_deps plan node)
      in
        case reason of
            cause :: _ =>
              (blocked := Redblackmap.insert (!blocked, key, cause);
               HolbuildStatus.skip status key name cause;
               SOME HolbuildStatus.UpToDate)
          | [] =>
              SOME (build_one is_settled is_failed NONE dat_hash_cache status options tc project base_context plan keys toolchain_key node)
              handle Thread.Interrupt => raise Thread.Interrupt
                   | e =>
                       (HolbuildStatus.fail_with_debug_artifacts status key name
                          (build_error_message e) (build_error_debug_artifacts e);
                        if #fail_fast options then raise reported_failure e
                        else (blocked := Redblackmap.insert (!blocked, key, name);
                              if is_failed node then () else failures := (name, reported_failure e) :: !failures;
                              NONE))
      end
    fun loop [] = ()
      | loop (node :: rest) =
          (case one node of
               SOME outcome =>
                 if outcome_may_create_checkpoints options project node outcome then
                   Option.app (fn state => refresh_checkpoint_budget_after_node state project node []) budget_state
                 else ()
             | NONE => ();
           loop rest)
  in
    loop (HolbuildBuildPlan.selected_nodes plan);
    raise_build_failures (rev (!failures))
  end

fun build_parallel is_settled is_failed dat_hash_cache status options tc project base_context plan keys toolchain_key jobs budget_state =
  let
    (* Keep scheduler state explicit and reusable: precompute reverse dependency
       edges once, then release dependents by decrementing remaining_dep counts.
       Do not add a serial all-up-to-date preflight in front of this path; that
       duplicates the unchanged-prefix work before any parallel worker can run. *)
    val selected = HolbuildBuildPlan.selected_nodes plan
    val node_count = length selected
    val nodes = Vector.fromList selected
    val key_index = HolbuildBuildPlan.build_key_index selected
    val remaining_deps = Array.array (node_count, 0)
    val dependents = Array.array (node_count, [] : int list)
    val ready = ref ([] : int list)
    val priority_ready_count = ref 0
    val mutex = Mutex.mutex ()
    val cv = ConditionVar.conditionVar ()
    val running = ref 0
    val priority_running = ref 0
    val completed = ref 0
    val active = ref jobs
    val active_nodes = Array.array (node_count, false)
    fun int_compare (left : int, right : int) =
      if left < right then LESS else if left > right then GREATER else EQUAL
    val active_ids : int Binaryset.set ref = ref (Binaryset.empty int_compare)
    (* A checkpoint refresh may unlink whole Poly/ML saved-state families.  Keep
       dispatch closed from the protected-family snapshot through eviction, and
       hand consecutive refreshes directly to the next completing worker so
       there is no dispatch window between them. *)
    val checkpoint_maintenance_owner = ref (NONE : int option)
    val checkpoint_maintenance_queue = ref ([] : int list)
    val failures = ref ([] : (string * exn) list)
    val skipped = Array.array (node_count, false)
    val failed_prefix_priority = Array.array (node_count, NONE : bool option)

    (* Pipelining state; see "Pipelined builds" above.  A node is committed
       once its outputs are final.  Each outline and attempt carries a
       generation number, unique in the run, and the set of nodes whose
       outlines it loaded, transitively; an owner is the worker thread
       running it.  An attempt is AQueued while it waits in attempt_queue
       and ARunning once a worker has it. *)
    val pipelining = pipeline_enabled options
    val root = project_artifact_root project
    val run_dir =
      Path.concat(root, ".holbuild/outline/" ^
                        LargeInt.toString (SysWord.toLargeInt (Posix.Process.pidToWord (Posix.ProcEnv.getpid ()))))
    datatype outline_state =
        ONone | OOff
      | ORunning of int * int Binaryset.set
      | OReady of int * string * int Binaryset.set
    datatype attempt_state =
        ANone | AOff
      | AQueued of int * int Binaryset.set
      | ARunning of int * int Binaryset.set
      | ADone of int * int Binaryset.set * speculative_result
    datatype work =
        PlainWork of int
      | CommitWork of int * speculative_result
      | OutlineWork of int * int * (HolbuildBuildPlan.node * string) list
      (* An attempt's late parents, each with its producer when the
         attempt started: the generation of its attempt, or NONE for its
         plain build. *)
      | AttemptWork of int * int * (HolbuildBuildPlan.node * string) list * (int * int option) list
    datatype 'a speculation = Succeeded of 'a | NotCold | Failed of string | Abandoned of string
    val deps_of = Array.array (node_count, [] : int list)
    val committed = Array.array (node_count, false)
    val plain_started = Array.array (node_count, false)
    val outline = Array.array (node_count, ONone)
    val attempt = Array.array (node_count, ANone)
    val outline_owner = Array.array (node_count, NONE : (int * Thread.thread) option)
    val attempt_owner = Array.array (node_count, NONE : (int * Thread.thread) option)
    (* The worker that took each node's plain build. *)
    val cold = Array.array (node_count, NONE : bool option)
    (* Whether a theory's ready outline exports what its outputs on disk do. *)
    val outline_unchanged = Array.array (node_count, false)
    (* Attempts started ahead of late parents: each one's generation and
       how many of its late parents have yet to arrive; and the theories
       whose attempt ahead was abandoned. *)
    val waiting_ahead = ref ([] : (int * int) list)
    val started_ahead = Array.array (node_count, false)
    val no_ahead = Array.array (node_count, false)
    (* Whether a theory would cut off on its dependencies' outputs on disk
       when first considered to start ahead: a late parent's outline can't
       show whether it will. *)
    val ahead_cuts_off = Array.array (node_count, NONE : bool option)
    val ahead_cap = Int.min (6, jobs div 3)
    val ahead_candidates = ref ([] : int list)
    val ahead_listed = Array.array (node_count, false)
    val outline_skips = ref (Binaryset.addList (Binaryset.empty String.compare,
                                          if pipelining then read_outline_skips root else []))
    val next_gen = ref 0
    val outline_queue = ref ([] : (int * int) list)
    val attempt_queue = ref ([] : (int * int) list)
    val commit_queue = ref ([] : (int * speculative_result) list)
    val counts = {outlines = ref 0, outline_failures = ref 0, gate_failures = ref 0,
                  attempt_failures = ref 0, withheld = ref 0}
    val _ = if pipelining then remove_tree (Path.concat(root, ".holbuild/outline")) else ()
    val _ = pipeline_proof_threads :=
              (case Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_PROOF_THREADS") of
                   SOME n => if n > 0 then n
                             else raise Error ("HOLBUILD_PROOF_THREADS must be a positive integer, not " ^ Int.toString n)
                 | NONE => Int.min (4, jobs))
    val context_tactics = pipelining andalso has_context_tactics tc

    fun node_name id = HolbuildBuildPlan.logical_name (Vector.sub (nodes, id))

    fun node_id node = HolbuildBuildPlan.indexed_key_id key_index (HolbuildBuildPlan.key node)

    fun node_may_create_checkpoints node =
      case #kind (HolbuildBuildPlan.source_of node) of
          HolbuildSourceIndex.TheoryScript =>
            let val policy = checkpoint_policy_for_node options project node
            in checkpoint_enabled policy andalso checkpoint_saves_enabled policy end
        | _ => false

    val checkpoints_possible = List.exists node_may_create_checkpoints selected

    val empty_protected_bases : string Binaryset.set = Binaryset.empty String.compare

    fun mark_active_node id =
      (Array.update (active_nodes, id, true);
       active_ids := Binaryset.add (!active_ids, id))

    fun clear_active_node id =
      (Array.update (active_nodes, id, false);
       active_ids := (Binaryset.delete (!active_ids, id) handle Binaryset.NotFound => !active_ids))

    fun failed_prefix_priority_node id =
      case Array.sub (failed_prefix_priority, id) of
          SOME value => value
        | NONE =>
            let val value =
                  (node_has_failed_prefix_checkpoint project (Vector.sub (nodes, id))
                   handle _ => false)
            in Array.update (failed_prefix_priority, id, SOME value); value end

    fun add_ready id =
      (if failed_prefix_priority_node id then
         priority_ready_count := !priority_ready_count + 1
       else ();
       ready := id :: !ready)

    fun register_node (id, node) =
      let val deps = HolbuildBuildPlan.direct_project_deps plan node
      in
        Array.update (remaining_deps, id, length deps);
        Array.update (deps_of, id, map node_id deps);
        List.app
          (fn dep =>
              let val dep_id = node_id dep
              in Array.update (dependents, dep_id, id :: Array.sub (dependents, dep_id)) end)
          deps
      end

    fun register_nodes id =
      if id >= node_count then ()
      else (register_node (id, Vector.sub (nodes, id)); register_nodes (id + 1))

    val _ = register_nodes 0

    (* A node's rank: the longest chain of selected dependents below it,
       then its count of descendants.  A restore-only build runs no theory,
       so ranking it would only cost time (the descendant counts take
       O(N * E / 8) up front): it takes ready nodes in ready-list order
       (most recently readied first). *)
    val ranked = not (#restore_only options)
    val critical_depth = Array.array (node_count, ~1)
    fun depth id =
      if Array.sub (critical_depth, id) >= 0 then Array.sub (critical_depth, id)
      else
        let val d = List.foldl (fn (c, m) => Int.max (m, 1 + depth c)) 0 (Array.sub (dependents, id))
        in Array.update (critical_depth, id, d); d end
    val descendant_count = Array.array (node_count, 0)
    val _ =
      if not ranked then ()
      else
      let
        val width = (node_count + 7) div 8
        val sets = Array.array (node_count, NONE : Word8Array.array option)
        fun mark set id =
          Word8Array.update (set, id div 8,
                             Word8.orb (Word8Array.sub (set, id div 8), Word8.<< (0w1, Word.fromInt (id mod 8))))
        fun descendants id =
          case Array.sub (sets, id) of
              SOME set => set
            | NONE =>
                let val set = Word8Array.array (width, 0w0)
                in
                  List.app (fn c => let val below = descendants c
                                    in Word8Array.modifyi (fn (i, w) => Word8.orb (w, Word8Array.sub (below, i))) set;
                                       mark set c
                                    end)
                    (Array.sub (dependents, id));
                  Array.update (sets, id, SOME set);
                  set
                end
        fun bits w = if w = 0w0 then 0 else Word8.toInt (Word8.andb (w, 0w1)) + bits (Word8.>> (w, 0w1))
      in
        List.app (fn id => Array.update (descendant_count, id,
                                         Word8Array.foldl (fn (w, n) => n + bits w) 0 (descendants id)))
          (List.tabulate (node_count, fn id => id))
      end
    fun outranks (a, b) =
      depth a > depth b orelse (depth a = depth b andalso Array.sub (descendant_count, a) > Array.sub (descendant_count, b))

    fun first_matching matches skipped ids =
      case ids of
          [] => NONE
        | id :: rest =>
            if matches id then SOME (id, List.revAppend (skipped, rest))
            else first_matching matches (id :: skipped) rest

    (* The best-ranked of IDS that MATCHES, and the others. *)
    fun best_matching matches ids =
      if not ranked then first_matching matches [] ids
      else
      case List.filter matches ids of
          [] => NONE
        | first :: rest =>
            let val best = List.foldl (fn (id, b) => if outranks (id, b) then id else b) first rest
            in SOME (best, List.filter (fn id => id <> best) ids) end

    val priority_focus = Array.array (node_count, false)
    val priority_focus_remaining = ref 0
    val priority_mode = ref false

    fun mark_priority_focus id =
      if Array.sub (priority_focus, id) then ()
      else
        let
          val node = Vector.sub (nodes, id)
          val deps = HolbuildBuildPlan.direct_project_deps plan node
          val _ = Array.update (priority_focus, id, true)
          val _ = priority_focus_remaining := !priority_focus_remaining + 1
        in
          List.app (mark_priority_focus o node_id) deps
        end

    fun mark_priority_root id =
      let val node = Vector.sub (nodes, id)
          val has = not (is_settled node) andalso
                    (node_has_failed_prefix_checkpoint project node handle _ => false)
      in
        Array.update (failed_prefix_priority, id, SOME has);
        if has then (priority_mode := true; mark_priority_focus id) else ()
      end

    fun mark_priority_roots id =
      if id >= node_count then ()
      else (mark_priority_root id; mark_priority_roots (id + 1))

    (* Replay retained failures before unrelated ready work.  This scheduling
       policy is independent of whether a post-failure REPL was requested. *)
    val _ = mark_priority_roots 0

    fun signal () = ConditionVar.broadcast cv
    fun lock () = Mutex.lock mutex
    fun unlock () = Mutex.unlock mutex

    fun priority_focus_node id = Array.sub (priority_focus, id)

    fun note_ready_pop priority =
      if priority then priority_ready_count := !priority_ready_count - 1 else ()

    (* The best-ranked ready node, retained failures' first. *)
    fun pop_ready () =
      let
        fun take matches priority =
          case best_matching matches (!ready) of
              SOME (id, remaining) => (ready := remaining; note_ready_pop (priority id); SOME (id, priority id))
            | NONE => NONE
      in
        if null (!ready) then NONE
        else if !priority_mode andalso !priority_focus_remaining > 0 then
          take priority_focus_node failed_prefix_priority_node
        else
          (priority_mode := false;
           if !priority_ready_count > 0 andalso List.exists failed_prefix_priority_node (!ready) then
             take failed_prefix_priority_node (fn _ => true)
           else if !priority_running > 0 then NONE
           else take (fn _ => true) (fn _ => false))
      end

    fun is_theory id =
      #kind (HolbuildBuildPlan.source_of (Vector.sub (nodes, id))) = HolbuildSourceIndex.TheoryScript

    (* A theory that can't pipeline builds only from its committed parents. *)
    fun speculable id =
      let val node = Vector.sub (nodes, id)
      in
        context_tactics andalso is_theory id andalso not (is_settled node) andalso Array.sub (cold, id) <> SOME false andalso
        pipelinable options project plan node andalso
        not (failed_prefix_priority_node id) andalso
        not (Binaryset.member (!outline_skips, HolbuildBuildPlan.input_key_for keys node))
      end

    fun outlinable id =
      not (null (Array.sub (dependents, id))) andalso (not (is_theory id) orelse speculable id)

    (* Whether theory ID would cut off early (build_theory_node) if it built
       now, on the outputs its dependencies have on disk.  Only scheduling
       reads it: its build checks again, and reports what fails here.  Until
       its dependencies have built, their outputs can change under the check,
       so it then remembers no digest or hash of them. *)
    fun cuts_off id =
      let
        val node = Vector.sub (nodes, id)
        val (deps_key, hashes) =
          if Array.sub (remaining_deps, id) = 0 then (deps_output_key, dat_hash_cache)
          else (probe_deps_output_key, new_file_hash_cache ())
      in
        not (force_node options project node) andalso
        Option.isSome
          (early_cutoff_metadata deps_key hashes (#allow_cache_timeout_discrepancy options)
             (checkpoint_policy_for_node options project node) project plan toolchain_key node)
      end
      handle _ => false

    fun new_gen () = (next_gen := !next_gen + 1; !next_gen)

    fun view_of consumed =
      map (fn id =>
              case Array.sub (outline, id) of
                  OReady (_, base, _) => (Vector.sub (nodes, id), base)
                | _ => raise Error ("internal error: the outline of " ^ node_name id ^ " is gone"))
          (Binaryset.listItems consumed)

    fun pop_outline () =
      case !outline_queue of
          [] => NONE
        | (id, gen) :: rest =>
            (outline_queue := rest;
             case Array.sub (outline, id) of
                 ORunning (current, consumed) =>
                   if current = gen andalso not (Array.sub (committed, id)) andalso not (Array.sub (skipped, id)) then
                     (Array.update (outline_owner, id, SOME (gen, Thread.self ()));
                      SOME (OutlineWork (id, gen, view_of consumed)))
                   else pop_outline ()
               | _ => pop_outline ())

    fun available id =
      Array.sub (committed, id) orelse (case Array.sub (outline, id) of OReady _ => true | _ => false)

    fun consumed_by deps =
      List.foldl
        (fn (dep, acc) =>
            if Array.sub (committed, dep) then acc
            else case Array.sub (outline, dep) of
                     OReady (_, _, consumed) => Binaryset.add (Binaryset.union (acc, consumed), dep)
                   | _ => acc)
        (Binaryset.empty int_compare) deps

    (* Whether node ID is being built: a worker has its build, its commit,
       its attempt or its outline, or its attempt is done and waits to
       commit. *)
    fun producing id =
      Array.sub (active_nodes, id) orelse Option.isSome (Array.sub (outline_owner, id)) orelse
      (case Array.sub (attempt, id) of ARunning _ => true | ADone _ => true | _ => false)

    (* Which build of a late parent ID an attempt waits for: its attempt's
       generation, or NONE for its plain build. *)
    fun producer id =
      case Array.sub (attempt, id) of ARunning (gen, _) => SOME gen | ADone (gen, _, _) => SOME gen | _ => NONE

    (* A parent an attempt can start ahead of: a theory being built on
       parents that are all available, and not itself still waiting for
       late parents of its own, whose outlines it hasn't loaded yet. *)
    fun late_parent id =
      not (available id) andalso is_theory id andalso producing id andalso
      not (case producer id of SOME g => List.exists (fn (w, _) => w = g) (!waiting_ahead) | NONE => false) andalso
      List.all available (Array.sub (deps_of, id))

    (* Whether a dependent of ID could start on its outline. *)
    fun has_eligible_child id =
      List.exists (fn c => List.all (fn d => d = id orelse available d orelse producing d) (Array.sub (deps_of, c)))
        (Array.sub (dependents, id))

    fun note_ahead_candidate id =
      if Array.sub (ahead_listed, id) then ()
      else (Array.update (ahead_listed, id, true); ahead_candidates := id :: !ahead_candidates)

    fun dispatched id = List.app note_ahead_candidate (Array.sub (dependents, id))

    fun start_attempt id gen consumed late =
      (Array.update (attempt, id, ARunning (gen, consumed));
       if outlinable id then Array.update (outline, id, ORunning (gen, consumed)) else ();
       Array.update (attempt_owner, id, SOME (gen, Thread.self ()));
       dispatched id;
       SOME (AttemptWork (id, gen, view_of consumed, late)))

    fun pop_commit () =
      case !commit_queue of
          [] => NONE
        | (id, result) :: rest =>
            (commit_queue := rest; mark_active_node id; dispatched id; SOME (CommitWork (id, result)))

    (* The best-ranked queued attempt still current. *)
    fun best_attempt () =
      let
        fun current (id, gen) =
          not (Array.sub (committed, id)) andalso not (Array.sub (skipped, id)) andalso
          (case Array.sub (attempt, id) of AQueued (g, _) => g = gen | _ => false)
        val _ = attempt_queue := List.filter current (!attempt_queue)
      in
        Option.map #1 (best_matching (fn _ => true) (map #1 (!attempt_queue)))
      end

    fun take_attempt id =
      case (List.find (fn (queued, _) => queued = id) (!attempt_queue), Array.sub (attempt, id)) of
          (SOME (_, gen), AQueued (_, consumed)) =>
            (attempt_queue := List.filter (fn (queued, _) => queued <> id) (!attempt_queue);
             start_attempt id gen consumed [])
        | _ => NONE

    (* The late parents of theory ID, if it can start its attempt ahead of
       them now. *)
    fun ahead_of id =
      let val deps = Array.sub (deps_of, id)
      in
        if Array.sub (no_ahead, id) orelse not (List.all (fn d => available d orelse late_parent d) deps) then NONE
        else
          case List.filter (not o available) deps of
              [] => NONE
            | late =>
                if not (speculable id) then NONE
                else
                  let
                    val cut =
                      case Array.sub (ahead_cuts_off, id) of
                          SOME known => known
                        | NONE => let val known = cuts_off id in Array.update (ahead_cuts_off, id, SOME known); known end
                  in
                    if cut then NONE else SOME late
                  end
      end

    (* The best-ranked theory that can start its attempt ahead of its late
       parents, if one may start. *)
    fun best_ahead () =
      (* Under machine memory admission a child waiting ahead would hold a
         lease its late parent's build may need. *)
      if not pipelining orelse Option.isSome (!HolbuildMachineMemory.settings) orelse
         length (!waiting_ahead) >= ahead_cap orelse jobs - !running <= 1 then NONE
      else
        let
          fun waits id =
            not (Array.sub (committed, id)) andalso not (Array.sub (skipped, id)) andalso
            not (Array.sub (plain_started, id)) andalso Array.sub (remaining_deps, id) > 0 andalso
            (case Array.sub (attempt, id) of ANone => true | _ => false)
          val (kept, gone) = List.partition waits (!ahead_candidates)
          val _ = List.app (fn id => Array.update (ahead_listed, id, false)) gone
          val _ = ahead_candidates := kept
        in
          Option.map #1 (best_matching (Option.isSome o ahead_of) kept)
        end

    fun start_ahead id =
      case ahead_of id of
          NONE => NONE
        | SOME late =>
            let
              val gen = new_gen ()
              (* The outlines a late parent's outline will load; one with
                 no attempt running comes built, loading none. *)
              fun consumed_of p =
                case Array.sub (attempt, p) of
                    ARunning (_, consumed) => consumed
                  | _ => Binaryset.empty int_compare
              val consumed =
                List.foldl (fn (p, acc) => Binaryset.union (acc, consumed_of p))
                  (consumed_by (Array.sub (deps_of, id))) late
            in
              waiting_ahead := (gen, length late) :: !waiting_ahead;
              Array.update (started_ahead, id, true);
              pipeline_trace ("dispatch ahead: " ^ node_name id ^ " (late " ^
                              String.concatWith ", " (map node_name late) ^ ")");
              start_attempt id gen consumed (map (fn p => (p, producer p)) late)
            end

    (* A ready node, pipelined if a child could start on its outline and a
       worker would still be left over once every ready node ranked as high
       had one.  The commit and outline queues are empty here, and running
       doesn't count this worker yet. *)
    fun dispatch_ready (id, priority) =
      if pipelining andalso speculable id then
        let
          val free = jobs - !running
          val ahead_of_it = length (List.filter (fn r => depth r >= depth id) (!ready))
          val pipelined = outlinable id andalso has_eligible_child id andalso 1 + ahead_of_it < free
        in
          pipeline_trace ("dispatch " ^ (if pipelined then "pipelined" else "plain") ^ ": " ^
                          node_name id ^ " (ranked ahead " ^ Int.toString ahead_of_it ^
                          ", free " ^ Int.toString free ^ ")");
          if pipelined then
            (Array.update (plain_started, id, false);
             start_attempt id (new_gen ()) (Binaryset.empty int_compare) [])
          else (mark_active_node id; dispatched id;
                SOME (PlainWork id))
        end
      else
        (mark_active_node id;
         dispatched id;
         if priority then priority_running := !priority_running + 1 else ();
         SOME (PlainWork id))

    (* Commits, then outlines, then the deepest of the best-ranked ready
       node, queued attempt and attempt that can start ahead, in that order
       on equal depth.  A retained failure's replay goes first. *)
    fun pop_work () =
      case pop_commit () of
          SOME work => SOME work
        | NONE =>
            case pop_outline () of
                SOME work => SOME work
              | NONE =>
                  let
                    (* A retained failure's focus prerequisites go before any speculation. *)
                    val focused = !priority_mode andalso !priority_focus_remaining > 0
                    val ready_pick = pop_ready ()
                    val first = case ready_pick of SOME (_, priority) => priority orelse focused | NONE => false
                    val attempt_pick = best_attempt ()
                    val ahead_pick = if first then NONE else best_ahead ()
                    fun beats (SOME a) (SOME b) = depth a > depth b
                      | beats (SOME _) NONE = true
                      | beats NONE _ = false
                    fun put_back () = Option.app (fn (id, _) => add_ready id) ready_pick
                    val ready_id = Option.map #1 ready_pick
                  in
                    if first then dispatch_ready (valOf ready_pick)
                    else if beats attempt_pick ready_id andalso not (beats ahead_pick attempt_pick) then
                      (put_back (); take_attempt (valOf attempt_pick))
                    else if beats ahead_pick ready_id andalso beats ahead_pick attempt_pick then
                      (put_back (); start_ahead (valOf ahead_pick))
                    else
                      case ready_pick of
                          SOME pick => dispatch_ready pick
                        | NONE => NONE
                  end

    fun next_work_locked () =
            if #fail_fast options andalso not (null (!failures)) then NONE
            else if Option.isSome (!checkpoint_maintenance_owner) then
              (ConditionVar.wait (cv, mutex); next_work_locked ())
            else
              case pop_work () of
                  SOME work => (running := !running + 1; SOME work)
                | NONE =>
                    if !completed = node_count andalso !running = 0 then NONE
                    else (ConditionVar.wait (cv, mutex); next_work_locked ())

    fun with_lock f =
      (lock (); f () before unlock ())
      handle e => (unlock (); raise e)

    fun next_work () = with_lock next_work_locked

    fun stop_owner owners id gen =
      case Array.sub (owners, id) of
          SOME (owner_gen, thread) =>
            if owner_gen = gen then
              (HolbuildProcessGroup.kill_thread_children thread; Array.update (owners, id, NONE))
            else ()
        | NONE => ()

    (* Starts what node ID can do now, once its dependencies are committed
       or outlined: a library's outline; while some are only outlined, a
       theory's speculative attempt, queued.  Once they are all committed,
       its build: a commit of its attempt, if it has one, or the ready
       queue, where dispatch_ready decides whether to pipeline it.  An
       attempt still queued then stays queued if a child could load its
       outline, on its built parents; otherwise it is withdrawn.

       A theory that would cut off early runs no HOL, so it gets no attempt:
       not while every theory outline it would load exports what that
       theory's outputs on disk do and it cuts off on those (they are its
       real parents' unless a gate then fails, and it builds plain once they
       commit), and not once its dependencies are committed and it cuts off
       on them. *)
    fun consider_locked id =
      if Array.sub (committed, id) orelse Array.sub (skipped, id) then ()
      else
        let
          (* A parent's outline or commit can change whether it cuts off. *)
          val _ = Array.update (ahead_cuts_off, id, NONE)
          val deps = Array.sub (deps_of, id)
          val all_available = pipelining andalso List.all available deps
          val _ =
            case Array.sub (outline, id) of
                ONone =>
                  if all_available andalso not (is_theory id) andalso outlinable id then
                    let val gen = new_gen ()
                    in
                      Array.update (outline, id, ORunning (gen, consumed_by deps));
                      outline_queue := !outline_queue @ [(id, gen)]
                    end
                  else ()
              | _ => ()
          val _ =
            case Array.sub (attempt, id) of
                ANone =>
                  if not (Array.sub (plain_started, id)) andalso Array.sub (remaining_deps, id) > 0 andalso
                     all_available andalso speculable id then
                    let
                      val consumed = consumed_by deps
                      fun unchanged p = not (is_theory p) orelse Array.sub (outline_unchanged, p)
                    in
                      if List.all unchanged (Binaryset.listItems consumed) andalso cuts_off id then
                        (Array.update (attempt, id, AOff);
                         pipeline_trace ("cutoff expected: " ^ node_name id))
                      else
                        let val gen = new_gen ()
                        in
                          Array.update (attempt, id, AQueued (gen, consumed));
                          attempt_queue := !attempt_queue @ [(id, gen)]
                        end
                    end
                  else if pipelining andalso Array.sub (remaining_deps, id) > 0 then note_ahead_candidate id
                  else ()
              | _ => ()
          fun make_ready () =
            (if speculable id andalso cuts_off id then Array.update (cold, id, SOME false) else ();
             Array.update (plain_started, id, true);
             add_ready id)
        in
          if Array.sub (plain_started, id) orelse Array.sub (remaining_deps, id) > 0 then ()
          else
            case Array.sub (attempt, id) of
                ADone (_, _, result) =>
                  (Array.update (plain_started, id, true);
                   commit_queue := !commit_queue @ [(id, result)])
              | ARunning _ => ()
              | AQueued (gen, _) =>
                  (* An attempt on the spine stays queued, on built parents. *)
                  if outlinable id andalso not (cuts_off id) then
                    Array.update (attempt, id, AQueued (gen, Binaryset.empty int_compare))
                  else (Array.update (attempt, id, ANone); make_ready ())
              | _ => make_ready ()
        end

    (* Drops every outline and attempt that loaded node P's outline, which
       failed its gate, and starts them again. *)
    fun drop_consumers_locked p =
      let
        fun uses consumed = Binaryset.member (consumed, p)
        fun drop id =
          let
            val outline_hit =
              case Array.sub (outline, id) of
                  ORunning (gen, consumed) =>
                    uses consumed andalso (stop_owner outline_owner id gen; true)
                | OReady (_, _, consumed) => uses consumed
                | _ => false
            val attempt_hit =
              case Array.sub (attempt, id) of
                  AQueued (_, consumed) => uses consumed
                | ARunning (gen, consumed) =>
                    uses consumed andalso (stop_owner attempt_owner id gen; true)
                | ADone (_, consumed, {stage_root, ...}) =>
                    uses consumed andalso (remove_tree stage_root; true)
                | _ => false
          in
            if outline_hit then
              (Array.update (outline, id, ONone); pipeline_trace ("dropped outline: " ^ node_name id))
            else ();
            if attempt_hit then
              (Array.update (attempt, id, ANone);
               (* An attempt started ahead doesn't start ahead again. *)
               if Array.sub (started_ahead, id) then Array.update (no_ahead, id, true) else ();
               pipeline_trace ("dropped attempt: " ^ node_name id))
            else ();
            outline_hit orelse attempt_hit
          end
      in
        List.app consider_locked (List.filter drop (List.tabulate (node_count, fn id => id)))
      end

    fun release_dependent child_id =
      (Array.update (remaining_deps, child_id, Array.sub (remaining_deps, child_id) - 1);
       consider_locked child_id)

    fun finish_priority_focus id =
      if priority_focus_node id then priority_focus_remaining := !priority_focus_remaining - 1 else ()

    fun finish_priority id =
      (finish_priority_focus id;
       if failed_prefix_priority_node id then priority_running := !priority_running - 1 else ())

    fun active_node_ids_snapshot_locked () =
      Binaryset.listItems (!active_ids)

    fun protected_bases_for_ids ids =
      Binaryset.listItems
        (List.foldl
           (* A child resumes only from a heap in its own checkpoint family.
              Project dependencies are loaded from ordinary .uo/.dat artifacts,
              so protecting their checkpoint families pins completed, unused
              state and can defeat the configured budget on a wide/deep graph. *)
           (fn (id, acc) =>
               Binaryset.add
                 (acc, checkpoint_base project (Vector.sub (nodes, id))))
           empty_protected_bases
           ids)

    fun finish_success_transition_locked id =
      (running := !running - 1;
       clear_active_node id;
       finish_priority id;
       completed := !completed + 1;
       Array.update (committed, id, true);
       List.app release_dependent (Array.sub (dependents, id)))

    fun wait_for_no_checkpoint_maintenance_locked () =
      case !checkpoint_maintenance_owner of
          NONE => ()
        | SOME _ =>
            (ConditionVar.wait (cv, mutex);
             wait_for_no_checkpoint_maintenance_locked ())

    fun finish_success id =
      with_lock
        (fn () =>
            (wait_for_no_checkpoint_maintenance_locked ();
             finish_success_transition_locked id;
             signal ()))

    fun enqueue_checkpoint_maintenance_locked id =
      case !checkpoint_maintenance_owner of
          NONE => checkpoint_maintenance_owner := SOME id
        | SOME _ =>
            checkpoint_maintenance_queue := !checkpoint_maintenance_queue @ [id]

    fun wait_for_checkpoint_maintenance_turn_locked id =
      case !checkpoint_maintenance_owner of
          SOME owner =>
            if owner = id then ()
            else
              (ConditionVar.wait (cv, mutex);
               wait_for_checkpoint_maintenance_turn_locked id)
        | NONE => raise Error "checkpoint maintenance owner disappeared"

    fun begin_checkpoint_maintenance id =
      with_lock
        (fn () =>
            let
              val _ = enqueue_checkpoint_maintenance_locked id
              val _ = wait_for_checkpoint_maintenance_turn_locked id
            in
              (* The completing node is still active here.  So are workers that
                 completed during an earlier pass and are waiting their turn. *)
              protected_bases_for_ids (active_node_ids_snapshot_locked ())
            end)

    fun advance_checkpoint_maintenance_locked id =
      case !checkpoint_maintenance_owner of
          SOME owner =>
            if owner <> id then raise Error "checkpoint maintenance owner mismatch"
            else
              (case !checkpoint_maintenance_queue of
                   [] => checkpoint_maintenance_owner := NONE
                 | next :: rest =>
                     (checkpoint_maintenance_owner := SOME next;
                      checkpoint_maintenance_queue := rest))
        | NONE => raise Error "checkpoint maintenance finished without an owner"

    fun finish_checkpoint_maintenance id =
      with_lock
        (fn () =>
            (finish_success_transition_locked id;
             advance_checkpoint_maintenance_locked id;
             signal ()))

    fun skip_descendants cause id =
      if Array.sub (skipped, id) then ()
      else
        let val node = Vector.sub (nodes, id)
        in
          Array.update (skipped, id, true);
          completed := !completed + 1;
          finish_priority_focus id;
          (* Its speculative work can never commit. *)
          (case Array.sub (attempt, id) of ARunning (gen, _) => stop_owner attempt_owner id gen | _ => ());
          (case Array.sub (outline, id) of ORunning (gen, _) => stop_owner outline_owner id gen | _ => ());
          HolbuildStatus.skip status (HolbuildBuildPlan.key node) (HolbuildBuildPlan.logical_name node) cause;
          List.app (skip_descendants cause) (Array.sub (dependents, id))
        end

    fun finish_failure id e =
      let
        val first_failure =
          with_lock
            (fn () =>
                let
                  val _ = running := !running - 1
                  val _ = clear_active_node id
                  val _ = finish_priority id
                  val _ = completed := !completed + 1
                  val first = null (!failures)
                  val node = Vector.sub (nodes, id)
                  val name = HolbuildBuildPlan.logical_name node
                  val _ = if is_failed node then () else failures := (name, e) :: !failures
                  val _ = if #fail_fast options then ()
                          else List.app (skip_descendants name) (Array.sub (dependents, id))
                in
                  signal ();
                  first
                end)
      in
        if first_failure andalso #fail_fast options then HolbuildToolchain.cleanup_active_children () else ()
      end

    fun worker_exit () =
      with_lock (fn () => (active := !active - 1; signal ()))

    fun speculation_stopped_locked () =
      #fail_fast options andalso not (null (!failures))

    (* The first call for a theory checks whether it would build from source,
       outside the lock: the check may copy a remote cache entry. *)
    fun cold_node id =
      case with_lock (fn () => Array.sub (cold, id)) of
          SOME value => value
        | NONE =>
            let val value = builds_from_source options project keys (Vector.sub (nodes, id))
            in with_lock (fn () => Array.update (cold, id, SOME value)); value end

    fun speculate run =
      run () handle AheadAbandoned msg => Abandoned msg | e => Failed (build_error_message e)

    fun finish_outline_locked id gen base outcome =
      (running := !running - 1;
       (case Array.sub (outline, id) of
            ORunning (current, consumed) =>
              if current <> gen orelse speculation_stopped_locked () orelse Array.sub (skipped, id) then ()
              else
                (Array.update (outline_owner, id, NONE);
                 case outcome of
                     Succeeded () =>
                       (Array.update (outline, id, OReady (gen, base, consumed));
                        #outlines counts := !(#outlines counts) + 1;
                        pipeline_trace ("outline ready: " ^ node_name id);
                        List.app consider_locked (Array.sub (dependents, id)))
                   | NotCold => Array.update (outline, id, OOff)
                   | Abandoned _ => Array.update (outline, id, OOff)
                   | Failed msg =>
                       (Array.update (outline, id, OOff);
                        #outline_failures counts := !(#outline_failures counts) + 1;
                        pipeline_trace ("outline failed: " ^ node_name id ^ "\n" ^ msg)))
          | _ => ());
       signal ())

    fun finish_attempt_locked id gen outcome =
      let
        fun drop () = case outcome of Succeeded {stage_root, ...} => remove_tree stage_root | _ => ()
      in
        running := !running - 1;
        waiting_ahead := List.filter (fn (g, _) => g <> gen) (!waiting_ahead);
        (case Array.sub (attempt, id) of
             ARunning (current, consumed) =>
               if current <> gen orelse speculation_stopped_locked () orelse Array.sub (skipped, id) then drop ()
               else
                 (Array.update (attempt_owner, id, NONE);
                  (* An outline it never published won't come, unless the
                     theory starts over. *)
                  (case Array.sub (outline, id) of
                       ORunning (g, _) =>
                         if g <> gen then ()
                         else Array.update (outline, id, case outcome of Abandoned _ => ONone | _ => OOff)
                     | _ => ());
                  case outcome of
                      Succeeded result =>
                        (Array.update (attempt, id, ADone (gen, consumed, result));
                         (case withheld_outline (#stage result) of
                              SOME reason =>
                                (#withheld counts := !(#withheld counts) + 1;
                                 pipeline_trace ("outline withheld: " ^ node_name id ^ " (" ^ reason ^ ")"))
                            | NONE => ());
                         pipeline_trace ("attempt done: " ^ node_name id))
                    | NotCold => (Array.update (cold, id, SOME false); Array.update (attempt, id, AOff))
                    | Failed msg =>
                        (* It builds again without deferring its proofs, now
                           and in later builds of the same input. *)
                        (Array.update (attempt, id, AOff);
                         #attempt_failures counts := !(#attempt_failures counts) + 1;
                         let val key = HolbuildBuildPlan.input_key_for keys (Vector.sub (nodes, id))
                         in outline_skips := Binaryset.add (!outline_skips, key); add_outline_skip root key end;
                         pipeline_trace ("attempt failed: " ^ node_name id ^ "\n" ^ msg))
                    | Abandoned msg =>
                        (Array.update (attempt, id, ANone);
                         Array.update (no_ahead, id, true);
                         pipeline_trace ("ahead abandoned: " ^ node_name id ^ " (" ^ msg ^ ")"));
                  consider_locked id)
           | _ => drop ());
        signal ()
      end

    fun run_outline id gen view =
      let
        val base = Path.concat(run_dir, Int.toString gen)
        val outcome =
          speculate
            (fn () => (build_outline project plan (outline_view root view) base (Vector.sub (nodes, id));
                       Succeeded ()))
      in
        with_lock (fn () => finish_outline_locked id gen base outcome)
      end

    (* The outline the pipelined build GEN of theory ID published in STAGE,
       installed for its dependents unless that build has been dropped. *)
    fun publish_theory_outline id gen stage =
      let
        val base = Path.concat(run_dir, Int.toString gen)
        fun current () =
          not (speculation_stopped_locked ()) andalso
          (case Array.sub (outline, id) of ORunning (g, _) => g = gen | _ => false)
        (* What the attempt loaded: its late parents' too, once arrived. *)
        fun loaded () =
          if current () then (case Array.sub (outline, id) of ORunning (_, consumed) => SOME (view_of consumed) | _ => NONE)
          else NONE
      in
        case with_lock loaded of
          NONE => ()
        | SOME view =>
          case speculate (fn () => (install_theory_outline root plan (outline_view root view) stage base
                                      (Vector.sub (nodes, id));
                                    Succeeded ())) of
              Succeeded () =>
                let val unchanged = outline_mismatch root run_dir base (Vector.sub (nodes, id)) = NONE
                in
                  with_lock
                    (fn () =>
                        if not (current ()) then ()
                        else
                          case Array.sub (outline, id) of
                              ORunning (_, consumed) =>
                                (Array.update (outline_unchanged, id, unchanged);
                                 Array.update (outline, id, OReady (gen, base, consumed));
                                 #outlines counts := !(#outlines counts) + 1;
                                 pipeline_trace ("outline ready: " ^ node_name id);
                                 List.app consider_locked (Array.sub (dependents, id));
                                 signal ())
                            | _ => ())
                end
            | outcome =>
                with_lock
                  (fn () =>
                      (if current () then Array.update (outline, id, OOff) else ();
                       #outline_failures counts := !(#outline_failures counts) + 1;
                       pipeline_trace ("outline failed: " ^ node_name id ^
                                       (case outcome of Failed msg => "\n" ^ msg | _ => ""))))
      end

    (* For attempt GEN of theory ID, started ahead of its late parent P
       while P's build PRODUCER (producer) ran: P's load stem once that
       build has outlined P or P is built, after which the attempt has
       loaded it.  Raises AheadAbandoned once the attempt is dropped or
       that build of P is no longer running. *)
    fun arrived id gen (p, p_producer) =
      with_lock
        (fn () =>
            let
              fun gone why = raise AheadAbandoned why
              val stem = load_stem (Vector.sub (nodes, p))
              val same_build =
                case p_producer of
                    SOME _ => producer p = p_producer
                  | NONE => Array.sub (active_nodes, p) andalso producer p = NONE
              fun note consumed =
                (Array.update (attempt, id, ARunning (gen, consumed));
                 (case Array.sub (outline, id) of
                      ORunning (g, _) => if g = gen then Array.update (outline, id, ORunning (gen, consumed)) else ()
                    | _ => ());
                 waiting_ahead :=
                   List.mapPartial (fn (g, n) => if g <> gen then SOME (g, n) else if n > 1 then SOME (g, n - 1) else NONE)
                     (!waiting_ahead);
                 pipeline_trace ("ahead arrived: " ^ node_name p ^ " for " ^ node_name id);
                 signal ())
              fun other consumed =
                if Array.sub (committed, p) then (note consumed; SOME stem)
                else if same_build then NONE
                else gone ("the build of " ^ node_name p ^ " it started ahead of stopped")
            in
              case Array.sub (attempt, id) of
                  ARunning (current, consumed) =>
                    if current <> gen orelse speculation_stopped_locked () orelse Array.sub (skipped, id) then
                      gone "the attempt was dropped"
                    else
                      (* An outline is what the attempt predicted P's
                         manifest from; a built P comes only without one. *)
                      (case Array.sub (outline, p) of
                           OReady (g, base, outlined) =>
                             if p_producer = SOME g then
                               (note (Binaryset.add (Binaryset.union (consumed, outlined), p));
                                SOME (outline_path root base stem))
                             else other consumed
                         | _ => other consumed)
                | _ => gone "the attempt was dropped"
            end)

    fun run_attempt id gen view late =
      let
        val node = Vector.sub (nodes, id)
        val outlines = outline_view root view
        val dir = Path.concat(run_dir, "ahead-" ^ Int.toString gen)
        fun stand_in parent = outline_path root dir (load_stem parent)
        val late_nodes = map (fn (p, _) => Vector.sub (nodes, p)) late
        val ahead_view =
          fn stem => case List.find (fn parent => load_stem parent = stem) late_nodes of
                         SOME parent => SOME (stand_in parent)
                       | NONE => outlines stem
        val ahead =
          if null late then NONE
          else
            SOME (load_ahead_locally
                    {tc = tc, root = root, plan = plan, base_context = base_context, view = ahead_view, dir = dir,
                     late = late_nodes, stand_in = stand_in, arrived = fn parent =>
                       arrived id gen (valOf (List.find (fn (p, _) => p = node_id parent) late))})
        val outcome =
          speculate
            (fn () =>
                if not (cold_node id) then NotCold
                else
                  Succeeded
                    (build_speculative options tc project base_context plan keys toolchain_key run_dir
                       (if null late then outlines else ahead_view) (Int.toString gen)
                       (publish_theory_outline id gen) ahead node))
        val _ = if null late then () else remove_tree dir
      in
        with_lock (fn () => finish_attempt_locked id gen outcome)
      end

    (* Once node ID has built, its outline is final: one still running is
       stopped, and a ready one must pass the gate, or everything that loaded
       it is dropped and its input key goes on the skip list. *)
    fun check_gate id =
      let
        val base =
          with_lock
            (fn () =>
                case Array.sub (outline, id) of
                    OReady (_, base, _) => SOME base
                  | ORunning (gen, _) =>
                      (stop_owner outline_owner id gen; Array.update (outline, id, OOff); NONE)
                  | _ => (Array.update (outline, id, OOff); NONE))
        val node = Vector.sub (nodes, id)
      in
        case base of
            NONE => ()
          | SOME base =>
              case if is_theory id then outline_mismatch root run_dir base node else NONE of
                  NONE => pipeline_trace ("gate passed: " ^ node_name id)
                | SOME reason =>
                (pipeline_trace ("gate failed: " ^ node_name id ^ " (" ^ reason ^ ")");
                 add_outline_skip root (HolbuildBuildPlan.input_key_for keys node);
                 with_lock
                   (fn () =>
                       (#gate_failures counts := !(#gate_failures counts) + 1;
                        outline_skips := Binaryset.add (!outline_skips, HolbuildBuildPlan.input_key_for keys node);
                        Array.update (outline, id, OOff);
                        drop_consumers_locked id;
                        signal ())))
      end

    fun worker () =
      let
        fun loop () =
          case next_work () of
              NONE => worker_exit ()
            | SOME (OutlineWork (id, gen, view)) => (run_outline id gen view; loop ())
            | SOME (AttemptWork (id, gen, view, late)) => (run_attempt id gen view late; loop ())
            | SOME (CommitWork (id, result)) =>
                build id false
                  (fn node =>
                      build_one is_settled is_failed (SOME result) dat_hash_cache status options tc project base_context plan keys
                        toolchain_key node
                      before remove_tree (#stage_root result))
            | SOME (PlainWork id) =>
                build id true (fn node => build_one is_settled is_failed NONE dat_hash_cache status options tc project base_context plan keys toolchain_key node)
        (* A pipelined build's commit saves no checkpoints, so it needs no
           checkpoint maintenance. *)
        and build id may_checkpoint run =
                let val node = Vector.sub (nodes, id)
                in
                  ((let
                      val outcome = run node
                      val _ = if pipelining then check_gate id else ()
                      val collect_protected =
                        may_checkpoint andalso checkpoints_possible andalso
                        outcome_may_create_checkpoints options project node outcome
                    in
                      if collect_protected then
                        let
                          val protected = begin_checkpoint_maintenance id
                          val _ = Option.app (fn state => refresh_checkpoint_budget_after_node state project node protected)
                                    budget_state
                        in
                          finish_checkpoint_maintenance id
                        end
                      else finish_success id
                    end;
                    loop ())
                   handle e =>
                     let
                       val msg = build_error_message e
                       val artifacts = build_error_debug_artifacts e
                     in
                       (HolbuildStatus.fail_with_debug_artifacts
                         status (HolbuildBuildPlan.key node) (HolbuildBuildPlan.logical_name node)
                         msg artifacts
                        handle IO.Io _ => ());
                       finish_failure id (reported_failure e);
                       loop ()
                     end)
                end
      in
        loop ()
      end

    fun wait_workers_locked () =
      if !active = 0 then ()
      else (ConditionVar.wait (cv, mutex); wait_workers_locked ())

    fun wait_workers_result () =
      (lock (); wait_workers_locked (); rev (!failures) before unlock ())
      handle e => (unlock (); raise e)

    fun wait_worker_threads threads =
      if List.exists Thread.isActive threads then
        (OS.Process.sleep (Time.fromReal 0.05); wait_worker_threads threads)
      else ()

    fun remove_speculation () =
      (Array.app (fn ADone (_, _, {stage_root, ...}) => remove_tree stage_root | _ => ()) attempt;
       remove_tree run_dir)

    val _ = List.app consider_locked (List.tabulate (node_count, fn id => id))
  in
    let
      val threads = List.tabulate (jobs, fn _ => Thread.fork (worker, []))
      val result = wait_workers_result ()
      val _ = wait_worker_threads threads
      val {outlines, outline_failures, gate_failures, attempt_failures, withheld} = counts
    in
      if pipelining then
        (remove_speculation ();
         pipeline_trace ("summary: outlines=" ^ Int.toString (!outlines) ^
                         " outline_failures=" ^ Int.toString (!outline_failures) ^
                         " gate_failures=" ^ Int.toString (!gate_failures) ^
                         " attempt_failures=" ^ Int.toString (!attempt_failures) ^
                         " withheld=" ^ Int.toString (!withheld)))
      else ();
      raise_build_failures result
    end
  end

fun write_text_atomic path text =
  let
    val tmp = path ^ ".tmp"
    val out = TextIO.openOut tmp
      handle e => raise Error ("could not write " ^ tmp ^ ": " ^ General.exnMessage e)
    fun close () = TextIO.closeOut out handle _ => ()
    fun remove_tmp () = FS.remove tmp handle _ => ()
  in
    (HolbuildBoundedOutput.text (out, text);
     TextIO.closeOut out;
     FS.rename {old = tmp, new = path}
       handle e => (remove_tmp ();
                    raise Error ("could not replace " ^ path ^ ": " ^ General.exnMessage e)))
    handle e => (close (); remove_tmp (); raise e)
  end

fun dump_key_label key =
  String.translate (fn #"\000" => "\\0" | c => str c) key

fun dump_key_row toolchain_key plan keys node =
  let
    val key = HolbuildBuildPlan.key node
    val input_key = HolbuildBuildPlan.input_key_for keys node
    val dependency_key =
      case #kind (HolbuildBuildPlan.source_of node) of
          HolbuildSourceIndex.TheoryScript =>
            SOME (dependency_input_context_key toolchain_key plan keys node)
        | _ => NONE
    val line =
      case dependency_key of
          SOME deps_key => String.concat [dump_key_label key, "\t", input_key, "\t", deps_key]
        | NONE => String.concat [dump_key_label key, "\t", input_key]
  in
    (key, line)
  end

fun compare_dump_rows ((left, _), (right, _)) = String.compare(left, right)

(* Key dumps are normally a faithful view of the build's cache keys.  Tests may
   supply a fixed toolchain identity: real toolchain keys hash platform-built
   HOL binaries, so using them in a checked-in golden fixture would make that
   fixture host-specific.  The fixed identity stands for both the theory
   toolchain key and the exact toolchain key.  This affects only the
   diagnostic dump; execution and cache lookup continue to use the real keys. *)
fun dump_toolchain_key () =
  case OS.Process.getEnv "HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY" of
      SOME key => if key = "" then NONE else SOME key
    | NONE => NONE

fun dump_keys_if_requested config_lines_for_node toolchain_key plan keys =
  case OS.Process.getEnv "HOLBUILD_DUMP_KEYS" of
      NONE => ()
    | SOME path =>
        let
          val (dump_toolchain, dump_keys) =
            case dump_toolchain_key () of
                NONE => (toolchain_key, keys)
              | SOME key => (key, HolbuildBuildPlan.input_keys config_lines_for_node key plan)
          val rows =
            HolbuildBuildPlan.sort_pairs compare_dump_rows
              (map (dump_key_row dump_toolchain plan dump_keys)
                   (HolbuildBuildPlan.selected_nodes plan))
          val text = String.concat (map (fn (_, line) => line ^ "\n") rows)
        in
          write_text_atomic path text
        end

(* A node whose metadata already records its input key is most likely up to
   date, so fetching its entry would only download what the build won't use. *)
fun prefetch_key (options : build_options) project keys node =
  let val input_key = HolbuildBuildPlan.input_key_for keys node
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.TheoryScript =>
          if cache_enabled node andalso not (force_node options project node) andalso
             not (built_here_for project node input_key) then
            SOME input_key
          else NONE
      | _ => NONE
  end

(* For a worker's transfers. *)
fun transfer_all work items = parallel_all 4 work items

(* For remote cache lookups, which are mostly latency. *)
val remote_probe_width = 16

fun prefetch_limit jobs =
  Option.getOpt (!HolbuildRemoteCacheConfig.prefetch_concurrency, Int.max (50, 2 * jobs))

(* Starts --prefetch-concurrency (default max(50, 2 * jobs)) background
   threads that hydrate the plan's remote theory cache entries into the local
   cache, in build order, while the build runs; returns a function that drops
   the nodes not yet started and waits for the copies in flight.  The build
   workers keep their own demand restore, so they never wait behind a
   prefetch. *)
fun start_remote_cache_prefetch (options : build_options) project plan keys jobs no_entry =
  case HolbuildRemoteCacheConfig.url () of
      SOME url =>
        if not (#use_cache options) then (fn () => ())
        else
          let
            val root = cache_root ()
            (* NO_ENTRY says a node has no entry to fetch: one found up to
               date, or a remote worker failed it or one it depends on. *)
            val nodes = List.filter (not o no_entry) (HolbuildBuildPlan.selected_nodes plan)
            fun prefetch node =
              case prefetch_key options project keys node of
                  SOME key => prefetch_remote_cache_key (node_cache_usable options project node) root url key
                | NONE => ()
            val limit = prefetch_limit jobs
            val _ = cache_trace ("remote cache prefetch threads: " ^ Int.toString (Int.min (limit, length nodes)))
            val {add, stop, ...} = start_background_pool limit prefetch
          in
            List.app add nodes;
            stop
          end
    | NONE => (fn () => ())

(* For build --remote-exec while it follows its batch: starts copying into
   the local cache the remote entries of KEYS, the keys of the plan's
   theories outside the batch that export found missing here, which the
   remote cache may hold, as start_remote_cache_prefetch does.  Returns
   {add, drain, stop}: add copies the entry of one more key, as the batch
   finishes its action; drain waits for the copies added so far; stop drops
   the copies not yet started, which the build's own prefetch makes, and
   waits for those in flight.  NODE_OF gives the plan's node of a key, whose
   timeout contract the copy must serve. *)
fun start_remote_exec_prefetch (options : build_options) project node_of jobs keys =
  let val none = {add = fn _ => (), drain = fn () => (), stop = fn () => ()}
  in
    case HolbuildRemoteCacheConfig.url () of
        SOME url =>
          if not (#use_cache options) then none
          else
            let
              fun usable key =
                case node_of key of
                    SOME node => node_cache_usable options project node
                  | NONE => (fn _ => true)
              val pool as {add, ...} =
                start_background_pool (prefetch_limit jobs)
                  (fn key => prefetch_remote_cache_key (usable key) (cache_root ()) url key)
            in
              List.app add keys;
              pool
            end
      | NONE => none
  end

(* The nodes a check during a batch found up to date, each with the input
   key it checked, and the hashes of their theories' data it read. *)
type settled = {nodes : (string, string) Binarymap.dict, dat_hash_cache : file_hash_cache}

(* For build --remote-exec while it follows a batch: checks on JOBS
   background threads, writing nothing, which selected nodes are up to date
   as the restore after the batch, with OPTIONS, would find them.  Nodes in
   the batch (their input keys in BATCH_KEYS) or deferred (their node keys in
   DEFERRED), and the nodes that depend on them, aren't checked: the restore
   replaces their outputs.  Then it remembers the output digests of the
   checked nodes the batch's theories depend on, which their restore takes.
   Returns {drain, settled}: drain waits for the checks; settled drops those
   that haven't started, waits for the others, and gives the nodes found up
   to date whose dependencies all were too. *)
fun start_settled_check (options : build_options) tc project plan keys toolchain_key jobs batch_keys deferred =
  let
    fun input_key node = HolbuildBuildPlan.input_key_for keys node
    val key = HolbuildBuildPlan.key
    val in_batch = Binaryset.addList (Binaryset.empty String.compare, batch_keys)
    val deferred = Binaryset.addList (Binaryset.empty String.compare, deferred)
    (* In plan order, so a node's dependencies come before it. *)
    val (outside, cone) =
      List.foldl
        (fn (node, (outside, cone)) =>
            if Binaryset.member (in_batch, input_key node) orelse Binaryset.member (deferred, key node) orelse
               List.exists (fn dep => Binaryset.member (cone, key dep)) (HolbuildBuildPlan.direct_project_deps plan node)
            then (outside, Binaryset.add (cone, key node))
            else (node :: outside, cone))
        ([], Binaryset.empty String.compare) (HolbuildBuildPlan.selected_nodes plan)
    val outside = rev outside
    val dat_hash_cache = new_file_hash_cache ()
    val passed = ref (Binarymap.mkDict String.compare)
    val passed_mutex = Mutex.mutex ()
    fun check node =
      let val policy = node_policy options project node
      in
        if not (force_node options project node) andalso not (always_reexecute node) andalso
           not (trace_steps policy) andalso
           (case up_to_date_metadata dat_hash_cache (#allow_cache_timeout_discrepancy options) policy
                   project plan (input_key node) node of
                SOME text => not (metadata_needs_rewrite (#emit_output_hashes options) node text)
              | NONE => false)
        then
          (Mutex.lock passed_mutex;
           passed := Binarymap.insert (!passed, key node, input_key node);
           Mutex.unlock passed_mutex)
        else ()
      end
    val batch_ancestors =
      List.filter (fn node => not (Binaryset.member (cone, key node)))
        (HolbuildBuildPlan.selected_closure plan
           (List.filter (fn node => Binaryset.member (in_batch, input_key node)) (HolbuildBuildPlan.selected_nodes plan)))
    fun chunks [] = []
      | chunks nodes =
          let val n = Int.min (64, length nodes)
          in List.take (nodes, n) :: chunks (List.drop (nodes, n)) end
    val {add, drain, stop} = start_background_pool (Int.max (1, jobs)) (fn work => work ())
    fun settled () =
      let
        val _ = stop ()
        val passed = !passed
        fun up_to_date (node, settled) =
          case Binarymap.peek (passed, key node) of
              SOME checked_key =>
                if List.all (fn dep => Option.isSome (Binarymap.peek (settled, key dep)))
                     (HolbuildBuildPlan.direct_project_deps plan node)
                then Binarymap.insert (settled, key node, checked_key)
                else settled
            | NONE => settled
        val nodes = List.foldl up_to_date (Binarymap.mkDict String.compare) outside
        (* The restore may replace the other nodes' data, so it gets only these hashes. *)
        val hashes = new_file_hash_cache ()
        fun keep_hash node =
          if Option.isSome (Binarymap.peek (nodes, key node)) andalso
             #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript
          then
            let val path = #data_path (theory_outputs node)
            in
              case Binarymap.peek (!(#entries dat_hash_cache), path) of
                  SOME hash => #entries hashes := Binarymap.insert (!(#entries hashes), path, hash)
                | NONE => ()
            end
          else ()
      in
        List.app keep_hash outside;
        cache_trace ("up to date during the batch: " ^ Int.toString (Binarymap.numItems nodes) ^ " of " ^
                     Int.toString (length outside) ^ " nodes outside it");
        {nodes = nodes, dat_hash_cache = hashes}
      end
  in
    (List.app (fn node => add (fn () => check node)) outside;
     List.app (fn nodes => add (fn () => ignore (remember_output_digests toolchain_key plan nodes))) (chunks batch_ancestors);
     {drain = drain, settled = settled})
    handle e => (stop (); raise e)
  end

(* Linux PSI: total microseconds runnable tasks, machine-wide, waited for a CPU.
   NONE where /proc/pressure/cpu doesn't exist (e.g. macOS). *)
fun cpu_pressure_total_us () =
  let
    val input = TextIO.openIn "/proc/pressure/cpu"
    val line = Option.getOpt (TextIO.inputLine input, "") before TextIO.closeIn input
  in
    Option.mapPartial (fn field => LargeInt.fromString (String.extract (field, size "total=", NONE)))
      (List.find (String.isPrefix "total=") (String.tokens Char.isSpace line))
  end
  handle IO.Io _ => NONE

fun trace_cpu_pressure_delta start =
  case (start, cpu_pressure_total_us ()) of
      (SOME before_us, SOME after_us) =>
        cache_trace ("system cpu pressure some delta: " ^ LargeInt.toString (after_us - before_us) ^ "us")
    | _ => ()

(* Builds the plan; SETTLED, from start_settled_check, holds the nodes a
   check during the batch found up to date, and FAILED the input keys of the
   theories the batch's workers failed: those fail and their dependents are
   skipped, but only another node's failure is raised. *)
fun build_checked (settled : settled option) failed (options : build_options) tc project plan keys toolchain_key jobs =
  let
    val cpu_pressure_start =
      if HolbuildStatus.cache_trace_enabled () then cpu_pressure_total_us () else NONE
    (* A build under --no-checkpoint-saves evicts no checkpoints. *)
    val budget_state =
      if #no_checkpoint_saves options then NONE
      else SOME (create_checkpoint_budget_state project)
    val _ =
      Option.app
        (fn state =>
            (register_checkpoint_budget_bases state
               (map (checkpoint_base project) (HolbuildBuildPlan.selected_nodes plan));
             enforce_checkpoint_budget_state_excluding state []))
        budget_state
    (* A build that only restores adds nothing to the store; it leaves
       sweeping it to the builds that do. *)
    val _ = if #restore_only options orelse #no_checkpoint_saves options then () else sweep_local_heap_store ()
    val base_context = toolchain_base_context tc
    val _ = dump_keys_if_requested (build_config_lines_for_node options project) toolchain_key plan keys
    (* Only for the input key it was checked for. *)
    fun is_settled node =
      case settled of
          SOME {nodes, ...} =>
            Binarymap.peek (nodes, HolbuildBuildPlan.key node) = SOME (HolbuildBuildPlan.input_key_for keys node)
        | NONE => false
    val failed = Binaryset.addList (Binaryset.empty String.compare, failed)
    fun is_failed node = Binaryset.member (failed, HolbuildBuildPlan.input_key_for keys node)
    (* The failed nodes and those depending on them, in plan order, so a
       node's dependencies come before it. *)
    val failed_cone =
      List.foldl
        (fn (node, cone) =>
            if is_failed node orelse
               List.exists (fn dep => Binaryset.member (cone, HolbuildBuildPlan.key dep))
                 (HolbuildBuildPlan.direct_project_deps plan node)
            then Binaryset.add (cone, HolbuildBuildPlan.key node)
            else cone)
        (Binaryset.empty String.compare) (HolbuildBuildPlan.selected_nodes plan)
    fun no_entry node =
      is_settled node orelse Binaryset.member (failed_cone, HolbuildBuildPlan.key node) orelse
      check_only_node options node
    val dat_hash_cache =
      case settled of
          SOME {dat_hash_cache, ...} => dat_hash_cache
        | NONE => new_file_hash_cache ()
    val _ =
      case settled of
          SOME _ =>
            List.app (fn node => if is_settled node then () else HolbuildBuildPlan.forget_output_digest plan node)
              (HolbuildBuildPlan.selected_nodes plan)
        | NONE => HolbuildBuildPlan.forget_output_digests plan
  in
    let
      val status = HolbuildStatus.create {total = length (HolbuildBuildPlan.selected_nodes plan), jobs = jobs}
      fun run () =
        let
          val stop_prefetch = start_remote_cache_prefetch options project plan keys jobs no_entry
          fun build_nodes () =
            if jobs <= 1 then build_serial is_settled is_failed dat_hash_cache status options tc project base_context plan keys toolchain_key budget_state
            else build_parallel is_settled is_failed dat_hash_cache status options tc project base_context plan keys toolchain_key jobs budget_state
        in
          (build_nodes (); stop_prefetch ())
          handle e => (stop_prefetch (); raise e)
        end
    in
      (run (); HolbuildStatus.finish status;
       trace_cpu_pressure_delta cpu_pressure_start;
       Option.app
         (fn state =>
             (finalize_checkpoint_budget_state_excluding state (!(#refreshed state)) [];
              clear_checkpoint_index_dirty state))
         budget_state)
      handle e => (HolbuildStatus.finish status;
                   trace_cpu_pressure_delta cpu_pressure_start;
                   Option.app
                     (fn state =>
                         (finalize_checkpoint_budget_state_excluding state true [];
                          clear_checkpoint_index_dirty state))
                     budget_state;
                   raise e)
    end
  end

fun build options tc project plan toolchain_key jobs =
  build_checked NONE [] options tc project plan
    (HolbuildBuildPlan.input_keys (build_config_lines_for_node options project)
       (HolbuildToolchain.action_toolchain_key tc (fn _ => toolchain_key)) plan)
    toolchain_key jobs

(* After remote execution, force and tracing have already been fulfilled. *)
fun remote_restore_options restore_only ({use_cache, verify_cache, force_targets, checkpoint_targets, skip_checkpoints, no_checkpoint_saves, checkpoint_seconds, proof_steps,
                           new_ir, proof_scope, node_tactic_timeouts, heavy_tactic_timeout, repl_on_failure,
                           emit_output_hashes, allow_cache_timeout_discrepancy, trknl, fail_fast, all_checkpoints, promote_preload,
                           check_only_targets, ...} : build_options)
    : build_options =
  {use_cache = use_cache, verify_cache = verify_cache, force = ForceNone, force_targets = force_targets,
   checkpoint_targets = checkpoint_targets, check_only_targets = check_only_targets, skip_checkpoints = skip_checkpoints,
   no_checkpoint_saves = no_checkpoint_saves, checkpoint_seconds = checkpoint_seconds,
   proof_steps = proof_steps, new_ir = new_ir, proof_scope = proof_scope,
   node_tactic_timeouts = node_tactic_timeouts, heavy_tactic_timeout = heavy_tactic_timeout,
   trace_steps = false, repl_on_failure = repl_on_failure,
   emit_output_hashes = emit_output_hashes,
   allow_cache_timeout_discrepancy = allow_cache_timeout_discrepancy, trknl = trknl,
   restore_only = restore_only, fail_fast = if restore_only then false else fail_fast,
   all_checkpoints = all_checkpoints, promote_preload = promote_preload}

(* Early cutoff for the theories export_action_specs deferred, once what they
   depend on is in the cache: restores (or builds, if not theories) the
   nodes they depend on, and runs each deferred theory's early cutoff, as
   restore_only does, without reporting progress.  As in build, a node is
   tried only when every dependency settled, so its dependencies' outputs
   are final; the rest are left for the next batch.  SETTLED, from
   start_settled_check, holds nodes already found up to date, which are
   not checked again.  The entries it reuses stay local for the next export
   to publish.  Returns how many deferred theories settled, and SETTLED
   with the nodes settled here added, for the build that follows. *)
fun settle_deferred (settled : settled option) (options : build_options) tc project plan keys toolchain_key deferred =
  let
    val options = remote_restore_options true options
    val base_context = toolchain_base_context tc
    val {nodes = checked, dat_hash_cache} =
      Option.getOpt (settled, {nodes = Binarymap.mkDict String.compare, dat_hash_cache = new_file_hash_cache ()})
    fun is_checked node =
      Binarymap.peek (checked, HolbuildBuildPlan.key node) = SOME (HolbuildBuildPlan.input_key_for keys node)
    val passed = ref checked
    val deferred = Binaryset.addList (Binaryset.empty String.compare, deferred)
    val nodes = List.filter (fn node => Binaryset.member (deferred, HolbuildBuildPlan.key node))
                  (HolbuildBuildPlan.selected_nodes plan)
    val needed =
      Binaryset.addList (deferred, map HolbuildBuildPlan.key (List.concat
        (map (HolbuildBuildPlan.transitive_project_deps plan) nodes)))
    val unsettled = ref (Binaryset.empty String.compare)
    val local_build_needed = !HolbuildHolSharedCache.local_build_needed
    (* The checked nodes are neither deferred nor depend on a deferred node. *)
    fun settle node =
      let val key = HolbuildBuildPlan.key node
      in
        if not (Binaryset.member (needed, key)) orelse is_checked node then false
        else if List.exists (fn dep => Binaryset.member (!unsettled, HolbuildBuildPlan.key dep))
                  (HolbuildBuildPlan.direct_project_deps plan node) then
          (unsettled := Binaryset.add (!unsettled, key); false)
        else
          (ignore (build_node NONE dat_hash_cache options tc project base_context plan keys toolchain_key node);
           HolbuildBuildPlan.forget_output_digest plan node;
           passed := Binarymap.insert (!passed, key, HolbuildBuildPlan.input_key_for keys node);
           Binaryset.member (deferred, key))
          handle Error _ => (unsettled := Binaryset.add (!unsettled, key); false)
               | ErrorWithDebugArtifacts _ => (unsettled := Binaryset.add (!unsettled, key); false)
      end
    (* As in build_checked, the checked nodes keep their digests. *)
    fun forget_unchecked_digests () =
      List.app (fn node => if is_checked node then () else HolbuildBuildPlan.forget_output_digest plan node)
        (HolbuildBuildPlan.selected_nodes plan)
    val _ = forget_unchecked_digests ()
    val _ = publish_aliases := false
    val reused = length (List.filter settle (HolbuildBuildPlan.selected_nodes plan))
                 handle e => (publish_aliases := true; raise e)
  in
    publish_aliases := true;
    (* Digests taken here go stale once the next batch's outputs land. *)
    forget_unchecked_digests ();
    HolbuildHolSharedCache.local_build_needed := local_build_needed;
    (reused, {nodes = !passed, dat_hash_cache = dat_hash_cache})
  end

(* The plan's node whose action has input key `input_key`. *)
(* A lookup of PLAN's selected node with an input key, its index built on
   first use.  Where two nodes share a key, the first selected one wins. *)
fun node_with_input_key plan keys =
  let
    val index = ref NONE
    fun build () =
      List.foldl
        (fn (node, dict) =>
            let val key = HolbuildBuildPlan.input_key_for keys node
            in if Option.isSome (Binarymap.peek (dict, key)) then dict
               else Binarymap.insert (dict, key, node)
            end)
        (Binarymap.mkDict String.compare) (HolbuildBuildPlan.selected_nodes plan)
  in
    fn input_key =>
      let
        val dict = case !index of
                       SOME dict => dict
                     | NONE => let val dict = build () in index := SOME dict; dict end
      in Binarymap.peek (dict, input_key) end
  end

(* Fetch a worker's log to LOG, replacing what was there.  The worker reported
   it, so it is read as required. *)
fun fetch_remote_log log log_sha256 =
  (ensure_parent log;
   remove_file log;
   (case HolbuildRemoteCacheConfig.url () of
        NONE => NONE
      | SOME url =>
          case HolbuildRemoteCache.required (fn () =>
                 HolbuildRemoteCache.fetch_unlisted_blob (HolbuildRemoteCache.remote url)
                   {hash = log_sha256, dst = log}) of
              HolbuildCacheBackend.Hit => SOME log
            | _ => (remove_file log; NONE))
   handle e => (remove_file log; raise e))

(* Fetch a worker's log to the same location as a local theory build. *)
fun fetch_remote_build_log project node log_sha256 =
  fetch_remote_log (current_build_log (current_log_dir (project_artifact_root project) (package node) (logical_name node)))
    log_sha256

(* Fetch a worker's log that no theory of the plan is known to own to a path
   named for its hash, leaving the theories' own logs alone.  The hash comes
   from the coordinator, so a malformed one touches no file. *)
fun fetch_remote_batch_log project log_sha256 =
  if not (HolbuildHash.valid_sha256 log_sha256)
  then raise Error ("the coordinator named a malformed log hash: " ^ log_sha256)
  else
    fetch_remote_log
      (Path.concat(Path.concat(project_artifact_root project, ".holbuild/logs/remote"), log_sha256 ^ ".log"))
      log_sha256

(* Print THEORY's worker log, which no theory of the plan is known to own; one
   that can't be fetched is warned of. *)
fun report_batch_log project theory log_sha256 =
  let
    fun warn_log reason = warn ("remote execution: could not fetch the build log of " ^ theory ^ ": " ^ reason)
  in
    (case fetch_remote_batch_log project log_sha256 of
         SOME path => HolbuildStatus.message_stderr (child_log_detail path ^ "\n")
       | NONE => warn_log "the remote cache doesn't hold it")
    handle HolbuildRemoteCache.Unavailable reason => warn_log reason
         | Error reason => warn_log reason
         | OS.SysErr (reason, _) => warn_log reason
         | e as IO.Io _ => warn_log (General.exnMessage e)
  end

(* The logs of the theories a failed batch finished, for what they report
   (such as a proof step that passed on its retry).  They are optional: one
   that can't be fetched is skipped. *)
fun restore_finished_build_logs (options : build_options) tc project plan keys toolchain_key logs =
  let
    val theories = List.filter
      (fn node => #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript)
      (HolbuildBuildPlan.selected_nodes plan)
    val nodes = List.foldl
      (fn (node, table) => Redblackmap.insert (table, HolbuildBuildPlan.input_key_for keys node, node))
      (Redblackmap.mkDict String.compare) theories
    fun restore (key, SOME sha) =
          ((case Redblackmap.peek (nodes, key) of
                SOME node => ignore (fetch_remote_build_log project node sha)
              | NONE => ())
           handle Thread.Interrupt => raise Thread.Interrupt
                | _ => ())
      | restore (_, NONE) = ()
  in
    detail_time_phase "build.remote_failure.finished_logs"
      (fn () => parallel_all remote_probe_width restore logs)
  end

(* Logs belong to this execution, not the cached theory entry. *)
fun restore_remote_build_logs (options : build_options) tc project plan keys toolchain_key logs =
  let
    val log_table = List.foldl
      (fn ((key, sha), table) => Redblackmap.insert (table, key, sha))
      (Redblackmap.mkDict String.compare) logs
    fun required_log node =
      force_node options project node orelse trace_steps (checkpoint_policy_for_node options project node)
    fun restore node =
      let
        val traced = trace_steps (checkpoint_policy_for_node options project node)
        val required = required_log node
        val key = HolbuildBuildPlan.input_key_for keys node
        val reported = Redblackmap.peek (log_table, key)
        val log =
          Option.mapPartial (fetch_remote_build_log project node) (Option.join reported)
          handle e as HolbuildRemoteCache.Unavailable _ => if required then raise e else NONE
        val reason =
          (if Option.isSome reported then "could not fetch the remote build log for "
           else "remote batch did not execute the required theory ") ^ package node ^ ":" ^ logical_name node
      in
        case log of
            NONE =>
              if required then raise Error reason
              else (if Option.isSome (Option.join reported) then warn reason else (); NONE)
          | SOME path => SOME (node, traced, path)
      end
    (* Check all required logs before printing any trace: a missing one may
       send the whole build back to local execution. *)
    val theories = List.filter
      (fn node => #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript)
      (HolbuildBuildPlan.selected_nodes plan)
    (* Clear every required target first, even if an earlier log is missing. *)
    val _ = List.app (fn node =>
      if force_node options project node orelse trace_steps (checkpoint_policy_for_node options project node) then
        let val dir = current_log_dir (project_artifact_root project) (package node) (logical_name node)
        in remove_file (current_build_log dir); remove_file (current_proof_trace_log dir) end
      else ()) theories
    (* Fetched in parallel, keeping the order of the theories.  An optional
       log outage must not put the transport into cooldown before the
       required logs have been fetched, so those go first. *)
    fun restore_all nodes =
      let
        val results = Array.array (length nodes, NONE)
        val indexed = ListPair.zip (List.tabulate (length nodes, fn i => i), nodes)
      in
        parallel_all remote_probe_width (fn (i, node) => Array.update (results, i, restore node)) indexed;
        Array.foldr (fn (SOME r, acc) => r :: acc | (NONE, acc) => acc) [] results
      end
    (* An optional log the batch didn't report has nothing to fetch. *)
    fun optional_log node =
      not (required_log node) andalso
      Redblackmap.inDomain (log_table, HolbuildBuildPlan.input_key_for keys node)
    val restored = restore_all (List.filter required_log theories)
    val restored = restored @ restore_all (List.filter optional_log theories)
    fun report (node, traced, path) =
      if not traced then ()
      else
        let val trace = current_proof_trace_log
                          (current_log_dir (project_artifact_root project) (package node) (logical_name node))
        in
          ignore (preserve_log path trace);
          Option.app HolbuildStatus.message_stdout (HolbuildTheoryDiagnostics.summarize_trace_steps path);
          HolbuildStatus.message_stdout ("proof step trace log: " ^ trace ^ "\n")
        end
  in
    List.app report restored
  end

(* Where the proof units are in theory `node`'s script, as read now: what
   the diagnostic of a proof that failed in it places the failure with, as
   a local build of it would. *)
type failure_spans = {source_text : string, boundaries : HolbuildTheoryCheckpoints.boundary list,
                      terminations : HolbuildTheoryCheckpoints.termination list}

(* The failure_spans of theory ACTION under POLICY, from its script as read now. *)
fun action_failure_spans policy (action : theory_action) : failure_spans =
  let
    val source_text = read_text (#source_file action)
    val {source_boundaries, termination_diagnostics} =
      source_spans_for_action policy action source_text
      handle Error _ => {source_boundaries = NONE, termination_diagnostics = []}
  in
    {source_text = source_text,
     boundaries =
       case source_boundaries of
           SOME {boundaries, ...} =>
             if proof_steps_enabled policy orelse checkpoint_enabled policy then boundaries else []
         | NONE => [],
     terminations = termination_diagnostics}
  end

fun remote_failure_spans options project plan keys toolchain_key node : failure_spans =
  (* Where the proof units are needs no deps key. *)
  action_failure_spans (checkpoint_policy_for_node options project node)
    (theory_action (project_artifact_root project) plan keys toolchain_key "" node)

(* The batches whose theories' spans are worked out while they run: at most
   this many theories, as an edit's are. *)
val remote_failure_spans_limit = 4

(* For build --remote-exec while it follows a batch of theories (their input
   keys BATCH_KEYS): works out each one's failure_spans on background
   threads, so that the diagnostic of a proof one of them fails needn't wait
   for the HOL analyser.  Returns {spans, drain, stop}: spans waits for them
   and gives a node's, if worked out; drain waits for them; stop drops those
   not started and waits for the others. *)
fun start_remote_failure_spans options tc project plan keys toolchain_key batch_keys =
  let
    val in_batch = Binaryset.addList (Binaryset.empty String.compare, batch_keys)
    val nodes =
      if length batch_keys > remote_failure_spans_limit then []
      else List.filter (fn node => Binaryset.member (in_batch, HolbuildBuildPlan.input_key_for keys node))
             (HolbuildBuildPlan.selected_nodes plan)
    val spans = ref (Binarymap.mkDict String.compare)
    val mutex = Mutex.mutex ()
    fun analyse node =
      let val result = remote_failure_spans options project plan keys toolchain_key node
      in
        Mutex.lock mutex;
        spans := Binarymap.insert (!spans, HolbuildBuildPlan.key node, result);
        Mutex.unlock mutex
      end
    val {add, drain, stop} = start_background_pool remote_failure_spans_limit analyse
  in
    List.app add nodes;
    {spans = fn node => (drain (); Binarymap.peek (!spans, HolbuildBuildPlan.key node)), drain = drain, stop = stop}
  end

(* The diagnostic of theory ACTION's proof that failed on a remote worker
   (failure KIND), from its worker log LOG and its script's SPANS. *)
fun remote_proof_error policy (action : theory_action) log ({source_text, boundaries, terminations} : failure_spans) kind =
  let
    val heading =
      (if kind = "tactic-timeout" then "tactic timed out" else "proof failed") ^
      " on a remote worker while building " ^ #logical action
    val output = SOME (RetainedLog log)
  in
    error_with_captured_output
      (heading ^ "\n" ^
       failure_detail policy (#source_file action) source_text boundaries terminations
         output "hol run failed while building theory script")
      output
  end

(* The error of theory `node`, whose proof failed on a remote worker
   (failure kind `proof` or `tactic-timeout`): the diagnostic a local build
   would give, from the worker's build log, which the remote cache holds as
   blob `log_sha256`, and the script's SPANS if worked out already.  The log
   goes where a local build leaves it.  NONE when the log can't be fetched.
   Runs no HOL. *)
fun remote_proof_failure (options : build_options) tc project plan keys toolchain_key node spans {kind, log_sha256} =
  let
    fun diagnose node =
      case detail_time_phase "build.remote_failure.log" (fn () => fetch_remote_build_log project node log_sha256) of
          NONE => NONE
        | SOME log =>
            SOME (remote_proof_error (checkpoint_policy_for_node options project node)
                    (theory_action (project_artifact_root project) plan keys toolchain_key "" node) log
                    (case spans of
                         SOME spans => spans
                       | NONE => remote_failure_spans options project plan keys toolchain_key node)
                    kind)
  in
    detail_time_phase "build.remote_failure.report" (fn () => diagnose node handle Error _ => NONE)
  end

(* ActionSpecs: a theory action serialized for a remote worker, and the batch
   of uncached actions a coordinator schedules.  Everything a spec names is
   relative to an action root or the theory's stage root, never to this
   machine.  The README describes the formats. *)

val action_spec_header = "holbuild-action-spec-v1"
val action_batch_header = "holbuild-action-batch-v1"

fun spec_token context text =
  if text <> "" andalso not (CharVector.exists (fn c => Char.isSpace c orelse Char.isCntrl c) text)
  then text
  else raise Error ("action-spec: " ^ context ^ " can't run remotely: " ^
                    HolbuildHash.quote text ^ " is empty or contains whitespace")

fun is_theory_node node = #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript

fun escapes_root rel = Path.isAbsolute rel orelse rel = ".." orelse String.isPrefix "../" rel

(* Whether the preload names a HOL theory or library by a path on this
   machine rather than by name; a worker has no such file. *)
fun hol_load_by_path name = CharVector.exists (fn c => c = #"/") name

(* Why a theory can't run remotely, if it can't. *)
fun excluded_reason plan node =
  if always_reexecute node then SOME "it sets always_reexecute"
  else if not (cache_enabled node) then SOME "it sets cache = false"
  else if escapes_root (HolbuildBuildPlan.relative_path node) then
    SOME "its script lies outside its package root"
  else
    case List.find (fn {path, ...} => escapes_root path) (#inputs (theory_inputs plan node)) of
        SOME {path, ...} => SOME ("its extra input " ^ path ^ " lies outside its package root")
      | NONE =>
          case List.find hol_load_by_path (HolbuildBuildPlan.direct_external_theories plan node @
                                           HolbuildBuildPlan.direct_external_libs plan node) of
              SOME name => SOME ("it loads " ^ name ^ " by path")
            | NONE => NONE

(* Passes over replicas whose timeout contract is too weak, as a restore does. *)
fun remote_entry_satisfies remote (options : build_options) project plan node input_key =
  let
    val requested = tactic_timeout (checkpoint_policy_for_node options project node)
    val usable = manifest_timeout_satisfies (#allow_cache_timeout_discrepancy options) requested
  in
    case HolbuildRemoteCache.get_action_using usable remote input_key of
        NONE => false
      | SOME text =>
          entry_satisfies options project plan node input_key
            (fn sha => HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.blob_present remote sha)) text
  end

(* Whether the remote cache holds an entry this build would restore,
   after publishing the local cache's entry there, with PUBLISH, when only
   the local cache holds one. *)
fun remote_available remote options project plan node input_key publish =
  remote_entry_satisfies remote options project plan node input_key orelse
  publish andalso local_entry_satisfies options project plan node input_key andalso
  (publish_remote_cache_key (cache_root ()) input_key;
   remote_entry_satisfies remote options project plan node input_key)

(* Where a worker places a library's source, relative to its action root. *)
fun library_source_path node =
  normalize_path (String.concatWith "/"
    [".holbuild/action-src", package node, HolbuildBuildPlan.relative_path node])

fun library_manifest root plan node =
  let
    val context = package node ^ ":" ^ logical_name node
    fun name text =
      if CharVector.exists (fn c => c = #"/") text then
        raise Error ("action-spec: " ^ context ^ " can't run remotely: it loads " ^ text ^ " by path")
      else spec_token context text
    fun rooted path = spec_token context (root_relative root path)
    fun load (LoadObject stem) = rooted stem
      | load other = name (load_name other)
    val loads =
      map load (ordered_loads plan node load_stem (HolbuildBuildPlan.direct_project_deps plan node)) @
      [spec_token context (library_source_path node)]
    fun line suffix loads =
      String.concatWith " "
        (["lib", context, rooted (drop_suffix suffix (one_with_suffix suffix (#objects (source_artifacts node)))),
          suffix] @ loads)
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.Sig => [line ".ui" loads]
      | HolbuildSourceIndex.Sml =>
          line ".uo" loads ::
          (if has_signature_companion plan node then [] else [line ".ui" []])
      | HolbuildSourceIndex.TheoryScript => []
  end

(* One export can name a shared library thousands of times. Reuse only
   identities outside the filesystem's racy timestamp window; this table is
   discarded after export and never substitutes for a planned source hash.
   SEED holds hashes an earlier export recorded the same way, reused while
   the file's stat still matches; RECORDED gives what this one holds. *)
fun export_file_hash seed =
  let
    val start_ns = Time.toNanoseconds (Time.now ())
    val hashes = ref (Redblackmap.fromList String.compare seed)
    val mutex = Mutex.mutex ()
    fun locked f =
      (Mutex.lock mutex;
       (f () before Mutex.unlock mutex)
       handle e => (Mutex.unlock mutex; raise e))
    fun hash path =
      case HolbuildStatCache.stat_ident path of
          NONE => HolbuildHash.file_sha256 path
        | SOME ident =>
            let
              val cached = locked (fn () => Redblackmap.peek (!hashes, path))
              fun compute () =
                let val digest = HolbuildHash.file_sha256 path
                in
                  case HolbuildStatCache.stat_ident path of
                      SOME final_ident =>
                        if not (HolbuildStatCache.same_ident (ident, final_ident)) then
                          raise Error ("file changed while exporting: " ^ path)
                        else
                          (if HolbuildPlanRecord.racy_at start_ns ident then ()
                           else locked (fn () => hashes := Redblackmap.insert (!hashes, path, (ident, digest)));
                           digest)
                    | NONE => raise Error ("file disappeared while exporting: " ^ path)
                end
            in
              case cached of
                  SOME (recorded, digest) =>
                    if HolbuildStatCache.same_ident (ident, recorded) then digest else compute ()
                | NONE => compute ()
            end
    fun recorded path = locked (fn () => Redblackmap.peek (!hashes, path))
  in {hash = hash, recorded = recorded} end

(* build --scratch-input's hashes are kept from export to export, under
   git's index scheme (export_file_hash), so an unchanged file isn't read
   again; a missing or damaged record only means it is. *)
fun scratch_input_stats root = in_root root ".holbuild/scratch-input-stats"

(* The record's entries; a damaged record's numbers can overflow its parse. *)
fun scratch_input_entries root =
  Binarymap.listItems (!(#entries (HolbuildStatCache.load {path = scratch_input_stats root})))
  handle Overflow => []

fun scratch_input_seed root =
  if null (!scratch_input_files) then []
  else
    List.filter (fn (file, _) => List.exists (fn f => f = file) (!scratch_input_files))
      (scratch_input_entries root)

(* The most files the record holds: it keeps other builds' files too, so
   builds that alternate between inputs each skip the rehash. *)
val scratch_input_stats_limit = 8

fun record_scratch_input_hash root recorded =
  case List.mapPartial (fn file => Option.map (fn entry => (file, entry)) (recorded file))
         (!scratch_input_files) of
      [] => ()
    | fresh =>
        let
          val others =
            List.filter (fn (file, _) => not (List.exists (fn (f, _) => f = file) fresh))
              (scratch_input_entries root)
          val kept = List.take (others, Int.min (length others, Int.max (0, scratch_input_stats_limit - length fresh)))
        in
          HolbuildStatCache.flush
            (HolbuildStatCache.new_instance true (SOME (scratch_input_stats root))
               (List.foldl (fn ((file, entry), entries) => Binarymap.insert (entries, file, entry))
                  (HolbuildStatCache.empty_entries ()) (kept @ fresh)))
        end
        handle _ => ()

fun file_line hash_file role path from =
  String.concatWith " "
    ["file", role, path, hash_file from, Position.toString (FS.fileSize from)]

fun dep_theory_line root keys token label dep =
  String.concatWith " "
    [label, token (package dep ^ ":" ^ logical_name dep),
     token (root_relative root (load_stem dep)), HolbuildBuildPlan.input_key_for keys dep]

(* A dependency's load order, which a worker sorts restored manifests by;
   "." stands for an empty package or directory. *)
fun load_order_spec_line plan token dep =
  let
    val {tier, package, dir, ...} = HolbuildBuildPlan.load_order plan dep
    fun field "" = "."
      | field text = token text
  in
    String.concatWith " "
      ["order", token (HolbuildBuildPlan.package dep ^ ":" ^ logical_name dep), Int.toString tier,
       field package, field dir]
  end

fun theory_load_spec_line token (LoadTheory name) = "load theory " ^ token name
  | theory_load_spec_line token (LoadLibrary name) = "load library " ^ token name
  | theory_load_spec_line token (LoadObject stem) = "load object " ^ token stem

fun bool_option name value = "option " ^ name ^ "=" ^ bool_text value

(* The spec lines that make DEPS available to a worker: each library's
   source, each theory to restore, and each library's load manifest. *)
fun dependency_spec_lines hash_file root plan keys token deps =
  let
    val theory_deps = List.filter is_theory_node deps
    val libraries = List.filter (not o is_theory_node) deps
    (* A library's key comes from its planned source hash, which the action
       text doesn't carry, so the file shipped must be the one planned. *)
    fun library_line lib =
      let val line = file_line hash_file "library" (token (library_source_path lib)) (source_file lib)
      in
        if List.nth (String.tokens Char.isSpace line, 3) = HolbuildBuildPlan.source_hash plan lib then line
        else raise Error ("library changed since the build was planned: " ^ source_file lib)
      end
  in
    {library_lines = map library_line libraries,
     dep_lines =
       List.concat
         (map (fn dep => [dep_theory_line root keys token "dep theory" dep, load_order_spec_line plan token dep])
              theory_deps),
     lib_lines =
       List.concat (map (library_manifest root plan) libraries) @
       map (load_order_spec_line plan token) libraries,
     library_files = map source_file libraries}
  end

(* A spec's lines but those its source and action text decide, which
   action_spec_assemble puts with these: TARGET is its target and source
   lines up to the source's hash, BODY its file and output lines, OPTIONS
   its option lines before the scratch inputs' hashes and TIMING those
   after, FILES the files besides the source it names, whose hashes it
   holds. *)
type spec_parts =
  {runtime : string, toolchain_line : string, deps_key : string, target : string list,
   body : string list, options : string list, timing : string list, files : string list}

fun action_spec_parts hash_file {root, plan, keys, action_toolchain_key, runtime, toolchain_line} policy
                      {theorem_checkpoints, forced, skip_checkpoints, pipeline, install_dependencies_first}
                      (action : theory_action) node : spec_parts =
  let
    val context = #package action ^ ":" ^ #logical action
    val token = spec_token context
    val {sig_path, sml_path, data_path} = #outputs action
    val input_lines =
      map (fn {path, from} => file_line hash_file "input" (token path) from) (#inputs action)
    val {library_lines, dep_lines, lib_lines, library_files} =
      dependency_spec_lines hash_file root plan keys token (HolbuildBuildPlan.transitive_project_deps plan node)
  in
    {runtime = runtime, toolchain_line = toolchain_line,
     deps_key = dependency_input_context_key action_toolchain_key plan keys node,
     target = ["target " ^ token context, "source " ^ token (#package action) ^ " " ^ token (#relative_path action)],
     body =
       input_lines @
       library_lines @
       dep_lines @
       lib_lines @
       map (theory_load_spec_line token) (#loads action) @
       ["output sig " ^ token sig_path,
        "output sml " ^ token sml_path,
        "output dat " ^ token data_path] @
       map (fn decl => "output extra " ^ token decl) (#extra_outputs action),
     options =
       [bool_option "proof-steps" (proof_steps_enabled policy),
        "option tactic-timeout=" ^ timeout_text (tactic_timeout policy),
        bool_option "new-ir" (proof_ir_enabled policy)] @
       (if timeout_text (heavy_tactic_timeout policy) =
           timeout_text (heavy_budget NONE (tactic_timeout policy)) then []
        else ["option heavy-tactic-timeout=" ^ timeout_text (heavy_tactic_timeout policy)]) @
       (if theorem_checkpoints then [] else [bool_option "theorem-checkpoints" false]) @
       (if checkpoint_target_enabled policy then [bool_option "checkpoint-target" true] else []) @
       (if skip_checkpoints then [bool_option "skip-checkpoints" true] else []) @
       (if promotes_preload policy then [bool_option "promote-preload" true] else []) @
       (if checks_only policy then [bool_option "check-only" true] else []) @
       (if checkpoint_saves_enabled policy then [] else [bool_option "no-checkpoint-saves" true]) @
       (if Real.== (checkpoint_seconds policy, default_checkpoint_seconds) then []
        else ["option checkpoint-seconds=" ^ Real.toString (checkpoint_seconds policy)]) @
       (if forced then [bool_option "force" true] else []) @
       (if trace_steps policy then [bool_option "trace-steps" true] else []) @
       (if pipeline then [bool_option "pipeline" true] else []) @
       (if install_dependencies_first then [bool_option "install-dependencies-first" true] else []) @
       (case !tool_cache_name of SOME name => ["option tool-cache=" ^ name] | NONE => []),
     timing = if timing_source_loads () then [bool_option "source-load-timing" true] else [],
     files = map #from (#inputs action) @ library_files}
  end

(* An exported theory action: its node, input key, spec and its sha256,
   the files the spec names with their hashes, and the parts its action
   text and spec are made of. *)
type exported_spec =
  {node : HolbuildBuildPlan.node, input_key : string, spec_sha256 : string, text : string,
   blobs : (string * string) list,
   action_parts : {head : string list, tail : string list}, spec_parts : spec_parts}

(* The spec of the action with these PARTS whose source hashes to
   SOURCE_HASH and has SOURCE_SIZE bytes, whose action text is ACTION_TEXT
   and whose scratch inputs hash to SCRATCH_HASHES. *)
fun action_spec_assemble ({runtime, toolchain_line, deps_key, target, body, options, timing, ...} : spec_parts)
                         {input_key, action_text, source_hash, source_size, scratch_hashes} =
  String.concatWith "\n"
    ([action_spec_header,
      "holbuild-version=" ^ HolbuildVersion.version,
      "holbuild-runtime=" ^ runtime,
      toolchain_line,
      "input-key=" ^ input_key,
      "action-text-sha256=" ^ HolbuildToolchain.hash_text action_text,
      "deps-key=" ^ deps_key] @
     List.take (target, length target - 1) @
     [String.concatWith " " [List.last target, source_hash, Position.toString source_size]] @
     body @
     options @
     map (fn hash => "option scratch-input=" ^ hash) scratch_hashes @
     timing @
     ["action-text"]) ^ "\n" ^ action_text

(* The spec text and the files a worker fetches by content hash for it. *)
(* A worker saves theorem checkpoints unless the spec says otherwise: a
   spec without the line, as older clients write, means true.  Likewise a
   spec without a checkpoint-seconds line means the default, so a default
   build's spec is the same as before the option existed.  A spec says
   checkpoint-target=true for a target (checkpoint_target_node), which
   saves checkpoints as it runs; without it a theory saves only a failed
   prefix.  PIPELINE: the client's options let the theory build pipelined
   (pipelinable); a worker told to pipeline then does, where its HOL can.
   check-only=true: the worker reports the verdict alone (build
   --check-only) and publishes no outputs.  no-checkpoint-saves=true: the
   worker restores shared checkpoints as usual but saves and publishes
   none (build --no-checkpoint-saves). *)
fun action_spec_text hash_file context policy flags (action : theory_action) node action_text =
  let
    val parts = action_spec_parts hash_file context policy flags action node
    val source = #source_file action
  in
    {parts = parts,
     text = action_spec_assemble parts
              {input_key = #input_key action, action_text = action_text, source_hash = hash_file source,
               source_size = FS.fileSize source, scratch_hashes = map hash_file (!scratch_input_files)},
     files = source :: #files parts @ !scratch_input_files}
  end

(* A theory waits for the nearest uncached theories it depends on, looking
   through libraries and cached theories, which a worker restores but
   doesn't build. *)
fun uncached_parents plan uncached node =
  let
    fun walk (dep, (seen, parents)) =
      let val key = HolbuildBuildPlan.key dep
      in
        if Binaryset.member (seen, key) then (seen, parents)
        else
          let val seen = Binaryset.add (seen, key)
          in
            if is_theory_node dep andalso uncached dep then (seen, dep :: parents)
            else List.foldl walk (seen, parents) (HolbuildBuildPlan.direct_project_deps plan dep)
          end
      end
    val (_, parents) =
      List.foldl walk (Binaryset.empty String.compare, []) (HolbuildBuildPlan.direct_project_deps plan node)
  in
    rev parents
  end

(* PUT whether or not the remote cache already holds the blob: a cache
   node can answer for a blob from its own disk after its backing store has
   dropped it, and a PUT writes it to that store anew.
   A skipped PUT, a PUT that got no answer or a 429 or 5xx, and any failed
   PUT while the remote cache's breaker is tripped, is tried again each
   second, for up to spec_upload_outage, so that a short outage costs a wait
   rather than the build; each try sends nothing until the breaker admits it.
   Any other failure fails at once.  Returns whether the blob went up: false when
   stopped () held before a try, which it then doesn't make. *)
val spec_upload_outage = Time.fromSeconds 180

fun publish_spec_blob remote stopped {hash, path} =
  let
    val give_up = Time.+ (Time.now (), spec_upload_outage)
    fun fail message = raise Error ("could not upload " ^ path ^ ": " ^ message)
    fun retry message =
      if Time.>= (Time.now (), give_up) then fail message
      else (OS.Process.sleep (Time.fromSeconds 1); publish ())
    and publish () =
      not (stopped ()) andalso
      (case HolbuildRemoteCache.publish_hashed_blob remote {hash = hash, src = path} of
           HolbuildCacheBackend.Published => true
         | HolbuildCacheBackend.AlreadyPresent => true
         | HolbuildCacheBackend.Conflict message =>
             if HolbuildRemoteCache.tripped () orelse
                HolbuildRemoteCache.transient_put_failure message
             then retry message
             else fail message
         | HolbuildCacheBackend.Skipped => retry "skipped")
  in
    publish ()
  end

(* The remote ledger: what earlier exports found the remote cache at a URL
   to hold, one "theory <input key>" or "blob <sha256>" per line, so that the
   next export doesn't ask again.  Its entries are content-addressed, so it
   lives in the cache root and every project and worktree using that root
   shares it.  The remote cache can lose either; a worker that finds one
   missing fails its batch, and the build then forgets the ledger
   (forget_remote_ledger) and resubmits.  Builds change it under its lock,
   rewriting it whole; a build that would take it past
   max_remote_ledger_entries keeps only those it used or learned, so it
   grows past that bound only as far as one build's own entries.

   A remote cache may drop what it holds after a while, however often it is
   read (one over S3 expires each object a fixed time after it was written).
   So the ledger's first line, "#started <seconds>", says when its oldest
   entry was learned, and a ledger started remote_ledger_lifetime_seconds ago
   or more, or without that line, counts as empty.  Its blobs are learned
   only from PUTs, which write them anew; a theory it lists that the remote
   cache dropped since costs a resubmission, as above. *)
fun remote_ledger_path remote =
  Path.concat(Path.concat(cache_root (), "remote-ledger"),
              HolbuildHash.string_sha256 (HolbuildRemoteCache.base_url remote))

val max_remote_ledger_entries = 100000

val remote_ledger_lifetime_seconds : LargeInt.int = 12 * 60 * 60

val remote_ledger_started = "#started "

(* TEXT if it is a ledger started less than remote_ledger_lifetime_seconds
   before NOW, with when it started; else the empty ledger, starting NOW. *)
fun live_remote_ledger now text =
  let
    val first = hd (String.fields (fn c => c = #"\n") text)
    val started =
      if String.isPrefix remote_ledger_started first
      then LargeInt.fromString (String.extract (first, size remote_ledger_started, NONE))
      else NONE
  in
    case started of
        SOME t => if t <= now andalso now - t < remote_ledger_lifetime_seconds then (t, text) else (now, "")
      | NONE => (now, "")
  end

fun now_seconds () = Time.toSeconds (Time.now ())

fun read_live_remote_ledger path =
  live_remote_ledger (now_seconds ()) (read_text path handle IO.Io _ => "")

fun read_remote_ledger path =
  let val (started, text) = read_live_remote_ledger path
  in
    (started,
     Binaryset.addList (Binaryset.empty String.compare,
                        List.filter (not o String.isPrefix remote_ledger_started)
                          (String.tokens (fn c => c = #"\n") text)))
  end

(* Whether ITEM is a whole line of TEXT, by binary search: the ledger is
   written sorted by String.compare.  Only an exact whole line matches, so a
   ledger out of order can only hide entries, which costs a check or an
   upload, never claim one. *)
fun sorted_lines_member text item =
  let
    val n = size text
    fun line_start i = if i > 0 andalso String.sub (text, i - 1) <> #"\n" then line_start (i - 1) else i
    fun line_end i = if i < n andalso String.sub (text, i) <> #"\n" then line_end (i + 1) else i
    (* LO and HI are line starts, or HI is the end of TEXT. *)
    fun search lo hi =
      if lo >= hi then false
      else
        let
          val start = line_start ((lo + hi) div 2)
          val stop = line_end start
        in
          case String.compare (item, String.substring (text, start, stop - start)) of
              EQUAL => true
            | LESS => search lo start
            | GREATER => search (stop + 1) hi
        end
  in
    search 0 n
  end

fun with_remote_ledger_lock path f =
  let val lock = detail_time_phase "action_spec.ledger.lock" (fn () =>
                   HolbuildFileLock.acquire_exclusive_path_wait {path = path ^ ".lock"})
  in (f () before HolbuildFileLock.release lock) handle e => (HolbuildFileLock.release lock; raise e) end

(* Adds LEARNED to the ledger, keeping the entries other builds added
   meanwhile, but not those a concurrent forget dropped.  When that would
   pass max_remote_ledger_entries, it keeps of the others only those in USED. *)
fun record_remote_ledger_entries path {learned, used} =
  with_remote_ledger_lock path (fn () =>
    let
      val (started, existing) = detail_time_phase "action_spec.ledger.parse" (fn () => read_remote_ledger path)
      val merged = Binaryset.addList (existing, learned)
      val entries =
        if Binaryset.numItems merged <= max_remote_ledger_entries then merged
        else Binaryset.addList (Binaryset.intersection (existing, used), learned)
    in
      detail_time_phase "action_spec.ledger.write" (fn () =>
        write_text path (String.concat (map (fn line => line ^ "\n")
                                          ((remote_ledger_started ^ LargeInt.toString started) ::
                                           Binaryset.listItems entries))))
    end)
  handle e => warn ("could not record the remote ledger " ^ path ^ ": " ^ General.exnMessage e)

fun forget_remote_ledger () =
  case HolbuildRemoteCacheConfig.url () of
      NONE => ()
    | SOME url =>
        let val path = remote_ledger_path (HolbuildRemoteCache.remote url)
        in
          with_remote_ledger_lock path (fn () => remove_file path)
          handle e => warn ("could not forget the remote ledger " ^ path ^ ": " ^ General.exnMessage e)
        end

(* The input keys of the plan's theories whose input key is one of MISSING
   or MISFITS, or that depend on a theory whose input key is one of MISFITS. *)
fun theory_keys_depending_on (options : build_options) tc project plan keys toolchain_key {missing, misfits} =
  let
    val key_of = HolbuildBuildPlan.input_key_for keys
    fun among list node = List.exists (fn key => key_of node = key) list
    fun depends node =
      among missing node orelse among misfits node orelse
      List.exists (among misfits) (HolbuildBuildPlan.transitive_project_deps plan node)
  in
    map key_of (List.filter (fn node => is_theory_node node andalso depends node) (HolbuildBuildPlan.selected_nodes plan))
  end

(* Drops the local cache's entry for key when its outputs differ from the
   remote cache's, so that the next restore takes the remote's; true when it
   dropped it. *)
fun drop_local_copy_if_stale remote key =
  let val cache = cache_root ()
  in
    case HolbuildCache.get_action cache key of
        NONE => false
      | SOME mine =>
          case HolbuildRemoteCache.get_action remote key of
              NONE => false
            | SOME theirs =>
                not (cache_manifest_outputs_equal key mine theirs handle _ => false) andalso
                drop_cache_manifest_if_unchanged cache key mine
  end

(* Drops the local cache's entries for keys, so that a build restores them
   from the remote cache. *)
fun drop_local_cache_entries keys =
  let val root = cache_root ()
  in
    List.app (fn key => HolbuildCache.with_action_publish_lock_wait root key
                          (fn () => HolbuildCache.remove_action root key))
             keys
  end

(* The spec line naming the HOL a worker installs: the project's git HOL. *)
fun spec_toolchain_line (tc : HolbuildToolchain.t) project =
  case HolbuildProject.resolved_hol_dependency_with {kernel_variant = #kernel_variant tc} project of
      SOME (HolbuildProject.Dependency {source = HolbuildProject.GitSource {git, rev}, ...}) =>
        "toolchain git=" ^ spec_token "the HOL dependency" git ^ " rev=" ^ spec_token "the HOL dependency" rev ^
        " kernel=" ^ HolbuildToolchain.kernel_variant_name (#kernel_variant tc)
    | _ => raise Error "action-spec: the project has no git dependencies.hol"

(* Runs PRED over ITEMS on the prefetch pool and returns, in order, the
   items it fails for, reporting "<doing>: <done>/<total> <items_name>"
   at most every 5 s. *)
fun failing_on_pool remote jobs doing items_name pred items =
  let
    datatype check = Pass | Fail | CheckFailed of exn
    val checks = map (fn item => (item, ref Fail)) items
    val total = length items
    val completed = ref 0
    val next_report = ref (Time.now ())
    val progress_mutex = Mutex.mutex ()
    fun report () =
      let val now = Time.now ()
      in
        if not (HolbuildStatus.quiet_mode ()) andalso
           (!completed = total orelse Time.>= (now, !next_report)) then
          (HolbuildStatus.message_stderr
             (doing ^ ": " ^ Int.toString (!completed) ^ "/" ^
              Int.toString total ^ " " ^ items_name ^ "\n");
           next_report := Time.+ (now, Time.fromSeconds 5))
        else ()
      end
    fun check (item, result) =
      (* Each check owns the mutable blob metadata, as restore prefetch does. *)
      (result := ((if pred (HolbuildRemoteCache.remote (HolbuildRemoteCache.base_url remote)) item
                   then Pass else Fail) handle e => CheckFailed e);
       Mutex.lock progress_mutex;
       ((completed := !completed + 1; report ()) before Mutex.unlock progress_mutex)
       handle e => (Mutex.unlock progress_mutex; raise e))
  in
    if null items then []
    else
      let
        val _ = report ()
        val {add, drain, stop} = start_background_pool (prefetch_limit jobs) check
        val _ = (List.app add checks; drain ()) handle e => (stop (); raise e)
      in
        List.mapPartial (fn (item, result) =>
          case !result of Pass => NONE | Fail => SOME item | CheckFailed e => raise e) checks
      end
  end

(* Uploads FILES to the remote cache's CAS, those it lacks, on the prefetch
   pool.  Specs share their sources, so each file goes up once.  After the
   first failure the uploads not yet started are skipped, and those waiting
   out the remote cache's breaker stop, for the caller to fall back at once.  A file whose (path, sha256) known holds is taken as
   present; learn is told the (path, sha256) of each one uploaded or found
   present. *)
fun upload_spec_files hash_file remote jobs {known, learn} files =
  let
    val upload_failed = ref false
    val failure_mutex = Mutex.mutex ()
    fun with_failure_lock f =
      (Mutex.lock failure_mutex; f () before Mutex.unlock failure_mutex)
      handle e => (Mutex.unlock failure_mutex; raise e)
    fun failed () = with_failure_lock (fn () => !upload_failed)
    fun uploaded remote path =
      failed () orelse
      (let val hash = hash_file path
       in
         if known (path, hash) then ()
         else if publish_spec_blob remote failed {hash = hash, path = path} then learn (path, hash)
         else ()
       end;
       true)
      handle e => (with_failure_lock (fn () => upload_failed := true); raise e)
    val files = unique_strings files
  in
    if null files then ()
    else HolbuildToolchain.time_phase "action_spec.upload" (fn () =>
           ignore (failing_on_pool remote jobs "uploading to remote cache" "files" uploaded files))
  end

(* Writes the ActionSpec of every theory in the plan the remote cache can't
   satisfy, or whose input key is in forced, uploads them and their sources
   with upload, removes the spec files unless keep_specs, and returns the
   batch.
   With local_resumable, a theory built here for its current input key, and
   not forced, stays out unchecked, unless a theory in the batch depends on
   it and it can't be published from the local cache.
   A theory whose input key is in skip, or that depends on one, stays out.
   A theory built here whose key is in publish joins the batch unless it is
   or can be published to the remote cache, as one a theory in the batch
   depends on does.
   With defer, so do the theories early cutoff may reuse once their
   dependencies are built, and those that depend on them; deferred holds
   their keys, for settle_deferred.  Deferring only schedules: whether a
   theory's outputs are reused is decided by early cutoff alone.
   With named_targets, the build named its targets, the theories an edit
   checks; without, every root-package theory is one, and, as under
   --all-checkpoints, a target the build didn't name has a worker install its
   dependencies before HOL starts, which a fresh preload, the usual start of
   such a theory, needs. *)
fun export_action_specs (options : build_options) tc project plan keys toolchain_key jobs
      {upload, keep_specs, local_resumable, forced, skip, defer, publish, ledger, named_targets} =
  let
    val root = project_artifact_root project
    val {hash = hash_file, recorded} = export_file_hash (scratch_input_seed root)
    val _ = if upload then HolbuildOffline.require_online "upload action specs" else ()
    val installs_dependencies_first =
      List.map HolbuildProject.package_name
        (List.filter HolbuildProject.package_install_dependencies_first
           (HolbuildBuildPlan.analysis_packages (HolbuildBuildPlan.analysis_state plan)))
    val remote =
      case HolbuildRemoteCacheConfig.url () of
          SOME url => HolbuildRemoteCache.remote url
        | NONE => raise Error "action-spec needs a remote cache: pass --remote-cache URL"
    val _ =
      if #trknl options then
        raise Error "action-spec: tracing-kernel actions key on the exact HOL executable and stay local"
      else if not (#use_cache options) then
        raise Error "action-spec: a remote action's result is its cache entry, so --no-cache can't apply"
      else ()
    val ledger_path = remote_ledger_path remote
    (* The ledger's entries this export found it to hold, and those it
       learned the remote cache to hold. *)
    val used = ref (Binaryset.empty String.compare)
    val learned = ref (Binaryset.empty String.compare)
    val ledger_mutex = Mutex.mutex ()
    fun add set item =
      (Mutex.lock ledger_mutex;
       (set := Binaryset.add (!set, item); Mutex.unlock ledger_mutex)
       handle e => (Mutex.unlock ledger_mutex; raise e))
    fun learn item = if ledger then add learned item else ()
    val config_lines = build_config_lines_for_node options project
    val action_toolchain_key = HolbuildToolchain.action_toolchain_key tc (fn _ => toolchain_key)
    val theories = List.filter is_theory_node (HolbuildBuildPlan.selected_nodes plan)
    (* Each theory with its input key: the theory action, which stages its
       inputs and orders its loads, is built only for those exported. *)
    val actions =
      detail_time_phase "action_spec.export.actions" (fn () =>
        map (fn node => (node, {input_key = HolbuildBuildPlan.input_key_for keys node})) theories)
    val _ =
      List.app
        (fn (node, _) =>
            case excluded_reason plan node of
                SOME reason =>
                  raise Error ("action-spec: " ^ package node ^ ":" ^ logical_name node ^
                               " can't run remotely: " ^ reason)
              | NONE => ())
        actions
    val failing = failing_on_pool remote jobs
    (* Materialized theories and valid local cache entries need no worker.
       Dependencies of exported actions still go through the publication
       pass below: a worker cannot restore from the client's local cache. *)
    fun is_forced (node, action) =
      force_node options project node orelse trace_steps (checkpoint_policy_for_node options project node) orelse
      List.exists (fn key => key = #input_key action) forced
    (* A check-only theory's verdict comes from its outputs, a pass this
       build has, or a worker: its parents may not be installed here yet,
       so a cache entry can't be checked against them (check_only_verdict). *)
    fun check_only (node, _) = check_only_node options node
    fun local_blobs (node, action) =
      if not local_resumable orelse is_forced (node, action) then NONE
      else if check_only (node, action) andalso checked_verdict (#input_key action) then SOME []
      else if
        (case current_metadata (metadata_path project node) of
             SOME text =>
               metadata_input_key_matches (#input_key action) text andalso
               metadata_timeout_satisfies (#allow_cache_timeout_discrepancy options)
                 (checkpoint_policy_for_node options project node) node text
           | NONE => false)
      then SOME []
      else if check_only (node, action) then NONE
      else
        case HolbuildCache.get_action (cache_root ()) (#input_key action) of
            NONE => NONE
          | SOME text =>
              if entry_satisfies options project plan node (#input_key action) (fn _ => true) text
              then SOME (HolbuildCacheTransfer.unique_blobs text)
              else NONE
    val (here_actions, other_actions) =
      detail_time_phase "action_spec.export.built_here" (fn () =>
        let
          (* Read in parallel: each reads a theory's metadata, and on a busy
             host those files are often out of the page cache. *)
          val blobs_of = Array.array (length actions, NONE)
          val _ =
            detail_time_phase "action_spec.export.built_here.keys" (fn () =>
              parallel_all remote_probe_width (fn (i, action) => Array.update (blobs_of, i, local_blobs action))
                (ListPair.zip (List.tabulate (length actions, fn i => i), actions)))
          val prepared = ListPair.zip (actions, Array.foldr op:: [] blobs_of)
          val blobs = unique_strings (List.concat (List.mapPartial #2 prepared))
          val verified =
            detail_time_phase "action_spec.export.built_here.verified_blobs" (fn () =>
              Binaryset.addList (Binaryset.empty String.compare, HolbuildCache.verified_blobs (cache_root ()) blobs))
          fun built_here (_, NONE) = false
            | built_here (_, SOME hashes) = List.all (fn hash => Binaryset.member (verified, hash)) hashes
          val (here, other) = List.partition built_here prepared
        in (map #1 here, map #1 other) end)
    fun key_set list = Binaryset.addList (Binaryset.empty String.compare, list)
    (* Whether the theory, or one it depends on, has its input key in SET. *)
    fun meets set (node, _) =
      Binaryset.numItems set > 0 andalso
      List.exists (fn node => Binaryset.member (set, HolbuildBuildPlan.input_key_for keys node))
        (node :: HolbuildBuildPlan.transitive_project_deps plan node)
    fun input_keys actions = key_set (map (#input_key o #2) actions)
    fun uncached_in actions =
      let val keys = key_set (map (fn (node, _) => HolbuildBuildPlan.key node) actions)
      in fn node => Binaryset.member (keys, HolbuildBuildPlan.key node)
      end
    val unskipped = List.filter (not o meets (key_set skip)) other_actions
    fun remote_check actions =
      detail_time_phase "action_spec.export.remote_check" (fn () =>
        failing "checking remote cache" "theories" (fn remote => fn (node, action) =>
                    not (is_forced (node, action)) andalso not (check_only (node, action)) andalso
                    remote_entry_satisfies remote options project plan node (#input_key action))
                actions)
    (* Early cutoff aliases the entry of the theory's last build, so one
       without a usable entry gains nothing from waiting. *)
    fun cutoff_candidate (node, _) =
      case early_cutoff_own_metadata (#allow_cache_timeout_discrepancy options)
             (checkpoint_policy_for_node options project node) project plan toolchain_key node of
          SOME text =>
            let val lines = metadata_lines text
            in
              Option.isSome (metadata_value "deps_output_key" lines) andalso
              (case metadata_value "input_key" lines of
                   SOME old_key => local_entry_satisfies options project plan node old_key
                 | NONE => false)
            end
        | NONE => false
    (* Settling runs without force, so a forced theory must not wait for it. *)
    val candidates =
      if defer andalso not (List.exists is_forced actions) then List.filter cutoff_candidate unskipped
      else []
    (* The theories that may be deferred are checked last: one that depends
       on a theory the remote cache lacks waits for that theory's batch
       whatever the cache holds, so it isn't checked.  During the batch the
       prefetch fetches what the cache does hold. *)
    val uncached_actions =
      let
        val (cone, outside) = List.partition (meets (input_keys candidates)) unskipped
        val missing = remote_check outside
        val (waiting, rest) = List.partition (meets (input_keys missing)) cone
        val uncached = uncached_in (missing @ waiting @ remote_check rest)
      in
        List.filter (uncached o #1) unskipped
      end
    val candidates = List.filter (uncached_in uncached_actions o #1) candidates
    val (deferred, uncached_actions) = List.partition (meets (input_keys candidates)) uncached_actions
    (* The workers restore from the remote cache what the batch's theories
       depend on, so each one built here goes there from the local cache
       unless it is there already; one that can't joins the batch.  The
       batch then holds every theory its theories depend on that the remote
       cache lacks, as before.  The remote cache is asked afresh about
       the theories in PUBLISH, which nothing has published yet. *)
    val held = key_set publish
    val batch_deps =
      List.foldl (fn ((node, _), set) =>
                     Binaryset.addList (set, map HolbuildBuildPlan.key (HolbuildBuildPlan.transitive_project_deps plan node)))
                 held uncached_actions
    (* A check-only theory a batch never loads, and one held back needs only
       its verdict, no entry. *)
    val deps_actions = List.filter (fn (node, _) => Binaryset.member (batch_deps, HolbuildBuildPlan.key node) andalso
                                                    not (check_only_node options node)) here_actions
    (* Read once, without the lock, as writers replace the file by rename;
       and only by an export with something to look up, so a build with
       nothing to do reads none of it. *)
    val ledger_text =
      if ledger andalso not (null uncached_actions andalso null deps_actions) then
        #2 (read_live_remote_ledger ledger_path)
      else ""
    fun known item = sorted_lines_member ledger_text item andalso (add used item; true)
    fun known_theory (node, action) =
      not (Binaryset.member (held, HolbuildBuildPlan.key node)) andalso known ("theory " ^ #input_key action)
    fun available remote (node, action) =
      remote_available remote options project plan node (#input_key action) upload andalso
      (learn ("theory " ^ #input_key action); true)
    (* Only the theories the ledger doesn't know go to the pool, so with a
       ledger that knows them all no thread starts. *)
    val unavailable =
      detail_time_phase "action_spec.export.publish_deps" (fn () =>
        failing "checking remote cache" "theories" available (List.filter (not o known_theory) deps_actions))
    val uncached_actions =
      if null unavailable then uncached_actions
      else
        let val included = uncached_in (uncached_actions @ unavailable)
        in List.filter (fn (node, _) => included node) actions
        end
    val uncached = uncached_in uncached_actions
    val toolchain_line = spec_toolchain_line tc project
    val spec_dir = Path.concat(root, ".holbuild/action-specs")
    val context = {root = root, plan = plan, keys = keys, action_toolchain_key = action_toolchain_key,
                   runtime = runtime_identity (), toolchain_line = toolchain_line}
    (* Not pipeline_enabled: --remote-only builds nothing locally (restore_only)
       but has the workers build, and pipelinable checks the rest per theory. *)
    val pipelining = pipeline_switched_on ()
    (* Only a lone theory's spec is kept whole, for the re-submit record
       (compare_export): a spec grows with its theory's dependencies, and
       thousands of them kept until the upload outgrew the client's heap. *)
    val lone = case uncached_actions of [_] => true | _ => false
    (* No deps key: nothing here reads it, and action_spec_text writes the
       spec's own.  Computing it for every theory is quadratic in the plan. *)
    fun export (node, _) =
      let
        val action = theory_action root plan keys toolchain_key "" node
        val {parts = action_parts, text = action_text} =
          HolbuildBuildPlan.action_parts_with plan config_lines action_toolchain_key keys node
        val _ =
          if HolbuildToolchain.hash_text action_text = #input_key action then ()
          else raise Error ("internal error: action text of " ^ logical_name node ^ " does not hash to its input key")
        val policy = checkpoint_policy_for_node options project node
        val {parts = spec_parts, text, files} =
          action_spec_text hash_file context policy
            {theorem_checkpoints = true,
             forced = force_node options project node, skip_checkpoints = #skip_checkpoints options,
             pipeline = pipelining andalso pipelinable options project plan node,
             install_dependencies_first =
               List.exists (fn name => name = package node) installs_dependencies_first orelse
               (checkpoint_target_enabled policy andalso
                not (named_targets andalso force_target_node (#checkpoint_targets options) node))}
            action node action_text
        val spec_sha256 = HolbuildHash.string_sha256 text
        val path = Path.concat(spec_dir, spec_sha256)
        val _ = (ensure_dir spec_dir; write_text path text)
      in
        {files = files @ [path], spec = path, lines = String.concatWith " "
          ["action", #input_key action, HolbuildRemoteCache.remote_action_key (#input_key action),
           spec_sha256, package node ^ ":" ^ logical_name node] ::
        map (fn parent => "edge " ^ #input_key action ^ " " ^ HolbuildBuildPlan.input_key_for keys parent)
            (uncached_parents plan uncached node),
         exported =
           if lone then
             SOME ({node = node, input_key = #input_key action, spec_sha256 = spec_sha256, text = text,
                    blobs = map (fn file => (file, hash_file file)) files,
                    action_parts = action_parts, spec_parts = spec_parts} : exported_spec)
           else NONE}
      end
    (* Each spec's files join the upload's, first appearance first, as the
       spec is written, so that no spec's list outlives it. *)
    fun add_spec (action, {seen, files, lines, specs, exported}) =
      let
        val {files = spec_files, spec, lines = spec_lines, exported = this} = export action
        fun add_file (file, (seen, files)) =
          if Binaryset.member (seen, file) then (seen, files) else (Binaryset.add (seen, file), file :: files)
        val (seen, files) = List.foldl add_file (seen, files) spec_files
      in
        {seen = seen, files = files, lines = List.revAppend (spec_lines, lines), specs = spec :: specs,
         exported = if Option.isSome this then this else exported}
      end
    val {files = upload_files, lines = action_lines, specs, exported, ...} =
      detail_time_phase "action_spec.export.specs" (fn () =>
        List.foldl add_spec {seen = Binaryset.empty String.compare, files = [], lines = [], specs = [], exported = NONE}
          uncached_actions)
    val (upload_files, action_lines, specs) = (rev upload_files, rev action_lines, rev specs)
    (* A worker rejects a spec it can't fetch rather than reporting it
       missing, so a spec the ledger hid would never be uploaded again: specs
       skip the ledger, and as no lookup would read them, the ledger doesn't
       learn them. *)
    fun is_spec path = String.isPrefix (spec_dir ^ "/") path
    (* Once uploaded, workers read a spec from the remote cache alone, so
       without keep_specs nothing reads the local copy again. *)
    fun remove_specs () = if keep_specs then () else List.app remove_file specs
    val _ =
      (if upload then
         upload_spec_files hash_file remote jobs
           {known = fn (path, hash) => not (is_spec path) andalso known ("blob " ^ hash),
            learn = fn (path, hash) => if is_spec path then () else learn ("blob " ^ hash)}
           upload_files
       else ())
      handle e => (remove_specs (); raise e)
    val _ = remove_specs ()
    val _ = record_scratch_input_hash root recorded
    (* The caller records the ledger once the batch is submitted: it waits
       for the ledger's lock, which other builds hold to rewrite it. *)
    fun record () =
      if not ledger orelse Binaryset.isEmpty (!learned) then ()
      else record_remote_ledger_entries ledger_path {learned = Binaryset.listItems (!learned), used = !used}
  in
    {batch = String.concatWith "\n" (action_batch_header :: action_lines) ^ "\n",
     deferred = map (HolbuildBuildPlan.key o #1) deferred, record = record,
     exported = {count = length uncached_actions, lone = exported},
     (* The cache entries the build may restore that aren't here, for
        start_remote_exec_prefetch. *)
     prefetch = List.mapPartial (fn (node, action) =>
                                   if cache_enabled node andalso not (force_node options project node) andalso
                                      not (check_only_node options node)
                                   then SOME (#input_key action) else NONE)
                                other_actions}
  end

(* Run specs: a caller's script to run in the context of a built theory, or
   of a theory of the HOL toolchain, keyed by what it reads, for a remote
   worker.  The README describes the formats. *)

val run_spec_header = "holbuild-run-spec-v1"

datatype run_context =
    HolContext of string  (* a theory of the toolchain's sigobj, as XTheory *)
  | ProjectContext of {package : string option, logical : string}

datatype run_load =
    ToolchainLoad of string  (* a library of the toolchain's sigobj *)
  | PlannedLoad of {package : string option, logical : string}

type run_request =
  {contexts : run_context list, script : string, supports : string list,
   loads : run_load list, outputs : string list, timeout : int option, closure : bool}

(* A run's context, resolved against the plan. *)
datatype resolved_context = ToolchainContext of string | PlannedContext of HolbuildBuildPlan.node

(* A run of a request: its context's name (PACKAGE:THEORY, or HOL:XTheory),
   the run text's context= value, and its run key. *)
type run = {name : string, context : string, run_key : string}

fun run_token what text =
  if text <> "" andalso not (CharVector.exists (fn c => Char.isSpace c orelse Char.isCntrl c) text)
  then text
  else raise Error ("run-action: " ^ what ^ " " ^ HolbuildHash.quote text ^ " is empty or contains whitespace")

(* A theory's logical name, XTheory; the Theory structure itself is none. *)
fun theory_logical_name name = size name > size "Theory" andalso has_suffix "Theory" name

fun sigobj_has holdir name = FS.access (Path.concat (Path.concat (holdir, "sigobj"), name ^ ".uo"), [])

(* Every theory of the toolchain, as XTheory. *)
fun toolchain_theories holdir =
  let
    val dir = FS.openDir (Path.concat (holdir, "sigobj"))
    fun loop acc =
      case FS.readDir dir of
          NONE => acc
        | SOME file =>
            loop (if has_suffix ".uo" file andalso theory_logical_name (drop_suffix ".uo" file)
                  then drop_suffix ".uo" file :: acc else acc)
  in
    sort_strings (loop [] before FS.closeDir dir)
  end

fun qualified_name text =
  case String.fields (fn c => c = #":") text of
      [logical] => {package = NONE, logical = run_token "name" logical}
    | [package, logical] =>
        if package <> "" andalso logical <> "" then
          {package = SOME (run_token "package" package), logical = run_token "name" logical}
        else raise Error ("run-action: expected NAME or PACKAGE:NAME, got " ^ HolbuildHash.quote text)
    | _ => raise Error ("run-action: expected NAME or PACKAGE:NAME, got " ^ HolbuildHash.quote text)

(* A fetched run's directory holds KEY, CONTEXT and LOG beside its outputs. *)
fun output_name text =
  if text = "KEY" orelse text = "CONTEXT" orelse text = "LOG" then
    raise Error ("run-action: KEY, CONTEXT and LOG are not output names: a fetched run's directory holds them")
  else if text <> "" andalso String.sub (text, 0) <> #"." andalso
     CharVector.all (fn c => Char.isAlphaNum c orelse c = #"." orelse c = #"_" orelse c = #"-") text
  then text
  else raise Error ("run-action: output name " ^ HolbuildHash.quote text ^
                    " must be letters, digits, '.', '_' and '-', not starting with '.'")

(* The request a run-action command line makes: hol:X is a toolchain theory
   when sigobj has it (X or XTheory), hol:* every one; a library sigobj has
   is the toolchain's; the rest are planned as build targets. *)
fun run_request holdir {targets, script, supports, loads, outputs, timeout, closure} : run_request =
  let
    fun context target =
      if target = "hol:*" then map HolContext (toolchain_theories holdir)
      else
        case qualified_name target of
            name as {package = SOME "hol", logical} =>
              let val theory = if theory_logical_name logical then logical else logical ^ "Theory"
              in if sigobj_has holdir theory then [HolContext theory] else [ProjectContext name] end
          | name => [ProjectContext name]
    fun load text =
      case qualified_name text of
          name as {package = NONE, logical} =>
            if sigobj_has holdir logical then ToolchainLoad logical else PlannedLoad name
        | name => PlannedLoad name
    val outputs = map output_name outputs
  in
    if null targets then raise Error "run-action: name at least one TARGET"
    else if null outputs then raise Error "run-action: declare at least one --output"
    else if length (unique_strings outputs) <> length outputs then raise Error "run-action: an --output is declared twice"
    else
      {contexts = List.concat (map context targets), script = script, supports = supports,
       loads = map load loads, outputs = sort_strings outputs, timeout = timeout, closure = closure}
  end

(* The build targets to plan for a request. *)
fun run_planning_targets ({contexts, loads, ...} : run_request) =
  unique_strings
    (List.mapPartial (fn ProjectContext {logical, ...} => SOME logical | HolContext _ => NONE) contexts @
     List.mapPartial (fn PlannedLoad {logical, ...} => SOME logical | ToolchainLoad _ => NONE) loads)

(* A library's .uo; its signature, a node of the same name, is its dependency. *)
fun is_sml_node node = #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.Sml

fun planned_node plan kind want {package = wanted_package, logical} =
  let
    val text = (case wanted_package of SOME p => p ^ ":" | NONE => "") ^ logical
    fun matches node =
      logical_name node = logical andalso want node andalso
      (case wanted_package of SOME p => package node = p | NONE => true)
  in
    case List.filter matches (HolbuildBuildPlan.selected_nodes plan) of
        [node] => node
      | [] => raise Error ("run-action: " ^ text ^ " is not a " ^ kind ^ " of the project")
      | _ => raise Error ("run-action: several packages have " ^ logical ^ "; name it as PACKAGE:" ^ logical)
  end

(* PATH as an absolute path, named as given: symbolic links are kept, since
   a script opens its files by these names. *)
fun given_file what path =
  let val full = normalize_path (Path.mkAbsolute {path = path, relativeTo = FS.getDir ()})
  in
    if (not (FS.isDir full) handle OS.SysErr _ => false) then full
    else raise Error ("run-action: no " ^ what ^ " " ^ path)
  end

(* The caller's script, and its support files by their path relative to the
   script's directory, sorted. *)
fun run_files script supports =
  let
    val script = given_file "script" script
    val dir = Path.dir script
    fun support path =
      let val rel = Path.mkRelative {path = given_file "support file" path, relativeTo = dir}
      in
        if escapes_root rel then
          raise Error ("run-action: support file " ^ path ^ " is not under the script's directory " ^ dir)
        else {rel = run_token "support file" rel, path = Path.concat (dir, rel)}
      end
    val supports = map support supports
    val rels = map #rel supports
    val _ = if length (unique_strings rels) = length rels then ()
            else raise Error "run-action: a --support file is given twice"
  in
    {script = script,
     supports = List.concat (map (fn rel => List.filter (fn s => #rel s = rel) supports) (sort_strings rels))}
  end

(* Nodes in order of first appearance. *)
fun unique_nodes nodes = unique_by HolbuildBuildPlan.key nodes

(* A run's entry in the remote cache, if it has one with exactly the
   declared OUTPUTS: its text and its (name, sha256) outputs. *)
fun remote_run_entry remote run_key outputs =
  case HolbuildRemoteCache.get_action remote run_key of
      NONE => NONE
    | SOME text =>
        let val found = run_manifest_outputs run_key text
        in
          if sort_strings (map #1 found) = sort_strings outputs then SOME (text, found) else NONE
        end
        handle Error _ => NONE

(* Whether the remote cache holds a run's entry and every output it names. *)
fun run_already_done remote run_key outputs =
  case remote_run_entry remote run_key outputs of
      SOME (_, found) =>
        List.all (fn (_, sha) => HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.blob_present remote sha)) found
    | NONE => false

(* The runs of REQUEST, one per context: with --closure, each project
   context's dependency theories follow the contexts named.  Each run has
   its context's name, the run text's context= value, its run key and the
   theories a worker restores for it; computing them reads no cache.
   EXPORT writes the run specs of the runs given under .holbuild/run-specs
   and uploads the specs and every file they name to the remote cache, then
   removes the specs it wrote unless KEEP_SPECS.  A
   theory a worker restores that the remote cache lacks is published there
   from the local cache first; a run with one that neither cache holds is
   refused, and EXPORT returns it among the refused.  PLANNED is the plan of
   the request's run_planning_targets, NONE when it has none. *)
fun plan_runs tc project planned jobs {keep_specs}
              ({contexts, script, supports, loads, outputs, timeout, closure} : run_request) =
  let
    val remote =
      case HolbuildRemoteCacheConfig.url () of
          SOME url => HolbuildRemoteCache.remote url
        | NONE => raise Error "run-action needs a remote cache: pass --remote-cache URL"
    val _ =
      if HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc) then
        raise Error "run-action: tracing-kernel actions key on the exact HOL executable and stay local"
      else ()
    val hash_file = #hash (export_file_hash [])
    val root = project_artifact_root project
    val action_toolchain_key = HolbuildToolchain.action_toolchain_key tc HolbuildToolchain.toolchain_key
    val toolchain_line = spec_toolchain_line tc project
    val runtime = runtime_identity ()
    val {script, supports} = run_files script supports
    val script_sha256 = hash_file script
    val planned =
      Option.map (fn {options, plan, toolchain_key} =>
                     {options = options, plan = plan, toolchain_key = toolchain_key,
                      keys = HolbuildBuildPlan.input_keys (build_config_lines_for_node options project)
                               action_toolchain_key plan})
                 planned
    fun the_plan () =
      case planned of
          SOME p => p
        | NONE => raise Error "internal error: run-action has project targets but no plan"
    (* Each load with its planned node, if it has one. *)
    val loads =
      map (fn ToolchainLoad name => (NONE, run_token "library" name)
            | PlannedLoad name =>
                (SOME (planned_node (#plan (the_plan ())) "library" is_sml_node name), #logical name))
          loads
    (* Libraries of the hol package come with the toolchain, so the
       toolchain key fixes them, as it does sigobj's. *)
    fun load_key_line (NONE, name) = "load=" ^ name
      | load_key_line (SOME node, _) =
          if package node = "hol" then "load=" ^ logical_name node
          else "load=" ^ package node ^ ":" ^ logical_name node ^ "@" ^
               HolbuildBuildPlan.input_key_for (#keys (the_plan ())) node
    fun run_load_line (NONE, name) = "run-load HOLLIB:" ^ name
      | run_load_line (SOME node, _) = "run-load " ^ package node ^ ":" ^ logical_name node
    fun load_closure () =
      unique_nodes (List.concat (List.mapPartial
                     (fn (SOME node, _) => SOME (HolbuildBuildPlan.transitive_project_deps (#plan (the_plan ())) node @ [node])
                       | (NONE, _) => NONE)
                   loads))
    val run_text_tail =
      ["script=" ^ script_sha256] @
      map (fn {rel, path} => "support=" ^ rel ^ "@" ^ hash_file path) supports @
      map load_key_line loads @
      map (fn name => "output=" ^ name) outputs
    val spec_dir = Path.concat (root, ".holbuild/run-specs")
    val named =
      map (fn HolContext theory => ToolchainContext theory
            | ProjectContext wanted =>
                PlannedContext (planned_node (#plan (the_plan ())) "theory" is_theory_node wanted))
          contexts
    val expanded =
      if closure then
        named @
        List.concat (map (fn PlannedContext node =>
                               map PlannedContext (List.filter is_theory_node
                                              (HolbuildBuildPlan.transitive_project_deps (#plan (the_plan ())) node))
                           | ToolchainContext _ => [])
                         named)
      else named
    fun context_name (ToolchainContext theory) = "HOL:" ^ theory
      | context_name (PlannedContext node) = package node ^ ":" ^ logical_name node
    val expanded = unique_by context_name expanded
    fun run context =
      let
        val name = context_name context
        val key_line = "context=" ^ name ^
          (case context of ToolchainContext _ => ""
             | PlannedContext node => "@" ^ HolbuildBuildPlan.input_key_for (#keys (the_plan ())) node)
        val input_layout =
          case context of
              PlannedContext node =>
                if Option.isSome (HolbuildBuildPlan.extra_inputs_key (#plan (the_plan ())) node)
                then ["context-input-layout=package-v1"] else []
            | ToolchainContext _ => []
        val run_text =
          String.concatWith "\n"
            (["holbuild-run-v1", "toolchain=" ^ action_toolchain_key, key_line] @ input_layout @ run_text_tail) ^ "\n"
        val run_key = HolbuildToolchain.hash_text run_text
        fun prepare load_closure =
          let
            (* THEORIES are restored by the worker and have their scripts shipped. *)
            val (context_line, {library_lines, dep_lines, lib_lines, library_files}, load_lines,
                 theories, inputs) =
              case context of
                  ToolchainContext theory =>
                    let
                      val name = "HOL:" ^ theory
                      val extras = load_closure
                    in
                      case planned of
                          SOME {plan, keys, ...} =>
                            ("context " ^ name,
                             dependency_spec_lines hash_file root plan keys (spec_token name) extras, [],
                             List.filter is_theory_node extras, [])
                        | NONE =>
                            ("context " ^ name,
                             {library_lines = [], dep_lines = [], lib_lines = [], library_files = []}, [], [], [])
                    end
                | PlannedContext node =>
                    let
                      val {plan, keys, toolchain_key, ...} = the_plan ()
                      val name = package node ^ ":" ^ logical_name node
                      val token = spec_token name
                      (* Run specs need the action's staging and loads, not its deps key. *)
                      val action = theory_action root plan keys toolchain_key "" node
                      val _ =
                        case excluded_reason plan node of
                            SOME reason => raise Error ("run-action: " ^ name ^ " can't run remotely: " ^ reason)
                          | NONE => ()
                      val planned_inputs = List.concat
                        (map (fn decl => map #2 (#files (HolbuildBuildPlan.planned_input_expansion plan node decl)))
                             (HolbuildBuildPlan.extra_input_decls plan node))
                      val _ =
                        if sort_strings (unique_strings planned_inputs) =
                           sort_strings (unique_strings (map #from (#inputs action))) then ()
                        else raise Error ("extra input files changed since the build was planned: " ^ name)
                      val planned_hashes = HolbuildBuildPlan.input_hashes plan
                      fun planned_hash from =
                        case List.find (fn (path, _) => path = from) planned_hashes of
                            SOME (_, hash) => hash
                          | NONE => raise Error ("extra input was not hashed by the plan: " ^ from)
                      val deps = HolbuildBuildPlan.transitive_project_deps plan node
                      val closure = node :: deps
                      val in_closure = Binaryset.addList (Binaryset.empty String.compare, map HolbuildBuildPlan.key closure)
                      val extras = List.filter (fn n => not (Binaryset.member (in_closure, HolbuildBuildPlan.key n))) load_closure
                      val context_lines = dependency_spec_lines hash_file root plan keys token deps
                      val extra_lines = dependency_spec_lines hash_file root plan keys token extras
                    in
                      (dep_theory_line root keys token "context" node,
                       {library_lines = #library_lines context_lines @ #library_lines extra_lines,
                        dep_lines = #dep_lines context_lines @ #dep_lines extra_lines @
                                    [load_order_spec_line plan token node],
                        lib_lines = #lib_lines context_lines @ #lib_lines extra_lines,
                        library_files = #library_files context_lines @ #library_files extra_lines},
                       map (theory_load_spec_line token) (#loads action),
                       node :: List.filter is_theory_node (deps @ extras),
                       map (fn {path, from} =>
                              {path = normalize_path (String.concatWith "/"
                                        [".holbuild/action-src", package node, path]),
                               from = from, hash = planned_hash from})
                           (#inputs action))
                    end
            fun write () =
              let
                val token = spec_token name
                (* The context's key names each script's planned hash, so the
                   file shipped must be the one planned. *)
                fun script_line node =
                  let val line = file_line hash_file "context-script" (token (library_source_path node)) (source_file node)
                  in
                    if List.nth (String.tokens Char.isSpace line, 3) =
                       HolbuildBuildPlan.source_hash (#plan (the_plan ())) node
                    then line
                    else raise Error ("theory script changed since the build was planned: " ^ source_file node)
                  end
                fun input_line {path, from, hash} =
                  let
                    val expected = hash
                    val line = file_line hash_file "input" (token path) from
                  in
                    if List.nth (String.tokens Char.isSpace line, 3) = expected then line
                    else raise Error ("extra input changed since the build was planned: " ^ from)
                  end
                val input_lines = unique_strings (map input_line inputs)
                val input_paths = map (fn line => List.nth (String.tokens Char.isSpace line, 2)) input_lines
                val _ = if length (unique_strings input_paths) = length input_paths then ()
                        else raise Error ("run-action: conflicting extra inputs for " ^ name)
                val lines =
                  [run_spec_header,
                   "holbuild-version=" ^ HolbuildVersion.version,
                   "holbuild-runtime=" ^ runtime,
                   toolchain_line,
                   "run-key=" ^ run_key,
                   context_line] @
                  library_lines @ dep_lines @ lib_lines @ load_lines @ map script_line theories @ input_lines @
                  ["script " ^ script_sha256 ^ " " ^ Position.toString (FS.fileSize script)] @
                  map (fn {rel, path} => file_line hash_file "support" rel path) supports @
                  map run_load_line loads @
                  map (fn output => "output " ^ output) outputs @
                  (case timeout of SOME seconds => ["option timeout=" ^ Int.toString seconds] | NONE => []) @
                  ["run-text"]
                val text = String.concatWith "\n" lines ^ "\n" ^ run_text
                val spec_sha256 = HolbuildHash.string_sha256 text
                val path = Path.concat (spec_dir, spec_sha256)
                val _ = (ensure_dir spec_dir; write_text path text)
              in
                {spec_sha256 = spec_sha256,
                 files = script :: map #path supports @ map source_file theories @ library_files @ map #from inputs @ [path]}
              end
          in {theories = theories, write = write} end
      in
        {run = {name = name, context = String.extract (key_line, size "context=", NONE), run_key = run_key},
         prepare = prepare}
      end
    val runs = map run expanded
    fun key_of node = HolbuildBuildPlan.input_key_for (#keys (the_plan ())) node
    fun export wanted =
      let
        val wanted_keys = Binaryset.addList (Binaryset.empty String.compare, map #run_key wanted)
        val chosen = List.filter (fn {run = {run_key, ...}, ...} => Binaryset.member (wanted_keys, run_key)) runs
        val load_closure = if null chosen then [] else load_closure ()
        val runs = map (fn {run, prepare} =>
                          let val {theories, write} = prepare load_closure
                          in {run = run, theories = theories, write = write} end) chosen
        val theories = unique_nodes (List.concat (map #theories runs))
        (* A theory the remote cache still lacks though the local cache
           holds it failed to publish, which a later try may not. *)
        val unavailable =
          case planned of
              NONE => []
            | SOME {options, plan, ...} =>
                let
                  val unavailable =
                    failing_on_pool remote jobs "checking remote cache" "theories"
                      (fn remote => fn node => remote_available remote options project plan node (key_of node) true)
                      theories
                in
                  case List.find (fn node => local_entry_satisfies options project plan node (key_of node))
                                 unavailable of
                      SOME node =>
                        raise Error ("could not publish " ^ package node ^ ":" ^ logical_name node ^
                                     " to the remote cache")
                    | NONE => unavailable
                end
        val unavailable_keys = Binaryset.addList (Binaryset.empty String.compare, map HolbuildBuildPlan.key unavailable)
        fun is_unavailable node = Binaryset.member (unavailable_keys, HolbuildBuildPlan.key node)
        fun refuse (run : run) node =
          let val needed = package node ^ ":" ^ logical_name node
          in
            HolbuildStatus.message_stderr
              ("holbuild: run-action: " ^
               (if needed = #name run then #name run else #name run ^ " needs " ^ needed ^ ", which") ^
               " is not in the local or remote cache for its current inputs; build it first\n")
          end
        val (refused, ready) =
          List.partition (fn {theories, ...} => List.exists is_unavailable theories) runs
        val _ =
          List.app (fn {run, theories, ...} => refuse run (valOf (List.find is_unavailable theories))) refused
        val written = map (fn {run, write, ...} => (run, write ())) ready
        fun remove_specs () =
          if keep_specs then ()
          else List.app (fn (_, {spec_sha256, ...}) => remove_file (Path.concat (spec_dir, spec_sha256))) written
        val _ = upload_spec_files hash_file remote jobs {known = fn _ => false, learn = fn _ => ()}
                    (List.concat (map (#files o #2) written))
                handle e => (remove_specs (); raise e)
        val _ = remove_specs ()
      in
        {exported = map (fn (run, {spec_sha256, ...}) => (run, spec_sha256)) written,
         refused = map #run refused}
      end
  in
    {remote = remote, runs = map #run runs, export = export}
  end

(* run-action --export-only: exports every run of REQUEST and returns a
   line "<context> <run_key> <spec_sha256>" for each run exported, and
   whether a run was refused. *)
fun export_run_specs tc project planned jobs request =
  let
    val {runs, export, ...} = plan_runs tc project planned jobs {keep_specs = true} request
    val {exported, refused} = export runs
  in
    {lines = map (fn ({name, run_key, ...} : run, spec_sha256) => String.concatWith " " [name, run_key, spec_sha256])
                 exported,
     refused = not (null refused)}
  end

(* Fetches a run's entry and outputs from the remote cache into
   DIR/<package>/<theory>, as KEY (the run key), CONTEXT (the run text's
   context= value) and the declared outputs, replacing what was there;
   false when it can't fetch any of them. *)
fun fetch_run remote dir outputs ({name, context, run_key} : run) =
  case remote_run_entry remote run_key outputs of
      NONE => false
    | SOME (_, found) =>
        let
          val (package, theory) =
            case String.fields (fn c => c = #":") name of
                [package, theory] => (package, theory)
              | _ => raise Error ("internal error: run context " ^ name)
          val final = Path.concat (Path.concat (dir, package), theory)
          val tmp = HolbuildTempPath.near final ".fetch"
          fun fetched (output, hash) =
            HolbuildRemoteCache.required (fn () =>
              HolbuildRemoteCache.fetch_blob remote {hash = hash, dst = Path.concat (tmp, output)}) =
            HolbuildCacheBackend.Hit
          val _ = (remove_tree tmp; ensure_dir tmp)
          val _ = if (FS.isDir tmp handle OS.SysErr _ => false) then ()
                  else raise Error ("run-action: could not create " ^ tmp)
        in
          if List.all fetched found then
            (write_text (Path.concat (tmp, "KEY")) (run_key ^ "\n");
             write_text (Path.concat (tmp, "CONTEXT")) (context ^ "\n");
             remove_tree final;
             FS.rename {old = tmp, new = final};
             true)
          else (remove_tree tmp; false)
        end

(* Replaces a failed run's outputs with its identity and optional worker log.
   An unavailable diagnostic must not hide the known run failure. *)
fun fetch_failed_run remote dir ({name, context, run_key} : run) log_sha256 =
  let
    val (package, theory) =
      case String.fields (fn c => c = #":") name of
          [package, theory] => (package, theory)
        | _ => raise Error ("internal error: run context " ^ name)
    val final = Path.concat (Path.concat (dir, package), theory)
    val tmp = HolbuildTempPath.near final ".fetch"
    val log = Path.concat (tmp, "LOG")
    val _ = (remove_tree tmp; ensure_dir tmp)
    val _ = if (FS.isDir tmp handle OS.SysErr _ => false) then ()
            else raise Error ("run-action: could not create " ^ tmp)
    val _ =
      case log_sha256 of
          NONE => ()
        | SOME hash =>
            if (HolbuildRemoteCache.required (fn () =>
                  HolbuildRemoteCache.fetch_unlisted_blob remote {hash = hash, dst = log}) =
                HolbuildCacheBackend.Hit
                handle HolbuildRemoteCache.Unavailable _ => false) then ()
            else (remove_tree log; warn ("could not fetch the log of failed run " ^ name))
  in
    write_text (Path.concat (tmp, "KEY")) (run_key ^ "\n");
    write_text (Path.concat (tmp, "CONTEXT")) (context ^ "\n");
    remove_tree final;
    FS.rename {old = tmp, new = final}
  end

(* holbuild exec-action: a remote worker builds one ActionSpec in a fixed
   action root under the cache root, with only the remote cache as input, and
   reports the outcome as a result record.  See README, "Running one theory
   action as a remote worker". *)

val action_result_header = "holbuild-action-result-v1"

datatype action_failure =
    ProofFailure
  | TacticTimeoutFailure
  | MemoryFailure
  | InputMissing of string list  (* "theory <input_key>" or "blob <sha256>", each missing; one at least *)
  | PublishFailure
  | ToolchainFailure
  | DiskFailure
  | SpecRejected
  | InternalFailure
  | UnavailableFailure  (* the remote cache didn't answer; not the action's fault *)
  | ScriptFailure  (* a run's script failed or left a declared output unwritten *)
  | TimeoutFailure  (* a run outlasted its option timeout *)
  | AheadAbandoned  (* a load ahead of late parents stopped; built plain later *)

exception ActionFailed of action_failure * string

fun failure_name ProofFailure = "proof"
  | failure_name TacticTimeoutFailure = "tactic-timeout"
  | failure_name MemoryFailure = "memory"
  | failure_name (InputMissing _) = "input-missing"
  | failure_name PublishFailure = "publish"
  | failure_name ToolchainFailure = "toolchain"
  | failure_name DiskFailure = "disk"
  | failure_name SpecRejected = "spec-rejected"
  | failure_name InternalFailure = "internal"
  | failure_name UnavailableFailure = "unavailable"
  | failure_name ScriptFailure = "script"
  | failure_name TimeoutFailure = "timeout"
  | failure_name AheadAbandoned = "ahead-abandoned"

(* 1 is final, 2 retries on more memory, 3 retries or resubmits, 4 rejects. *)
fun failure_exit_code ProofFailure = 1
  | failure_exit_code TacticTimeoutFailure = 1
  | failure_exit_code ScriptFailure = 1
  | failure_exit_code TimeoutFailure = 1
  | failure_exit_code MemoryFailure = 2
  | failure_exit_code SpecRejected = 4
  | failure_exit_code _ = 3

fun reject_spec msg = raise ActionFailed (SpecRejected, msg)

type spec_file = {path : string, sha256 : string, size : string}

type action_spec =
  {version : string, runtime : string,
   toolchain : {git : string, rev : string, kernel : string},
   input_key : string, action_text_sha256 : string, deps_key : string,
   package : string, logical : string,
   source : spec_file,
   inputs : spec_file list, libraries : spec_file list,
   deps : {target : string, stem : string, key : string} list,
   libs : {target : string, stem : string, suffix : string, loads : string list} list,
   orders : {target : string, order : HolbuildBuildPlan.load_order} list,
   loads : theory_load list,
   outputs : {sig_path : string, sml_path : string, data_path : string},
   extra_outputs : string list,
   proof_steps : bool, tactic_timeout : real option,
   heavy_tactic_timeout : real option option, new_ir : bool,
   theorem_checkpoints : bool, checkpoint_target : bool, skip_checkpoints : bool, promote_preload : bool,
   check_only : bool, no_checkpoint_saves : bool,
   checkpoint_seconds : real, force : bool, trace_steps : bool,
   pipeline : bool, tool_cache : string option, scratch_inputs : string list, source_load_timing : bool,
   install_dependencies_first : bool, action_text : string}

(* A spec's lines, and the text after its SECTION line. *)
fun split_spec_text section text =
  let val marker = "\n" ^ section ^ "\n"
      val (head, rest) = Substring.position marker (Substring.full text)
  in
    if Substring.size rest = 0 then reject_spec ("spec has no " ^ section ^ " section")
    else (Substring.string head, Substring.string (Substring.triml (size marker) rest))
  end

fun target_name text =
  case String.fields (fn c => c = #":") text of
      [package, logical] =>
        if package <> "" andalso logical <> "" then (package, logical)
        else reject_spec ("malformed target " ^ text)
    | _ => reject_spec ("malformed target " ^ text)

fun spec_key_value text =
  case Substring.position "=" (Substring.full text) of
      (key, value) =>
        if Substring.size value = 0 then reject_spec ("malformed spec line: " ^ text)
        else (Substring.string key, Substring.string (Substring.triml 1 value))

fun spec_toolchain line (git, rev, kernel) =
  case (spec_key_value git, spec_key_value rev, spec_key_value kernel) of
      (("git", g), ("rev", r), ("kernel", k)) => {git = g, rev = r, kernel = k}
    | _ => reject_spec ("malformed toolchain line: " ^ line)

fun spec_load_order text (tier, package, dir) =
  let fun field "." = "" | field value = value
  in
    case Int.fromString tier of
        SOME n =>
          if n >= 0 andalso Int.toString n = tier then
            {target = text, order = {tier = n, package = field package, dir = field dir,
                                     file = #2 (target_name text)}}
          else reject_spec ("malformed load order tier: " ^ tier)
      | NONE => reject_spec ("malformed load order tier: " ^ tier)
  end

fun spec_bool name text =
  case text of "true" => true | "false" => false
     | _ => reject_spec ("option " ^ name ^ " is not a boolean: " ^ text)

fun parse_action_spec text : action_spec =
  let
    val (head, action_text) = split_spec_text "action-text" text
    val lines = List.filter (fn line => line <> "") (String.fields (fn c => c = #"\n") head)
    val _ =
      case lines of
          first :: _ => if first = action_spec_header then ()
                        else reject_spec ("not an ActionSpec: " ^ HolbuildHash.quote first)
        | [] => reject_spec "empty spec"
    val values = ref ([] : (string * string) list)
    val toolchain = ref NONE
    val target = ref NONE
    val source = ref NONE
    val inputs = ref []
    val libraries = ref []
    val deps = ref []
    val libs = ref []
    val orders = ref []
    val loads = ref []
    val outputs = ref ([] : (string * string) list)
    val extra_outputs = ref []
    fun push r x = r := x :: !r
    val key_value = spec_key_value
    fun line text =
      case String.tokens (fn c => c = #" ") text of
          ["toolchain", git, rev, kernel] => toolchain := SOME (spec_toolchain text (git, rev, kernel))
        | ["target", t] => target := SOME t
        | ["source", package, path, sha256, size] =>
            source := SOME (package, {path = path, sha256 = sha256, size = size})
        | ["file", "input", path, sha256, size] => push inputs {path = path, sha256 = sha256, size = size}
        | ["file", "library", path, sha256, size] => push libraries {path = path, sha256 = sha256, size = size}
        | ["dep", "theory", t, stem, key] => push deps {target = t, stem = stem, key = key}
        | "lib" :: t :: stem :: suffix :: lib_loads =>
            push libs {target = t, stem = stem, suffix = suffix, loads = lib_loads}
        | ["order", t, tier, package, dir] => push orders (spec_load_order t (tier, package, dir))
        | ["load", "theory", name] => push loads (LoadTheory name)
        | ["load", "library", name] => push loads (LoadLibrary name)
        | ["load", "object", stem] => push loads (LoadObject stem)
        | ["output", "extra", decl] => push extra_outputs decl
        | ["output", role, path] => push outputs (role, path)
        | ["option", option] =>
            let val (key, value) = key_value ("option " ^ option)
            in
              if key = "option cached-proofs" then
                reject_spec "cached-proofs was removed; proofs must run through the kernel"
              else push values (key, value)
            end
        | [single] => push values (key_value single)
        | _ => reject_spec ("unknown spec line: " ^ text)
    val _ = List.app line (tl lines)
    fun value key =
      case List.find (fn (k, _) => k = key) (!values) of
          SOME (_, v) => v
        | NONE => reject_spec ("spec has no " ^ key)
    fun output role =
      case List.find (fn (r, _) => r = role) (!outputs) of
          SOME (_, path) => path
        | NONE => reject_spec ("spec has no output " ^ role)
    val (package, logical) =
      target_name (case !target of SOME t => t | NONE => reject_spec "spec has no target")
    val (source_package, source_file) =
      case !source of SOME s => s | NONE => reject_spec "spec has no source"
    val _ = if source_package = package then ()
            else reject_spec "the source's package is not the target's"
    val tactic_timeout =
      case parse_timeout_text (value "option tactic-timeout") of
          SOME timeout => timeout
        | NONE => reject_spec "malformed option tactic-timeout"
    (* A spec without the line, as default builds and older clients write,
       means the default heavy budget (heavy_budget). *)
    val heavy_tactic_timeout =
      case List.find (fn (k, _) => k = "option heavy-tactic-timeout") (!values) of
          NONE => NONE
        | SOME (_, v) =>
            (case parse_timeout_text v of
                 SOME timeout => SOME timeout
               | NONE => reject_spec "malformed option heavy-tactic-timeout")
  in
    {version = value "holbuild-version", runtime = value "holbuild-runtime",
     toolchain = (case !toolchain of SOME t => t | NONE => reject_spec "spec has no toolchain"),
     input_key = value "input-key", action_text_sha256 = value "action-text-sha256",
     deps_key = value "deps-key", package = package, logical = logical,
     source = source_file, inputs = rev (!inputs), libraries = rev (!libraries),
     deps = rev (!deps), libs = rev (!libs), orders = rev (!orders), loads = rev (!loads),
     outputs = {sig_path = output "sig", sml_path = output "sml", data_path = output "dat"},
     extra_outputs = rev (!extra_outputs),
     proof_steps = spec_bool "proof-steps" (value "option proof-steps"),
     tactic_timeout = tactic_timeout,
     heavy_tactic_timeout = heavy_tactic_timeout,
     new_ir = spec_bool "new-ir" (value "option new-ir"),
     theorem_checkpoints =
       (case List.find (fn (k, _) => k = "option theorem-checkpoints") (!values) of
            SOME (_, v) => spec_bool "theorem-checkpoints" v
          | NONE => true),
     checkpoint_target =
       (case List.find (fn (k, _) => k = "option checkpoint-target") (!values) of
            SOME (_, v) => spec_bool "checkpoint-target" v
          | NONE => false),
     skip_checkpoints =
       (case List.find (fn (k, _) => k = "option skip-checkpoints") (!values) of
            SOME (_, v) => spec_bool "skip-checkpoints" v
          | NONE => false),
     promote_preload =
       (case List.find (fn (k, _) => k = "option promote-preload") (!values) of
            SOME (_, v) => spec_bool "promote-preload" v
          | NONE => false),
     check_only =
       (case List.find (fn (k, _) => k = "option check-only") (!values) of
            SOME (_, v) => spec_bool "check-only" v
          | NONE => false),
     no_checkpoint_saves =
       (case List.find (fn (k, _) => k = "option no-checkpoint-saves") (!values) of
            SOME (_, v) => spec_bool "no-checkpoint-saves" v
          | NONE => false),
     checkpoint_seconds =
       (case List.find (fn (k, _) => k = "option checkpoint-seconds") (!values) of
            SOME (_, v) =>
              (case HolbuildTheoryCacheManifest.parse_nonnegative_finite_real_text v of
                   SOME seconds => seconds
                 | NONE => reject_spec ("malformed option checkpoint-seconds: " ^ v))
          | NONE => default_checkpoint_seconds),
     force =
       (case List.find (fn (k, _) => k = "option force") (!values) of
            SOME (_, v) => spec_bool "force" v
          | NONE => false),
     trace_steps =
       (case List.find (fn (k, _) => k = "option trace-steps") (!values) of
            SOME (_, v) => spec_bool "trace-steps" v
          | NONE => false),
     pipeline =
       (case List.find (fn (k, _) => k = "option pipeline") (!values) of
            SOME (_, v) => spec_bool "pipeline" v
          | NONE => false),
     tool_cache =
       (case List.find (fn (k, _) => k = "option tool-cache") (!values) of
            SOME (_, name) =>
              if plain_file_name name then SOME name
              else reject_spec ("malformed option tool-cache: " ^ HolbuildHash.quote name)
          | NONE => NONE),
     (* In the order the client gave them: values holds the lines reversed. *)
     scratch_inputs = rev (List.mapPartial (fn (k, v) => if k = "option scratch-input" then SOME v else NONE) (!values)),
     source_load_timing =
       (case List.find (fn (k, _) => k = "option source-load-timing") (!values) of
            SOME (_, v) => spec_bool "source-load-timing" v
          | NONE => false),
     install_dependencies_first =
       (case List.find (fn (k, _) => k = "option install-dependencies-first") (!values) of
            SOME (_, v) => spec_bool "install-dependencies-first" v
          | NONE => false),
     action_text = action_text}
  end

(* The values of TEXT's lines that start with PREFIX. *)
fun text_values text prefix =
  List.mapPartial
    (fn line => if String.isPrefix prefix line then SOME (String.extract(line, size prefix, NONE)) else NONE)
    (String.fields (fn c => c = #"\n") text)

fun action_text_values (spec : action_spec) prefix = text_values (#action_text spec) prefix

fun action_text_value spec key =
  case action_text_values spec (key ^ "=") of
      [value] => value
    | _ => reject_spec ("the action text has no single " ^ key ^ " line")

(* Step 1: the spec is for this holbuild, intact, and of an action a worker
   may run. *)
fun escapes path =
  Path.isAbsolute path orelse List.exists (fn c => c = "..") (String.fields (fn c => c = #"/") path)

fun sha256_text text =
  size text = 64 andalso CharVector.all (fn c => Char.isDigit c orelse (c >= #"a" andalso c <= #"f")) text

fun verify_action_spec (spec : action_spec) =
  let
    val text_hash = HolbuildToolchain.hash_text (#action_text spec)
    fun check ok msg = if ok then () else reject_spec msg
    (* The extra inputs are the files the action text names with their
       hashes: a manifest input by its path in the package, a script's by its
       path from the script's directory. *)
    val script_dir = Path.dir (#path (#source spec))
    fun named prefix base =
      map (fn value =>
             case rev (String.fields (fn c => c = #"@") value) of
                 hash :: (rel as _ :: _) =>
                   let val rel = String.concatWith "@" (rev rel)
                   in (normalize_path (if base = "" then rel else Path.concat(base, rel)), hash) end
               | _ => reject_spec ("malformed action text line " ^ prefix ^ value))
          (action_text_values spec prefix)
    val text_inputs = named "extra_dep=" "" @ named "source_extra_dep=" script_dir
    val spec_inputs = map (fn {path, sha256, ...} => (normalize_path path, sha256)) (#inputs spec)
    fun contains xs x = List.exists (fn y => y = x) xs
    fun same_files (xs, ys) = List.all (contains ys) xs andalso List.all (contains xs) ys
    (* A direct project dependency is a theory with this key or a library;
       a HOL dependency has no key. *)
    fun direct_dep_ok dep_line =
      case String.fields (fn c => c = #"@") dep_line of
          [target, key] =>
            (case List.find (fn {target = t, ...} => t = target) (#deps spec) of
                 SOME {key = spec_key, ...} => spec_key = key
               | NONE => List.exists (fn {target = t, ...} => t = target) (#libs spec))
        | _ => true
  in
    check (#version spec = HolbuildVersion.version)
      ("spec is for holbuild " ^ #version spec ^ ", this is " ^ HolbuildVersion.version);
    check (#runtime spec = runtime_identity ()) "spec is for different holbuild runtime sources";
    check (#kernel (#toolchain spec) = "stdknl") "spec is for a tracing kernel";
    check (not (#trace_steps spec) orelse #proof_steps spec) "trace-steps requires proof-steps";
    check (sha256_text (#deps_key spec)) "deps-key is not a SHA-256";
    check (List.all (sha256_text o #key) (#deps spec)) "a dependency's key is not a SHA-256";
    (* File hashes name blobs in the cache, so they must not be paths. *)
    check (List.all (sha256_text o #sha256) (#source spec :: #inputs spec @ #libraries spec))
      "a file's SHA-256 is malformed";
    check (List.all sha256_text (#scratch_inputs spec))
      "the scratch input's SHA-256 is malformed";
    check (text_hash = #input_key spec) "the action text does not hash to input-key";
    check (#action_text_sha256 spec = text_hash) "action-text-sha256 does not match the action text";
    check (action_text_value spec "package" = #package spec) "the action text names another package";
    check (action_text_value spec "logical" = #logical spec) "the action text names another theory";
    check (action_text_value spec "source" = #path (#source spec)) "the action text names another source";
    check (action_text_value spec "source-sha256" = #sha256 (#source spec))
      "the source's SHA-256 does not match the action text";
    check (action_text_value spec "cache" = "true") "the action sets cache = false";
    check (action_text_value spec "always_reexecute" = "false") "the action sets always_reexecute";
    check (List.all direct_dep_ok (action_text_values spec "dep="))
      "a dependency's key does not match the action text";
    check (same_files (text_inputs, spec_inputs)) "the extra inputs do not match the action text";
    check (same_files (action_text_values spec "source_extra_output=", #extra_outputs spec))
      "the extra outputs do not match the action text";
    check (List.all (fn {suffix, ...} => suffix = ".ui" orelse suffix = ".uo") (#libs spec))
      "a library manifest is neither .ui nor .uo";
    List.app (fn path => check (not (escapes path)) ("path " ^ path ^ " leaves the action root"))
      (#package spec :: #logical spec :: map (#1 o target_name o #target) (#deps spec) @
       map (#1 o target_name o #target) (#libs spec) @
       #path (#source spec) :: #extra_outputs spec @ map #path (#inputs spec @ #libraries spec) @
       map #stem (#deps spec) @ map #stem (#libs spec) @
       List.filter (CharVector.exists (fn c => c = #"/")) (List.concat (map #loads (#libs spec))) @
       [#sig_path (#outputs spec), #sml_path (#outputs spec), #data_path (#outputs spec)]);
    (* The worker keeps what a spec writes between actions, by path: each
       lies where clients put it, under one spelling, outside the rest of
       .holbuild, which is the worker's. *)
    let
      fun under dirs path =
        path = normalize_path path andalso List.exists (fn dir => String.isPrefix (".holbuild/" ^ dir ^ "/") path) dirs
      val {sig_path, sml_path, data_path} = #outputs spec
      val stem = drop_suffix ".dat" data_path
    in
      check (List.all (under ["action-src"] o #path) (#libraries spec))
        "a library file is not a canonical action-src path";
      check (List.all (under ["obj", "packages"]) (data_path :: map #stem (#deps spec) @ map #stem (#libs spec)))
        "an object is not a canonical path under .holbuild/obj or .holbuild/packages";
      check (String.isSuffix ".dat" data_path andalso sig_path = stem ^ ".sig" andalso sml_path = stem ^ ".sml")
        "the outputs are not one theory's"
    end
  end

(* The extra-inputs key the build plan records for checkpoint keys, from the
   extra-input lines of the action text, which name the same bytes. *)
fun spec_inputs_key (spec : action_spec) =
  let
    val lines =
      List.filter
        (fn line => List.exists (fn prefix => String.isPrefix prefix line)
                      ["extra_dep_decl=", "extra_dep=", "source_extra_dep_decl=", "source_extra_dep="])
        (String.fields (fn c => c = #"\n") (#action_text spec))
  in
    case lines of
        [] => NONE
      | _ => SOME (HolbuildToolchain.hash_text
                     (String.concatWith "\n" ("holbuild-extra-inputs-v1" :: lines) ^ "\n"))
  end

fun action_source_path package path =
  normalize_path (String.concatWith "/" [".holbuild/action-src", package, path])

(* What a worker restores for a spec: library sources and load manifests,
   and the theories it needs from the cache. *)
type spec_deps =
  {libraries : spec_file list,
   deps : {target : string, stem : string, key : string} list,
   libs : {target : string, stem : string, suffix : string, loads : string list} list,
   orders : {target : string, order : HolbuildBuildPlan.load_order} list}

fun theory_spec_deps (spec : action_spec) : spec_deps =
  {libraries = #libraries spec, deps = #deps spec, libs = #libs spec, orders = #orders spec}

(* The stem and load order of a theory or library the spec names, the first
   stem given for a name winning.  Built once per spec: a hydrate resolves
   every dependency's parents in it. *)
fun spec_resolver (spec : spec_deps) =
  let
    fun lookup pairs =
      List.foldl (fn ((name, value), dict) => insert_first_string_dict (dict, name, value))
        (Binarymap.mkDict String.compare) pairs
    val stems =
      lookup (map (fn {target, stem, ...} => (#2 (target_name target), stem)) (#deps spec) @
              map (fn {target, stem, ...} => (#2 (target_name target), stem)) (#libs spec))
    val orders = lookup (map (fn {target, order} => (#2 (target_name target), order)) (#orders spec))
    fun order name =
      case Binarymap.peek (orders, name) of
          SOME order => order
        | NONE => reject_spec ("spec has no load order for " ^ name)
  in
    fn name => Option.map (fn stem => (stem, order name)) (Binarymap.peek (stems, name))
  end

(* The spec's theory action, its checkpoints keyed on DEPS_KEY, preloading
   LOADS. *)
fun spec_theory_action root (spec : action_spec) {deps_key, loads} : theory_action =
  let
    val package = #package spec
    val path = #path (#source spec)
    val script_dir = case Path.dir path of "" => "" | dir => normalize_path dir
  in
    {input_key = #input_key spec,
     deps_key = deps_key,
     inputs_key = spec_inputs_key spec,
     package = package,
     logical = #logical spec,
     relative_path = path,
     source_file = in_root root (action_source_path package path),
     source_name =
       (case action_text_values spec "source-name=" of
            [] => HolbuildBuildPlan.default_source_name package path
          | [name] => name
          | _ => reject_spec "the action text has more than one source-name line"),
     script_dir = script_dir,
     inputs = map (fn {path, ...} => {path = path, from = in_root root (action_source_path package path)}) (#inputs spec),
     loads = loads,
     outputs = #outputs spec,
     extra_outputs = #extra_outputs spec}
  end

fun spec_policy (spec : action_spec) =
  let val timeout = effective_tactic_timeout (#proof_steps spec) (#tactic_timeout spec)
  in
  CheckpointPolicy {checkpoint = not (#skip_checkpoints spec),
                    theorem_checkpoints = not (#skip_checkpoints spec) andalso #theorem_checkpoints spec,
                    checkpoint_saves = not (#no_checkpoint_saves spec),
                    checkpoint_target = #checkpoint_target spec andalso not (#check_only spec),
                    checkpoint_seconds = #checkpoint_seconds spec,
                    proof_steps = #proof_steps spec,
                    new_ir = #new_ir spec,
                    tactic_timeout = timeout,
                    heavy_tactic_timeout = heavy_budget (#heavy_tactic_timeout spec) timeout,
                    trace_steps = #trace_steps spec,
                    repl_on_failure = false,
                    trknl = false,
                    promote_preload = #promote_preload spec,
                    check_only = #check_only spec}
  end

(* SPEC's theory action, with its script at SOURCE_FILE here. *)
fun spec_action_here (spec : action_spec) source_file : theory_action =
  let
    val {input_key, deps_key, inputs_key, package, logical, relative_path, source_name, script_dir, inputs,
         loads, outputs, extra_outputs, ...} = spec_theory_action "" spec {deps_key = "", loads = []}
  in
    {input_key = input_key, deps_key = deps_key, inputs_key = inputs_key, package = package, logical = logical,
     relative_path = relative_path, source_file = source_file, source_name = source_name, script_dir = script_dir,
     inputs = inputs, loads = loads, outputs = outputs, extra_outputs = extra_outputs}
  end

(* The failure_spans of the theory of SPEC, whose script is SOURCE_FILE here. *)
fun spec_failure_spans spec source_file = action_failure_spans (spec_policy spec) (spec_action_here spec source_file)

(* As remote_proof_failure, from the theory's action SPEC alone, with no
   plan, for its script at SOURCE_FILE here and its SPANS. *)
fun spec_proof_failure project (spec : action_spec) source_file spans {kind, log_sha256} =
  let
    val log = current_build_log (current_log_dir (project_artifact_root project) (#package spec) (#logical spec))
    fun diagnose () =
      case detail_time_phase "build.remote_failure.log" (fn () => fetch_remote_log log log_sha256) of
          NONE => NONE
        | SOME log => SOME (remote_proof_error (spec_policy spec) (spec_action_here spec source_file) log (spans ()) kind)
  in
    detail_time_phase "build.remote_failure.report" (fn () => diagnose () handle Error _ => NONE)
  end

val no_space = HolbuildCacheTransfer.no_space
(* A failed child's log is no evidence of a full disk either way: it is on
   that filesystem, and a handled checkpoint write failure warns into it. *)
val out_of_space = HolbuildCacheTransfer.out_of_space

(* Whether a worker's disk counts as full: below the floor, or unable to
   take a small write.  The write alone can miss a full disk that another
   process has just freed a little of. *)
fun disk_full dir = HolbuildCacheTransfer.below_disk_floor dir orelse out_of_space dir

(* A full disk is a disk failure, whichever step hit it.  A failed download
   need not say so (curl reports only a failed write, or leaves a short
   file), so the cache root is probed too. *)
fun classify_failure failure msg =
  (if String.isSubstring no_space msg orelse disk_full (cache_root ()) then DiskFailure
   else failure, msg)

fun action_failed failure msg = ActionFailed (classify_failure failure msg)

(* A worker keeps the spec's sources and libraries in its local blob store,
   so it fetches each once rather than once per action.  One no cache entry
   names is evicted on its own when least recently used
   (local_cache_families).  The spec names each blob, so its read is
   required (HolbuildRemoteCache.required). *)
fun fetch_spec_blob remote {hash, dst} =
  let
    val cache = cache_root ()
    fun fetch_remote () =
      case HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.fetch_unlisted_blob remote {hash = hash, dst = dst}) of
          HolbuildCacheBackend.Hit =>
            (case HolbuildCache.publish_blob cache {hash = hash, src = dst} of
                 HolbuildCacheBackend.Conflict msg => warn ("could not keep blob " ^ hash ^ ": " ^ msg)
               | HolbuildCacheBackend.AlreadyPresent => HolbuildCache.touch (HolbuildCache.blob_path cache hash)
               | _ => ())
        | HolbuildCacheBackend.Miss => raise ActionFailed (InputMissing ["blob " ^ hash], "blob " ^ hash ^ " is not in the cache")
        | HolbuildCacheBackend.Corrupt msg => raise action_failed InternalFailure ("cannot fetch blob " ^ hash ^ ": " ^ msg)
  in
    ensure_parent dst;
    case HolbuildCache.fetch_blob cache {hash = hash, dst = dst} of
        HolbuildCacheBackend.Hit => HolbuildCache.touch (HolbuildCache.blob_path cache hash)
      | _ => fetch_remote ()
  end

(* The text of blob HASH, as fetch_spec_blob would leave it at DST: read
   once from the local cache when it holds it intact, without writing DST. *)
fun fetch_spec_text remote {hash, dst} =
  let
    val blob = HolbuildCache.blob_path (cache_root ()) hash
    fun fetched () = (fetch_spec_blob remote {hash = hash, dst = dst}; read_text dst)
  in
    case SOME (read_text blob) handle IO.Io _ => NONE of
        SOME text =>
          if HolbuildHash.string_sha256 text = hash then (HolbuildCache.touch blob; text)
          else fetched ()
      | NONE => fetched ()
  end

(* Restores a theory the action depends on, or the action's own entry, into
   the directory FILES, writing its load manifests with the spec's stems in
   the action root NAMED, where its files are loaded from.  Returns the
   local cache manifest it restored, what its .uo was generated from, its
   .sig blob's hash and the .sml text written. *)
fun restore_spec_theory_in remote {files, named} resolver {key, subject, stem, extra_outputs, requested_timeout} =
  let
    val cache = cache_root ()
    val entry =
      checked_cache_entry false
        {root = cache, input_key = key, subject = subject,
         expected_extra_outputs = extra_outputs,
         requested_timeout = requested_timeout, require_trace = false}
    val manifest_text = #manifest_text entry
    fun resolve name = Option.map (fn (s, order) => (in_root named s, order)) (resolver name)
    val stem_path = in_root files stem
    val written = ref {parents = [] : string list, mldeps = [] : string list}
    fun write_manifests metadata =
      (written := metadata;
       write_root_object_manifest (stem_path ^ ".ui") [in_root named stem ^ ".sig"];
       write_root_object_manifest (stem_path ^ ".uo")
         (generated_theory_loads resolve metadata @ [in_root named stem ^ ".sml"]))
    val {sml_text, ...} =
      install_cache_entry
        {copy = fn hash => fn dst => fetch_spec_blob remote {hash = hash, dst = dst},
         sml_text = fn hash => fn dst => fetch_spec_text remote {hash = hash, dst = dst},
         object = place_root_object,
         (* The fetches refreshed every blob the entry names. *)
         refresh = fn () => HolbuildCache.touch (HolbuildCache.action_manifest cache key)}
        key subject entry
        {outputs = {sig_path = stem_path ^ ".sig", sml_path = stem_path ^ ".sml", data_path = stem_path ^ ".dat"},
         (* Apart from the sources, so a restored output never replaces an
            input the action fetched by its hash; the build reads none. *)
         extra_destination = fn decl =>
           if escapes decl then raise Error ("cache entry " ^ key ^ " has an extra output outside the action root: " ^ decl)
           else in_root files (normalize_path (String.concatWith "/" [".holbuild/action-extra", key, decl])),
         write_manifests = write_manifests}
      handle e as ActionFailed (InputMissing _, _) =>
        (ignore (drop_cache_manifest_if_unchanged cache key manifest_text);
         raise e)
  in
    {manifest_text = manifest_text, metadata = !written,
     sig_hash = #sig_hash (#blobs entry), sml_text = sml_text}
  end

fun restore_spec_theory remote root = restore_spec_theory_in remote {files = root, named = root}

(* Whether a theory's .dat, given by the parent hashes it records, records
   the dependency as a parent. *)
fun records_parent recorded ({target, ...} : {target : string, stem : string, key : string}) =
  Option.isSome (Binarymap.peek (recorded, theory_name_from_logical (#2 (target_name target))))

(* A worker's local copy of an entry goes out of date when the remote's entry
   for its key changes.  This drops the local copies of the spec's
   dependencies selected by wanted whose outputs differ from the remote's,
   so that the next restore takes the remote's; true when it dropped one.
   With revalidate, the remote cache checks each entry with its origin
   first (HolbuildRemoteCache.revalidating). *)
fun drop_stale_dep_copies revalidate remote (spec : spec_deps) wanted =
  let
    val checks = map (fn dep => (dep, ref false)) (List.filter wanted (#deps spec))
    fun read f = if revalidate then HolbuildRemoteCache.revalidating f else f ()
  in
    parallel_all remote_probe_width
      (fn (dep, dropped) =>
          dropped := HolbuildRemoteCache.required (fn () => read (fn () => drop_local_copy_if_stale remote (#key dep))))
      checks;
    List.exists (fn (_, dropped) => !dropped) checks
  end

(* The dependencies a restored or built .dat records as parents. *)
fun dat_records_parent path = records_parent (parse_dat_parent_hashes (read_dat_header path))

(* The spec's dependencies by the name a .dat records its parents under. *)
fun deps_by_parent_name (spec : spec_deps) =
  List.foldl
    (fn (dep as {target, ...}, dict) =>
        let val name = theory_name_from_logical (#2 (target_name target))
        in Binarymap.insert (dict, name, dep :: getOpt (Binarymap.peek (dict, name), [])) end)
    (Binarymap.mkDict String.compare) (#deps spec)

(* Each restored theory's .dat records the hashes of its parents' .dat
   files, RECORDED; every parent the spec places must match, as DAT_HASH
   gives a stem's .dat hash. *)
fun parent_hashes_match by_name dat_hash recorded =
  List.all (fn (name, hash) =>
               List.all (fn {stem, ...} => dat_hash stem = SOME hash) (getOpt (Binarymap.peek (by_name, name), [])))
           recorded

(* KNOWN gives the hash of a .dat the root lacks, by its path. *)
fun spec_parent_hashes_match known root (spec : spec_deps) data_path =
  let val dat_hashes = new_file_hash_cache ()
  in
    parent_hashes_match (deps_by_parent_name spec)
      (fn stem =>
          let val path = in_root root (stem ^ ".dat")
          in case known path of SOME hash => SOME hash | NONE => cached_file_hash dat_hashes path end)
      (Binarymap.listItems (parse_dat_parent_hashes (read_dat_header data_path)))
  end

(* The time each step of a hydrate took, summed over repeats; exec-action
   reports them beside its hydrate phase. *)
val hydrate_steps = ref ([] : (string * LargeInt.int) list)

fun hydrate_step name f =
  let
    val t0 = Time.now ()
    fun record () =
      let
        val ms = Time.toMilliseconds (Time.-(Time.now (), t0))
        val earlier = case List.find (fn (n, _) => n = name) (!hydrate_steps) of SOME (_, e) => e | NONE => 0
      in
        hydrate_steps := (name, earlier + ms) :: List.filter (fn (n, _) => n <> name) (!hydrate_steps)
      end
  in
    (f () before record ()) handle e => (record (); raise e)
  end

(* Adds N to the count NAME among the hydrate's steps. *)
fun hydrate_count name n =
  let val earlier = case List.find (fn (m, _) => m = name) (!hydrate_steps) of SOME (_, e) => e | NONE => 0
  in hydrate_steps := (name, earlier + LargeInt.fromInt n) :: List.filter (fn (m, _) => m <> name) (!hydrate_steps) end

structure Resident = HolbuildActionResident

val theory_suffixes = [".sig", ".sml", ".dat", ".tr.gz", ".ui", ".uo"]

(* Removes what an entry of the action root's records stands for, and the
   directories that leaves empty, which a cold root wouldn't have. *)
(* The files an entry of the action root's records stands for, its extra
   outputs aside. *)
fun resident_files (path, entry) =
  let
    fun objects path = [path, hfs_remapped_path path]
  in
    case entry of
        Resident.File _ => [path]
      | Resident.Manifest _ => objects path
      | _ => List.concat (map (fn suffix => objects (path ^ suffix)) theory_suffixes)
  end

fun remove_resident root (entry as (_, kind)) =
  let
    fun remove_empty dir =
      if dir = root orelse not (String.isPrefix (root ^ "/") dir) then ()
      else (FS.rmDir dir; remove_empty (Path.dir dir)) handle OS.SysErr _ => ()
    fun remove path = (remove_file path; remove_empty (Path.dir path))
    fun remove_extra key = remove_tree (in_root root (Path.concat (".holbuild/action-extra", key)))
  in
    List.app remove (resident_files entry);
    case kind of
        Resident.Theory {key, ...} => remove_extra key
      | Resident.Scratch key => remove_extra key
      | _ => ()
  end

(* Step 3: the caller's files, given as {hash, dst}, the spec's libraries
   and library manifests from the spec, dependency theories from the cache;
   the transfers run in parallel.  A worker's local copy of an entry goes
   out of date when the remote's entry for its key changes; the remote's
   replaces it for the dependencies selected by direct, which a build
   records as parents even when their copies fit the rest, and for all of
   them when one doesn't fit the others.

   RESIDENT records what ROOT holds already (DESIGN.md, "Persistent action
   root on workers"): an item installed from what the spec names is kept,
   and an item the spec doesn't name is removed, so the root ends as an
   empty one would; with LIGHT, that waits for the full install, but for
   what stands in the way of a path the spec writes.  SCRATCH names the
   stems, with their keys, the action writes besides its dependencies; they
   are emptied for it.

   With LIGHT, for an action that reads no dependency file when it resumes
   from a heap that loaded them: the dependencies not kept are removed and
   not installed, kept ones are not checked against the remote, and their
   records, as an install would write
   them, are returned with their load manifests' lines, for the early
   cutoff and the parent checks; or, when one's .dat hash isn't known
   without its .dat, all are installed and NONE returned, as it is without
   LIGHT. *)
fun hydrate_spec_deps remote root resident scratch files (spec : spec_deps) direct light =
  let
    val cache = cache_root ()
    fun library {path, sha256, ...} = {hash = sha256, dst = in_root root path}
    (* A path listed twice gets its last hash, as fetching in order would
       leave it; fetch_unlisted_blob writes dst in place. *)
    fun last_per_dst items =
      #2 (List.foldr (fn (item as {dst, ...} : {hash : string, dst : string}, (seen, kept)) =>
                         if Binaryset.member (seen, dst) then (seen, kept)
                         else (Binaryset.add (seen, dst), item :: kept))
                     (Binaryset.empty String.compare, []) items)
    val files = last_per_dst (files @ map library (#libraries spec))
    (* Whether the files an entry stands for are all there.  The records
       alone can't tell: a file they keep may have gone since. *)
    fun present paths =
      case List.find (not o path_exists) paths of
          NONE => true
        | SOME path => (warn ("the action root lost " ^ path ^ ", which its records keep; restoring it"); false)
    fun objects path = [path, hfs_remapped_path path]
    fun fetch_file (file as {hash, dst}) =
      if Resident.find resident dst = SOME (Resident.File hash) andalso present [dst] then Resident.want resident dst
      else (fetch_spec_blob remote file; Resident.put resident dst (Resident.File hash))
    fun lib_load load = if CharVector.exists (fn c => c = #"/") load then in_root root load else load
    fun write_lib {stem, suffix, loads, ...} =
      let
        val path = in_root root (stem ^ suffix)
        val lines = map lib_load loads
        val sha = HolbuildHash.string_sha256 (manifest_text lines)
      in
        if Resident.find resident path = SOME (Resident.Manifest sha) andalso present (objects path)
        then Resident.want resident path
        else (ensure_parent path; write_root_object_manifest path lines; Resident.put resident path (Resident.Manifest sha))
      end
    val resolver = spec_resolver spec
    fun resolve name = Option.map (fn (s, order) => (in_root root s, order)) (resolver name)
    fun uo_lines stem metadata = generated_theory_loads resolve metadata @ [in_root root stem ^ ".sml"]
    (* The hashes of the cache manifests the kept dependencies came from, by
       the manifests' stat: holbuild's stat cache never returns a source's
       hash from its stat, as a same-size write in one timestamp tick can
       keep it; git's index scheme makes it safe for these files, which only
       exec-action writes in its own cache: a stat is kept only when taken
       before the read, equal after it, and older than the scan by more than
       a second, so any later replacement shows in the stat. *)
    val manifest_stats_file = Path.concat (cache, "action-manifest-stats")
    val scan_ns = Time.toNanoseconds (Time.now ())
    val known = ref NONE
    (* Read when the first check starts; a damaged record only means the
       manifests are hashed again. *)
    fun load_known () =
      if Option.isSome (!known) then ()
      else known := SOME (!(#entries (HolbuildStatCache.load {path = manifest_stats_file}))
                          handle _ => HolbuildStatCache.empty_entries ())
    val seen = HolbuildStatCache.new_instance true (SOME manifest_stats_file) (HolbuildStatCache.empty_entries ())
    fun see path entry =
      HolbuildStatCache.with_lock seen (fn () => #entries seen := Binarymap.insert (!(#entries seen), path, entry))
    fun trusted path entry =
      HolbuildStatCache.with_lock seen (fn () =>
        (#entries seen := Binarymap.insert (!(#entries seen), path, entry);
         #hits seen := !(#hits seen) + 1))
    fun source_sha key =
      let val path = HolbuildCache.action_manifest cache key
      in
        case HolbuildStatCache.stat_ident path of
            NONE => NONE
          | SOME ident =>
              case Option.mapPartial (fn entries => Binarymap.peek (entries, path)) (!known) of
                  SOME (entry as (recorded, hash)) =>
                    if HolbuildStatCache.same_ident (recorded, ident) then (trusted path entry; SOME hash)
                    else hash_manifest key path ident
                | NONE => hash_manifest key path ident
      end
    and hash_manifest key path ident =
      Option.map
        (fn text =>
            let val hash = HolbuildHash.string_sha256 text
            in
              case HolbuildStatCache.stat_ident path of
                  SOME after =>
                    if HolbuildStatCache.same_ident (ident, after) andalso not (HolbuildPlanRecord.racy_at scan_ns ident)
                    then see path (ident, hash)
                    else ()
                | NONE => ();
              hash
            end)
        (HolbuildCache.get_action cache key)
    (* A dependency installed from the local cache's current entry for its
       key, with the .uo this spec would write, stays. *)
    fun kept {target, stem, key} =
      let val path = in_root root stem
      in
        case Resident.theory resident path of
            SOME {target = t, key = k, source, parents, mldeps, ...} =>
              t = target andalso k = key andalso source_sha key = SOME source andalso
              Resident.file_hash resident (path ^ ".uo") =
                SOME (HolbuildHash.string_sha256 (manifest_text (uo_lines stem {parents = parents, mldeps = mldeps}))) andalso
              present (List.concat (map (fn suffix => objects (path ^ suffix)) [".sig", ".sml", ".dat", ".ui", ".uo"])) andalso
              (Resident.want resident path; true)
          | NONE => false
      end
    fun remove_old {stem, ...} =
      let val path = in_root root stem
      in Option.app (fn entry => remove_resident root (path, entry)) (Resident.find resident path) end
    fun install {target, stem, key} =
      let
        val path = in_root root stem
        val _ = ensure_parent path
        val {manifest_text = source_text, metadata = metadata as {parents, mldeps}, sig_hash, sml_text} =
          restore_spec_theory remote root resolver
            {key = key, subject = target, stem = stem, extra_outputs = NONE, requested_timeout = NONE}
        (* Those of Resident.hashed_suffixes: the .sml has its .dat path
           written in, and the .ui and .uo are the manifests just written. *)
        val hashes =
          [sig_hash, HolbuildHash.string_sha256 sml_text,
           HolbuildHash.string_sha256 (manifest_text [path ^ ".sig"]),
           HolbuildHash.string_sha256 (manifest_text (uo_lines stem metadata))]
      in
        Resident.put resident path
          (Resident.Theory {target = target, key = key, source = HolbuildHash.string_sha256 source_text,
                            parents = parents, mldeps = mldeps, dat_hash = written_dat_hash (path ^ ".dat") sml_text,
                            dat_parents = Binarymap.listItems (parse_dat_parent_hashes (read_dat_header (path ^ ".dat"))),
                            hashes = hashes})
      end
    fun restorable f (dep as {target, key, ...}) =
      HolbuildRemoteCache.required (fn () => f dep)
      handle e as HolbuildRemoteCache.Unavailable _ => raise e
           | e as ActionFailed (DiskFailure, _) => raise e
           | e as ActionFailed (InternalFailure, _) => raise e
           | e => raise action_failed (InputMissing ["theory " ^ key])
                          ("dependency " ^ target ^ " (" ^ key ^ ") is not restorable from the cache: " ^
                           General.exnMessage e)
    (* Every dependency is tried, so a failure names each one missing, not
       just the first: the batch is then resubmitted once for all of them. *)
    fun restorable_all f deps =
      let
        val missing = Array.array (length deps, NONE)
        fun restore (i, dep) =
          restorable f dep handle ActionFailed (InputMissing items, msg) => Array.update (missing, i, SOME (items, msg))
      in
        transfer_all restore (ListPair.zip (List.tabulate (length deps, fn i => i), deps));
        case List.mapPartial (fn x => x) (Array.foldr op:: [] missing) of
            [] => ()
          | found as (_, msg) :: rest =>
              raise ActionFailed (InputMissing (List.concat (map #1 found)),
                                  if null rest then msg else msg ^ " (and " ^ Int.toString (length rest) ^ " more)")
      end
    (* Removing a dependency's old copy removes the directories it leaves
       empty, which may be the directory another install has just made; so
       the old copies all go before the installs run in parallel. *)
    fun restore_deps_now () =
      let
        val checks = map (fn dep => (dep, ref false)) (#deps spec)
        val _ = hydrate_step "hydcheck" (fn () =>
                  (load_known ();
                   transfer_all (fn (dep, stale) => stale := not (restorable kept dep)) checks))
        val stale = map #1 (List.filter (! o #2) checks)
      in
        hydrate_count "hydstatn" (HolbuildStatCache.with_lock seen (fn () => !(#hits seen) before #hits seen := 0));
        hydrate_count "hydinstn" (length stale);
        hydrate_step "hydinst" (fn () =>
          (List.app (restorable remove_old) stale;
           restorable_all install stale))
      end
    (* The dependencies whose .dat doesn't fit their parents', from the records. *)
    fun misfits () =
      hydrate_step "hydmisfit" (fn () =>
        let
          val by_name = deps_by_parent_name spec
          fun dat_hash stem = Option.map #dat_hash (Resident.theory resident (in_root root stem))
        in
          List.filter
            (fn {stem, ...} =>
                not (parent_hashes_match by_name dat_hash
                       (case Resident.theory resident (in_root root stem) of
                            SOME {dat_parents, ...} => dat_parents
                          | NONE => raise Error ("no record of dependency " ^ stem))))
            (#deps spec)
        end)
    fun restore_deps () = hydrate_step "hyddeps" restore_deps_now
    (* Kept local copies are trusted by their records here: the install
       (install_light) checks them against the remote's entries, and its
       records against these. *)
    fun light_deps_now () =
      let
        val checks = map (fn dep => (dep, ref false)) (#deps spec)
        val _ = hydrate_step "hydcheck" (fn () =>
                  (load_known ();
                   transfer_all (fn (dep, stale) => stale := not (restorable kept dep)) checks))
        val stale = map #1 (List.filter (! o #2) checks)
        val records = Resident.empty ()
        val unknown = ref false
        val manifests = ref (Binarymap.mkDict String.compare)
        val manifests_lock = Mutex.mutex ()
        fun add_manifest (file, lines) =
          (Mutex.lock manifests_lock;
           manifests := Binarymap.insert (!manifests, file, lines);
           Mutex.unlock manifests_lock)
        fun record {target, stem, key} =
          let
            val path = in_root root stem
            (* The remote's manifest is read, not copied with its blobs, as
               checked_cache_entry would copy them. *)
            val source_text =
              case HolbuildCache.get_action cache key of
                  SOME text => text
                | NONE =>
                    case HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.get_action remote key) of
                        SOME text => text
                      | NONE => raise Error ("cache entry " ^ key ^ " not found")
            (* As checked_cache_entry does, a manifest with a transient stage
               mldep is dropped, so a retry finds the remote's entry. *)
            val _ =
              case transient_stage_mldep_in_manifest source_text of
                  SOME dep => transient_cache_manifest_error cache key (HolbuildCache.action_manifest cache key)
                                source_text dep
                | NONE => ()
            val {sig_hash, sml_hash, parents, mldeps, ...} =
              cache_manifest_blobs_from_lines key (cache_manifest_lines source_text)
            val fetched = in_root root (".holbuild/light-" ^ sml_hash)
            (* A local manifest whose blob is gone is dropped, as the full
               restore drops it, so a retry finds the remote's entry. *)
            val sml_text =
              replace_all cache_sml_token (path ^ ".dat")
                (fetch_spec_text remote {hash = sml_hash, dst = fetched} before remove_file fetched)
              handle e as ActionFailed (InputMissing _, _) =>
                (ignore (drop_cache_manifest_if_unchanged cache key source_text); raise e)
            val ui = [path ^ ".sig"]
            val uo = uo_lines stem {parents = parents, mldeps = mldeps}
          in
            case theory_sml_hash_literal sml_text of
                NONE => unknown := true
              | SOME dat_hash =>
                  (Resident.put records path
                     (Resident.Theory {target = target, key = key, source = HolbuildHash.string_sha256 source_text,
                                       parents = parents, mldeps = mldeps, dat_hash = dat_hash, dat_parents = [],
                                       hashes = [sig_hash, HolbuildHash.string_sha256 sml_text,
                                                 HolbuildHash.string_sha256 (manifest_text ui),
                                                 HolbuildHash.string_sha256 (manifest_text uo)]});
                   add_manifest (path ^ ".ui", ui);
                   add_manifest (path ^ ".uo", uo))
          end
        fun manifest file = Binarymap.peek (!manifests, file)
      in
        hydrate_count "hydlightn" (length stale);
        List.app (fn dep as {stem, ...} =>
                    (restorable remove_old dep; Resident.forget resident (in_root root stem)))
                 stale;
        hydrate_step "hydlight" (fn () => restorable_all record stale);
        if !unknown then NONE else SOME {records = records, manifest = manifest}
      end
    fun refresh revalidate wanted =
      hydrate_step "hydstale" (fn () => drop_stale_dep_copies revalidate remote spec wanted) andalso (restore_deps (); true)
    (* A light hydrate leaves what earlier actions installed in place: the
       resumed HOL reads none of it, and install_light prunes. *)
    fun prune () =
      let
        val pruned = ref 0
      in
        hydrate_step "hydprune" (fn () =>
          (Resident.prune resident (fn entry => (pruned := !pruned + 1; remove_resident root entry));
           (* Extra outputs lie under their theory's key, so a directory there
              for no recorded key (an early cutoff restores the action's own
              under its earlier key) is nobody's. *)
           let
             val extras = in_root root ".holbuild/action-extra"
             val keys = Resident.keys resident
           in
             List.app (fn key => if List.exists (fn k => k = key) keys then () else remove_tree (Path.concat (extras, key)))
                      (HolbuildBuildPlan.list_dir extras handle HolbuildBuildPlan.Error _ => [])
           end));
        hydrate_count "hydprunen" (!pruned)
      end
    fun write_files () =
      hydrate_step "hydfiles" (fn () =>
        (transfer_all fetch_file files;
         List.app write_lib (#libs spec)))
    (* Every path an item writes: two items sharing one would let a kept
       item stand for files another replaced or removed. *)
    fun theory_files stem = List.concat (map (fn suffix => objects (in_root root stem ^ suffix)) theory_suffixes)
    val claims =
      map #dst files @
      List.concat (map (fn {stem, suffix, ...} => objects (in_root root (stem ^ suffix))) (#libs spec)) @
      List.concat (map (theory_files o #stem) (#deps spec) @ map (theory_files o #1) scratch)
    val _ =
      List.foldl (fn (path, seen) =>
                    if Binaryset.member (seen, path) then reject_spec ("two items of the spec write " ^ path)
                    else Binaryset.add (seen, path))
                 (Binaryset.empty String.compare) claims
    (* A light hydrate keeps what it doesn't want, but not where it would
       stand in the way of a file it writes before HOL: at it, at a
       directory above it, or under it.  Dependencies are written only by
       the full install, which prunes first. *)
    fun clear_conflicts () =
      let
        fun dirs path =
          let val dir = Path.dir path
          in if dir = root orelse not (String.isPrefix (root ^ "/") dir) then [] else dir :: dirs dir end
        val written =
          map #dst files @ List.concat (map (fn {stem, suffix, ...} => objects (in_root root (stem ^ suffix))) (#libs spec))
        val claimed = Binaryset.addList (Binaryset.empty String.compare, written)
        val above = Binaryset.addList (Binaryset.empty String.compare, List.concat (map dirs written))
        fun conflicts path =
          Binaryset.member (claimed, path) orelse Binaryset.member (above, path) orelse
          List.exists (fn dir => Binaryset.member (claimed, dir)) (dirs path)
      in
        Resident.prune_where resident (List.exists conflicts o resident_files) (remove_resident root)
      end
  in
    Resident.discard resident;
    Resident.start resident;
    List.app (fn {dst, ...} => Resident.want resident dst) files;
    List.app (fn {stem, suffix, ...} => Resident.want resident (in_root root (stem ^ suffix))) (#libs spec);
    List.app (fn {stem, ...} => Resident.want resident (in_root root stem)) (#deps spec);
    List.app (fn (stem, key) =>
                let val path = in_root root stem
                in remove_resident root (path, getOpt (Resident.find resident path, Resident.Scratch key));
                   Resident.put resident path (Resident.Scratch key)
                end)
             scratch;
    if light then clear_conflicts () else prune ();
    write_files ();
    let
      val light_records = if light then hydrate_step "hyddeps" light_deps_now else NONE
    in
    if Option.isSome light_records then () else
    (* The prune may remove an earlier entry that shared a path the files
       were just written to. *)
    ((if light then (prune (); write_files ()) else ());
    restore_deps ();
    ignore (refresh false direct);
    case misfits () of
        [] => ()
      | first =>
          (* The files change only if the refresh drops a copy.  The remote
             cache may hold a copy its origin has since replaced, which the
             local one matches: ask it to check. *)
          case (if refresh true (fn _ => true) then misfits () else first) of
              [] => ()
            | found as {target, ...} :: rest =>
                raise ActionFailed (InputMissing (map (fn {key, ...} => "theory " ^ key) found),
                                    "dependency " ^ target ^ " does not match its parents in the cache" ^
                                    (if null rest then "" else " (and " ^ Int.toString (length rest) ^ " more)")));
    Resident.save resident;
    (* A stale or missing record only means a manifest is hashed again. *)
    hydrate_step "hydcheck" (fn () => HolbuildStatCache.flush seen handle _ => ());
    light_records
    end
  end

(* The stems of the project objects the build loads: the ones its preload
   names and, through the libraries among them (a library with a signature
   has a manifest for each), the ones those load. *)
fun spec_loaded_stems (spec : action_spec) =
  let
    fun visit (stem, seen) =
      if List.exists (fn s => s = stem) seen then seen
      else
        List.foldl visit (stem :: seen)
          (List.concat (map (fn {loads, ...} => List.filter (CharVector.exists (fn c => c = #"/")) loads)
                            (List.filter (fn lib => #stem lib = stem) (#libs spec))))
  in
    List.foldl visit [] (List.mapPartial (fn LoadObject stem => SOME stem | _ => NONE) (#loads spec))
  end

(* The stem of the action's own outputs, with its key, for hydrate_spec_deps. *)
fun own_scratch (spec : action_spec) = (drop_suffix ".dat" (#data_path (#outputs spec)), #input_key spec)

fun hydrate_action_root remote root resident (spec : action_spec) light =
  let
    val package = #package spec
    fun file {path, sha256, ...} = {hash = sha256, dst = in_root root (action_source_path package path)}
  in
    hydrate_spec_deps remote root resident [own_scratch spec]
      (map file (#source spec :: #inputs spec)) (theory_spec_deps spec)
      (fn {stem, ...} => List.exists (fn loaded => loaded = stem) (spec_loaded_stems spec))
      light
  end

(* Whether the remote holds an entry for the action that its restore would
   take: one meeting its timeout contract.  A weaker one, which a build
   with other proof options left, is replaced by building. *)
fun action_built remote (spec : action_spec) =
  Option.isSome (HolbuildRemoteCache.get_action_using
                   (manifest_timeout_satisfies false (#tactic_timeout spec)) remote (#input_key spec))

(* Step 4: the action's own entry restores with full validation, the
   remote's when the local copy doesn't fit the restored parents and differs
   from it. *)
fun action_already_done known remote root (spec : action_spec) =
  let
    val {sig_path, sml_path, data_path} = #outputs spec
    val stem = drop_suffix ".dat" data_path
    (* SOME fits once restored, NONE when the restore fails. *)
    fun restored () =
      (restore_spec_theory remote root (spec_resolver (theory_spec_deps spec))
         {key = #input_key spec, subject = #package spec ^ ":" ^ #logical spec, stem = stem,
          extra_outputs = SOME (#extra_outputs spec), requested_timeout = #tactic_timeout spec};
       SOME (spec_parent_hashes_match known root (theory_spec_deps spec) (in_root root data_path)))
      handle e as HolbuildRemoteCache.Unavailable _ => raise e
           | _ => NONE
    (* The remote cache may hold a copy its origin has since replaced, which
       the local one matches: on a parent misfit, ask it to check. *)
    fun drop_stale misfit =
      (if misfit then HolbuildRemoteCache.revalidating (fn () => drop_local_copy_if_stale remote (#input_key spec))
       else drop_local_copy_if_stale remote (#input_key spec))
      handle e as HolbuildRemoteCache.Unavailable _ => raise e
           | _ => false
  in
    case restored () of
        SOME true => true
      | first => drop_stale (first = SOME false) andalso restored () = SOME true
  end

(* The remote's .dat for the action, given by its manifest, fetched into the
   action root; NONE when the remote doesn't serve it. *)
fun fetch_resident_dat remote root (spec : action_spec) resident =
  let
    val {dat_hash, ...} = cache_manifest_blobs_from_lines (#input_key spec) (cache_manifest_lines resident)
    val path = in_root root ".holbuild/resident.dat"
  in
    ensure_parent path;
    case HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.fetch_blob remote {hash = dat_hash, dst = path}) of
        HolbuildCacheBackend.Hit => SOME path
      | _ => NONE
  end

(* Whether the remote's entry for the action, given by its manifest, records
   parents other than the remote's own, as restored in the action root: no
   build that restores them can use it.  Each parent it records must have
   been restored from an entry with the remote's outputs, since one from the
   worker's local cache may be out of date. *)
fun resident_misfits_parents remote root (spec : action_spec) resident =
  let
    fun as_remote key =
      (* The worker restored the parent, so its entry exists, maybe on another
         node only. *)
      case (HolbuildCache.get_action (cache_root ()) key,
            HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.get_action remote key)) of
          (SOME mine, SOME theirs) => cache_manifest_outputs_equal key mine theirs
        | _ => false
  in
    case fetch_resident_dat remote root spec resident of
        SOME path =>
          let val recorded = dat_records_parent path
          in
            not (spec_parent_hashes_match (fn _ => NONE) root (theory_spec_deps spec) path) andalso
            List.all (fn dep => not (recorded dep) orelse as_remote (#key dep)) (#deps spec)
          end
      | NONE => false
  end
  handle e as HolbuildRemoteCache.Unavailable _ => raise e
       | _ => false

(* Whether the remote's entry for the action differs from the worker's, MINE,
   only in a .dat that records the restored parents.  The two .dat files then
   differ only in what the digest in the .sml leaves out, such as the
   dependency records of two builds whose proofs took different paths, and
   either serves the action's dependents. *)
fun resident_differs_only_in_dat remote root (spec : action_spec) mine resident =
  cache_manifest_outputs_equal_but_dat (#input_key spec) mine resident andalso
  (case fetch_resident_dat remote root spec resident of
       SOME path => spec_parent_hashes_match (fn _ => NONE) root (theory_spec_deps spec) path
     | NONE => false)
  handle e as HolbuildRemoteCache.Unavailable _ => raise e
       | _ => false

(* Whether the remote cache lost a blob ENTRY names, so that no build can
   restore it.  It GETs each blob, since a node can answer HEAD for one its
   store lost, which is how remote_entry_satisfies took the entry for a hit. *)
fun remote_entry_lost_blob remote entry =
  not (List.all (fn sha => HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.blob_served remote sha))
                (HolbuildCacheTransfer.unique_blobs entry))

(* Uploads every blob of the local entry for the action, raising if one fails
   (the build's own publish only warns), then puts the action.  A different
   entry already there is replaced, on each node holding one, when the cache
   lost one of its blobs; and replaced when it records parents other than the
   restored ones; and, on each node holding one, when only its .dat differs
   and its timeout contract is weaker (publish_theory_action); and otherwise
   left for check_remote_publication to judge.  Returns the entry
   read after putting a new one, which saves that check a read. *)
(* Uploads every blob of the local cache entry KEY, raising if one fails,
   and returns the entry. *)
fun upload_entry_blobs remote key =
  let
    val local_cache = HolbuildFSCacheBackend.filesystem (cache_root ())
    val source = fs_cache_source local_cache
    val destination = remote_cache_destination remote
    val stage_dir = HolbuildFSCacheBackend.blobs_dir local_cache
    val manifest =
      case #get_action source key of
          SOME text => text
        | NONE => raise ActionFailed (PublishFailure, "the build published no local cache entry")
  in
    ensure_dir stage_dir;
    (transfer_all (fn hash => ignore (HolbuildCacheTransfer.copy_blob source destination stage_dir hash (0, 0)))
       (HolbuildCacheTransfer.unique_blobs manifest)
     handle e as HolbuildRemoteCache.Unavailable _ => raise e
          | e => raise action_failed PublishFailure ("could not publish the entry: " ^ General.exnMessage e));
    manifest
  end

fun publish_action_entry remote root (spec : action_spec) =
  let
    val key = #input_key spec
    val manifest = upload_entry_blobs remote key
  in
    #2 (publish_theory_action true remote
          (case HolbuildRemoteCache.get_action remote key of
               SOME resident =>
                 let
                   fun replace why =
                     (warn ("replacing remote cache entry " ^ key ^ ": " ^ why);
                      ignore (HolbuildRemoteCache.replace_action_unconditionally remote {key = key, text = manifest});
                      HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.get_action remote key))
                   fun lost_blob text =
                     remote_entry_lost_blob remote text handle HolbuildRemoteCache.Unavailable _ => false
                 in
                   if (cache_manifest_outputs_equal key resident manifest handle _ => false) then SOME resident
                   else if remote_entry_lost_blob remote resident then
                     (* Written only to the nodes whose entry lost a blob: another
                        may hold a restorable entry, which must stay.  The
                        writes are best effort, so one still there is reported
                        as the cache being unavailable, not as a conflict. *)
                     (warn ("replacing remote cache entry " ^ key ^ ": the cache no longer holds all of its blobs");
                      HolbuildRemoteCache.repair_action_replicas remote
                        {key = key, text = manifest, attempts = remote_theory_publish_attempts,
                         should_replace = lost_blob};
                      case HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.get_action remote key) of
                          SOME text =>
                            if remote_entry_lost_blob remote text then
                              raise HolbuildRemoteCache.Unavailable
                                ("could not replace remote cache entry " ^ key ^ ", whose blobs the cache lost")
                            else SOME text
                        | NONE => NONE)
                   else if resident_misfits_parents remote root spec resident then
                     replace "its recorded parents differ from the cache's"
                   else SOME resident
                 end
             | NONE => NONE)
          {key = key, text = manifest})
  end

(* Step 6: publish the entry, then check that the remote holds an entry for
   the action with this build's outputs and a timeout contract at least as
   strict as the spec's. *)
fun check_remote_publication remote root (spec : action_spec) =
  let
    val key = #input_key spec
    val published = publish_action_entry remote root spec
    val local_manifest = HolbuildCache.get_action (cache_root ()) key
    val remote_manifest =
      case published of
          NONE => HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.get_action remote key)
        | SOME _ => published
    fun fail msg = raise ActionFailed (PublishFailure, msg)
  in
    case (local_manifest, remote_manifest) of
        (NONE, _) => fail "the build published no local cache entry"
      | (_, NONE) => fail "the remote cache holds no entry for the action after publishing"
      | (SOME mine, SOME theirs) =>
          if not (cache_manifest_outputs_equal key mine theirs) andalso
             not (resident_differs_only_in_dat remote root spec mine theirs) then
            (* The retry then restores the remote's entry, not this one. *)
            (ignore (drop_cache_manifest_if_unchanged (cache_root ()) key mine);
             fail ("the remote cache holds different outputs for the action" ^
                   "\n  existing outputs: " ^
                   cache_manifest_output_summary (cache_manifest_blobs_from_lines key (cache_manifest_lines theirs)) ^
                   "\n  new outputs: " ^
                   cache_manifest_output_summary (cache_manifest_blobs_from_lines key (cache_manifest_lines mine)) ^
                   "\nThe same inputs must produce identical outputs, including declared extra outputs; " ^
                   "put timings in the build log instead."))
          else if not (timeout_satisfies (#tactic_timeout spec)
                         (cache_manifest_proof_timeout (cache_manifest_lines theirs))) then
            fail "the remote cache's entry has a weaker timeout contract than requested"
          else ()
  end

(* The OOM killer's count for this process's cgroup (v2), if readable. *)
fun cgroup_oom_kills () =
  let
    fun own_events () =
      case List.find (String.isPrefix "0::")
                     (String.fields (fn c => c = #"\n") (read_text "/proc/self/cgroup")) of
          SOME line => "/sys/fs/cgroup" ^ String.extract(line, 3, NONE) ^ "/memory.events"
        | NONE => raise Fail "no cgroup v2"
    (* Tests point HOLBUILD_TEST_MEMORY_EVENTS at a stand-in file. *)
    val path =
      case OS.Process.getEnv "HOLBUILD_TEST_MEMORY_EVENTS" of
          SOME path => path
        | NONE => own_events ()
    fun count line =
      case String.tokens Char.isSpace line of
          ["oom_kill", n] => Int.fromString n
        | _ => NONE
  in
    List.mapPartial count (String.fields (fn c => c = #"\n") (read_text path))
  end
  handle _ => []

(* Linux's getrusage(RUSAGE_CHILDREN) ru_maxrss, in KiB: the largest
   resident set of any child this process waited for, or of their children
   they waited for, as the shell around each HOL child does.  Only
   exec-action calls it, once, from one thread: Foreign resolves the symbol
   on the first call without synchronising (HolbuildHttp has the details). *)
local
  open Foreign
  val getrusage = buildCall2 (getSymbol (loadExecutable ()) "getrusage", (cInt, cPointer), cInt)
  val rusage_children = ~1
  (* struct rusage on LP64: two struct timevals, then ru_maxrss. *)
  val rusage_bytes = 0w144
  val maxrss_index = 0w4
in
  fun children_peak_rss_mb () =
    if not (file_exists "/proc/self/status") then NONE
    else
      let
        val buffer = Memory.malloc rusage_bytes
        val kb =
          (if getrusage (rusage_children, buffer) = 0
           then SOME (SysWord.toInt (Memory.get64 (buffer, maxrss_index)))
           else NONE)
          handle e => (Memory.free buffer; raise e)
      in
        Memory.free buffer;
        Option.map (fn n => n div 1024) kb
      end
      handle _ => NONE
end

fun peak_rss_mb stage =
  (case String.tokens Char.isSpace (read_text (Path.concat(stage, peak_rss_report_name))) of
      ["VmHWM:", kb, "kB"] => Option.map (fn n => n div 1024) (Int.fromString kb)
    | _ => NONE)
  handle _ => NONE

fun scan_child_log path scan =
  let val input = TextIO.openIn path
  in
    (scan input before TextIO.closeIn input) handle e => (TextIO.closeIn input; raise e)
  end
  handle IO.Io _ => false | OS.SysErr _ => false

val failure_log_chunk_size = 65536

(* A diagnostic can straddle two chunks. MATCH gets the next chunk with
   the previous chunk's tail, and whether this is the end of the log. *)
fun log_contains_with_tail keep matches path =
  scan_child_log path (fn input =>
    let
      fun scan tail =
        case TextIO.inputN (input, failure_log_chunk_size) of
            "" => matches true tail
          | chunk =>
              let val text = tail ^ chunk
              in
                matches false text orelse
                scan (String.extract (text, Int.max (0, size text - keep), NONE))
              end
    in scan "" end)

(* A checkpoint write that failed only warned, and the run went on.
   Keep the first segment's warning status and a short tail if a line
   continues into the next chunk. *)
fun child_reports_no_space path =
  scan_child_log path (fn input =>
    let
      val warning = "holbuild: warning: dropping checkpoint"
      val keep = Int.max (size warning, size no_space)
      fun should_skip (at_start, skip) line = skip orelse
        (at_start andalso Substring.isPrefix warning line)
      fun has_error state line =
        not (should_skip state line) andalso Substring.isSubstring no_space line
      fun scan (tail, state) =
        case TextIO.inputN (input, failure_log_chunk_size) of
            "" => has_error state (Substring.full tail)
          | chunk => lines state (Substring.fields (fn c => c = #"\n") (Substring.full (tail ^ chunk)))
      and lines _ [] = false
        | lines (state as (at_start, _)) [last] =
            let val drop = Int.max (0, Substring.size last - keep)
            in
              has_error state last orelse
              scan (Substring.string (Substring.triml drop last), (at_start andalso drop = 0, should_skip state last))
            end
        | lines state (line :: rest) = has_error state line orelse lines (true, false) rest
    in scan ("", (true, false)) end)

(* What the latest classify_run_failure found behind a memory failure:
   "kernel-oom" (the cgroup's OOM kill count rose), "poly-out-of-store"
   (Poly/ML ran out of store) or "both"; NONE for another failure.  A
   result record says it, so retries can be told apart. *)
val memory_cause : string option ref = ref NONE

(* The failure kind of a run that raised `msg`, and `msg` with what the
   kernel did to the child: a failed child with the cgroup's OOM kill count
   raised lost a process to the OOM killer, which the child can't report
   itself.  The peak is that of the largest child this process waited for so
   far, which a killed child, unlike the exporter's report, still has. *)
fun classify_run_failure_with_status (child_failed, signal) stage log_path oom_before msg =
  let
    (* The victim need not be the child itself: a process it started (a
       nested HOL, a prover) can be killed while the child catches the error
       and exits 1.  A worker runs one action at a time in its container, so
       a rise in the container's count during a failed run is this action's. *)
    val oom_kills =
      if not child_failed then NONE
      else
        case (oom_before, cgroup_oom_kills ()) of
            ([earlier], [later]) => if later > earlier then SOME (earlier, later) else NONE
          | _ => NONE
    val kill_notes =
      (case oom_kills of
           SOME (earlier, later) =>
             ["the kernel's OOM killer killed a process of the action (cgroup oom_kill count " ^
              Int.toString earlier ^ " -> " ^ Int.toString later ^ ")"]
         | NONE => []) @
      (if Option.isSome signal orelse Option.isSome oom_kills then
         case children_peak_rss_mb () of
             SOME mb => ["largest child resident set so far: " ^ Int.toString mb ^ " MB"]
           | NONE => []
       else [])
    val diagnostic = HolbuildStatus.without_source_excerpts msg
    val out_of_store = String.isSubstring "Run out of store" diagnostic orelse
                       log_contains_with_tail (size "Run out of store")
                         (fn _ => String.isSubstring "Run out of store") log_path
    val _ =
      memory_cause :=
        (case (Option.isSome oom_kills, out_of_store) of
             (true, true) => SOME "both"
           | (true, false) => SOME "kernel-oom"
           | (false, true) => SOME "poly-out-of-store"
           | (false, false) => NONE)
    val failure =
      if Option.isSome oom_kills orelse out_of_store then MemoryFailure
      else if (if child_failed then child_reports_no_space log_path orelse disk_full stage
               else String.isSubstring no_space diagnostic) then DiskFailure
      else if not child_failed then InternalFailure
      else if String.isPrefix "tactic timed out" diagnostic then TacticTimeoutFailure
      else if Option.isSome signal then InternalFailure
      else ProofFailure
  in
    (failure, String.concatWith "\n" (msg :: kill_notes))
  end

fun classify_run_failure stage log_path oom_before msg =
  let
    val status =
      case !last_child_status of
          SOME status => (not (OS.Process.isSuccess status), death_signal status)
        | NONE => (false, NONE)
  in
    classify_run_failure_with_status status stage log_path oom_before msg
  end

(* Whether TEXT has a line HOL starts with one of those, naming a file
   WANTED holds of: it writes the message on a line of its own before
   raising it.  TEXT starts a line if STARTS_LINE. *)
fun names_missing_file_in starts_line wanted text =
  let
    fun named message =
      let
        fun from s =
          let val (_, found) = Substring.position message s
          in
            if Substring.isEmpty found then false
            else
              let
                val (whole, at, _) = Substring.base found
                val (name, rest) = Substring.splitl (not o Char.isSpace) (Substring.triml (size message) found)
                (* What the message wraps the name in: an exception's
                   quotes, a following colon. *)
                val name = Substring.dropr (fn c => c = #"\"" orelse c = #"'" orelse c = #":") name
              in
                ((if at = 0 then starts_line else String.sub (whole, at - 1) = #"\n") andalso wanted (Substring.string name))
                orelse from rest
              end
          end
      in
        from (Substring.full text)
      end
  in
    List.exists named missing_file_messages
  end

fun names_missing_file wanted text = names_missing_file_in true wanted text

(* Whether the log at PATH names a missing file WANTED holds of, read a
   chunk at a time: a passing child's log may be large.  A missing log
   names none. *)
fun log_names_missing_file wanted path =
  if not (file_exists path) then false
  else
    let
      val input = TextIO.openIn path
      (* A message and its file name split across two chunks, with the line
         break before them, lie within the kept tail, which starts a line
         only if the byte before it ends one. *)
      val keep = 4096
      fun scan (tail, starts_line) =
        case TextIO.inputN (input, 1048576) of
            "" => false
          | chunk =>
              let
                val text = tail ^ chunk
                val cut = Int.max (0, size text - keep)
              in
                names_missing_file_in starts_line wanted text orelse
                scan (String.extract (text, cut, NONE),
                      if cut = 0 then starts_line else String.sub (text, cut - 1) = #"\n")
              end
    in
      (scan ("", true) before TextIO.closeIn input) handle e => (TextIO.closeIn input; raise e)
    end

(* Whether HOL's output says it couldn't find a file under the action root
   ROOT that the records RESIDENT say the hydrate put there: a dependency's
   file, a library manifest or a fetched file. *)
fun lost_restored_file resident root text log_path =
  let
    fun restored path =
      case Resident.find resident path of
          SOME (Resident.Manifest _) => true
        | SOME (Resident.File _) => true
        | _ =>
            List.exists (fn ext => Path.ext path = SOME ext) ["sig", "sml", "dat", "ui", "uo"] andalso
            Option.isSome (Resident.theory resident (Path.base path))
    (* HOL names the path it was asked for, or the .hol/objs copy it reads
       a .ui or .uo at; the records name the path beside the source. *)
    fun unmapped path =
      if Path.file (Path.dir path) = "objs" andalso Path.file (Path.dir (Path.dir path)) = ".hol" then
        SOME (Path.concat(Path.dir (Path.dir (Path.dir path)), Path.file path))
      else NONE
    fun lost path =
      restored path orelse restored (hfs_remapped_path path) orelse
      (case unmapped path of SOME path => restored path | NONE => false)
    fun text_lost finished text =
      let
        fun paths what =
          let
            val prefix = what ^ root ^ "/"
            fun from remaining =
              let val (_, found) = Substring.position prefix remaining
              in
                if Substring.isEmpty found then false
                else
                  let
                    val (path, rest) = Substring.splitl (not o Char.isSpace) (Substring.triml (size what) found)
                    (* Exception quotes and a following colon do not name the file. *)
                    val path = Substring.dropr (fn c => c = #"\"" orelse c = #"'" orelse c = #":") path
                  in
                    ((finished orelse not (Substring.isEmpty rest)) andalso lost (Substring.string path))
                    orelse from rest
                  end
              end
          in from (Substring.full text) end
      in List.exists paths missing_file_messages end
  in
    text_lost true text orelse log_contains_with_tail (4096 + size root) text_lost log_path
  end

(* The worker cache cap covers everything a worker keeps between
   actions (its checkpoint tree, the toolchains with their analysers, and the
   local cache), swept before each action.  It extends the checkpoint budget
   sweep's family eviction to the whole cache root: a family goes whole, and a
   toolchain another process is using is pinned. *)
(* A family's eviction returns the bytes it freed, or NONE if it was kept. *)
type cache_family = {mtime : Time.time, evict : unit -> Position.int option}

fun checkpoint_cache_families families =
  List.map
    (fn ({base, mtime, bytes} : checkpoint_family) =>
        {mtime = mtime,
         evict = fn () => (remove_checkpoint_family_base base;
                           if checkpoint_family_root_exists base then NONE else SOME bytes)})
    families

fun toolchain_cache_families () =
  let
    (* Any cutoff after now makes every entry stale, so gc_entry removes it
       unless a process holds its usage lease. *)
    val cutoff = Time.+(Time.now (), Time.fromSeconds 86400)
    fun family k =
      {mtime = Option.getOpt (HolbuildHolSharedCache.last_use_time k, Time.zeroTime),
       evict = fn () =>
         let val bytes = tree_bytes (HolbuildHolSharedCache.entry_dir_for_key k)
         in
           if HolbuildHolSharedCache.gc_entry cutoff k = HolbuildHolSharedCache.GcRemoved then SOME bytes
           else NONE
         end
         handle e => (warn ("could not evict HOL toolchain " ^ k ^ ": " ^ General.exnMessage e); NONE)}
  in
    List.map family (HolbuildHolSharedCache.toolchain_keys ())
  end

(* Local cache entries, and a family of the blobs no entry names.  Evicting an
   entry removes the blobs no remaining entry names, whatever order the
   entries go in. *)
fun local_cache_families cache =
  let
    val blobs_dir = HolbuildCache.blobs_dir cache
    val entries =
      List.map (fn dir => (dir, HolbuildCache.action_live_blobs dir))
               (HolbuildCache.children (HolbuildCache.actions_dir cache))
    fun count_blob (blob, users) =
      Redblackmap.insert (users, blob, 1 + Option.getOpt (Redblackmap.peek (users, blob), 0))
    val users = ref (List.foldl (fn ((_, blobs), users) => Redblackset.foldl count_blob users blobs)
                                (Redblackmap.mkDict String.compare) entries)
    fun remove_paths paths =
      List.foldl
        (fn (path, freed) =>
            let val bytes = tree_bytes path
            in remove_tree path; if path_exists path then freed else freed + bytes end)
        (0 : Position.int) paths
    fun release blob =
      case Redblackmap.peek (!users, blob) of
          SOME 1 => (users := #1 (Redblackmap.remove (!users, blob)); [Path.concat(blobs_dir, blob)])
        | SOME n => (users := Redblackmap.insert (!users, blob, n - 1); [])
        | NONE => []
    fun entry_family (dir, blobs) =
      {mtime = modified_time (HolbuildCache.manifest_path dir),
       evict = fn () =>
         let val freed = remove_paths [dir]
         in
           if path_exists dir then NONE
           else
             (ignore (HolbuildCache.remove_unheld_action_lock cache (Path.file dir));
              SOME (freed + remove_paths (List.concat (map release (Redblackset.listItems blobs)))))
         end}
    (* An unpublished blob may belong to a sibling's in-flight transfer.
       Prefer all other families until its five-minute grace has elapsed. *)
    fun orphan_family path = {mtime = modified_time path, evict = fn () => SOME (remove_paths [path])}
    val orphans =
      List.filter (fn path => not (Option.isSome (Redblackmap.peek (!users, Path.file path))))
                  (HolbuildCache.children blobs_dir)
    val cutoff = Time.-(Time.now (), Time.fromSeconds 300)
    val (young, old) = List.partition (fn path => Time.>=(modified_time path, cutoff)) orphans
  in
    (List.map orphan_family old @ List.map entry_family entries, List.map orphan_family young)
  end

fun store_cache_families cache =
  List.map (fn dir => {mtime = modified_time dir, evict = fn () => evict_store_family dir})
           (store_families (share_store cache))

(* The store's families no build used within DAYS, except one a running
   process leases or a heap a tree still links: removing that frees nothing.
   The caller holds the cache's GC lock. *)
fun collect_checkpoint_store cache days =
  let
    val cutoff = retention_cutoff days
    fun removable dir = Time.<(modified_time dir, cutoff) andalso store_heap_links dir <= 1
  in
    if not (path_exists (share_store cache)) then 0
    else
      List.foldl
        (fn (dir, n) =>
            if removable dir andalso Option.isSome (try_evict_store_family_if (fn () => removable dir) dir)
            then n + 1 else n)
        0 (store_families (share_store cache))
  end

fun gc_checkpoint_store days =
  let val cache = HolbuildCache.cache_root ()
  in
    if path_exists (share_store cache) then
      HolbuildCache.with_lock cache (fn () =>
        let val removed = collect_checkpoint_store cache days
        in
          (* stderr: gc's stdout is its one summary line. *)
          if removed = 0 then ()
          else HolbuildBoundedOutput.text (TextIO.stdErr, "checkpoint store gc: removed families=" ^
                                             Int.toString removed ^ "\n")
        end)
    else ()
  end

(* After a command that wrote to the cache: the collections `holbuild gc`
   runs on the cache and its checkpoint store, once THRESHOLD bytes were
   written since the last cache GC. Skipped while another process holds the
   GC lock; a failure only warns. Reports on stderr, only what it removed. *)
fun auto_cache_gc threshold =
  let val cache = HolbuildCache.cache_root ()
  in
    if not (path_exists cache) orelse HolbuildCache.growth_since_gc cache < threshold then ()
    else
      case HolbuildCache.try_with_lock_value cache (fn lock =>
             (HolbuildCache.collect_root cache HolbuildCache.default_retention_days lock,
              collect_checkpoint_store cache HolbuildCache.default_retention_days)) of
          SOME (counts, families) =>
            if HolbuildCache.gc_counts_removed counts orelse families > 0 then
              (if HolbuildStatus.quiet_mode () orelse HolbuildStatus.json_mode () then ()
               else HolbuildStatus.message_stderr
                      ("holbuild: automatic cache gc: " ^ HolbuildCache.gc_counts_text counts ^
                       " checkpoint-families=" ^ Int.toString families ^ "\n"))
            else ()
        | NONE => ()
  end
  handle HolbuildCache.Error msg => warn ("automatic gc failed: " ^ msg)
       | e => warn ("automatic gc failed: " ^ General.exnMessage e)

fun read_gc_state project =
  Option.getOpt (Int.fromString (read_text (gc_state_path project)), 0)
  handle IO.Io _ => 0

(* After a command that built in PROJECT: the collection `holbuild gc` runs on
   the project, once THRESHOLD theories were built, restored or exported there
   since its last GC. The count since the last GC is kept in
   .holbuild/gc.state. Skipped while another
   process holds the project lock, as auto_cache_gc is for the GC lock. *)
fun auto_project_gc project threshold =
  let
    val work = !HolbuildStatus.project_work
    val since_gc = read_gc_state project + work
    fun collect () =
      collect_project project HolbuildCache.default_retention_days (project_checkpoint_limit_gb project)
    fun removed_any ({stage, logs, action_specs, run_specs, checkpoints, eviction, ...} : project_gc_counts) =
      stage + logs + action_specs + run_specs + checkpoints + #evicted eviction > 0
  in
    HolbuildStatus.project_work := 0;
    if since_gc < threshold then
      (if work > 0 then write_text (gc_state_path project) (Int.toString since_gc ^ "\n") else ())
    else
      case HolbuildProjectLock.try_with_lock project "automatic gc" collect of
          SOME counts =>
            if removed_any counts andalso
               not (HolbuildStatus.quiet_mode () orelse HolbuildStatus.json_mode ()) then
              HolbuildStatus.message_stderr ("holbuild: automatic project gc: " ^ project_gc_text counts ^ "\n")
            else ()
        | NONE => write_text (gc_state_path project) (Int.toString since_gc ^ "\n")
  end
  handle HolbuildProjectLock.Error msg => warn ("automatic gc failed: " ^ msg)
       | e => warn ("automatic gc failed: " ^ General.exnMessage e)

(* Factory modules have no on-disk module parents.  Once loaded their code
   is resident, so concurrent eviction only makes a later load use source.
   A store whose writer is filling it is skipped; a file is no store. *)
fun module_cache_families cache =
  List.map
    (fn path =>
       {mtime = modified_time path,
        evict = fn () =>
          let
            fun remove path =
              let val bytes = tree_bytes path
              in
                remove_tree path;
                if path_exists path then NONE else SOME bytes
              end
            (* Moved aside under the lock, so that a writer arriving while
               it is removed starts a new store instead of filling this one. *)
            fun move_aside () =
              let val gone = path ^ ".evicted-" ^ HolbuildTempPath.suffix ()
              in
                if (FS.rename {old = path, new = gone}; true) handle OS.SysErr _ => false
                then remove gone else NONE
              end
          in
            if not (FS.isDir path handle OS.SysErr _ => false) then remove path
            else
              case HolbuildFileLock.try_acquire_path
                     {path = Path.concat (path, module_store_writer_lock), obsolete_kind = NONE} of
                  NONE => NONE
                | SOME lock => (move_aside () before HolbuildFileLock.release lock)
                               handle e => (HolbuildFileLock.release lock; raise e)
          end})
    (HolbuildCache.children (HolbuildCache.theory_modules_dir cache))

(* A toolchain retired but not yet removed when its remover stopped. *)
fun toolchain_trash_family () =
  {mtime = Time.zeroTime,
   evict = fn () =>
     SOME (List.foldl
             (fn (path, freed) =>
                 let val bytes = tree_bytes path
                 in
                   HolbuildHolSharedCache.remove_unlocked_tree path;
                   if path_exists path then freed else freed + bytes
                 end)
             (0 : Position.int) (HolbuildHolSharedCache.toolchain_trash ()))}

(* A linked toolchain cache belongs to its target's owner, not this cap. *)
fun toolchains_owned_by_cache () =
  let val dir = HolbuildHolSharedCache.toolchains_dir ()
  in path_exists dir andalso not (Posix.FileSys.ST.isLink (Posix.FileSys.lstat dir)) end
  handle OS.SysErr _ => false

(* Follow other configured root aliases, but never links found inside a tree. *)
fun cache_root_bytes path = tree_bytes (FS.fullPath path) handle OS.SysErr _ => 0

fun cache_root_id path =
  case file_id path of
      NONE => "-"
    | SOME (dev, ino) =>
        SysWord.toString (Posix.FileSys.devToWord dev) ^ ":" ^
        SysWord.toString (Posix.FileSys.inoToWord ino)

fun worker_cache_roots cache =
  let
    fun tree path = {id = fn () => cache_root_id path, measure = fn () => cache_root_bytes path}
    fun toolchain_id () =
      let val path = HolbuildHolSharedCache.toolchains_dir ()
      in
        if (Posix.FileSys.ST.isLink (Posix.FileSys.lstat path) handle OS.SysErr _ => false)
        then "excluded" else cache_root_id path
      end
    fun toolchain_bytes () =
      if not (toolchains_owned_by_cache ()) then 0 else
        List.foldl (fn (path, total) => total + tree_bytes path)
                   (0 : Position.int) (HolbuildHolSharedCache.toolchain_trash ()) +
        List.foldl (fn (k, total) => total + tree_bytes (HolbuildHolSharedCache.entry_dir_for_key k))
                   (0 : Position.int) (HolbuildHolSharedCache.toolchain_keys ())
  in
    [tree (share_store cache), {id = toolchain_id, measure = toolchain_bytes},
     tree (HolbuildCache.actions_dir cache), tree (HolbuildCache.blobs_dir cache),
     tree (HolbuildCache.theory_modules_dir cache)]
  end

(* Evict least recently used families until the cache leaves reserve_bytes of
   room under limit_bytes. An action reuses a recent shared scan while the
   cache stays within limit_bytes, so the reserve absorbs growth between
   evictions instead of every action waiting on one; private checkpoints
   are always measured locally. Zero reserves scan live.
   With refresh, as after
   an action's result, scan only when the stamp is past half its life and no other process holds
   gc.lock, so that busy hosts keep the stamp fresh and actions seldom wait
   on a scan.
   With min_free_bytes > 0, files outside the cache count too: when the disk
   has less free (or under 65536 free inodes), the sweep evicts to the floor
   plus a buffer. A sweep that took that on marks its stamp floor-handled, so
   that siblings don't queue behind it, nor sweep again for the floor while
   the stamp is fresh when files the cap can't evict hold the disk below it. *)
fun enforce_worker_cache_cap {cache, checkpoint_root, limit_bytes, reserve_bytes, min_free_bytes, refresh} =
  let
    (* This worker's own: its checkpoints. *)
    fun private_bytes () = cache_root_bytes checkpoint_root
    val roots = worker_cache_roots cache
    fun root_ids () = map (fn {id, ...} => id ()) roots
    fun sum sizes = List.foldl (op +) (0 : Position.int) sizes
    val target = limit_bytes - reserve_bytes
    (* Releases before the theory-modules root keep their four-root stamp in
       worker-cache-cap.state, so a host running both doesn't thrash either. *)
    val state_path = Path.concat(HolbuildCache.locks_dir cache, "worker-cache-cap-v3.state")
    val state_header = "holbuild-worker-cache-cap-v3"
    (* Bytes to evict to bring the disk back over the floor with an 8 GiB
       buffer, or 0 when it is over. *)
    fun floor_deficit () =
      if min_free_bytes <= 0 then 0
      else
        case HolbuildCacheTransfer.disk_free cache of
            NONE => 0
          | SOME {bytes = free, inodes} =>
              if free >= min_free_bytes andalso (case inodes of SOME n => n >= 65536 | NONE => true) then 0
              else
                let val buffer = gb_to_bytes 8
                in LargeInt.max (buffer, min_free_bytes + buffer - free) end
    fun parse_sizes [] = SOME []
      | parse_sizes (id :: bytes :: rest) =
          (case (IntInf.fromString bytes, parse_sizes rest) of
               (SOME bytes, SOME entries) => if bytes >= 0 then SOME ((id, bytes) :: entries) else NONE
             | _ => NONE)
      | parse_sizes _ = NONE
    val stamp_life = 60000000000 : LargeInt.int
    fun stamp_age () =
      (case String.tokens Char.isSpace (read_text state_path) of
           header :: measured :: _ =>
             if header <> state_header then NONE else
             Option.map (fn measured => Time.toNanoseconds (Time.now ()) - measured) (LargeInt.fromString measured)
         | _ => NONE)
      handle IO.Io _ => NONE
           | OS.SysErr _ => NONE
    fun recent_scan_fits private_bytes =
      reserve_bytes > 0 andalso
      (case String.tokens Char.isSpace (read_text state_path) of
           header :: measured :: floor_state :: entries =>
             (case (header = state_header, LargeInt.fromString measured, parse_sizes entries) of
                  (true, SOME measured, SOME entries) =>
                    let val age = Time.toNanoseconds (Time.now ()) - measured
                    in
                      age >= 0 andalso age < stamp_life andalso length entries = length roots andalso
                      sum (ListPair.map
                             (* A private root can differ while its siblings
                                are shared. Keep their hits without stamp churn. *)
                             (fn (({id = identify, measure}), (id, bytes)) =>
                                 if identify () = id then bytes else measure ())
                             (roots, entries)) + private_bytes () <= limit_bytes andalso
                      (floor_state = "floor-handled" orelse (floor_state = "floor-ok" andalso floor_deficit () = 0))
                    end
                | _ => false)
         | _ => false)
      handle IO.Io _ => false
           | OS.SysErr _ => false
    fun by_age families = sort_by_mtime_ascending (fn ({mtime, ...} : cache_family) => mtime) families
    (* Steps a sweep or its lock wait took, logged once so a slow cap or
       post-result refresh can be attributed. *)
    val steps : (string * LargeInt.int) list ref = ref []
    fun timed name f =
      let
        val start = Time.now ()
        val result = f ()
      in
        steps := !steps @ [(name, Time.toMilliseconds (Time.-(Time.now (), start)))];
        result
      end
    (* The bytes a family held can stay in use after it goes: a heap a
       checkpoint tree still links, or a sparse file's unallocated bytes. So
       once they cover a floor deficit, statvfs says whether the disk is back
       over the floor, and eviction goes on while it isn't. *)
    fun sweep floor_short goal total remaining =
      if total <= goal andalso not (floor_short ()) then total
      else
        case remaining of
            [] => total
          | ({evict, ...} : cache_family) :: rest =>
              let
                val freed =
                  evict () handle e => (warn ("worker cache eviction failed: " ^ General.exnMessage e); NONE)
              in
                sweep floor_short goal (total - Option.getOpt (freed, 0)) rest
              end
    fun measure_shared () =
      let
        val measured = Time.toNanoseconds (Time.now ())
        val ids = root_ids ()
      in
        {measured = measured, ids = ids, sizes = map (fn {measure, ...} => measure ()) roots}
      end
    fun publish floor_handled {measured, ids, sizes} =
      if ids <> root_ids () then remove_file state_path
      else write_text state_path
        (state_header ^ "\n" ^ LargeInt.toString measured ^ "\n" ^
         (if floor_handled then "floor-handled\n" else "floor-ok\n") ^
         String.concat (ListPair.map (fn (id, bytes) => id ^ " " ^ IntInf.toString bytes ^ "\n")
                                    (ids, sizes)))
    fun scan reuse =
      let val private_size = private_bytes ()
      in
        if reuse andalso recent_scan_fits (fn () => private_size) then ()
        else
          let
            val shared = timed "walk" measure_shared
            val total = sum (#sizes shared) + private_size
            val deficit = floor_deficit ()
            val goal = LargeInt.min (target, total - deficit)
          in
            if total <= goal then publish false shared
            else
              let
                (* Eviction can outlast the stamp's life. The fresh walk
                   only overestimates while it runs, so siblings within the
                   limit reuse it instead of waiting on gc.lock. Stamped
                   when the walk ends, so eviction gets the stamp's whole
                   life. *)
                val _ = publish (deficit > 0) {measured = Time.toNanoseconds (Time.now ()), ids = #ids shared,
                                 sizes = #sizes shared}
                val families =
                  timed "families" (fn () =>
                    let val (local_families, young_orphans) = local_cache_families cache
                    in
                      by_age ((if toolchains_owned_by_cache () then
                                 toolchain_trash_family () :: toolchain_cache_families () else []) @
                              checkpoint_cache_families (collect_checkpoint_families checkpoint_root) @
                              store_cache_families cache @ module_cache_families cache @
                              local_families) @ by_age young_orphans
                    end)
                fun floor_short () = deficit > 0 andalso floor_deficit () > 0
                val after = timed "evict" (fn () => sweep floor_short goal total families)
                val unmet = after > goal orelse floor_short ()
              in
                (* Measure again rather than publish an estimate derived from
                   the mixed private and shared freed total, so a waiter on
                   gc.lock reuses the result rather than repeating the scan.
                   Until then siblings keep reusing the pre-eviction walk. *)
                if after <= target then
                  (publish unmet (timed "rewalk" measure_shared);
                   if unmet then
                     warn ("the disk stays under the " ^ gb_decimal_text min_free_bytes ^
                           " GB free-space floor with the worker cache down to " ^ gb_decimal_text after ^
                           " GB of entries in use")
                   else ())
                else (remove_file state_path;
                      warn ("worker cache holds " ^ gb_decimal_text after ^ " GB of entries in use, over the " ^
                           gb_decimal_text target ^ " GB left under the cap after its reserve"))
              end
          end
      end
    (* gc.lock is also shared by explicit cache gc. The action-root
       lock lives outside locks/ and can be container-private. *)
    val lock_path = HolbuildCache.gc_lock_path cache
    fun locked lock reuse =
      (((scan reuse before HolbuildFileLock.release lock)
        handle e => (HolbuildFileLock.release lock; raise e));
       if null (!steps) then ()
       else HolbuildStatus.message_stderr
              ("holbuild: worker cache sweep (ms): " ^
               String.concatWith " " (map (fn (name, ms) => name ^ "=" ^ LargeInt.toString ms) (!steps)) ^
               "\n"))
  in
    if refresh then
      let
        val fresh =
          case stamp_age () of SOME age => age >= 0 andalso age < stamp_life div 2 | NONE => false
      in
        (* Only caps that reuse a stamp gain from refreshing it. *)
        if fresh orelse reserve_bytes <= 0 then ()
        else
          Option.app (fn lock => locked lock false)
            (HolbuildFileLock.try_acquire_path {path = lock_path, obsolete_kind = SOME "cache gc"})
      end
    else if recent_scan_fits private_bytes then ()
    else
      let
        val _ = HolbuildFileLock.remove_obsolete_lock_dir "cache gc" lock_path
        val lock = timed "wait" (fn () => HolbuildFileLock.acquire_exclusive_path_wait {path = lock_path})
      in
        locked lock true
      end
  end
  handle e => warn ("worker cache sweep failed: " ^ General.exnMessage e)

fun with_action_root_lock cache f =
  let
    val _ = ensure_dir cache
    val lock = HolbuildFileLock.acquire_exclusive_path_wait {path = Path.concat(cache, "action.lock")}
  in
    (f () before HolbuildFileLock.release lock)
    handle e => (HolbuildFileLock.release lock; raise e)
  end

(* exec-action --sweep-only: the sweep an action starts with, for a worker
   short of disk space that has no action to start. *)
fun sweep_worker_cache {limit_bytes, reserve_bytes, min_free_bytes} =
  let val cache = cache_root ()
  in
    with_action_root_lock cache (fn () =>
      enforce_worker_cache_cap
        {cache = cache, checkpoint_root = Path.concat(cache, "checkpoints"), limit_bytes = limit_bytes,
         reserve_bytes = reserve_bytes, min_free_bytes = min_free_bytes, refresh = false})
  end

fun phases_text sep unit phases =
  String.concatWith sep (map (fn (name, ms) => name ^ unit ^ LargeInt.toString ms) phases)

(* One entry per phase name, where it first ran: a phase run again (the
   hydrate of a load ahead that builds plain after all) adds its time, and
   a span keeps its earliest start and latest end.  The coordinator folds
   repeated names the same way, as releases before 0.14.72 send them. *)
fun merge_phases phases =
  let
    fun combine name (a, b) =
      if String.isSuffix "start" name then LargeInt.min (a, b)
      else if String.isSuffix "end" name then LargeInt.max (a, b)
      else a + b
    fun add ((name, ms), merged) =
      if List.exists (fn (n, _) => n = name) merged then
        map (fn (n, e) => if n = name then (n, combine name (e, ms)) else (n, e)) merged
      else merged @ [(name, ms)]
  in
    List.foldl add [] phases
  end

(* The phases in the "holbuild hol-phases" lines a theory child prints: the
   proof runtime's at exit (proof_runtime.sml), and the preload's after it
   saves the deps heap and after its loads (module_statistics_line).  Only
   the names the runtime prints are taken, with their values summed over
   the lines; a value that isn't a nonnegative integer is dropped.  Each
   line in which HOL says it refused a theory's module counts one
   holmodrefusedn.  holload runs from CHILD_START, when the child that
   wrote the log was admitted to start, to its first runtime install (the
   least holloadend: a runtime loaded again later prints its line first), less
   the preload's save (holsave in a line without holloadend); without a
   runtime install, to the script's start (holscriptstart, which the stage
   prints whether or not the script is instrumented).  holscript runs from
   that start to the exporter's (holscriptend), holexport from there to the
   theory's export (holexportend); the marks themselves aren't phases.
   Each runtime's line also marks when its last top-level part ended
   (holpartend) and when the exit began (holexitmark): a runtime loaded
   again later ends the earlier one's time, the gap to its install counted
   as holgap; holtail runs from the last runtime's holpartend to the exit,
   and holexit from there to CHILD_END, when the parent saw the child end.  The log is the child's, so it is read in bounded pieces and a line
   longer than a phases line could be is skipped.  Reading stops at the
   first report a worker appends to the log
   (HolbuildTheoryDiagnostics.worker_report): what follows is holbuild's
   report on the child's output, not that output, so no phases line there
   counts. *)
val hol_log_phase_names =
  ["holloadend", "holscriptstart", "holscriptend", "holexportend", "holpartend", "holexitmark",
   "holsalvage", "holleaves", "holrewind", "holtactics", "holprint", "holsave",
   "holgap", "holplan", "holreplay", "holresume",
   "holcompiledn", "holreplayedn", "holrewoundn", "holmodhitn", "holmodmissn", "holmodwriten",
   "srclib", "srclibn", "srcrt", "srcrtn", "srcthy", "srcthyn"]

fun hol_log_phases early log_file child_start child_end =
  let
    val prefix = "holbuild hol-phases "
    val max_line = 4096
    fun phase item =
      case String.fields (fn c => c = #"=") item of
          [name, value] =>
            if List.exists (fn known => known = name) hol_log_phase_names andalso
               value <> "" andalso CharVector.all Char.isDigit value
            then Option.map (fn n => (name, n)) (LargeInt.fromString value)
            else NONE
        | _ => NONE
    fun parse line =
      if String.isPrefix prefix line andalso
         (early orelse not (String.isSuffix " failure-ready=1" line)) then
        SOME (List.mapPartial phase (String.tokens Char.isSpace (String.extract (line, size prefix, NONE))))
      else if String.isPrefix "theory modules: " line andalso
              String.isSuffix ": module refused, loading from .dat" line
      then SOME [("holmodrefusedn", 1)]
      else NONE
    (* A line read so far: its first MAX_LINE characters, and whether it is
       longer. *)
    fun extend (text, long) piece =
      if size text + size piece <= max_line then (text ^ piece, long)
      else (text ^ String.substring (piece, 0, max_line - size text), true)
    fun add (text, long) found =
      case (if long then NONE else parse text) of SOME p => p :: found | NONE => found
    (* PENDING is the current line so far. *)
    fun read ins pending found =
      let val chunk = TextIO.inputN (ins, 65536)
      in
        if chunk = "" then rev (add pending found)
        else
          let
            val pieces = String.fields (fn c => c = #"\n") chunk
            fun lines [last] pending found = (SOME (extend pending last), found)
              | lines (piece :: rest) pending found =
                  let val line = extend pending piece
                  in
                    if HolbuildTheoryDiagnostics.worker_report (#1 line) then (NONE, found)
                    else lines rest ("", false) (add line found)
                  end
              | lines [] pending found = (SOME pending, found)
          in
            case lines pieces pending found of
                (SOME pending, found) => read ins pending found
              | (NONE, found) => rev found
          end
      end
    val lines =
      let val ins = TextIO.openIn log_file
      in (read ins ("", false) [] before TextIO.closeIn ins) handle e => (TextIO.closeIn ins; raise e) end
      handle IO.Io _ => []
    fun value name line = Option.map #2 (List.find (fn (n, _) => n = name) line)
    fun sum name lines = List.foldl (fn (line, total) => total + getOpt (value name line, 0)) 0 lines
    val loads = List.mapPartial (value "holloadend") lines
    val preload = List.filter (fn line => not (isSome (value "holloadend" line))) lines
    fun mark name = List.find (fn _ => true) (List.mapPartial (value name) lines)
    val script_start = mark "holscriptstart"
    val script_end = mark "holscriptend"
    fun span name (SOME from, SOME to) = if to >= from then [(name, to - from)] else []
      | span _ _ = []
    val load =
      case (loads, script_start, child_start) of
          (first :: rest, _, SOME start) =>
            let val ms = List.foldl LargeInt.min first rest - start - sum "holsave" preload
            in if ms >= 0 then [("holload", ms)] else [] end
        | ([], SOME first, SOME start) =>
            let val ms = first - start - sum "holsave" preload
            in if ms >= 0 then [("holload", ms)] else [] end
        | _ => []
    (* The runtimes' lines, in the order they were installed. *)
    fun insert (r, []) = [r]
      | insert (r, x :: xs) = if #1 r <= #1 x then r :: x :: xs else x :: insert (r, xs)
    val runtimes =
      List.foldl insert []
        (List.mapPartial
           (fn line =>
               case (value "holloadend" line, value "holpartend" line, value "holexitmark" line) of
                   (SOME install, SOME part_end, SOME exit) => SOME (install, part_end, exit)
                 | _ => NONE)
           lines)
    fun gaps ((_, part_end, _) :: (rest as (install, _, _) :: _)) =
          LargeInt.max (0, install - part_end) + gaps rest
      | gaps _ = 0
    val exit = List.foldl (fn ((_, _, e), m) => LargeInt.max (e, m)) 0 runtimes
    val tail =
      case List.rev runtimes of
          (_, part_end, _) :: _ =>
            [("holgap", gaps runtimes), ("holtail", LargeInt.max (0, exit - part_end))] @
            (case child_end of SOME ended => [("holexit", LargeInt.max (0, ended - exit))] | NONE => [])
        | [] => []
    val marks = ["holloadend", "holscriptstart", "holscriptend", "holexportend", "holpartend", "holexitmark"]
  in
    load @ span "holscript" (script_start, script_end) @ span "holexport" (script_end, mark "holexportend") @
    List.filter (fn (name, _) => not (List.exists (fn mark => mark = name) marks)) (List.concat lines) @ tail
  end

(* A failure message as one line of a result record: printable ASCII, every
   other character a space, at most 500 characters. *)
fun result_detail msg =
  String.map (fn c => if #" " <= c andalso c <= #"~" then c else #" ")
    (if size msg > 500 then String.substring (msg, 0, 500) else msg)

(* A failure without a log says why in detail=, the client's only
   diagnostic of it; one with a log has the message in the log.  An action
   that succeeded says there why its log upload failed, and why its
   pipelined attempt was given up (FALLBACK), which its log holds too. *)
(* PENDING: the action answers before it uploads the failed prefix it left
   (publication=pending), and its worker tells the coordinator when the
   upload ends. *)
fun result_text (spec_sha256, input_key) {status, failure, memory_cause, wall_ms, phases, peak, log, log_error, fallback,
                                          pending} =
  String.concatWith "\n"
    ([action_result_header,
      "spec=" ^ spec_sha256,
      "input-key=" ^ input_key,
      "status=" ^ status] @
     (if pending then ["publication=pending"] else []) @
     (case failure of
          NONE =>
            let
              val upload = case (log, log_error) of (NONE, SOME msg) => [msg] | _ => []
              (* A long reason leaves the upload error room. *)
              fun reason msg =
                if null upload orelse size msg <= 300 then msg else String.substring (msg, 0, 300)
            in
              case (case fallback of
                        SOME msg => ["pipelined attempt failed, built plain: " ^ reason msg]
                      | NONE => []) @ upload of
                  [] => []
                | details => ["detail=" ^ result_detail (String.concatWith "; " details)]
            end
        | SOME (kind, msg) =>
            ("failure=" ^ failure_name kind) ::
            (* The first for coordinators that know one only. *)
            (case kind of
                 InputMissing (missing :: more) =>
                   ("missing=" ^ missing) :: (if null more then [] else ["missing-more=" ^ String.concatWith "," more])
               | _ => []) @
            (case (kind, memory_cause) of
                 (MemoryFailure, SOME cause) => ["memory-cause=" ^ cause]
               | _ => []) @
            (case log of NONE => ["detail=" ^ result_detail msg] | SOME _ => [])) @
     (case peak of SOME mb => ["peak-rss-mb=" ^ Int.toString mb] | NONE => []) @
     ["wall-ms=" ^ LargeInt.toString wall_ms] @
     (if null phases then [] else ["phase-ms=" ^ phases_text "," ":" phases]) @
     (case log of SOME (sha, bytes) => ["log=" ^ sha ^ " " ^ bytes] | NONE => [])) ^ "\n"

(* A fleet action's build.log goes to the cache whole up to this size.  A
   longer one goes as its first log_head_bytes, a line saying how much was
   cut, and its last log_tail_bytes: a multi-GB log is refused by the cache,
   and a client restores every action log it is given. *)
val log_upload_limit = 64 * 1024 * 1024
val log_head_bytes = 16 * 1024 * 1024
val log_tail_bytes = log_upload_limit - log_head_bytes

fun write_truncated_log src dst =
  let
    val total = FS.fileSize src
    val marker =
      "\n... [holbuild: truncated " ^ Position.toString (total - Position.fromInt log_upload_limit) ^
      " bytes of " ^ Position.toString total ^ "-byte build log] ...\n"
    val fd = Posix.FileSys.openf (src, Posix.FileSys.O_RDONLY, Posix.FileSys.O.flags [])
    val out = BinIO.openOut dst
      handle e => (Posix.IO.close fd; raise e)
    fun copy 0 = ()
      | copy n =
          let val chunk = Posix.IO.readVec (fd, Int.min (n, 65536))
          in
            if Word8Vector.length chunk = 0 then ()
            else (BinIO.output (out, chunk); copy (n - Word8Vector.length chunk))
          end
  in
    (copy log_head_bytes;
     BinIO.output (out, Byte.stringToBytes marker);
     ignore (Posix.IO.lseek (fd, total - Position.fromInt log_tail_bytes, Posix.IO.SEEK_SET));
     copy log_tail_bytes;
     BinIO.closeOut out;
     Posix.IO.close fd)
    handle e => (BinIO.closeOut out handle _ => (); Posix.IO.close fd handle _ => (); raise e)
  end

fun exception_failure e =
  let val msg = General.exnMessage e
  in
    if String.isSubstring "No space left on device" msg then (DiskFailure, msg)
    else (InternalFailure, msg)
  end

(* Shared heaps and checkpoints (exec-action --share-heaps).

   A run's checkpoints are Poly/ML child states that name their parents by
   absolute path: each context checkpoint is a child of the one before it,
   back to the deps-loaded heap, whose parent is the toolchain's hol.state.
   A published checkpoint's manifest lists that chain by SHA-256: the heap,
   the spine between the heap and the checkpoint, and each checkpoint's
   records (.ok, with .meta and .prefix for a failed prefix), so a worker
   with the same cache root restores exactly those bytes at the same paths.

   The host store, CACHE/checkpoint-store/<heap>/<sha256>, keeps the files of
   each published heap and the checkpoints built on it, one directory per
   heap, and never writes one in place; the family's records/ holds this
   host's record of the failed prefix it left (local_record_path).  The
   action's checkpoint tree is its own: emptied before and after the action
   and filled from the store, its Poly/ML states by links to the store's
   files and its records by copies.
   The run never writes into a linked state: it removes or renames over one
   before saving its own (begin_replacement, advance_failed_prefix_checkpoint). *)

(* A blob a shared entry names that the remote cache no longer holds. *)
exception MissingSharedBlob of string

(* The restore's steps, reported beside its phase as the hydrate's are:
   milliseconds, or for the names ending in n and kb a count and KiB
   (rsthitn counts blobs already in the store, rstfetchn those fetched,
   rstgetn the entries read from the remote cache).
   Blobs are placed in parallel, so the steps summed per blob can exceed
   the restore's wall time. *)
val restore_steps = ref ([] : (string * LargeInt.int) list)
val restore_steps_mutex = Mutex.mutex ()

fun add_restore_step name amount =
  (Mutex.lock restore_steps_mutex;
   restore_steps :=
     (name, amount + (case List.find (fn (n, _) => n = name) (!restore_steps) of SOME (_, e) => e | NONE => 0))
     :: List.filter (fn (n, _) => n <> name) (!restore_steps);
   Mutex.unlock restore_steps_mutex)

fun restore_step name f =
  let
    val t0 = Time.now ()
    fun record () = add_restore_step name (Time.toMilliseconds (Time.-(Time.now (), t0)))
  in
    (f () before record ()) handle e => (record (); raise e)
  end

fun file_kb path = Position.toLarge (FS.fileSize path) div 1024

(* Puts blob `sha` of heap `heap`'s family at `dst`, from the store, which
   fetches it from the remote cache if it lacks it. *)
fun place_shared_blob remote store heap {sha, dst, save} =
  let
    val stored = store_path store heap sha
    fun fetch () =
      let
        val tmp = store_temp stored
        fun get () =
          HolbuildRemoteCache.required (fn () =>
            HolbuildRemoteCache.fetch_unlisted_blob remote {hash = sha, dst = tmp})
      in
        ensure_parent tmp;
        (* The manifest that names it may have reached the store before it.
           The deps heap, the family's own blob, is also timed apart. *)
        case restore_step "rstfetch" (fn () => if sha = heap then restore_step "rstheap" get else get ()) of
            HolbuildCacheBackend.Hit =>
              let val kb = file_kb tmp
              in
                add_restore_step "rstfetchn" 1;
                add_restore_step "rstfetchkb" kb;
                if sha = heap then add_restore_step "rstheapkb" kb else ();
                FS.rename {old = tmp, new = stored}
              end
          | HolbuildCacheBackend.Miss => (remove_file tmp; raise MissingSharedBlob sha)
          | HolbuildCacheBackend.Corrupt msg =>
              (remove_file tmp; raise Error ("could not fetch shared checkpoint blob " ^ sha ^ ": " ^ msg))
      end
    fun copy () =
      (restore_step "rstcopy" (fn () => copy_binary stored dst);
       add_restore_step "rstcopykb" (file_kb dst))
    fun place () = if save then place_state stored dst else copy ()
    (* Another worker's cap sweep may evict the family between the check
       and the link. *)
    fun from_store () =
      file_exists stored andalso ((place (); add_restore_step "rsthitn" 1; true) handle Error _ => false)
  in
    lease_store_family store heap;
    ensure_parent dst;
    if from_store () then () else (fetch (); place ())
  end

(* What shared_heap_key hashes besides the deps key: the digest of the
   action's loads, and the lines of the rest. *)
fun shared_heap_key_parts tc root (action : theory_action) =
  {preload = HolbuildHash.string_sha256
               (String.concatWith "\n" (map (theory_load_line root) (#loads action)) ^ "\n"),
   rest = ["toolchain-exact=" ^ HolbuildToolchain.toolchain_key tc,
           "holdir=" ^ FS.fullPath (#holdir tc),
           "action-root=" ^ FS.fullPath root,
           "platform=" ^ String.concatWith " "
                           (map HolbuildHolSharedCache.platform_value
                                ["uname -s", "uname -m", "getconf GNU_LIBC_VERSION"]),
           "runtime=" ^ heap_runtime_identity ()]}

fun shared_heap_key tc root (action : theory_action) =
  let val {preload, rest} = shared_heap_key_parts tc root action
  in
    HolbuildHash.string_sha256
      (String.concatWith "\n"
         (["holbuild-shared-heap-v1", "deps-key=" ^ #deps_key action, "preload=" ^ preload] @ rest) ^ "\n")
  end

fun shared_checkpoint_key heap_key kind checkpoint_key =
  HolbuildHash.string_sha256
    (String.concat ["holbuild-shared-checkpoint-v1\nheap=", heap_key, "\nkind=", kind,
                    "\ncheckpoint-key=", checkpoint_key, "\n"])

(* A worker claims a cold heap before uploading it, so other workers that
   see the claim skip their own upload. The cache has no conditional
   write, so workers can both claim and upload. Recheck ownership before
   publishing the heap entry and before releasing the claim. An abandoned
   claim lapses after shared_heap_claim_seconds. *)
fun shared_heap_claim_key heap_key =
  HolbuildHash.string_sha256 ("holbuild-shared-heap-claim-v1\nheap=" ^ heap_key ^ "\n")

val shared_heap_claim_seconds = 300

fun shared_heap_claim_text owner seconds =
  String.concat ["holbuild-shared-heap-claim-v1\nowner=", owner,
                 "\ntime=", LargeInt.toString seconds, "\n"]

(* Whether a claim in the cache, if under `lapse` seconds old, holds the
   heap for a worker other than `owner` at time `now`. A time over a minute
   ahead of ours is a broken clock or entry, so it holds nothing; nor does
   an entry that doesn't parse. *)
fun shared_heap_claim_holds lapse owner now text =
  case String.tokens (fn c => c = #"\n") text of
      ["holbuild-shared-heap-claim-v1", owner_line, time_line] =>
        String.isPrefix "owner=" owner_line andalso
        String.extract (owner_line, 6, NONE) <> owner andalso
        String.isPrefix "time=" time_line andalso
        (case LargeInt.fromString (String.extract (time_line, 5, NONE)) of
             SOME time => time <= now + 60 andalso now - time < LargeInt.fromInt lapse
           | NONE => false)
    | _ => false

fun shared_heap_claim_active owner now text = shared_heap_claim_holds shared_heap_claim_seconds owner now text

(* How long a restore waits for a heap another worker claimed and is
   uploading. A 466 MB heap PUT took about 2 s, so a 784 MB one should take
   a few; the cold load it saves takes tens of seconds to minutes. *)
val shared_heap_wait = Time.fromSeconds 60
(* The worker kills exec-action two minutes after its result (worker.py's
   POST_RESULT_SECONDS), and the claim is written after the result, so an
   older claim is an upload that was killed before it released it. *)
val shared_heap_upload_seconds = 125
val shared_heap_poll = Time.fromMilliseconds 500

fun read_heap_entry remote key =
  HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.get_action remote key)

fun read_shared_heap_claim remote key =
  HolbuildRemoteCache.revalidating (fn () =>
    Option.map #manifest (HolbuildRemoteCache.fetch_action remote key))

(* The heap under HEAP_KEY once the worker whose claim holds it has
   published it, polled until DEADLINE; NONE if no claim holds it, it is
   released without the heap, or the deadline passes.  With it, the
   lookup's verdict (shared_heap_line): hit or miss when no claim held the
   heap, wait-hit, wait-miss (released without it) or wait-timeout when one
   did.  The worker that built the heap
   reports its result before uploading it, so the next action on the same
   ancestors would otherwise load them all itself.  COUNTED runs each
   read of the cache. *)
fun await_shared_heap counted remote heap_key deadline =
  let
    val claim_key = shared_heap_claim_key heap_key
    fun heap () = counted (fn () => read_heap_entry remote heap_key)
    (* A restore holds no claim, so any claim is another worker's. *)
    fun claimed () =
      case counted (fn () => read_shared_heap_claim remote claim_key) of
          SOME text =>
            shared_heap_claim_holds shared_heap_upload_seconds "" (Time.toSeconds (Time.now ())) text
        | NONE => false
    (* The claimant publishes the heap before releasing its claim. *)
    fun found seen heap =
      (heap, case (seen, heap) of
                 (false, NONE) => "miss"
               | (false, SOME _) => "hit"
               | (true, NONE) => "wait-miss"
               | (true, SOME _) => "wait-hit")
    fun wait seen =
      if not (claimed ()) then found seen (heap ())
      else if Time.>= (Time.now (), deadline) then (NONE, "wait-timeout")
      else (OS.Process.sleep shared_heap_poll;
            case heap () of
                NONE => wait true
              | some => found true some)
  in
    wait false
  end

(* A checkpoint a build can resume from, under its key in the shared cache. *)
type shared_candidate =
  {kind : string, key : string, boundary : int, path : string, sidecars : string list,
   accepts : unit -> bool}

(* The records a checkpoint's state may have beside it. *)
val shared_sidecar_suffixes = [".ok", ".meta", ".prefix"]

(* Later boundaries first and, at one boundary, a failed prefix before the
   context, the order in which a local build prefers them. *)
fun shared_candidates policy base {theorem_checkpoints, declaration_checkpoints, termination_diagnostics = _} =
  let
    val timeout = tactic_timeout policy
    fun theorem (cp : HolbuildTheoryCheckpoints.checkpoint) : shared_candidate =
      {kind = "theorem_context", key = #checkpoint_key cp, boundary = #boundary cp,
       path = #context_path cp, sidecars = [".ok"],
       accepts = fn () => theorem_context_checkpoint_exists timeout base cp}
    fun declaration (cp : HolbuildTheoryCheckpoints.declaration_checkpoint) : shared_candidate =
      {kind = "definition_context", key = #checkpoint_key cp, boundary = #boundary cp,
       path = #context_path cp, sidecars = [".ok"],
       accepts = fn () => declaration_context_checkpoint_exists timeout base cp}
    (* A failed prefix's local identity is its .ok fields; the recorded
       timeout is checked on restore, as for contexts. *)
    fun failed (cp : HolbuildTheoryCheckpoints.checkpoint) : shared_candidate =
      {kind = "failed_prefix",
       key = HolbuildHash.string_sha256
               (String.concatWith "\n"
                  (List.filter (fn line => not (String.isPrefix "proof_timeout=" line))
                               (String.fields (fn c => c = #"\n") (#failed_prefix_ok cp)))),
       boundary = #boundary cp, path = #failed_prefix_path cp,
       sidecars = [".ok", ".meta", ".prefix"],
       accepts = fn () => Option.isSome (failed_prefix_checkpoint timeout cp)}
    fun before_ (a : shared_candidate) (b : shared_candidate) =
      #boundary a > #boundary b orelse
      (#boundary a = #boundary b andalso #kind a = "failed_prefix")
    fun insert c [] = [c]
      | insert c (d :: ds) = if before_ c d then c :: d :: ds else d :: insert c ds
  in
    if not (theorem_checkpoints_enabled policy) then [] else
    List.foldl (fn (c, sorted) => insert c sorted) []
      ((if proof_steps_enabled policy then map failed theorem_checkpoints else []) @
       map theorem theorem_checkpoints @ map declaration declaration_checkpoints)
  end

(* Manifest lines are `blob=<sha256> <role> [<argument>]`, which the remote
   cache lists as the entry's blobs. *)
fun shared_manifest_blob_line (role, sha, arg) =
  "blob=" ^ sha ^ " " ^ role ^ (if arg = "" then "" else " " ^ arg) ^ "\n"

fun shared_manifest header kind entries =
  String.concat
    (header ^ "\n" ::
     (case kind of SOME k => "kind=" ^ k ^ "\n" | NONE => "") ::
     map shared_manifest_blob_line entries)

(* The fewest missing modules a writer starts for once the store has its
   base theories.  A writer costs about as much to start as loading
   sixteen theories from their .dat files instead of their modules, so an
   action that lacks only the few parents just built loads those from
   their .dat files. *)
fun module_writer_min_missing () =
  (* Tests lower it (HOLBUILD_TEST_MODULE_MIN_MISSING). *)
  case Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_TEST_MODULE_MIN_MISSING") of
      SOME n => n
    | NONE => 16

fun shared_manifest_entries text =
  List.mapPartial
    (fn line =>
        if not (String.isPrefix "blob=" line) then NONE
        else
          case String.fields (fn c => c = #" ") (String.extract(line, 5, NONE)) of
              sha :: role :: arg =>
                if sha256_text sha then SOME (role, sha, String.concatWith " " arg)
                else raise Error ("malformed shared checkpoint manifest line: " ^ line)
            | _ => raise Error ("malformed shared checkpoint manifest line: " ^ line))
    (String.tokens (fn c => c = #"\n") text)

(* Files the module writer leaves in a toolchain's store beside its
   modules and its lock.  [module_store_unsupported]: the toolchain has
   HOL's module helper but its runtime or Meta cannot write modules, so no
   writer runs again for it (the store, named by the HOL directory, is per
   Poly/ML runtime).  [module_store_base_theories]: the theories of the
   toolchain's base state, one per line; they are in the state, so HOL
   writes no module for them. *)
val module_store_unsupported = "unsupported"
val module_store_base_theories = "base-theories"

(* Whether the toolchain's HOL can write theory modules, as far as is known
   before trying. *)
fun module_writer_supported tc =
  file_exists (Path.concat (#holdir tc, "tools-poly/poly/theory_modules.ML")) andalso
  not (path_exists (Path.concat (module_store tc, module_store_unsupported)))

(* A deps heap entry's `missing=` line: how many of the modules its cone
   expects the heap doesn't load, when its publisher knew.  Readers before
   it take only `blob=` lines. *)
fun heap_entry_missing text = Option.mapPartial Int.fromString (metadata_value "missing" (metadata_lines text))

(* A deps heap entry saved short of its cone's modules: one that lacks
   module_writer_min_missing or more, or, for a toolchain that writes
   modules (MODULES), one that loads none and doesn't say, as published
   before entries said.  A host whose store has since got the modules
   saves a heap that loads them, and replaces it. *)
fun short_heap_entry modules text =
  case heap_entry_missing text of
      SOME n => n >= module_writer_min_missing ()
    | NONE => modules andalso not (List.exists (fn (role, _, _) => role = "module") (shared_manifest_entries text))

(* Which of a theory's checkpoints are published on a heap, most recently
   used first, so that a restore probes those rather than every boundary
   of the script, most of which no build saved.  Only a hint: a listed
   checkpoint is validated as any other, and one it doesn't list isn't
   probed.  Theories can share a heap, so the theory is in the key. *)
val shared_index_header = "holbuild-shared-checkpoint-index-v1"
val shared_index_limit = 1024

fun shared_index_key heap_key (action : theory_action) =
  HolbuildHash.string_sha256
    (String.concat [shared_index_header, "\nheap=", heap_key, "\npackage=", #package action,
                    "\npath=", #relative_path action, "\n"])

fun shared_index_text keys =
  String.concat (shared_index_header ^ "\n" :: map (fn key => "checkpoint=" ^ key ^ "\n") keys)

(* NONE for an entry of another format, which a restore treats as no index. *)
fun shared_index_keys text =
  case String.tokens (fn c => c = #"\n") text of
      header :: lines =>
        if header <> shared_index_header then NONE
        else SOME (List.mapPartial (fn line => if String.isPrefix "checkpoint=" line
                                               then SOME (String.extract (line, 11, NONE)) else NONE)
                                   lines)
    | [] => NONE

(* A failed prefix saved with no deps heap under it, by a theory that saves
   none (checkpoint_policy), is a chain of states ending at the toolchain's
   base state.  It is published once per theory, the theory's latest, and
   looked for only when no deps heap is published: then nothing else is. *)
val shared_standalone_header = "holbuild-shared-failed-prefix-v1"

fun shared_standalone_key heap_key (action : theory_action) =
  HolbuildHash.string_sha256
    (String.concat [shared_standalone_header, "\nheap=", heap_key, "\npackage=", #package action,
                    "\npath=", #relative_path action, "\n"])

(* A worker's own record of the failed prefix it last left for a theory on
   a heap, in the heap's store family (so evicted with it), named by the
   theory's index key.  exec-action --last-host tries it before the remote
   index and candidates; it names the blobs of the prefix's chain, which
   the restore checks as it does a remote entry's. *)
val local_record_header = "holbuild-local-prefix-record-v1"
(* A record of a prefix staged and not yet uploaded, which releases that
   predate staging refuse: they would take its blobs as in the cache. *)
val local_staged_record_header = "holbuild-local-staged-prefix-record-v1"

fun local_record_path store heap record_key =
  Path.concat (Path.concat (Path.concat (store, heap), "records"), record_key)

(* Byte 0 protects selection while an early failure saves its prefix.
   Byte 1 orders uploads. Older drivers lock the whole file for uploads. *)
fun local_record_lock_path store heap record_key =
  Path.concat (Path.concat (Path.concat (store, heap), "record-locks"), record_key)

fun record_lock_range fd byte ltype =
  ignore (Posix.IO.setlk (fd, Posix.IO.FLock.flock
    {ltype = ltype, whence = Posix.IO.SEEK_SET, start = byte, len = 1, pid = NONE}))

(* Closing any descriptor of an fcntl lock file drops every range this
   process holds on it. Reuse its descriptor through selection and upload. *)
fun record_locks cancelled =
  let
    fun check_cancelled () =
      if !cancelled then raise ActionFailed (UnavailableFailure, "interrupted") else ()
    val record_fds = ref []
    fun acquire_record path byte ltype wait =
      let
        val fd =
          case List.find (fn (name, _) => name = path) (!record_fds) of
              SOME (_, fd) => fd
            | NONE =>
                let
                  val _ = ensure_parent path
                  val fd = HolbuildFileLock.open_lock_file path
                in
                  HolbuildFileLock.set_close_on_exec fd;
                  record_fds := (path, fd) :: !record_fds;
                  fd
                end
        val follower = byte = 0 andalso ltype = Posix.IO.F_RDLCK
        fun lock warned =
          (if follower then check_cancelled () else ();
           record_lock_range fd byte ltype;
           SOME (fn () => record_lock_range fd byte Posix.IO.F_UNLCK))
          handle OS.SysErr (_, SOME err) =>
            if wait andalso not (!cancelled) andalso
               (err = Posix.Error.acces orelse err = Posix.Error.again orelse err = Posix.Error.intr)
            then
              (if follower andalso not warned then
                 HolbuildStatus.message_stdout "holbuild resume: waiting for this host's failed prefix\n"
               else ();
               ignore (Posix.Process.sleep (Time.fromMilliseconds 1));
               lock true)
            else (if follower then check_cancelled () else (); NONE)
      in lock false end
      handle OS.SysErr _ => NONE
  in
    {acquire = acquire_record, close = fn () => List.app (HolbuildFileLock.close_fd o #2) (!record_fds)}
  end

fun with_record_range acquire path byte ltype wait f =
  case acquire path byte ltype wait of
      NONE => NONE
    | SOME release => (SOME (f ()) before release ()) handle e => (release (); raise e)

(* The lock held only while a record is checked and written or removed:
   staging takes it without waiting for an upload. *)
fun local_record_write_lock_path store heap record_key =
  local_record_lock_path store heap record_key ^ ".write"

(* SOME (F ()) under the lock at PATH; NONE, without running F, if the
   lock can't be taken. *)
fun under_lock path f =
  case (SOME (HolbuildFileLock.acquire_exclusive_path_wait {path = path}) handle _ => NONE) of
      NONE => NONE
    | SOME lock =>
        (SOME (f ()) before HolbuildFileLock.release lock)
        handle e => (HolbuildFileLock.release lock; raise e)

(* Removes the record at PATH only while it still reads TEXT: another slot
   may have written a later record since TEXT was read.  Under the record's
   write lock, which every writer holds. *)
fun remove_record_if_unchanged path text =
  if ((read_text path = text) handle _ => false) then remove_file path else ()

(* The name of a host's failed-prefix record for INDEX_KEY: one per client
   CHECKOUT (exec-action --checkout), so that checkouts building the same
   theory each keep their own; one per INDEX_KEY without one. *)
fun local_record_key index_key NONE = index_key
  | local_record_key index_key (SOME checkout) =
      HolbuildHash.string_sha256 (index_key ^ "\ncheckout=" ^ checkout ^ "\n")

(* ATTEMPT: the exec-action that staged the prefix for an upload after its
   result (StageOnly), which uploads it only while the record still names
   it; NONE for a prefix the cache already took.  RUN: when the writing run
   started (run_stamp). *)
fun local_record_text {theory, deps, root, heap, key, attempt, run} entries =
  String.concat
    [case attempt of SOME _ => local_staged_record_header | NONE => local_record_header,
     "\ntheory=", theory, "\ndeps=", deps, "\nroot=", root, "\nheap=", heap,
     "\nkind=failed_prefix\nkey=", key, "\nrun=", run, "\n",
     case attempt of SOME a => "attempt=" ^ a ^ "\n" | NONE => "",
     String.concat (map shared_manifest_blob_line (List.filter (fn (role, _, _) => role <> "heap") entries))]

(* THEORY: the action's theory as its batch names it, package:Theory, for
   the worker's log lines (shared_heap_line). *)
type shared_context =
  {store : string, checkpoint_root : string, heap_key : string, index_key : string, record_key : string,
   standalone_key : string,
   base_state : string, deps_key : string, deps_loaded : string, requested_timeout : real option,
   candidates : shared_candidate list, module_store : string, modules : bool, heap_only : bool,
   theory : string}

(* A worker log line saying what became of the deps heap under HEAP_KEY
   when THEORY looked it up or published it (WHAT), and the result: so a
   miss joins on the key to the publish, or its absence, before it. *)
fun shared_heap_line what theory heap_key result =
  HolbuildStatus.message_stdout
    (String.concat ["holbuild shared-heap ", what, " theory=", theory, " heap=", heap_key, " result=", result, "\n"])

(* HEAP_ONLY (exec-action --share-deps-heap): the deps heap is shared, and
   no checkpoint the script saved: a script checkpoint's state, a failed
   prefix's above all, may hold what code outside its key did. *)
fun shared_context heap_only checkout cache checkpoint_root tc root policy (action : theory_action) checkpoints
    : shared_context =
  let
    val base = action_checkpoint_base checkpoint_root action
    val heap_key = shared_heap_key tc root action
    val index_key = shared_index_key heap_key action
  in
    {store = share_store cache, checkpoint_root = checkpoint_root,
     heap_key = heap_key, index_key = index_key, record_key = local_record_key index_key checkout,
     standalone_key = shared_standalone_key heap_key action,
     base_state = FS.fullPath (HolbuildToolchain.base_state tc),
     deps_key = #deps_key action,
     deps_loaded = deps_loaded_path base (#deps_key action),
     requested_timeout = tactic_timeout policy,
     candidates = if heap_only then [] else shared_candidates policy base checkpoints,
     module_store = module_store tc, modules = module_writer_supported tc, heap_only = heap_only,
     theory = #package action ^ ":" ^ #logical action}
  end

fun heap_parent_ok base_state heap =
  case saved_parent heap of
      SOME parent => (FS.fullPath parent = base_state handle OS.SysErr _ => false)
    | NONE => false

fun shared_heap_parent_ok ({deps_loaded, base_state, ...} : shared_context) = heap_parent_ok base_state deps_loaded

fun tree_relative root path =
  if String.isPrefix (root ^ "/") path then SOME (String.extract(path, size root + 1, NONE)) else NONE

fun tree_path root rel =
  if rel = "" orelse escapes rel then raise Error ("shared checkpoint path leaves the checkpoint tree: " ^ rel)
  else Path.concat(root, rel)

(* The files restored, with their SHA-256s, and the heap they are on; and
   the entries found naming blobs the cache no longer holds, with those
   blobs, which the publish replaces. *)
(* POISONED: the entry of a heap given up because its modules could not be
   verified, which the publish replaces unless it changed.
   ENTRY: the entry of the heap restored.
   PREFIX: the failed prefix restored on it, by its key, with the entries
   naming its chain, which the publish records (local_record_path). *)
type shared_restore =
  {heap : string option, files : (string * string) list, stale : string list, missing : string list,
   poisoned : string option, entry : string option,
   prefix : {key : string, entries : (string * string * string) list} option}

val nothing_restored : shared_restore =
  {heap = NONE, files = [], stale = [], missing = [], poisoned = NONE, entry = NONE, prefix = NONE}

(* A module file, against the heap entry's digest and the heap's id. *)
datatype heap_module_state = ModuleMatches | ModuleWrong | ModulePoisoned

(* The module files of a store this host hashed, with their stat, in
   HolbuildStatCache's format keyed by file name. *)
val module_store_verified = ".verified-modules"

(* The SHA-256 of the module files of STORE (HASH), read again only when a
   file's stat differs from the one recorded when this host last hashed it;
   each file read counts one rstmodhashn.  git's index scheme, as for the
   action manifests' stats: a stat is recorded only when taken before the
   read, equal after it, and older than this record's start by more than a
   second, so a file replaced or rewritten since shows in its stat.  SAVE
   writes back what HASH recorded; a damaged record only means the files
   are hashed again. *)
fun module_hash_record store =
  let
    val record = Path.concat (store, module_store_verified)
    val start_ns = Time.toNanoseconds (Time.now ())
    val known = ref (NONE : (string, HolbuildStatCache.entry) Binarymap.dict option)
    val changed = ref false
    val mutex = Mutex.mutex ()
    fun locked f =
      (Mutex.lock mutex;
       (f () before Mutex.unlock mutex)
       handle e => (Mutex.unlock mutex; raise e))
    fun entries () =
      case !known of
          SOME entries => entries
        | NONE =>
            let val entries = !(#entries (HolbuildStatCache.load {path = record}))
                              handle Overflow => HolbuildStatCache.empty_entries ()
            in known := SOME entries; entries end
    fun read path =
      (add_restore_step "rstmodhashn" 1; HolbuildHash.file_sha256 path)
    fun rehash path ident =
      let val sha = read path
      in
        case HolbuildStatCache.stat_ident path of
            SOME after =>
              if HolbuildStatCache.same_ident (ident, after) andalso not (HolbuildPlanRecord.racy_at start_ns ident)
              then locked (fn () => (known := SOME (Binarymap.insert (entries (), Path.file path, (ident, sha)));
                                     changed := true))
              else ()
          | NONE => ();
        sha
      end
    fun hash path =
      case HolbuildStatCache.stat_ident path of
          NONE => read path
        | SOME ident =>
            case locked (fn () => Binarymap.peek (entries (), Path.file path)) of
                SOME (recorded, sha) => if HolbuildStatCache.same_ident (recorded, ident) then sha else rehash path ident
              | NONE => rehash path ident
    fun save () =
      if not (!changed) then ()
      else
        (HolbuildStatCache.write_text_atomically record
           (HolbuildStatCache.version ^ "\n" ^
            String.concat (map HolbuildStatCache.entry_line (Binarymap.listItems (entries ()))));
         changed := false)
        handle OS.SysErr _ => () | IO.Io _ => ()
  in
    {hash = hash, save = save}
  end

(* Before the run: the latest checkpoint the cache holds for this source,
   else the heap, placed in the action's checkpoint tree, which is empty. *)
(* With RESUMES false the run saves every boundary itself, so only the heap
   is restored: a linked checkpoint would sit where it saves. *)
(* FETCH_MODULES installs (digest, filename, id) triples from the heap
   entry into this host's module store, and returns the files whose blob
   has another id and the digests of the blobs the cache has lost.
   DECLINES says whether the run leaves the published heap and its
   checkpoints, to preload afresh (declines_short_heap); on a short heap
   whose checkpoint index lists a failed prefix ahead of any deeper
   checkpoint, it is asked only when no such failed prefix restores.
   LAST_HOST (exec-action --last-host): this host ran the theory's latest
   action that saved checkpoints, so its own record of the failed prefix
   it left (local_record_path) is tried first; only read with
   RECORD_READ_ONLY. *)
fun restore_shared_checkpoints acquire_record remote (ctx as {store, checkpoint_root, heap_key, index_key, standalone_key, base_state,
                                              deps_key, deps_loaded, module_store,
                                              requested_timeout, candidates, theory, ...} : shared_context) resumes
                               last_host record_read_only fetch_modules declines =
  let
    (* What the lookup of the deps heap found (shared_heap_line). *)
    val lookup = ref "miss"
    val stale = ref ([] : string list)
    val missing = ref ([] : string list)
    val heap_entry = ref (NONE : string option)
    val heap_rechecked = ref false
    val poisoned = ref (NONE : string option)
    val restored_prefix = ref (NONE : {key : string, entries : (string * string * string) list} option)
    exception RefreshHeap of string option
    (* Each entry read from the remote cache counts one rstgetn. *)
    fun remote_read f = (add_restore_step "rstgetn" 1; f ())
    fun missing_blob key sha =
      (warn ("the cache lost blob " ^ sha ^ " of shared entry " ^ key);
       stale := key :: !stale; missing := sha :: !missing)
    val no_files = {heap = NONE, files = []}
    fun wipe () = remove_tree checkpoint_root
    fun place heap (sha, dst) = place_shared_blob remote store heap {sha = sha, dst = dst, save = true}
    (* States, failed prefixes' too, are linked: the run removes or renames
       over a state before saving its own (begin_replacement,
       advance_failed_prefix_checkpoint), never writing into it.  Sidecars
       are copies: a failed prefix's first save writes its .meta and .prefix
       in place. *)
    fun place_sidecar heap (sha, dst) = place_shared_blob remote store heap {sha = sha, dst = dst, save = false}
    fun heap_placed heap =
      (write_text (checkpoint_ok_path deps_loaded) (deps_checkpoint_ok_text deps_key);
       touch_dir (Path.concat(store, heap)))
    fun place_heap heap = (place heap (heap, deps_loaded); heap_placed heap)
    val heap_modules = ref (Redblackmap.mkDict String.compare : (string, string) Redblackmap.dict)
    fun add_digest (("module", sha, file), digests) =
          if not (heap_module_name file) then digests
          else
            (case Redblackmap.peek (digests, file) of
                 NONE => Redblackmap.insert (digests, file, sha)
               | SOME old => if old = sha then digests
                             else raise Error ("conflicting theory module digests for " ^ file))
      | add_digest (_, digests) = digests
    fun digest path =
      if Path.dir path = module_store then Redblackmap.peek (!heap_modules, Path.file path) else NONE
    val module_hashes = module_hash_record module_store
    (* A module at the right path may have been written on another host
       with a different ID. Match the blob recorded alongside the heap
       before attempting to load it.  A file of the entry's digest but
       another id proves the entry was published with a module its heap
       doesn't load; that is checked again on a link of its own, so a file
       replaced meanwhile never condemns the entry. *)
    fun module_state (id, path) =
      case digest path of
          NONE => ModuleWrong
        | SOME sha =>
            let
              fun observe file =
                if not (Posix.FileSys.ST.isReg (Posix.FileSys.lstat file)) then ModuleWrong
                else
                  case (module_file_id file, #hash module_hashes file = sha) of
                      (_, false) => ModuleWrong
                    | (NONE, true) => ModuleMatches
                    | (SOME found, true) => if found = id then ModuleMatches else ModulePoisoned
              (* The link changes the file's ctime, so it is hashed again
                 and not recorded. *)
              fun confirm () =
                let val link = store_temp path
                in
                  (Posix.FileSys.link {old = path, new = link}; observe link before remove_file link)
                  handle e => (remove_file link; raise e)
                end
            in
              case observe path of
                  ModulePoisoned => confirm ()
                | state => state
            end
            handle OS.SysErr _ => ModuleWrong | IO.Io _ => ModuleWrong
    (* The time checking the modules the heap loads (rstmodhash); each
       file hashed counts one rstmodhashn. *)
    fun module_states modules =
      let val checks = map (fn module => (module, ref ModuleWrong)) modules
      in
        restore_step "rstmodhash" (fn () =>
          (transfer_all (fn (module, state) => state := module_state module) checks;
           #save module_hashes ()));
        map (fn (module, state) => (module, !state)) checks
      end
    fun in_state state checks = List.mapPartial (fn (module, s) => if s = state then SOME module else NONE) checks
    val modules_ok = ref (NONE : bool option)
    fun drop_heap why module =
      (poisoned := !heap_entry; add_restore_step "rstmoddropn" 1; warn (why ^ ": " ^ module); false)
    fun drop_poisoned module =
      drop_heap "the shared deps-loaded heap's entry names a theory module of another id" module
    (* The heap entry may have changed while we checked its modules.
       Recheck once before acting on a module of another ID. *)
    fun refresh_heap_on_mismatch checks =
      if !heap_rechecked orelse List.all (fn (_, state) => state = ModuleMatches) checks then ()
      else
        let
          val fresh = restore_step "rstprobe" (fn () =>
            HolbuildRemoteCache.required (fn () => remote_read (fn () => read_heap_entry remote heap_key)))
          val _ = heap_rechecked := true
        in
          if fresh = !heap_entry then () else raise RefreshHeap fresh
        end
    fun heap_modules_ok () =
      case !modules_ok of
          SOME ok => ok
        | NONE =>
            let
              val checks = module_states (saved_module_ids deps_loaded)
              val _ = refresh_heap_on_mismatch checks
              val ok =
                case (in_state ModulePoisoned checks, in_state ModuleWrong checks) of
                    ((_, path) :: _, _) => drop_poisoned path
                  | ([], []) => true
                  | ([], wrong) =>
                      let
                        fun want (id, path) = Option.map (fn sha => (sha, Path.file path, id)) (digest path)
                        val {other_ids, lost} =
                          restore_step "rstmodfetch" (fn () => fetch_modules (List.mapPartial want wrong))
                        val _ =
                          List.app (fn sha => warn ("the cache lost blob " ^ sha ^ " of shared entry " ^ heap_key))
                                   lost
                        val rechecked = module_states wrong
                        val still = in_state ModuleWrong rechecked
                        val fetched = length wrong - length still - length (in_state ModulePoisoned rechecked)
                      in
                        add_restore_step "rstmodn" (LargeInt.fromInt fetched);
                        case (other_ids, in_state ModulePoisoned rechecked, still) of
                            (file :: _, _, _) => drop_poisoned file
                          | ([], (_, path) :: _, _) => drop_poisoned path
                          | ([], [], []) => true
                          | ([], [], (_, path) :: _) =>
                              drop_heap "the shared deps-loaded heap needs a missing or unverifiable theory module" path
                      end
            in
              modules_ok := SOME ok;
              ok
            end
    (* Once the heap is given up for a module, no candidate on it is tried
       or counted: the run preloads afresh. *)
    fun modules_given_up () = !modules_ok = SOME false
    fun single role entries =
      case List.filter (fn (r, _, _) => r = role) entries of
          [(_, sha, arg)] => (sha, arg)
        | _ => raise Error ("shared checkpoint manifest needs one " ^ role)
    fun is_base_state path = (FS.fullPath path = base_state handle OS.SysErr _ => false)
    (* Each file's recorded parent is the next one down the chain, to the
       deps heap, or with no heap to the base state. *)
    fun chain_ok heap paths =
      case paths of
          [] => true
        | [last] =>
            (case (heap, saved_parent last) of
                 (SOME _, parent) => parent = SOME deps_loaded
               | (NONE, SOME parent) => is_base_state parent
               | (NONE, NONE) => false)
        | p :: (rest as q :: _) => saved_parent p = SOME q andalso chain_ok heap rest
    (* A checkpoint is chained to the heap its manifest names, so only those
       on the heap now published under heap_key are restored. *)
    fun candidate_key (c : shared_candidate) = shared_checkpoint_key heap_key (#kind c) (#key c)
    (* Places checkpoint C and the chain its manifest ENTRIES name under it:
       on HEAP, or with none on the base state, the chain's lowest file then
       naming its store family. *)
    fun restore_chain key heap (c : shared_candidate) entries =
      let
        val (leaf, leaf_rel) = single "leaf" entries
        val _ = if tree_path checkpoint_root leaf_rel = #path c then ()
                else raise Error "shared checkpoint manifest names another checkpoint"
        val spine =
          List.mapPartial (fn ("spine", sha, rel) => SOME (sha, tree_path checkpoint_root rel) | _ => NONE)
                          entries
        (* The spine's own records, so that a retry after HOL rejects
           the leaf resumes from the checkpoint under it. *)
        val spine_sidecars =
          List.mapPartial
            (fn ("spine-sidecar", sha, rel) =>
                  let val path = tree_path checkpoint_root rel
                  in
                    if List.exists (fn (_, p) => List.exists (fn suffix => path = p ^ suffix)
                                                             shared_sidecar_suffixes)
                                   spine
                    then SOME (sha, path)
                    else raise Error ("unexpected shared checkpoint sidecar " ^ rel)
                  end
              | _ => NONE)
            entries
        val sidecars =
          List.mapPartial
            (fn ("sidecar", sha, suffix) =>
                  if List.exists (fn s => s = suffix) (#sidecars c) then SOME (sha, #path c ^ suffix)
                  else raise Error ("unexpected shared checkpoint sidecar " ^ suffix)
              | _ => NONE)
            entries
        val family = case (heap, spine) of
                         (SOME heap, _) => heap
                       | (NONE, (bottom, _) :: _) => bottom
                       | (NONE, []) => leaf
        val heap_files = case heap of SOME heap => [(heap, deps_loaded)] | NONE => []
        val restored = heap_files @ spine @ spine_sidecars @ ((leaf, #path c) :: sidecars)
      in
        (* The small .ok first: a checkpoint with a laxer timeout than
           requested is skipped before its chain is fetched. *)
        (restore_step "rstplace" (fn () => List.app (place_sidecar family) sidecars);
        if not (checkpoint_timeout_satisfies requested_timeout (#path c)) then (wipe (); NONE)
        else
          (restore_step "rstplace" (fn () =>
             (transfer_all (fn (placer, file) => placer family file)
                (map (fn file => (place, file)) (heap_files @ spine @ [(leaf, #path c)]) @
                 map (fn f => (place_sidecar, f)) spine_sidecars);
              Option.app heap_placed heap));
           if (not (Option.isSome heap) orelse shared_heap_parent_ok ctx andalso heap_modules_ok ()) andalso
              chain_ok heap (#path c :: rev (map #2 spine)) andalso #accepts c () then
             (HolbuildStatus.message_stdout
                ("restored shared " ^ (if Option.isSome heap then "" else "standalone ") ^ #kind c ^
                 " checkpoint " ^ leaf_rel ^ "\n");
              HolbuildStatus.message_stdout
                ("holbuild resume: selected shared " ^ #kind c ^ " checkpoint " ^ key ^ "\n");
              if Option.isSome heap andalso #kind c = "failed_prefix" then
                restored_prefix := SOME {key = #key c, entries = entries}
              else ();
              SOME {heap = heap, files = map (fn (sha, path) => (path, sha)) restored})
           else (warn ("shared checkpoint failed validation: " ^ leaf_rel); wipe (); NONE)))
      end
    fun restore_entry key restore =
      restore ()
      handle e as RefreshHeap _ => raise e
           | MissingSharedBlob sha => (missing_blob key sha; wipe (); NONE)
           | e => (warn ("could not restore shared checkpoint: " ^ General.exnMessage e);
                   wipe (); NONE)
    (* A fetched manifest whose checkpoint isn't restored is a rejection. *)
    fun counting_rejection kind key restored =
      case restored of
          NONE =>
            (add_restore_step "rstrejectn" 1;
             HolbuildStatus.message_stdout
               ("holbuild resume: rejected shared " ^ kind ^ " checkpoint " ^ key ^ "\n");
             NONE)
        | SOME _ => restored
    fun try_candidate published_heap (c : shared_candidate, fetched) =
      case fetched of
          NONE => NONE
        | SOME action =>
          if modules_given_up () then NONE
          else
            let
              val restored =
                restore_entry (candidate_key c) (fn () =>
                  let
                    fun on_published {blobs = _, manifest} =
                      #1 (single "heap" (shared_manifest_entries manifest)) = published_heap
                    (* A cache in front of the store may still serve an entry
                       chained to a heap the store has since replaced, so the
                       store's own is asked for before the entry is rejected. *)
                    val current =
                      if on_published action then SOME action
                      else remote_read (fn () => HolbuildRemoteCache.revalidating (fn () =>
                             HolbuildRemoteCache.fetch_action remote (candidate_key c)))
                  in
                    case current of
                        SOME found =>
                          if not (on_published found) then NONE
                          else restore_chain (candidate_key c) (SOME published_heap) c
                                 (shared_manifest_entries (HolbuildRemoteCache.remember_action remote found))
                      | NONE => NONE
                  end)
            in
              if modules_given_up () then NONE else counting_rejection (#kind c) (candidate_key c) restored
            end
    (* The theory's standalone failed prefix: the failed-prefix candidate at
       the path its manifest names. *)
    fun try_standalone () =
      case restore_step "rstprobe" (fn () =>
             remote_read (fn () => HolbuildRemoteCache.revalidating (fn () =>
               HolbuildRemoteCache.fetch_action remote standalone_key))) of
          NONE => NONE
        | SOME action =>
            counting_rejection "standalone failed_prefix" standalone_key (restore_entry standalone_key (fn () =>
              let
                (* Only the manifest of a candidate it tries records its blobs
                   as present, as in first_window. *)
                val text = #manifest action
                val entries = shared_manifest_entries text
                val path = tree_path checkpoint_root (#2 (single "leaf" entries))
                val key = metadata_value "key" (metadata_lines text)
              in
                case List.find (fn c => #kind c = "failed_prefix" andalso #path c = path andalso key = SOME (#key c))
                               candidates of
                    SOME c => (ignore (HolbuildRemoteCache.remember_action remote action);
                               restore_chain standalone_key NONE c entries)
                  | NONE => NONE
              end))
    (* Fetch a window of manifests at once, then try them in order. Every
       fetch has ended before a window is tried, and only a manifest that is
       tried records its blobs as present. *)
    fun first_window heap candidates =
      case candidates of
          [] => NONE
        | _ => if modules_given_up () then NONE else
            let
              val n = Int.min (remote_probe_width, length candidates)
              val window = map (fn c => (c, ref NONE)) (List.take (candidates, n))
              val _ = restore_step "rstprobe" (fn () =>
                        parallel_all n (fn (c, fetched) =>
                                          let
                                            val fetch = fn () =>
                                              HolbuildRemoteCache.fetch_action remote (candidate_key c)
                                          in
                                            fetched := remote_read (fn () =>
                                              if #kind c = "failed_prefix" then
                                                HolbuildRemoteCache.revalidating fetch
                                              else fetch ())
                                          end)
                                       window)
            in
              case first_some (try_candidate heap) (map (fn (c, fetched) => (c, !fetched)) window) of
                  SOME restored => SOME restored
                | NONE => first_window heap (List.drop (candidates, n))
            end
    (* Without an index (a heap published before there were any) every
       candidate is probed.  Every build of the theory replaces the index,
       so the cache is asked to check its copy: one in front of the store
       may still hold an index from before the last build's publish.  Also
       says whether an index was read. *)
    fun listed [] = ([], false)
      | listed candidates =
          let val count = Int.toString (length candidates)
          in
            case Option.mapPartial (shared_index_keys o #manifest)
                                   (restore_step "rstprobe" (fn () =>
                                      remote_read (fn () => HolbuildRemoteCache.revalidating (fn () =>
                                        HolbuildRemoteCache.fetch_action remote index_key)))) of
                NONE =>
                  (add_restore_step "rstindexn" 0;
                   HolbuildStatus.message_stdout
                     ("no shared checkpoint index: probing all " ^ count ^ " candidates\n");
                   (candidates, false))
              | SOME keys =>
                  let
                    val _ = add_restore_step "rstindexn" 1
                    val published = Redblackset.addList (Redblackset.empty String.compare, keys)
                    val kept = List.filter (fn c => Redblackset.member (published, candidate_key c)) candidates
                  in
                    HolbuildStatus.message_stdout
                      ("shared checkpoint index lists " ^ Int.toString (length kept) ^ " of " ^ count ^
                       " candidates\n");
                    (kept, true)
                  end
          end
    fun try_heap heap =
      (restore_step "rstplace" (fn () => place_heap heap);
       if shared_heap_parent_ok ctx andalso deps_checkpoint_exists deps_loaded deps_key andalso heap_modules_ok () then
         (HolbuildStatus.message_stdout "restored shared deps-loaded heap\n";
          {heap = SOME heap, files = [(deps_loaded, heap)]})
       else (lookup := "stale"; warn "shared deps-loaded heap failed validation"; wipe (); no_files))
      handle e as RefreshHeap _ => raise e
           | MissingSharedBlob sha => (lookup := "stale"; missing_blob heap_key sha; wipe (); no_files)
           | e => (lookup := (case e of HolbuildRemoteCache.Unavailable _ => "unavailable" | _ => "stale");
                   warn ("could not restore the shared heap: " ^ General.exnMessage e);
                   wipe (); no_files)
    (* Without a usable heap, a theory that saves none (not a target) may
       have published a failed prefix of its own. *)
    fun or_standalone (restored as {files = [], ...}) =
          (case (if resumes andalso not (#heap_only ctx) then try_standalone () else NONE) of
               SOME standalone => standalone
             | NONE => restored)
      | or_standalone restored = restored
    (* This host's record of the failed prefix it left on HEAP, checked as a
       remote entry is; a lost blob is fetched, as for one.  A record that
       doesn't restore is deleted and counted, and says nothing about any
       remote entry.  A run that saves no checkpoints (RECORD_READ_ONLY)
       only reads it: one it refuses stays for the checks that save, and
       is counted apart (rstlocalrorejn). *)
    fun restore_record heap text =
      let
        val path = local_record_path store heap (#record_key ctx)
        (* A refused record goes only under its lock, so no upload checking
           the record meanwhile finds it gone: while one holds the lock, it
           stays for the next check. *)
        fun remove_refused heap text =
          ignore (with_record_range acquire_record (local_record_lock_path store heap (#record_key ctx))
            1 Posix.IO.F_WRLCK false (fn () =>
              under_lock (local_record_write_lock_path store heap (#record_key ctx)) (fn () =>
                remove_record_if_unchanged path text)))
        (* CODE says why in phase-ms (rstlocalrejwhy): 1 the record is of
           another theory, deps, root or heap, or doesn't parse; 2 its key
           is none of this action's failed prefixes; 3 it didn't restore. *)
        fun refuse key code why =
          (wipe ();
           if record_read_only then add_restore_step "rstlocalrorejn" 1
           else (Option.app (remove_refused heap) text; add_restore_step "rstlocalrejn" 1);
           add_restore_step "rstlocalrejwhy" code;
           HolbuildStatus.message_stdout
             ("holbuild resume: refused local failed_prefix record " ^ key ^ ": " ^ why ^ "\n");
           NONE)
      in
        case text of
            NONE => (add_restore_step "rstlocalmissn" 1; NONE)
          | SOME text =>
              let
                val lines = metadata_lines text
                fun field name = metadata_value name lines
                val key = getOpt (field "key", "?")
                val fits =
                  (List.take (lines, 1) = [local_record_header] orelse
                   List.take (lines, 1) = [local_staged_record_header]) andalso
                  field "theory" = SOME theory andalso field "deps" = SOME deps_key andalso
                  field "root" = SOME checkpoint_root andalso field "heap" = SOME heap andalso
                  field "kind" = SOME "failed_prefix"
                  handle Subscript => false
                val candidate =
                  if fits then List.find (fn c => #kind c = "failed_prefix" andalso SOME (#key c) = field "key")
                                         candidates
                  else NONE
              in
                case candidate of
                    NONE => if fits then refuse key 2 "not this action's" else refuse key 1 "not this action's"
                  | SOME c =>
                      let
                        val restored =
                          restore_chain (candidate_key c) (SOME heap) c (shared_manifest_entries text)
                          handle e as RefreshHeap _ => raise e
                               | e => (warn ("could not restore the local failed prefix record: " ^
                                             General.exnMessage e);
                                       wipe (); NONE)
                      in
                        if modules_given_up () then NONE
                        else
                          case restored of
                              NONE => refuse key 3 "failed validation"
                            | SOME found =>
                                (record_blobs := map #2 (List.filter (fn (_, sha) => sha <> heap) (#files found));
                                 record_attempt := field "attempt";
                                 add_restore_step "rstlocaln" 1;
                                 HolbuildStatus.message_stdout
                                   ("holbuild resume: restored local failed_prefix record " ^ key ^ "\n");
                                 SOME found)
                      end
              end
      end
    fun try_record heap =
      let
        val _ = lease_store_family store heap
        fun read () = SOME (read_text (local_record_path store heap (#record_key ctx))) handle _ => NONE
        val text = Option.join (with_record_range acquire_record (local_record_lock_path store heap (#record_key ctx))
                     0 Posix.IO.F_RDLCK true read)
      in
        (* The family lease keeps the immutable blobs available once the
           record has been selected. Validation can involve cache reads. *)
        test_pause "HOLBUILD_TEST_PREFIX_SELECTED_PAUSE";
        restore_record heap text
      end
      handle OS.SysErr _ => NONE
    fun restore_heap text =
      (heap_entry := SOME text;
       case (let val entries = shared_manifest_entries text
             in
               heap_modules := List.foldl add_digest (Redblackmap.mkDict String.compare) entries;
               SOME (#1 (single "heap" entries))
             end
             handle e => (lookup := "stale";
                          warn ("could not restore the shared heap: " ^ General.exnMessage e); NONE)) of
           NONE => no_files
         | SOME heap =>
             case (if last_host andalso resumes andalso not (#heap_only ctx) then try_record heap else NONE) of
                 SOME restored => restored
               | NONE =>
             if modules_given_up () then (lookup := "stale"; no_files) else
             let
               fun given_up () = (lookup := "stale"; no_files)
               fun declined () = declines {key = heap_key, heap = heap, entry = text}
               fun rest resumable =
                 case first_window heap resumable of
                     SOME restored => restored
                   | NONE => if modules_given_up () then given_up () else try_heap heap
               fun leading_prefixes (c :: cs) =
                     if #kind c = "failed_prefix"
                     then let val (prefixes, others) = leading_prefixes cs in (c :: prefixes, others) end
                     else ([], c :: cs)
                 | leading_prefixes [] = ([], [])
               (* An edit's failed prefix that the index lists ahead of any
                  deeper checkpoint, on a short heap, resumes before the
                  decline is judged: a decline would replay the theory. *)
               val short_listed =
                 if resumes andalso short_heap_entry false text then SOME (listed candidates) else NONE
               val (prefixes, others) =
                 case short_listed of
                     SOME (listed_candidates, true) => leading_prefixes listed_candidates
                   | SOME (listed_candidates, false) => ([], listed_candidates)
                   | NONE => ([], [])
             in
               if null prefixes then
                 if declined () then (lookup := "declined"; no_files)
                 else rest (if Option.isSome short_listed then others
                            else if resumes then #1 (listed candidates) else [])
               else
                 case first_window heap prefixes of
                     SOME restored => restored
                   | NONE =>
                       if modules_given_up () then given_up ()
                       else if declined () then (lookup := "declined"; no_files)
                       else rest others
             end)
      handle RefreshHeap fresh =>
        (wipe ();
         case fresh of
             NONE => (lookup := "stale"; no_files)
           | SOME text => restore_heap text)
    (* No other checkpoint is published without its heap. *)
    val initial =
      case restore_step "rstprobe" (fn () => remote_read (fn () => read_heap_entry remote heap_key)) of
          NONE =>
            let
              val (heap, verdict) = restore_step "rstwait" (fn () =>
                await_shared_heap remote_read remote heap_key (Time.+ (Time.now (), shared_heap_wait)))
              val _ = lookup := verdict
            in
              heap
            end
        | found => (lookup := "hit"; found)
    val {heap, files} = or_standalone (case initial of NONE => no_files | SOME entry => restore_heap entry)
  in
    shared_heap_line "lookup" theory heap_key (!lookup);
    {heap = heap, files = files, stale = !stale, missing = !missing, poisoned = !poisoned,
     entry = if Option.isSome heap then !heap_entry else NONE,
     prefix = if Option.isSome heap then !restored_prefix else NONE}
  end
  handle e as ActionFailed _ => raise e
       | e => (warn ("shared checkpoint restore failed: " ^ General.exnMessage e);
               shared_heap_line "lookup" (#theory ctx) (#heap_key ctx)
                 (case e of HolbuildRemoteCache.Unavailable _ => "unavailable" | _ => "error");
               remove_tree (#checkpoint_root ctx); nothing_restored)

(* When a failed action's checkpoints go out (exec-action
   --answer-before-upload).  PublishNow: all at once, as for any other
   action.  StageOnly ATTEMPT, before the result of a failure on a heap it
   restored: the newest failed prefix, with its chain and sidecars, only
   into this host's store and record (naming ATTEMPT), so that the next
   check here resumes from it before it is uploaded.  PublishStaged
   ATTEMPT, after the result: under the record's lock, what PublishNow
   publishes but the record, unless the record names a later attempt by
   then, whose upload replaces the same entries.  PublishNow on a heap it
   restored takes that lock too. *)
datatype publish_mode = PublishNow | StageOnly of string | PublishStaged of string

(* After the run, successful or not (FAILED): the heap if this run saved
   it, then, if the heap under them is the published one, the new
   checkpoints, and this host's record of the failed prefix it leaves.
   CAPTURED: how many of its cone's expected modules the heap this run's
   preload saved doesn't load, and how many the cone expects, when known. *)
fun publish_shared_checkpoints acquire_record remote (ctx as {store, checkpoint_root, heap_key, index_key, standalone_key, base_state,
                                              deps_key, deps_loaded, candidates, module_store, ...} : shared_context)
                               ({heap = restored_heap, files = restored, stale, missing, poisoned, prefix, ...} : shared_restore)
                               (captured : {missing : int, cone : int} option) failed mode =
  let
    (* What became of the deps heap (shared_heap_line). *)
    val heap_verdict = ref "none"
    fun verdict v = heap_verdict := v
    fun member x xs = List.exists (fn y => y = x) xs
    (* Probes read in parallel. *)
    fun remote_read f =
      (Mutex.lock publish_remote_reads_mutex;
       publish_remote_reads := !publish_remote_reads + 1;
       Mutex.unlock publish_remote_reads_mutex;
       f ())
    (* An entry naming a blob the cache lost is replaced, as if absent. *)
    fun present key = not (member key stale) andalso Option.isSome (HolbuildRemoteCache.get_action remote key)
    (* So is a heap entry the restore could not verify, unless another
       worker has replaced it since; and a short one (short_heap_entry) by
       a heap that loads all but fewer than module_writer_min_missing of a
       cone expecting at least as many. *)
    val complete =
      case captured of
          SOME {missing, cone} => missing < module_writer_min_missing () andalso cone >= module_writer_min_missing ()
        | NONE => false
    (* A heap entry naming a blob the cache lost counts as absent only
       while the store's copy still names one: another worker may have
       replaced it since. *)
    fun names_lost text =
      List.exists (fn (_, sha, _) => member sha missing) (shared_manifest_entries text) handle Error _ => true
    fun heap_present () =
      let
        val lost = member heap_key stale
        fun read () = remote_read (fn () => read_heap_entry remote heap_key)
        val found =
          if Option.isSome poisoned then HolbuildRemoteCache.required read else read ()
      in
        case found of
            NONE => false
          | found as SOME text =>
              not (lost andalso names_lost text) andalso found <> poisoned andalso
              not (complete andalso (short_heap_entry (#modules ctx) text handle Error _ => false))
      end
    (* Every checkpoint's manifest names its whole spine, so the same files
       come up for each candidate; none changes while this runs.  A restored
       state still linked to the store is the blob it was restored from: the
       run could only read it, and only replace it with a file of its own. *)
    fun linked path =
      let val st = Posix.FileSys.lstat path
      in Posix.FileSys.ST.isLink st orelse Posix.FileSys.ST.nlink st > 1 end
      handle OS.SysErr _ => false
    val hashes =
      ref (List.foldl (fn ((path, sha), dict) => if linked path then Redblackmap.insert (dict, path, sha) else dict)
                      (Redblackmap.mkDict String.compare) restored)
    fun hash path =
      case Redblackmap.peek (!hashes, path) of
          SOME sha => sha
        | NONE =>
            let val sha = HolbuildHash.file_sha256 path
            in hashes := Redblackmap.insert (!hashes, path, sha); sha end
    val uploaded = ref (Redblackset.empty String.compare)
    (* has_blob knows only the blobs of the entries this process read. *)
    (* With the blobs a probe found the cache lacks since. *)
    val absent_blobs = ref missing
    val absent_mutex = Mutex.mutex ()
    fun needs_upload sha =
      not (Redblackset.member (!uploaded, sha) orelse
           HolbuildRemoteCache.has_blob remote sha andalso not (member sha (!absent_blobs)))
    fun put path sha =
      case HolbuildRemoteCache.publish_hashed_blob remote {hash = sha, src = path} of
          HolbuildCacheBackend.Published => ()
        | HolbuildCacheBackend.AlreadyPresent => ()
        | _ => raise Error ("could not upload " ^ path)
    (* Puts each missing blob once. A failed transfer must not prevent
       unrelated candidates from publishing their complete spines.  A blob
       restored from this host's record is asked for first: the action that
       left the record usually uploaded it, but may have failed to. *)
    fun upload_all pairs =
      let
        val pending =
          #2 (List.foldl (fn ((path, sha), (seen, kept)) =>
                             if Redblackset.member (seen, sha) orelse not (needs_upload sha) then (seen, kept)
                             else (Redblackset.add (seen, sha), (path, sha, ref false) :: kept))
                         (Redblackset.empty String.compare, []) pairs)
        (* A blob the cache confirms is remembered as one it holds, as a
           put one is, for the entries that name it.  The HEAD asks the
           cache to check with its store: a cache in front of it may still
           answer for a blob the store lost. *)
        fun confirm (path, sha, succeeded) =
          if member sha (!record_blobs) andalso
             (HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.blob_confirmed remote sha)
              handle HolbuildRemoteCache.Unavailable _ => false)
          then
            (HolbuildRemoteCache.remember_blob remote {sha256 = sha, size = Position.toString (FS.fileSize path)};
             succeeded := true)
            handle OS.SysErr _ => ()
          else ()
        val _ = parallel_all remote_probe_width confirm pending
        fun upload (path, sha, succeeded) =
          if !succeeded then ()
          else
            (put path sha; succeeded := true)
            handle e => warn ("could not publish shared checkpoint blob " ^ path ^ ": " ^ General.exnMessage e)
      in
        transfer_all upload (rev pending);
        uploaded := Redblackset.addList
          (!uploaded, List.mapPartial (fn (_, sha, succeeded) => if !succeeded then SOME sha else NONE) pending)
      end
    (* The child wrote the heap's module table, so it may name any file the
       worker can read: a heap naming one that isn't a module of this
       toolchain's store isn't published. *)
    fun modules_ok heap_file =
      case List.find (not o store_module_file module_store) (saved_modules heap_file) of
          NONE => true
        | SOME path =>
            (warn ("not publishing the shared deps-loaded heap: it loads " ^ path ^
                   ", outside the theory module store");
             false)
    (* A heap this run saved is published only where no other worker's is:
       checkpoints on a heap that lost are chained to bytes no other worker
       has, so they stay local.  HEAP_FILE is the parent's own copy of it,
       whose bytes are the ones checked and put. *)
    fun publish_heap_file heap_file sha =
      if not (heap_parent_ok base_state heap_file) orelse not (modules_ok heap_file) then (verdict "refused"; NONE)
      else
        let
          val claim_key = shared_heap_claim_key heap_key
          val owner = HolbuildTempPath.new_token ()
          fun now () = Time.toSeconds (Time.now ())
          fun read_claim () = remote_read (fn () => read_shared_heap_claim remote claim_key)
          fun write_claim text = HolbuildRemoteCache.publish_action remote {key = claim_key, text = text}
          fun claim_new () =
            let val text = shared_heap_claim_text owner (now ())
            in
              case write_claim text of
                  HolbuildCacheBackend.Published => SOME text
                | _ => NONE
            end
          fun claim () =
            case read_claim () of
                SOME text => if shared_heap_claim_active owner (now ()) text then NONE else claim_new ()
              | NONE => claim_new ()
          fun owns_claim text = HolbuildRemoteCache.required read_claim = SOME text
          (* Release also after failure so another worker can repair the heap. *)
          fun release text =
            (if owns_claim text then ignore (write_claim (shared_heap_claim_text owner 0)) else ())
            handle HolbuildRemoteCache.Unavailable _ => ()
          (* The theory modules the heap loads, as linked when the preload
             saved it. *)
          fun with_snapshot f =
            case !captured_heap_modules of
                SOME {modules, ...} => f modules
              | NONE => (verdict "refused";
                         warn "not publishing the shared deps-loaded heap: its theory modules weren't linked"; NONE)
          (* With the theory modules the heap loads, for the hosts that lack
             them (fetch_heap_modules). *)
          fun upload_modules claim_text modules =
            let
              val manifest =
                shared_manifest "holbuild-shared-heap-v1" NONE
                  (("heap", sha, "") :: map (fn (path, module) => ("module", module, Path.file path)) modules) ^
                (case captured of SOME {missing, ...} => "missing=" ^ Int.toString missing ^ "\n" | NONE => "")
              (* The host that wrote a module usually published it
                 (converge_modules), so only those the cache lacks are put.
                 Each is probed, even one named by an entry this run read:
                 the cache may have lost it since.  A cache that doesn't
                 answer leaves the module to be put.  Not a required read: a
                 dead node beside a 404 must give a miss, not a failure that
                 trips the breaker before the puts. *)
              fun probe (path, module) =
                if Redblackset.member (!uploaded, module) then ()
                else if (HolbuildRemoteCache.blob_present remote module
                         handle HolbuildRemoteCache.Unavailable _ => false)
                then HolbuildRemoteCache.remember_blob remote
                       {sha256 = module, size = Position.toString (FS.fileSize path)}
                else (Mutex.lock absent_mutex; absent_blobs := module :: !absent_blobs;
                      Mutex.unlock absent_mutex)
              val _ = parallel_all remote_probe_width probe modules
              val _ = upload_all ((heap_file, sha) :: modules)
            in
              if not (owns_claim claim_text) then (verdict "claim-lost"; NONE)
              else
                let
                  val _ =
                    case List.find (fn (_, blob) => needs_upload blob) ((heap_file, sha) :: modules) of
                        SOME (path, _) => raise Error ("could not upload " ^ path)
                      | NONE => ()
                  val _ = HolbuildRemoteCache.replace_action_everywhere remote {key = heap_key, text = manifest}
                in
                  if HolbuildRemoteCache.required (fn () => remote_read (fn () => read_heap_entry remote heap_key))
                     = SOME manifest then
                    (verdict "published"; store_add store sha {sha = sha, src = heap_file, save = true}; SOME sha)
                  else (verdict "failed"; NONE)
                end
            end
          fun upload claim_text =
            if heap_present () then (verdict "present"; NONE)
            else with_snapshot (fn snapshot =>
              case List.find (not o module_file_has_id) snapshot of
                  SOME (_, copy) =>
                    (verdict "refused";
                     warn ("not publishing the shared deps-loaded heap: its theory module " ^ Path.file copy ^
                           " was replaced by one of another id");
                     NONE)
                | NONE => upload_modules claim_text (map (fn (_, copy) => (copy, HolbuildHash.file_sha256 copy)) snapshot))
        in
          case claim () of
              SOME text => ((upload text before release text) handle e => (release text; raise e))
            | NONE =>
                (verdict "skipped-claimed";
                 HolbuildStatus.message_stdout "another worker is publishing the shared deps-loaded heap\n";
                 NONE)
        end
    fun publish_heap sha =
      if heap_present () then (verdict "present"; NONE)
      else
        let val copy = store_temp (store_path store sha sha)
        in
          (copy_binary deps_loaded copy;
           (if HolbuildHash.file_sha256 copy = sha then publish_heap_file copy sha
            else (verdict "refused"; warn "not publishing the shared deps-loaded heap: it changed while being published"; NONE))
           before remove_file copy)
          handle e => (remove_file copy; raise e)
        end
    fun publish_deps_heap () =
      if not (deps_checkpoint_exists deps_loaded deps_key) then NONE
      else
        let val current = hash deps_loaded
        in
          (* A restored heap Poly failed to load was replaced by this run's.
             A heap of this run's own is published only as its preload saved
             it, before the script ran (with_deps_heap_capture). *)
          if restored_heap = SOME current then (verdict "restored"; restored_heap)
          else if !captured_deps_heap = SOME current then publish_heap current
          else (verdict "refused"; warn "not publishing the shared deps-loaded heap: it isn't the one the preload saved"; NONE)
        end
        handle e => (verdict "failed"; raise e)
    fun was_restored path =
      List.exists (fn (p, sha) => p = path andalso (hash path = sha handle _ => false))
                  restored
    (* The checkpoints this build used go to the front of the index, so
       those every edit shares, early in the script, are the last to be
       dropped.  A heap published anew starts an index of its own: the
       checkpoints listed before are chained to the heap it replaced.  The
       index read is checked with the store, as in the restore's. *)
    fun update_index heap used =
      let
        val old =
          if SOME heap <> restored_heap then NONE
          else Option.mapPartial (shared_index_keys o #manifest)
                 (remote_read (fn () =>
                    HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.fetch_action remote index_key)))
        fun add (key, (seen, kept)) =
          if Redblackset.member (seen, key) then (seen, kept) else (Redblackset.add (seen, key), key :: kept)
        val merged = rev (#2 (List.foldl add (Redblackset.empty String.compare, []) (used @ getOpt (old, []))))
        val keys = if length merged > shared_index_limit then List.take (merged, shared_index_limit) else merged
      in
        if old = SOME keys then ()
        else ignore (HolbuildRemoteCache.replace_action_everywhere remote
                       {key = index_key, text = shared_index_text keys})
      end
      handle e => warn ("could not update the shared checkpoint index: " ^ General.exnMessage e)
    val spines = ref (Redblackmap.mkDict String.compare)
    (* The chain under PATH down to the deps heap, or with ON_BASE down to
       the base state, nearest first.  A run walks only one of the two (the
       base state's only without a deps heap), so the memo serves both.
       Shared tails make parent walking linear across valid candidates;
       each manifest still encodes its whole spine in the existing order. *)
    fun ancestors on_base path =
      let
        fun loop p n =
          case Redblackmap.peek (!spines, p) of
              SOME (depth, paths) => if n + depth <= 100000 then SOME (depth, paths) else NONE
            | NONE =>
                if n > 100000 then NONE
                else
                  let
                    val result =
                      case saved_parent p of
                          NONE => NONE
                        | SOME q =>
                            if q = deps_loaded then (if on_base then NONE else SOME (0, []))
                            else if on_base andalso (FS.fullPath q = base_state handle OS.SysErr _ => false) then
                              SOME (0, [])
                            else if Option.isSome (tree_relative checkpoint_root q) then
                              Option.map (fn (depth, paths) => (depth + 1, q :: paths)) (loop q (n + 1))
                            else NONE
                  in
                    case result of
                        NONE => NONE
                      | SOME spine => (spines := Redblackmap.insert (!spines, p, spine); result)
                  end
      in
        Option.map #2 (loop path 0)
      end
    (* A failed prefix's key doesn't say how far the prefix goes, so a run
       that resumed from the shared one and saved another in its place (it got
       further, or the restored one didn't validate) replaces the entry. *)
    fun replaces_restored path =
      List.exists (fn (p, sha) => p = path andalso (HolbuildHash.file_sha256 path <> sha handle _ => false))
                  restored
    fun warning (c : shared_candidate) e =
      warn ("could not publish shared checkpoint " ^ #path c ^ ": " ^ General.exnMessage e)
    (* A file restored unchanged from this host's record of a check that
       answered before its upload (record_attempt), which may never have
       reached the cache. *)
    fun from_staged_record path =
      Option.isSome (!record_attempt) andalso was_restored path andalso (member (hash path) (!record_blobs) handle _ => false)
    fun eligible (c : shared_candidate) =
      if checkpoint_exists (#path c) andalso (not (was_restored (#path c)) orelse from_staged_record (#path c)) andalso
         #accepts c ()
      then
        SOME (c, shared_checkpoint_key heap_key (#kind c) (#key c), ref false)
      else NONE
      handle e => (warning c e; NONE)
    (* Entries found to be replaced rather than added: a node may still
       hold the old one. *)
    val replaced = ref (Redblackset.empty String.compare)
    val replaced_mutex = Mutex.mutex ()
    fun replace key =
      (Mutex.lock replaced_mutex; replaced := Redblackset.add (!replaced, key); Mutex.unlock replaced_mutex; true)
    fun on_heap heap text =
      List.exists (fn (role, sha, _) => role = "heap" andalso sha = heap) (shared_manifest_entries text)
      handle _ => false
    (* While HEAP is the published heap, an entry chained to another, as
       one published before the heap entry was replaced, is never
       restored.  A run on a heap replaced since leaves the entries alone;
       the heap entry is read past any cache's stale copy, since a replaced
       short heap may still be served there. *)
    fun current heap =
      case remote_read (fn () =>
             HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.fetch_action remote heap_key)) of
          SOME action => on_heap heap (#manifest action)
        | NONE => false
    (* Whether the cache's entry of C's key is C, on HEAP, with every blob
       it names still there: an older prefix of the theorem has the same
       key, and a blob of the entry may have expired. *)
    fun prefix_in_cache heap (c : shared_candidate) =
      case remote_read (fn () =>
             HolbuildRemoteCache.revalidating (fn () =>
               HolbuildRemoteCache.fetch_action remote (shared_checkpoint_key heap_key (#kind c) (#key c)))) of
          SOME action =>
            let
              val entries = shared_manifest_entries (#manifest action) handle _ => []
              fun held (_, sha, _) =
                remote_read (fn () =>
                  HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.blob_confirmed remote sha))
            in
              on_heap heap (#manifest action) andalso
              List.exists (fn (role, sha, _) => role = "leaf" andalso sha = hash (#path c)) entries andalso
              List.all held entries
            end
        | NONE => false
    fun probe heap (c, key, absent) =
      (* Presence alone must not mark an un-restored entry's blobs as known:
         its /ac/ entry can outlive those blobs. *)
      absent := (member key stale andalso replace key orelse
                 (if from_staged_record (#path c) then not (prefix_in_cache heap c) andalso replace key
                  else
                    case remote_read (fn () => HolbuildRemoteCache.fetch_action remote key) of
                        NONE => true
                      | SOME action =>
                          (not (on_heap heap (#manifest action)) andalso current heap orelse
                           #kind c = "failed_prefix" andalso replaces_restored (#path c)) andalso replace key))
      handle e => warning c e
    fun prepare on_base (c : shared_candidate, key, absent) =
      if not (!absent) then NONE
      else
        case ancestors on_base (#path c) of
            NONE => (warn ("shared checkpoint chain is not on the heap: " ^ #path c); NONE)
          | SOME nearest_first =>
              let
                val rel = valOf o tree_relative checkpoint_root
                val spine = rev nearest_first
                val sidecars = List.filter (fn suffix => file_exists (#path c ^ suffix)) (#sidecars c)
                fun sidecars_of role p =
                  List.mapPartial
                    (fn suffix => if file_exists (p ^ suffix) then SOME (role, p ^ suffix, rel (p ^ suffix))
                                  else NONE)
                    shared_sidecar_suffixes
                val files =
                  map (fn p => ("spine", p, rel p)) spine @
                  List.concat (map (sidecars_of "spine-sidecar") spine) @
                  [("leaf", #path c, rel (#path c))] @
                  map (fn suffix => ("sidecar", #path c ^ suffix, suffix)) sidecars
                val entries = map (fn (role, path, arg) => (role, hash path, arg)) files
                val blobs = ListPair.map
                  (fn ((role, path, _), (_, sha, _)) =>
                    (path, sha, role = "spine" orelse role = "leaf")) (files, entries)
              in
                SOME (c, key, entries, blobs)
              end
      handle e => (warning c e; NONE)
    (* The files' hashes, a few files at a time: a replay saves hundreds
       of MB of checkpoints, and a failed build publishes them before its
       result. *)
    fun prehash paths =
      let
        val (_, unique) = List.foldl
          (fn (path, (seen, kept)) =>
            if Redblackset.member (seen, path) orelse Option.isSome (Redblackmap.peek (!hashes, path)) then (seen, kept)
            else (Redblackset.add (seen, path), (path, ref NONE) :: kept))
          (Redblackset.empty String.compare, []) paths
        (* A file that can't be hashed is left to `hash`, which reports it. *)
        val _ = transfer_all (fn (path, sha) => sha := SOME (HolbuildHash.file_sha256 path) handle _ => ()) unique
      in
        List.app (fn (path, ref (SOME sha)) => hashes := Redblackmap.insert (!hashes, path, sha) | _ => ()) unique
      end
    (* Only an entry the cache took counts as published. *)
    fun accepted HolbuildCacheBackend.Published = true
      | accepted HolbuildCacheBackend.AlreadyPresent = true
      | accepted _ = false
    (* The checkpoint a local resume picks, if the run failed and it is a
       failed prefix this run published or restored unchanged, is recorded;
       otherwise the record goes, lest it resume an earlier theorem's prefix
       past a later context. *)
    fun latest_checkpoint () = List.find (fn c => checkpoint_exists (#path c) andalso #accepts c ()) candidates
    fun write_record heap (c : shared_candidate) entries attempt why =
      let
        val path = local_record_path store heap (#record_key ctx)
        val tmp = store_temp path
      in
        published_record := 6;
        lease_store_family store heap;
        ensure_parent tmp;
        (write_text tmp (local_record_text {theory = #theory ctx, deps = deps_key, root = checkpoint_root,
                                            heap = heap, key = #key c, attempt = attempt,
                                            run = run_stamp (!run_started)} entries);
         FS.rename {old = tmp, new = path};
         published_record := why)
        handle e => (remove_file tmp; raise e)
      end
    fun record_prefix heap accepted_entries =
      let
        val path = local_record_path store heap (#record_key ctx)
        val latest = latest_checkpoint ()
        (* The record's entries, if any, and what became of it (published_record). *)
        val (entries, why) =
          case latest of
              SOME (c as {kind = "failed_prefix", ...}) =>
                if not failed then (NONE, 3)
                else
                  (case List.find (fn (p : shared_candidate, _, _, _) => #path p = #path c) accepted_entries of
                       SOME (_, _, entries, _) => (SOME (c, entries), 1)
                     | NONE =>
                         case prefix of
                             SOME {key, entries} =>
                               if key = #key c andalso was_restored (#path c) then (SOME (c, entries), 2)
                               else (NONE, 5)
                           | NONE => (NONE, 5))
            | _ => (NONE, if failed then 4 else 3)
        (* A run that started after this one, on another slot of the host,
           may have written the record (this one publishes after its result
           if it passed or was interrupted): its record stays. *)
        fun staged_later () = later_run (read_text path) handle _ => false
      in
        (* Without the write lock, the record stays as it is. *)
        ignore (under_lock (local_record_write_lock_path store heap (#record_key ctx)) (fn () =>
          if staged_later () then published_record := 8
          else
            case entries of
                NONE => (published_record := why; remove_file path)
              | SOME (c, entries) =>
                  (* Restored unchanged from a staged record and not
                     uploaded: the record still names the attempt, so a
                     later check publishes it again. *)
                  write_record heap c entries
                    (if why = 2 andalso from_staged_record (#path c) then !record_attempt else NONE) why))
      end
      handle e => warn ("could not record the failed prefix this host left: " ^ General.exnMessage e)
    (* The store gets each file once, on the main thread. *)
    fun store_once heap stored (path, sha, save) =
      if Redblackset.member (!stored, path) then ()
      else
        (stored := Redblackset.add (!stored, path);
         store_add store heap {sha = sha, src = path, save = save})
    fun add_to_store heap stored (item as (path, _, _)) =
      store_once heap stored item
      handle e => warn ("could not store shared checkpoint " ^ path ^ ": " ^ General.exnMessage e)
    (* StageOnly: the newest checkpoint, if it is a failed prefix, into the
       store and the record, restored unchanged or saved by this run.  A
       file the store can't take leaves no record, and the action uploads
       before its result.  A record an attempt that started after this one
       staged stays: it supersedes this one, which then answers after its
       publish step finds that record and uploads nothing. *)
    fun stage heap attempt =
      case latest_checkpoint () of
          SOME (c as {kind = "failed_prefix", ...}) =>
            (let
              val entries =
                if was_restored (#path c) then
                  case prefix of
                      SOME {key, entries} => if key = #key c then SOME entries else NONE
                    | NONE => NONE
                else
                  (prehash (#path c :: getOpt (ancestors false (#path c), []));
                   case prepare false (c, shared_checkpoint_key heap_key (#kind c) (#key c), ref true) of
                       SOME (_, _, entries, blobs) =>
                         (List.app (store_once heap (ref (Redblackset.empty String.compare))) blobs;
                          SOME entries)
                     | NONE => NONE)
            in
              case entries of
                  NONE => false
                | SOME entries =>
                    (* Without the write lock, nothing is staged and the
                       action uploads first. *)
                    (under_lock (local_record_write_lock_path store heap (#record_key ctx)) (fn () =>
                         if (later_run (read_text (local_record_path store heap (#record_key ctx)))
                             handle _ => false)
                         then (published_record := 8; false)
                         else (write_record heap c entries (SOME attempt) 7; true))) = SOME true
            end
            handle e => (warn ("could not stage the failed prefix this host left: " ^ General.exnMessage e); false))
        | _ => false
    (* STAGED: the record was written before the result, and stays. *)
    fun publish_candidates heap staged =
      let
        val eligible = List.mapPartial eligible candidates
        val (_, unique) = List.foldl
          (fn (item as (_, key, _), (seen, kept)) =>
            if Redblackset.member (seen, key) then (seen, kept)
            else (Redblackset.add (seen, key), item :: kept))
          (Redblackset.empty String.compare, []) eligible
        val probes = rev unique
        val _ = parallel_all remote_probe_width (probe heap) probes
        val _ = prehash (List.concat (map (fn (c : shared_candidate, _, absent) =>
                                              if not (!absent) then []
                                              else #path c :: getOpt (ancestors false (#path c), []))
                                          probes))
        val prepared = List.mapPartial (prepare false) probes
        val _ = upload_all (List.concat (map (fn (_, _, _, blobs) =>
                                  map (fn (path, sha, _) => (path, sha)) blobs) prepared))
        val complete = List.filter
          (fn (_, _, _, blobs) => List.all (fn (_, sha, _) => not (needs_upload sha)) blobs) prepared
        fun publish ((c : shared_candidate, key, entries, _), sent) =
          (* A failed prefix's entry is replaced as the prefix grows, and
             any entry probe found to replace on every node. *)
          sent := accepted
            ((if #kind c = "failed_prefix" orelse Redblackset.member (!replaced, key)
              then HolbuildRemoteCache.replace_action_everywhere
              else HolbuildRemoteCache.replace_action_unconditionally) remote
             {key = key, text = shared_manifest "holbuild-shared-checkpoint-v1" (SOME (#kind c))
                                  (("heap", heap, "") :: entries)})
          handle e => warning c e
        val sending = map (fn item => (item, ref false)) complete
        (* Another worker may have replaced the heap since the probes:
           checkpoints on the heap it replaced stay local. *)
        val publishing = null complete orelse (current heap handle HolbuildRemoteCache.Unavailable _ => false)
        val _ =
          if publishing then
            (transfer_all publish sending;
             published_checkpoints := !published_checkpoints + length (List.filter (! o #2) sending))
          else HolbuildStatus.message_stdout "the shared deps-loaded heap was replaced: not publishing its checkpoints\n"
        (* Store mutation stays on the main thread, once per physical file,
           rather than once for every manifest that names the file. *)
        val add = add_to_store heap (ref (Redblackset.empty String.compare))
        (* The staged prefix is published if the cache took it now, or
           holds it already. *)
        fun staged_published () =
          case latest_checkpoint () of
              SOME (c as {kind = "failed_prefix", ...}) =>
                publishing andalso
                (List.exists (fn ((p : shared_candidate, _, _, _), sent) => #path p = #path c andalso !sent) sending
                 orelse (prefix_in_cache heap c handle _ => false))
            | _ => false
      in
        List.app (fn (_, _, _, blobs) => List.app add blobs) complete;
        if not publishing then ()
        else
          update_index heap
            (List.mapPartial (fn (c : shared_candidate) =>
                                 if was_restored (#path c) then SOME (shared_checkpoint_key heap_key (#kind c) (#key c))
                                 else NONE)
                             candidates @
             List.mapPartial (fn (_, key, absent) => if !absent then NONE else SOME key) probes @
             map (fn (_, key, _, _) => key) complete);
        if staged then staged_prefix_published := staged_published ()
        else record_prefix heap (if publishing then map #1 (List.filter (! o #2) sending) else [])
      end
    (* With no deps heap, the theory's latest failed prefix, chained to the
       base state, unless it is the one restored. *)
    fun latest_failed_prefix () =
      List.find (fn c => #kind c = "failed_prefix" andalso checkpoint_exists (#path c) andalso #accepts c ())
                candidates
    fun publish_standalone () =
      case latest_failed_prefix () of
          NONE => ()
        | SOME c =>
            case (if was_restored (#path c) then NONE else prepare true (c, standalone_key, ref true)) of
                NONE => ()
              | SOME (_, _, entries, blobs) =>
                  let
                    val _ = upload_all (map (fn (path, sha, _) => (path, sha)) blobs)
                  in
                    if List.exists (fn (_, sha, _) => needs_upload sha) blobs then ()
                    else
                      let
                        (* The store family is the chain's lowest file. *)
                        val family = #2 (hd blobs)
                      in
                        if accepted (HolbuildRemoteCache.replace_action_everywhere remote
                                       {key = standalone_key,
                                        text = shared_manifest shared_standalone_header (SOME (#kind c)) entries ^
                                               "key=" ^ #key c ^ "\n"})
                        then published_checkpoints := !published_checkpoints + 1
                        else ();
                        List.app (fn (path, sha, save) => store_add store family {sha = sha, src = path, save = save})
                                 blobs
                      end
                  end
    (* F under HEAP's record lock, which orders the uploads on this host
       that replace the theory's failed-prefix entry. *)
    fun with_record_lock heap f =
      with_record_range acquire_record (local_record_lock_path store heap (#record_key ctx))
        1 Posix.IO.F_WRLCK true f
    fun skip_unlocked () =
      (verdict "unlocked";
       warn "could not lock this host's failed-prefix record: not uploading this check's checkpoints")
    fun skip_superseded () =
      (verdict "superseded";
       HolbuildStatus.message_stdout
         "holbuild publish: a later check's failed prefix is recorded here: not uploading this one's\n")
    (* Once ATTEMPT's staged prefix is in the cache, its record, if it still
       names ATTEMPT, becomes a plain one, which any release may take. *)
    fun promote_record heap attempt =
      let
        val path = local_record_path store heap (#record_key ctx)
      in
        ignore (under_lock (local_record_write_lock_path store heap (#record_key ctx)) (fn () =>
          let
            val lines = String.tokens (fn c => c = #"\n") (read_text path)
          in
            if List.exists (fn line => line = "attempt=" ^ attempt) lines then
              let val tmp = store_temp path
              in
                (write_text tmp (String.concat
                   (map (fn line => (if line = local_staged_record_header then local_record_header else line) ^ "\n")
                        (List.filter (not o String.isPrefix "attempt=") lines)));
                 FS.rename {old = tmp, new = path})
                handle e => (remove_file tmp; raise e)
              end
            else ()
          end))
      end
      handle e => warn ("could not mark the uploaded failed prefix in this host's record: " ^ General.exnMessage e)
    (* Whether this host's record was written by a run that started after
       this one: its prefix stands in for this one's.  Every record this
       release writes says its run; one gone (a check refused it), or of a
       release before staging, stands in for none. *)
    fun recorded_later heap =
      later_run (read_text (local_record_path store heap (#record_key ctx))) handle _ => false
    fun publish staged =
      case publish_deps_heap () of
          NONE => if #heap_only ctx orelse deps_checkpoint_exists deps_loaded deps_key then () else publish_standalone ()
        | SOME heap => if #heap_only ctx then () else publish_candidates heap staged
  in
    (case mode of
         PublishNow =>
           (case restored_heap of
                NONE => publish false
              | SOME heap =>
                  (* Without the lock, it uploads nothing: a later
                     attempt here could replace the theory's entry
                     meanwhile, and this one's must not overwrite it. *)
                  (case with_record_lock heap (fn () => if recorded_later heap then skip_superseded () else publish false) of
                       SOME () => ()
                     | NONE => skip_unlocked ()))
       | StageOnly attempt =>
           (* Only on the heap restored: a heap this run saved enters the
              cache only by winning its claim. *)
           (case restored_heap of
                SOME heap =>
                  if not (#heap_only ctx) andalso deps_checkpoint_exists deps_loaded deps_key andalso
                     hash deps_loaded = heap andalso stage heap attempt
                  then verdict "staged"
                  else verdict "unstaged"
              | NONE => verdict "unstaged")
       | PublishStaged attempt =>
           (case restored_heap of
                NONE => publish false
              | SOME heap =>
                  (* Without the lock, it uploads nothing: the record still
                     names the attempt, so a later check here publishes
                     the prefix. *)
                  (case with_record_lock heap (fn () =>
                          if recorded_later heap then skip_superseded ()
                          else (publish true; if !staged_prefix_published then promote_record heap attempt else ())) of
                       SOME () => ()
                     | NONE => skip_unlocked ())))
    handle e => warn ("shared checkpoint publish failed: " ^ General.exnMessage e);
    !heap_verdict
  end
  handle e => (warn ("shared checkpoint publish failed: " ^ General.exnMessage e); "failed")

(* Early cutoff for an action (DESIGN.md, "Early cutoff on remote
   workers").  Its spec is written before its dependencies are built, so
   the worker decides once they are restored: an earlier build of the same
   own inputs on dependency outputs that are byte for byte these produced
   the outputs this build would.  The remote cache maps that pair to the
   earlier build's input key. *)
val early_cutoff_header = "holbuild-early-cutoff-v1"

type early_cutoff = {pair_key : string, deps_output_key : string, deps_key : string, loads : theory_load list}

fun unkeyed_dep_line line =
  if String.isPrefix "dep=" line then
    case String.fields (fn c => c = #"@") line of
        [target, _] => target
      | _ => line
  else line

(* The modules a theory child on TC has loaded before its preload starts:
   those its hol.state loaded.  Found by running TC once, the way a theory
   child starts, and kept in the cache under TC's toolchain key, which
   hashes bin/hol and hol.state.  Empty, so that every preload is kept,
   when the run fails. *)
fun base_loaded_modules tc =
  let
    val cached = Path.concat(cache_root (), "toolchain-base-loaded/" ^ HolbuildToolchain.toolchain_key tc)
    fun script dir =
      let
        val sml = Path.concat(dir, "probe.sml")
      in
        write_text sml
          ("val _ = let val out = TextIO.openOut " ^
           HolbuildToolchain.sml_string (Path.concat(dir, "loaded")) ^
           " in List.app (fn m => TextIO.output (out, m ^ \"\\n\")) (Meta.loaded ()); " ^
           "TextIO.closeOut out end;\n");
        "cd " ^ HolbuildHash.quote dir ^ " && " ^
        HolbuildToolchain.command
          (HolbuildToolchain.theory_run_argv tc @
           ["--noconfig", "--holstate", HolbuildToolchain.base_state tc, sml]) ^
        " > " ^ HolbuildHash.quote (Path.concat(dir, "log")) ^ " 2>&1"
      end
    fun result (dir, status) =
      if HolbuildToolchain.success status then lines_of (read_text (Path.concat(dir, "loaded")))
      else raise Error ("the toolchain's base state didn't run:\n" ^
                        (read_text (Path.concat(dir, "log")) handle IO.Io _ => ""))
    fun probe lease =
      let
        val dir = HolbuildTempPath.temporary "base-loaded"
        fun remove () = HolbuildRemoveTree.remove_untrusted dir handle _ => ()
        val run = HolbuildProcessGroup.run_shell_inheriting lease
      in
        (FS.mkDir dir;
         result (dir, run (HolbuildActionSandbox.child_shell (script dir))) before remove ())
        handle e => (remove (); raise e)
      end
  in
    lines_of (read_text cached)
    handle IO.Io _ =>
      let
        val modules = HolbuildMachineMemory.with_reservation probe
        val tmp = cached ^ "." ^ HolbuildTempPath.suffix ()
      in
        if null modules then raise Error "the toolchain's base state reported no loaded modules" else ();
        ensure_parent cached;
        write_text tmp (String.concat (map (fn m => m ^ "\n") modules));
        FS.rename {old = tmp, new = cached};
        modules
      end
  end
  handle e => (warn ("keeping every preload: " ^ General.exnMessage e); [])

(* The spec's preloads that HOL's loader skips: Meta.load does nothing for a
   module it has loaded, so a preload of a module in BASE_LOADED (those the
   child starts with, base_loaded_modules) changes nothing; with FOLLOW, so
   does one an earlier preload already loaded through the load manifests
   restored in ROOT.  A proof that names a theory hol.state or its
   ancestors load adds such a preload.  Only project modules, named by
   path, are followed, so a preload reached only through a HOL module
   outside BASE_LOADED is kept; so is every preload when a manifest can't
   be read. *)
fun skipped_preloads {base_loaded, follow, known_manifest} root (spec : action_spec) =
  let
    fun lib_load load = if CharVector.exists (fn c => c = #"/") load then in_root root load else load
    val lib_manifests =
      map (fn {stem, suffix, loads, ...} => (in_root root stem ^ suffix, map lib_load loads)) (#libs spec)
    fun manifest file =
      case List.find (fn (path, _) => path = file) lib_manifests of
          SOME (_, lines) => lines
        | NONE =>
            case known_manifest file of
                SOME lines => lines
              | NONE =>
                  String.tokens (fn c => c = #"\n")
                    (read_text (if file_exists file then file else hfs_remapped_path file))
    fun is_file entry = has_suffix ".sml" entry orelse has_suffix ".sig" entry
    fun visit (entry, loaded) =
      if is_file entry orelse not (Path.isAbsolute entry) orelse
         Binaryset.member (loaded, Path.file entry) then loaded
      else
        List.foldl visit (Binaryset.add (loaded, Path.file entry))
          (manifest (entry ^ ".ui") @ manifest (entry ^ ".uo"))
    fun module (LoadTheory name) = name
      | module (LoadLibrary name) = name
      | module (LoadObject stem) = in_root root stem
    fun preload (load, (loaded, skipped)) =
      if Binaryset.member (loaded, Path.file (module load)) then (loaded, load :: skipped)
      else if follow then (visit (module load, loaded), skipped)
      else (loaded, skipped)
  in
    rev (#2 (List.foldl preload (Binaryset.addList (Binaryset.empty String.compare, base_loaded), [])
                         (#loads spec)))
    handle IO.Io _ => []
  end

(* The action text's dep= line of a preload. *)
fun preload_dep_lines (spec : action_spec) load =
  case load of
      LoadTheory name => ["dep=HOL:" ^ name]
    | LoadLibrary name => ["dep=HOLLIB:" ^ name]
    | LoadObject stem =>
        map (fn {target, ...} => "dep=" ^ target)
          (List.filter (fn {stem = s, ...} => s = stem)
             (map (fn {target, stem, ...} => {target = target, stem = stem}) (#deps spec) @
              map (fn {target, stem, ...} => {target = target, stem = stem}) (#libs spec)))

(* The pair key, and the key of the dependency context (deps_loaded.save and
   the checkpoints above it) on the same dependency outputs, from the files
   restored in ROOT, hashed by DAT_HASH (a .dat) and FILE_HASHES (the rest).
   Those name ROOT, so both keys are for one action root, as the shared heap
   key is.  The context leaves out the preloads HOL's loader skips
   (skipped_preloads with SKIP_LOADED), so an edit that adds one keeps the
   context; with its follow, the root's manifests must be the dependencies'
   own.  NONE when a file can't be read. *)
fun spec_early_cutoff_with {dat_hash, file_hashes, skip_loaded} root (spec : action_spec) : early_cutoff option =
  let
    val text_lines = String.fields (fn c => c = #"\n") (#action_text spec)
    val self_key =
      HolbuildHash.string_sha256
        (String.concatWith "\n" ("holbuild-remote-self-input-v1" :: map unkeyed_dep_line text_lines))
    (* Each .dat by the hash its children record (hol_dat_hash), the rest by content. *)
    val dat_files = map (fn {stem, ...} => in_root root stem ^ ".dat") (#deps spec)
    val other_files =
      List.concat
        (map (fn {stem, ...} => map (fn suffix => in_root root stem ^ suffix) [".sig", ".sml", ".ui", ".uo"])
             (#deps spec))
    val theory_lines =
      ListPair.map (fn (path, hash) => "theory-file " ^ path ^ " " ^ hash)
        (dat_files @ other_files, map dat_hash dat_files @ file_hashes other_files)
    val library_lines = map (fn {path, sha256, ...} => "library " ^ path ^ " " ^ sha256) (#libraries spec)
    val lib_lines =
      map (fn {target, stem, suffix, loads} => String.concatWith " " ("lib" :: target :: stem :: suffix :: loads))
          (#libs spec)
    val deps_output_key =
      HolbuildHash.string_sha256
        (String.concatWith "\n"
           ("holbuild-remote-deps-output-v1" :: theory_lines @ library_lines @ lib_lines) ^ "\n")
    val skipped = skipped_preloads skip_loaded root spec
    val skipped_lines = List.concat (map (preload_dep_lines spec) skipped)
    val dep_lines =
      List.filter (fn line => not (List.exists (fn s => s = line) skipped_lines))
        (map unkeyed_dep_line (List.filter (String.isPrefix "dep=") text_lines))
  in
    SOME {pair_key =
            HolbuildHash.string_sha256
              (String.concatWith "\n"
                 [early_cutoff_header, "self=" ^ self_key, "deps-output=" ^ deps_output_key] ^ "\n"),
          deps_output_key = deps_output_key,
          deps_key =
            HolbuildHash.string_sha256
              (String.concatWith "\n"
                 (["holbuild-remote-dependency-context-v2",
                   "toolchain=" ^ action_text_value spec "toolchain",
                   "deps-output=" ^ deps_output_key] @ dep_lines) ^ "\n"),
          loads = List.filter (fn load => not (List.exists (fn s => s = load) skipped)) (#loads spec)}
  end
  handle e => (warn ("no early cutoff: " ^ General.exnMessage e); NONE)

(* The hashes spec_early_cutoff_with reads, from the first of RECORDS to
   cover a file (a light hydrate's records come before the action root's,
   which may still describe an earlier copy); a file none covers is
   hashed. *)
fun resident_hashes records =
  let
    fun hash compute path =
      case List.mapPartial (fn resident => Resident.file_hash resident path) records of
          hash :: _ => hash
        | [] => compute path
  in
    {dat_hash = hash hol_dat_hash, file_hashes = map (hash HolbuildHash.file_sha256)}
  end

(* Restores the entry of the earlier build the pair names, given by the
   remote's ENTRY for the pair key, as this action's outputs, and copies it to
   the action's input key in the local cache.  False on a miss, and on any
   doubt: the entry's timeout contract, extra outputs, or recorded parents
   don't fit. *)
(* The input key of the earlier build an early-cutoff pair entry names. *)
fun earlier_build_key (spec : action_spec) text =
  let
    val old_key =
      case String.tokens (fn c => c = #"\n") text of
          [header, line] =>
            if header = early_cutoff_header andalso String.isPrefix "input-key=" line
            then String.extract(line, size "input-key=", NONE)
            else ""
        | _ => ""
  in
    if sha256_text old_key andalso old_key <> #input_key spec then SOME old_key else NONE
  end

fun reuse_earlier_build known remote root (spec : action_spec) {alias} entry =
  case Option.mapPartial (earlier_build_key spec) entry of
      NONE => false
    | SOME old_key =>
        let
          val cache = cache_root ()
          val new_key = #input_key spec
          val data_path = #data_path (#outputs spec)
        in
          (restore_spec_theory remote root (spec_resolver (theory_spec_deps spec))
             {key = old_key, subject = #package spec ^ ":" ^ #logical spec,
              stem = drop_suffix ".dat" data_path, extra_outputs = SOME (#extra_outputs spec),
              requested_timeout = #tactic_timeout spec};
           spec_parent_hashes_match known root (theory_spec_deps spec) (in_root root data_path)) andalso
          (* Without ALIAS (a check-only action, which needs only the
             verdict, or one whose dependencies aren't installed yet), no
             entry is written. *)
          (not alias orelse
          case HolbuildCache.get_action cache old_key of
               NONE => false
             | SOME old_text =>
                 (HolbuildCache.remove_action cache new_key;
                  HolbuildCache.write_action cache
                    {key = new_key,
                     text = replace_all ("\ninput_key=" ^ old_key ^ "\n") ("\ninput_key=" ^ new_key ^ "\n")
                                        old_text};
                  HolbuildStatus.message_stderr
                    ("holbuild: early cutoff: " ^ #package spec ^ ":" ^ #logical spec ^
                     " reuses the build of " ^ old_key ^ "\n");
                  true))
        end
  handle e => (warn ("early cutoff failed, building: " ^ General.exnMessage e); false)

(* The dependency context a build of SPEC runs in: CUTOFF's, else the
   spec's. *)
fun cutoff_context (spec : action_spec) (cutoff : early_cutoff option) =
  case cutoff of
      SOME {deps_key, loads, ...} => {deps_key = deps_key, loads = loads}
    | NONE => {deps_key = #deps_key spec, loads = #loads spec}

(* After a build: the pair names this action's entry, replacing an entry
   whose build may have left the cache. *)
fun publish_early_cutoff remote pair_key input_key =
  case HolbuildRemoteCache.publish_action remote
         {key = pair_key, text = early_cutoff_header ^ "\ninput-key=" ^ input_key ^ "\n"} of
      HolbuildCacheBackend.Published => ()
    | HolbuildCacheBackend.AlreadyPresent => ()
    | _ => warn "could not publish the early cutoff entry"
  handle HolbuildRemoteCache.Unavailable msg => warn ("could not publish the early cutoff entry: " ^ msg)

(* Run specs on a worker: a caller's script run in a theory's context (see
   README, "Running one theory action as a remote worker").  The spec
   carries the context's dependency lines as a theory's ActionSpec does, so
   the action root is hydrated the same way. *)

type run_spec =
  {version : string, runtime : string,
   toolchain : {git : string, rev : string, kernel : string},
   run_key : string,
   context : string,  (* <package>:<logical>, or HOL:<logical> for the toolchain's *)
   (* A project context, restored like a dependency. *)
   context_theory : {target : string, stem : string, key : string} option,
   deps : spec_deps,
   context_scripts : spec_file list, inputs : spec_file list,
   script : {sha256 : string, size : string},
   supports : spec_file list,
   run_loads : string list, outputs : string list, timeout : int option,
   run_text : string}

fun parse_run_spec text : run_spec =
  let
    val (head, run_text) = split_spec_text "run-text" text
    val lines = List.filter (fn line => line <> "") (String.fields (fn c => c = #"\n") head)
    val _ =
      case lines of
          first :: _ => if first = run_spec_header then ()
                        else reject_spec ("not a run spec: " ^ HolbuildHash.quote first)
        | [] => reject_spec "empty spec"
    val values = ref ([] : (string * string) list)
    val toolchain = ref NONE
    val context = ref NONE
    val script = ref NONE
    val timeout = ref NONE
    val libraries = ref []
    val deps = ref []
    val libs = ref []
    val orders = ref []
    val context_scripts = ref []
    val inputs = ref []
    val supports = ref []
    val run_loads = ref []
    val outputs = ref []
    fun push r x = r := x :: !r
    fun set r what x =
      case !r of
          NONE => r := SOME x
        | SOME _ => reject_spec ("spec has more than one " ^ what)
    fun file path sha256 size = {path = path, sha256 = sha256, size = size}
    fun line text =
      case String.tokens (fn c => c = #" ") text of
          ["toolchain", git, rev, kernel] => set toolchain "toolchain" (spec_toolchain text (git, rev, kernel))
        | ["context", name] => set context "context" (name, NONE)
        | ["context", name, stem, key] => set context "context" (name, SOME {target = name, stem = stem, key = key})
        | ["file", "library", path, sha256, size] => push libraries (file path sha256 size)
        | ["dep", "theory", t, stem, key] => push deps {target = t, stem = stem, key = key}
        | "lib" :: t :: stem :: suffix :: lib_loads =>
            push libs {target = t, stem = stem, suffix = suffix, loads = lib_loads}
        | ["order", t, tier, package, dir] => push orders (spec_load_order t (tier, package, dir))
        (* The context theory's own preload: the script loads the context. *)
        | ["load", kind, _] =>
            if List.exists (fn k => k = kind) ["theory", "library", "object"] then ()
            else reject_spec ("unknown spec line: " ^ text)
        | ["file", "context-script", path, sha256, size] => push context_scripts (file path sha256 size)
        | ["file", "input", path, sha256, size] => push inputs (file path sha256 size)
        | ["script", sha256, size] => set script "script" {sha256 = sha256, size = size}
        | ["file", "support", path, sha256, size] => push supports (file path sha256 size)
        | ["run-load", name] => push run_loads name
        | ["output", name] => push outputs name
        | ["option", option] =>
            (case spec_key_value option of
                 ("timeout", seconds) =>
                   (case Int.fromString seconds of
                        SOME n =>
                          if n > 0 andalso Int.toString n = seconds then set timeout "timeout" n
                          else reject_spec ("malformed option timeout: " ^ seconds)
                      | NONE => reject_spec ("malformed option timeout: " ^ seconds))
               | _ => reject_spec ("unknown spec option: " ^ option))
        | [single] => push values (spec_key_value single)
        | _ => reject_spec ("unknown spec line: " ^ text)
    val _ = List.app line (tl lines)
    fun value key =
      case List.find (fn (k, _) => k = key) (!values) of
          SOME (_, v) => v
        | NONE => reject_spec ("spec has no " ^ key)
    val (context, context_theory) =
      case !context of SOME c => c | NONE => reject_spec "spec has no context"
  in
    {version = value "holbuild-version", runtime = value "holbuild-runtime",
     toolchain = (case !toolchain of SOME t => t | NONE => reject_spec "spec has no toolchain"),
     run_key = value "run-key", context = context, context_theory = context_theory,
     deps = {libraries = rev (!libraries), deps = rev (!deps), libs = rev (!libs), orders = rev (!orders)},
     context_scripts = rev (!context_scripts), inputs = rev (!inputs),
     script = (case !script of SOME s => s | NONE => reject_spec "spec has no script"),
     supports = rev (!supports), run_loads = rev (!run_loads), outputs = rev (!outputs),
     timeout = !timeout, run_text = run_text}
  end

(* Where a worker puts the caller's script; its support files go beside it. *)
val run_source_dir = ".holbuild/run-src"
val run_script_name = "holbuild-run-script.sml"

(* The theories a run restores: its dependencies and a project context. *)
fun run_spec_deps (spec : run_spec) : spec_deps =
  let val {libraries, deps, libs, orders} = #deps spec
  in
    {libraries = libraries, libs = libs, orders = orders,
     deps = deps @ (case #context_theory spec of SOME theory => [theory] | NONE => [])}
  end

fun run_text_value (spec : run_spec) key =
  case text_values (#run_text spec) (key ^ "=") of
      [value] => value
    | _ => reject_spec ("the run text has no single " ^ key ^ " line")

(* The lib line a project run-load names. *)
fun run_load_lib (spec : run_spec) name =
  List.find (fn {target, ...} => target = name) (#libs (#deps spec))

(* Step 1 for a run: the spec is for this holbuild, intact, and its paths
   stay in the action root. *)
fun verify_run_spec (spec : run_spec) =
  let
    fun check ok msg = if ok then () else reject_spec msg
    val text_values = text_values (#run_text spec)
    val single = run_text_value spec
    val {libraries, deps, libs, ...} = #deps spec
    fun valid_output name = (ignore (output_name name); true) handle Error _ => false
    fun run_load_ok name =
      if String.isPrefix "HOLLIB:" name then
        size name > size "HOLLIB:" andalso not (CharVector.exists (fn c => c = #"/") name)
      else Option.isSome (run_load_lib spec name)
    (* A run-load and its load= line, as run-action writes them: HOLLIB:x and
       hol:x as x, any other pkg:x as pkg:x@<its input key>. *)
    fun run_load_matches (name, value) =
      case String.fields (fn c => c = #":") name of
          ["HOLLIB", x] => value = x
        | ["hol", x] => value = x
        | [_, _] =>
            String.isPrefix (name ^ "@") value andalso
            sha256_text (String.extract (value, size name + 1, NONE))
        | _ => false
    val support_paths = map #path (#supports spec)
    val input_paths = map #path (#inputs spec)
    fun source_path path =
      path = normalize_path path andalso
      case String.fields (fn c => c = #"/") path of
          ".holbuild" :: "action-src" :: pkg :: relative => pkg <> "" andalso not (null relative)
        | _ => false
    fun check_file ({path, sha256, ...} : spec_file, seen) =
      case Binarymap.peek (seen, path) of
          NONE => Binarymap.insert (seen, path, sha256)
        | SOME previous =>
            if previous = sha256 then seen
            else reject_spec ("conflicting files at " ^ path)
  in
    check (List.all source_path input_paths) "an input is not a canonical action-src path";
    check (length (unique_strings input_paths) = length input_paths) "duplicate input paths";
    ignore (List.foldl check_file (Binarymap.mkDict String.compare)
              (libraries @ #context_scripts spec @ #inputs spec));
    check (#version spec = HolbuildVersion.version)
      ("spec is for holbuild " ^ #version spec ^ ", this is " ^ HolbuildVersion.version);
    check (#runtime spec = runtime_identity ()) "spec is for different holbuild runtime sources";
    check (#kernel (#toolchain spec) = "stdknl") "spec is for a tracing kernel";
    check (HolbuildToolchain.hash_text (#run_text spec) = #run_key spec) "the run text does not hash to run-key";
    check (String.isPrefix "holbuild-run-v1\n" (#run_text spec)) "the run text is not a holbuild-run-v1 text";
    check (single "context" =
             (case #context_theory spec of
                  SOME {key, ...} => #context spec ^ "@" ^ key
                | NONE => #context spec))
      "the run text names another context";
    (case #context_theory spec of
         SOME {key, ...} => check (sha256_text key) "the context's key is not a SHA-256"
       | NONE => check (String.isPrefix "HOL:" (#context spec)) "a toolchain context has no HOL: name");
    check (single "script" = #sha256 (#script spec)) "the script's SHA-256 does not match the run text";
    check (sort_strings (text_values "support=") =
           sort_strings (map (fn {path, sha256, ...} => path ^ "@" ^ sha256) (#supports spec)))
      "the support files do not match the run text";
    check (not (null (#outputs spec)) andalso List.all valid_output (#outputs spec) andalso
           length (unique_strings (#outputs spec)) = length (#outputs spec))
      "the outputs are not distinct names a script can write";
    check (sort_strings (text_values "output=") = sort_strings (#outputs spec))
      "the outputs do not match the run text";
    check (List.all (sha256_text o #key) deps) "a dependency's key is not a SHA-256";
    (* File hashes name blobs in the cache, so they must not be paths. *)
    check (sha256_text (#sha256 (#script spec)) andalso
           List.all (sha256_text o #sha256) (libraries @ #context_scripts spec @ #inputs spec @ #supports spec))
      "a file's SHA-256 is malformed";
    check (List.all (fn {suffix, ...} => suffix = ".ui" orelse suffix = ".uo") libs)
      "a library manifest is neither .ui nor .uo";
    check (List.all run_load_ok (#run_loads spec)) "a run-load names no library of the spec";
    check (ListPair.allEq run_load_matches (#run_loads spec, text_values "load="))
      "the run-loads do not match the run text";
    check (not (List.exists (fn path => normalize_path path = run_script_name) support_paths))
      ("a support file is named " ^ run_script_name);
    List.app (fn path => check (not (escapes path)) ("path " ^ path ^ " leaves the action root"))
      (map (#1 o target_name o #target) (deps @ (case #context_theory spec of SOME t => [t] | NONE => [])) @
       map (#1 o target_name o #target) libs @
       map #path (libraries @ #context_scripts spec @ #inputs spec) @ support_paths @
       map #stem deps @ map #stem libs @
       (case #context_theory spec of SOME {stem, ...} => [stem] | NONE => []) @
       List.filter (CharVector.exists (fn c => c = #"/")) (List.concat (map #loads libs)))
  end

(* The script of a toolchain theory, beside its objects in HOL's source
   tree, or "" if there is none. *)
fun toolchain_theory_script holdir theory =
  let
    val objects = Path.dir (FS.realPath (Path.concat (Path.concat (holdir, "sigobj"), theory ^ ".uo")))
    val dir =
      if Path.file objects = "objs" andalso Path.file (Path.dir objects) = ".hol" then Path.dir (Path.dir objects)
      else objects
    val script = Path.concat (dir, drop_suffix "Theory" theory ^ "Script.sml")
  in
    if file_exists script then script else ""
  end
  handle OS.SysErr _ => ""

(* Steps 3 to 6 for a run: hydrate the root, run the script, publish. *)
fun exec_run (hol_phase, publish_phase) check_cancelled remote root tc (spec : run_spec) log =
  let
    val src = in_root root run_source_dir
    val output_dir = in_root root ".holbuild/run-output"
    val scratch = in_root root ".holbuild/run-scratch"
    val script = Path.concat (src, run_script_name)
    val files =
      {hash = #sha256 (#script spec), dst = script} ::
      map (fn {path, sha256, ...} => {hash = sha256, dst = Path.concat (src, path)}) (#supports spec) @
      map (fn {path, sha256, ...} => {hash = sha256, dst = in_root root path}) (#context_scripts spec @ #inputs spec)
    val deps = run_spec_deps spec
    val _ = check_cancelled ()
    val _ = hydrate_spec_deps remote root (Resident.empty ()) [] files deps (fn _ => false) false
    val _ = check_cancelled ()
    val _ = (ensure_dir output_dir; ensure_dir scratch)
    fun load name =
      if String.isPrefix "HOLLIB:" name then String.extract (name, size "HOLLIB:", NONE)
      else case run_load_lib spec name of
               SOME {stem, ...} => in_root root stem
             | NONE => reject_spec ("run-load " ^ name ^ " names no library of the spec")
    val prelude = in_root root ".holbuild/run-prelude.sml"
    val _ =
      HolbuildToolchain.write_run_prelude prelude
        {prelude_lines = [], load_dirs = HolbuildToolchain.load_path_dirs_under (in_root root ".holbuild"),
         from_loads = [], loads = map load (#run_loads spec)}
    (* The first context script is the project context's own. *)
    val (context_key, source) =
      case (#context_theory spec, #context_scripts spec) of
          (SOME {key, ...}, {path, ...} :: _) => (key, in_root root path)
        | (SOME {key, ...}, []) => (key, "")
        | (NONE, _) =>
            (run_text_value spec "toolchain",
             toolchain_theory_script (#holdir tc) (#2 (target_name (#context spec))))
    val env =
      ["HOLBUILD_RUN_ROOT=" ^ root,
       "HOLBUILD_RUN_CONTEXT=" ^ #context spec,
       "HOLBUILD_RUN_CONTEXT_KEY=" ^ context_key,
       "HOLBUILD_RUN_SOURCE=" ^ source,
       "HOLBUILD_RUN_OUTPUT_DIR=" ^ output_dir,
       "HOLBUILD_RUN_SCRATCH=" ^ scratch]
    val argv =
      "env" :: env @ HolbuildToolchain.hol_subcommand_argv tc "run" @
      ["--noconfig", "--holstate", HolbuildToolchain.base_state tc, prelude, run_script_name]
    val oom_before = cgroup_oom_kills ()
    val _ = last_child_status := NONE
    val _ = check_cancelled ()
    val {status, timed_out} =
      hol_phase (fn () => (case #timeout spec of
           SOME seconds =>
             HolbuildToolchain.run_in_dir_to_file_until src argv log
               (Time.fromSeconds (LargeInt.fromInt seconds))
         | NONE => {status = HolbuildToolchain.run_in_dir_to_file src argv log, timed_out = false})
      handle HolbuildToolchain.Error msg => raise action_failed InternalFailure msg)
    val _ = last_child_status := SOME status
    val _ = check_cancelled ()
    val _ =
      if timed_out then
        raise ActionFailed (TimeoutFailure,
                            "the script ran past its timeout of " ^
                            Int.toString (valOf (#timeout spec)) ^ " s and was killed")
      else if HolbuildToolchain.success status then ()
      else
        let
          val msg = String.concatWith "\n" ("the script failed" :: exit_detail status log)
          val failure =
            case classify_run_failure root log oom_before msg of
                (ProofFailure, msg) => (ScriptFailure, msg)
              | classified => classified
        in
          raise ActionFailed (#1 failure, #2 failure ^ "\n" ^ child_log_detail log)
        end
    fun output name =
      let val path = Path.concat (output_dir, name)
      in
        (* Only a regular file: hashing a FIFO would block for ever. *)
        if (Posix.FileSys.ST.isReg (Posix.FileSys.stat path) handle OS.SysErr _ => false) then (name, path)
        else raise ActionFailed (ScriptFailure, "the script did not write its declared output " ^ name)
      end
    val files = map output (sort_strings (#outputs spec))
    fun publish (name, path) =
      let
        val hash = HolbuildHash.file_sha256 path
        val _ = check_cancelled ()
      in
        case HolbuildRemoteCache.publish_blob remote {hash = hash, src = path} of
            HolbuildCacheBackend.Published => (name, hash)
          | HolbuildCacheBackend.AlreadyPresent => (name, hash)
          | _ => raise action_failed PublishFailure ("could not publish output " ^ name)
      end
  in
    publish_phase (fn () =>
      let
        val outputs = map publish files
        val manifest =
          run_manifest_text {input_key = #run_key spec, parent = Option.map #key (#context_theory spec),
                             outputs = outputs}
        val _ = check_cancelled ()
        val _ =
          HolbuildRemoteCache.put_action remote HolbuildCacheBackend.PutIfAbsentOrSame
            {key = #run_key spec, text = manifest}
      in
        case HolbuildRemoteCache.required (fn () => remote_run_entry remote (#run_key spec) (#outputs spec)) of
            NONE => raise ActionFailed (PublishFailure, "the remote cache holds no entry for the run after publishing")
          | SOME (resident, _) =>
              if cache_manifest_outputs_equal (#run_key spec) manifest resident then ()
              else raise ActionFailed (PublishFailure, "the remote cache holds different outputs for the run")
      end)
  end

(* The theory part `<theory>-<.dat SHA-1>.pmo` of a module file name: HOL
   names modules `<base id>-<theory>-<.dat SHA-1>.pmo`, the base id in hex. *)
fun module_file_theory_part file =
  let val (id, rest) = Substring.position "-" (Substring.full file)
  in
    if Substring.size id > 0 andalso Substring.size rest > 1 andalso
       CharVector.all Char.isHexDigit (Substring.string id)
    then SOME (Substring.string (Substring.triml 1 rest))
    else NONE
  end

(* The base id part, in hex, of a module file name (module_file_theory_part). *)
fun module_file_base_id file =
  case module_file_theory_part file of
      SOME _ => SOME (Substring.string (#1 (Substring.position "-" (Substring.full file))))
    | NONE => NONE

(* Whether the writer's output [file] is one of the [expected] modules,
   each `<theory>-<.dat SHA-1>.pmo`. *)
fun module_file_wanted expected file =
  case module_file_theory_part file of
      SOME part => List.exists (fn e => e = part) expected
    | NONE => false

(* The most theory modules one worker-run writer saves; tests lower it.
   High enough that module_writer_time, not the count, ends a writer on a
   deep cone: fleet writers install about one module per 200 ms, fetches
   included, so a 60 s child stores about 300. *)
fun module_writer_limit () =
  case Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_TEST_MODULE_WRITER_LIMIT") of
      SOME n => n
    | NONE => 512

(* How long a writer's HOL child may run.  The worker kills exec-action
   120 s after its result (POST_RESULT_SECONDS), so exec-action gives the
   writer what is left of module_writer_budget after the result and starts
   none with less than module_writer_min_time left. *)
val module_writer_time = Time.fromSeconds 60
val module_writer_budget = Time.fromSeconds 100
val module_writer_min_time = Time.fromSeconds 5

(* The module writer's root after the result, in the cache root, named
   for its exec-action's process. *)
val writer_root_prefix = "module-writer-"

(* The file the writer below leaves in its output for write_missing_modules:
   one line per fact, a key then its value.  `status`: `ineligible` (HOL
   loads no modules or its bindings changed), `no-base-id` (the base state
   isn't in the hierarchy) or `failed <message>`, when nothing was written;
   `base <id in hex>`; `needed <n>` theories, up to the last missing one;
   `unvisited <n>` of them once the limit was reached; and per theory
   visited, its outcome then its name: `written`, `registered` (stored
   and usable), `refused` (stored, not usable), `unreadable` (stored, not
   read), `noncanonical` (its .dat decoded to data not canonical here),
   `noroots` (no module could be made of it) or `error`, the name followed
   by the message. *)
val module_writer_report = "writer-report"

(* The most of a writer's report that is read: a line for each of the
   few thousand theories it may visit. *)
val module_writer_report_bytes = 1024 * 1024

(* HOL's module writer (TheoryModules.write_modules), except for a theory
   whose module is stored but HOL refuses it (module_loader_line): HOL
   writes that module again, under the same name, which the worker would
   not store anyway (write_missing_modules), and counts it against the
   writer's limit, so enough of them leave the missing modules after them
   unwritten.  Here such a theory is only registered, from its .dat file.
   It reads each theory's name and hash from its Theory.sml itself, not
   with HOL's sml_header, which in HOLs up to now reads only the first
   4 KiB, where the opens may not have ended, and wants `thyname = "` on
   one line, a line HOL's printer breaks for a name of 55 characters or
   more.  A theory whose header it can't read is skipped with an error,
   not the whole list; its descendants then have no canonical data, so
   they get no module either.
   It reports what it did with each theory (module_writer_report). *)
val module_writer_line =
  if_theory_modules_has
    ["eligible", "unchanged_bindings", "base_id_of", "absolute", "core_bindings",
     "file_digest", "module_file", "exists", "mkdir", "module_roots", "save_module", "read_module",
     "usable", "hex"]
    ("val _ = let " ^
     "fun write_modules {theories, directory, base_state, output, limit} = " ^
     "let " ^
     "val lines = ref ([] : string list); " ^
     "fun note line = lines := line :: !lines; " ^
     "fun message x = String.translate (fn c => if Char.isCntrl c then \" \" else String.str c) " ^
     "(General.exnMessage x); " ^
     "fun report written = " ^
     "(let val out = TextIO.openOut (OS.Path.concat (TheoryModules.absolute output, " ^
     HolbuildToolchain.sml_string module_writer_report ^ ")) " ^
     "in List.app (fn l => TextIO.output (out, l ^ \"\\n\")) (rev (!lines)); TextIO.closeOut out end " ^
     "handle x as Interrupt => PolyML.Exception.reraise x | _ => (); written) " ^
     "in report " ^
     "(case (TheoryModules.eligible () andalso TheoryModules.unchanged_bindings (), " ^
     "TheoryModules.base_id_of base_state handle OS.SysErr _ => NONE) of " ^
     "(true, SOME base_id) => " ^
     "(let " ^
     "val _ = note (\"base \" ^ TheoryModules.hex base_id); " ^
     "val directory = TheoryModules.absolute directory; " ^
     "val output = TheoryModules.absolute output; " ^
     "val bindings = TheoryModules.core_bindings (); " ^
     "fun header sml = " ^
     "let val input = HOLFileSys.openIn sml; " ^
     "fun read lines = case TextIO.inputLine input of NONE => lines " ^
     "| SOME line => if String.isSubstring \"path = path\" line then line :: lines " ^
     "else read (line :: lines); " ^
     "val text = String.concat (rev (read [])) before HOLFileSys.closeIn input; " ^
     "fun literal key = " ^
     "let val (_, rest) = Substring.position key (Substring.full text); " ^
     "val rest = Substring.dropl Char.isSpace (Substring.triml (size key) rest) " ^
     "in case Substring.getc rest of " ^
     "SOME (#\"\\\"\", rest) => " ^
     "let val (value, close) = Substring.splitl (fn c => c <> #\"\\\"\") rest " ^
     "in if Substring.isEmpty close then NONE else SOME (Substring.string value) end " ^
     "| _ => NONE end " ^
     "in case (literal \"thyname =\", literal \"hash =\") of " ^
     "(SOME thy, SOME hash) => SOME (thy, hash) | _ => NONE end " ^
     "handle IO.Io _ => NONE | OS.SysErr _ => NONE; " ^
     "fun entry sml = " ^
     "let val base = OS.Path.base sml " ^
     "in case header (base ^ \".sml\") of " ^
     "NONE => (TextIO.output (TextIO.stdErr, \"theory modules: no theory header in \" ^ sml ^ \"\\n\"); " ^
     "note (\"error \" ^ OS.Path.file base ^ \" no theory header\"); NONE) " ^
     "| SOME (thy, hash) => " ^
     "if TheoryReader.is_canonical thy then NONE " ^
     "else let val dat_digest = TheoryModules.file_digest (base ^ \".dat\") " ^
     "in SOME {base = base, thy = thy, hash = hash, dat_digest = dat_digest, " ^
     "file = TheoryModules.module_file base_id (thy, dat_digest)} end end; " ^
     "fun path (e : {base : string, thy : string, hash : string, dat_digest : string, file : string}) = " ^
     "OS.Path.concat (directory, #file e); " ^
     "fun missing e = not (TheoryModules.exists (path e)); " ^
     "fun through_last_missing entries = " ^
     "#2 (List.foldr (fn (e, (seen, acc)) => let val seen = seen orelse missing e " ^
     "in (seen, if seen then e :: acc else acc) end) (false, []) entries); " ^
     "fun decode e = TheoryReader.decode_thydata {thyname = #thy e, path = #base e ^ \".dat\", hash = #hash e}; " ^
     "fun outcome e what = note (what ^ \" \" ^ #thy e); " ^
     "fun save (e, name, written) = " ^
     "case decode e of " ^
     "(data, true) => " ^
     "(case TheoryModules.module_roots name (#dat_digest e) data bindings of " ^
     "SOME roots => (TheoryModules.save_module (OS.Path.concat (output, #file e)) base_id roots; " ^
     "outcome e \"written\"; written + 1) " ^
     "| NONE => (outcome e \"noroots\"; written)) " ^
     "| _ => (outcome e \"noncanonical\"; written); " ^
     "fun theory (e, written) = " ^
     "let val name = OS.Path.file (#base e) " ^
     "in if missing e then save (e, name, written) " ^
     "else case TheoryModules.read_module (path e) name (#thy e, #dat_digest e) of " ^
     "SOME m => if TheoryModules.usable m " ^
     "then (TheoryReader.register_kernel (#hash e) (#data m); outcome e \"registered\"; written) " ^
     "else ((PolyML.SaveState.releaseModule (#id m) handle x as Interrupt => PolyML.Exception.reraise x | _ => ()); " ^
     "ignore (decode e); outcome e \"refused\"; written) " ^
     "| NONE => (ignore (decode e); outcome e \"unreadable\"; written) end " ^
     "handle x as Interrupt => PolyML.Exception.reraise x " ^
     "| x => (TextIO.output (TextIO.stdErr, \"theory modules: \" ^ #thy e ^ \": \" ^ " ^
     "General.exnMessage x ^ \"\\n\"); note (\"error \" ^ #thy e ^ \" \" ^ message x); written); " ^
     "fun loop ([], written) = written " ^
     "| loop (entries as e :: rest, written) = " ^
     "if written >= limit then (note (\"unvisited \" ^ Int.toString (length entries)); written) " ^
     "else loop (rest, theory (e, written)) " ^
     "in case through_last_missing (List.mapPartial entry theories) of " ^
     "[] => (note \"needed 0\"; 0) " ^
     "| needed => (note (\"needed \" ^ Int.toString (length needed)); TheoryModules.mkdir output; loop (needed, 0)) end " ^
     "handle x as Interrupt => PolyML.Exception.reraise x " ^
     "| x => (TextIO.output (TextIO.stdErr, \"theory modules: \" ^ General.exnMessage x ^ \"\\n\"); " ^
     "note (\"status failed \" ^ message x); 0)) " ^
     "| (false, _) => (note \"status ineligible\"; 0) " ^
     "| (true, NONE) => (note \"status no-base-id\"; 0)) end " ^
     "in Meta.moduleWriter := SOME write_modules end;")

(* The writer script: loads HOL's module helper and replaces its writer
   (module_writer_line), records whether the toolchain can write modules,
   the base state's theories when [base_theories], and then writes the
   modules missing from the store.  quietbind runs only the first
   declaration of its text, so the recording and the call share one. *)
fun module_writer_script {output, base_state, base_theories, call} =
  let
    fun out file = HolbuildToolchain.sml_string (Path.concat (output, file))
    (* Writes nothing, but loads the helper, through Meta. *)
    val load_helper =
      if_structure_has "Meta" ["writeTheoryModules"]
        ("val _ = Meta.writeTheoryModules {theories = [], directory = " ^ HolbuildToolchain.sml_string output ^
         ", base_state = " ^ HolbuildToolchain.sml_string base_state ^
         ", output = " ^ HolbuildToolchain.sml_string output ^ ", limit = 0};")
    val record_base =
      if base_theories then
        "val _ = let val out = TextIO.openOut " ^ out module_store_base_theories ^
        " in List.app (fn thy => TextIO.output (out, thy ^ \"\\n\")) " ^
        "(List.filter TheoryReader.is_canonical (Theory.ancestry \"-\")); " ^
        "TextIO.closeOut out end; "
      else ""
  in
    load_helper ^ "\n" ^ module_writer_line ^ "\n" ^
    "val _ = let " ^
    "fun sub (ns : PolyML.NameSpace.nameSpace) name = " ^
    "Option.map PolyML.NameSpace.Structures.contents (#lookupStruct ns name); " ^
    "fun has values NONE = false | has values (SOME (ns : PolyML.NameSpace.nameSpace)) = " ^
    "List.all (Option.isSome o #lookupVal ns) values; " ^
    "val supported = has [\"writeTheoryModules\"] (sub PolyML.globalNameSpace \"Meta\") andalso " ^
    "has [\"showHierarchyWithIds\", \"saveDependentModuleBasic\"] " ^
    "(Option.mapPartial (fn ns => sub ns \"SaveState\") (sub PolyML.globalNameSpace \"PolyML\")) " ^
    "in if supported then CompilerSpecific.quietbind " ^
    HolbuildToolchain.sml_string ("val _ = let " ^ record_base ^ call ^ " in () end;") ^
    " else TextIO.closeOut (TextIO.openOut " ^ out module_store_unsupported ^ ") end;\n"
  end

(* Modules in the remote cache.  The writer below publishes the modules it
   stores, and fetches those another host published before it writes any.
   A module is named by the toolchain's exact identity (which fixes the
   base state, whose id HOL puts in the module and in its file name), by
   the store (named by the HOL directory, whose module helper writes the
   modules) and by the theory's .dat.  The entry lists the one module
   file, under the name HOL gave it. *)
val module_remote_header = "holbuild-theory-module-v2"

fun module_remote_key {toolchain, store, wanted, dat_sha256} =
  HolbuildHash.string_sha256
    (String.concat [module_remote_header, "\ntoolchain=", toolchain, "\nstore=", store,
                    "\nmodule=", wanted, "\ndat-sha256=", dat_sha256, "\n"])

(* Publishing may go on this long past the writer's deadline: the worker
   kills exec-action 20 s after module_writer_budget. *)
val module_publish_grace = Time.fromSeconds 10

(* Whether a remote request started now ends by DEADLINE even if it
   stalls: a request fails once it has moved no data for
   stall_timeout_seconds. *)
fun module_request_fits deadline =
  Time.<= (Time.+ (Time.now (), Time.fromSeconds (Int.toLarge HolbuildRemoteCache.stall_timeout_seconds)), deadline)

fun module_transfer_fits bounded deadline =
  if bounded then Time.< (Time.now (), deadline) else module_request_fits deadline

fun with_module_deadline bounded deadline f =
  HolbuildHttp.with_deadline (if bounded then SOME deadline else NONE)
    (fn () => HolbuildRemoteCache.retrying_within deadline f)

val module_confirmation_settle = Time.fromSeconds 1

(* Reserve one settle and a confirmation wave, even if the last transfer stalls. *)
fun module_confirmation_reserve deadline =
  Time.- (deadline, Time.+ (module_confirmation_settle, Time.fromSeconds 2))

(* Puts the module file SRC in STORE as NAME, unless the store has a
   module of that name: a name keeps the module it first held, whose id
   the deps heaps saved with it require (a module HOL writes again gets
   another id).  Whether SRC was put there. *)
fun install_module store {src, name} =
  (Posix.FileSys.link {old = src, new = Path.concat (store, name)}; true)
  handle e as OS.SysErr (_, SOME err) => if err = Posix.Error.exist then false else raise e

fun revalidate_module_action remote key =
  HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.get_action remote key)

fun settle_module_actions _ [] = ()
  | settle_module_actions confirm entries =
      (OS.Process.sleep module_confirmation_settle;
       parallel_all remote_probe_width confirm entries)

datatype published_module =
    DownloadedModule of {src : string, name : string}
  | MissingModuleBlob
  | UnusableModuleEntry

(* Only a confirmed cache miss permits repairing an existing entry. *)
fun download_published_module remote staging wanted fits text =
  case (shared_manifest_entries text handle Error _ => []) of
      [("file", sha, name)] =>
        if not (plain_file_name name andalso module_file_theory_part name = SOME wanted) then
          (warn ("ignoring the published theory module " ^ HolbuildHash.quote name ^ " for " ^ wanted);
           UnusableModuleEntry)
        else if not (fits ()) then UnusableModuleEntry
        else
          let
            val tmp = store_temp (Path.concat (staging, name))
            fun fetch () =
              case HolbuildRemoteCache.fetch_unlisted_blob_within HolbuildRemoteCache.stall_timeout_seconds
                     remote {hash = sha, dst = tmp} of
                  HolbuildCacheBackend.Hit => DownloadedModule {src = tmp, name = name}
                | HolbuildCacheBackend.Miss => (remove_file tmp; MissingModuleBlob)
                | _ => (remove_file tmp; UnusableModuleEntry)
          in
            fetch () handle e => (remove_file tmp; raise e)
          end
    | _ => (warn ("ignoring a malformed published theory module entry for " ^ wanted); UnusableModuleEntry)

fun install_downloaded_module store (file as {src, ...}) =
  (install_module store file before remove_file src) handle e => (remove_file src; raise e)

(* Fetches into STORE, by way of STAGING, the published ones of the
   WANTED modules, each a (`<theory>-<.dat SHA-1>.pmo`, remote key) pair,
   starting only requests that end by DEADLINE.  A module is installed
   only from an entry that lists one plain file named for it.  A miss or
   a failed fetch leaves the module to the writer, which looks again.  The
   result: how many entries were looked up, how many modules were
   installed, and the modules with no entry. *)
fun fetch_published_modules remote {store, staging, wanted, deadline} =
  let
    val remote_required = !HolbuildRemoteCache.fail_closed
    val probe_by = module_confirmation_reserve deadline
    val probes = ref 0
    val installed = ref 0
    val unpublished = ref ([] : string list)
    val observed = ref []
    val mutex = Mutex.mutex ()
    fun count f = (Mutex.lock mutex; f (); Mutex.unlock mutex)
    fun fits limit = module_transfer_fits remote_required limit
    fun fetch name text =
      case download_published_module remote staging name (fn () => fits deadline) text of
          DownloadedModule file =>
            if install_downloaded_module store file then count (fn () => installed := !installed + 1) else ()
        | _ => ()
    fun probe (item as (name, key)) =
      let fun get () = HolbuildRemoteCache.probe_action remote key
      in
        count (fn () => probes := !probes + 1);
        case HolbuildRemoteCache.revalidating get of
            {found = NONE, missing = true} => count (fn () => unpublished := name :: !unpublished)
          | {found = SOME _, ...} => count (fn () => observed := item :: !observed)
          | _ => ()
      end
    fun confirm (name, key) =
      HolbuildRemoteCache.required (fn () =>
        case revalidate_module_action remote key of SOME text => fetch name text | NONE => ())
    fun try limit work item =
      if not (fits limit) then ()
      else with_module_deadline remote_required limit (fn () => work item)
           handle Thread.Interrupt => raise Thread.Interrupt
                | e => warn ("theory module not fetched: " ^ General.exnMessage e)
  in
    HolbuildRemoveTree.remove_untrusted staging;
    ensure_dir staging;
    parallel_all remote_probe_width (try probe_by probe) wanted;
    settle_module_actions (try deadline confirm) (!observed);
    HolbuildRemoveTree.remove_untrusted staging;
    {probes = !probes, installed = !installed, unpublished = !unpublished}
  end

datatype module_confirmation = WrittenModule | ObservedModule of {src : string, name : string}

(* Stores a module only once the remote cache's entry for it is read back:
   its one URL can be a host cache in front of a shared store, and two
   hosts that both found no entry can both write one (put_action_if is not
   atomic), so even a single-node write is confirmed, and the entry read
   back wins.  A worker stores only modules published there; a local
   build stores its own module when it can't publish or confirm it. *)
fun converge_modules remote {store, staging, modules, deadline} =
  let
    val remote_required = !HolbuildRemoteCache.fail_closed
    val publish_by = module_confirmation_reserve deadline
    fun fits limit = module_transfer_fits remote_required limit
    val mutex = Mutex.mutex ()
    val installed = ref []
    val won = ref []
    val published = ref 0
    fun count f = (Mutex.lock mutex; f (); Mutex.unlock mutex)
    fun published_one () = count (fn () => published := !published + 1)
    fun install_own file =
      if install_module store {src = Path.concat (staging, file), name = file}
      then count (fn () => installed := file :: !installed) else ()
    fun local_fallback file = if remote_required then () else install_own file
    fun manifest file sha = shared_manifest module_remote_header NONE [("file", sha, file)]
    fun lookup key = revalidate_module_action remote key
    fun upload file =
      let
        val path = Path.concat (staging, file)
        val sha = HolbuildHash.file_sha256 path
      in
        case HolbuildRemoteCache.publish_hashed_blob remote {hash = sha, src = path} of
            HolbuildCacheBackend.Published => SOME sha
          | HolbuildCacheBackend.AlreadyPresent => SOME sha
          | _ => NONE
      end
    fun download limit file text =
      case module_file_theory_part file of
          SOME wanted => HolbuildRemoteCache.required (fn () =>
            download_published_module remote staging wanted (fn () => fits limit) text)
        | NONE => UnusableModuleEntry
    fun install_winner file downloaded =
      if install_downloaded_module store downloaded then count (fn () => won := file :: !won) else ()
    fun take_existing (file, key) text repair =
      case download publish_by file text of
          DownloadedModule downloaded => SOME (file, key, text, ObservedModule downloaded)
        | MissingModuleBlob => repair ()
        | UnusableModuleEntry => NONE
    fun heal (module as (file, key)) broken =
      let
        fun replace sha =
          let val text = manifest file sha
          in
            if fits publish_by andalso
               HolbuildRemoteCache.replace_action_everywhere remote {key = key, text = text}
               = HolbuildCacheBackend.Published
            then SOME (file, key, text, WrittenModule)
            else (local_fallback file; NONE)
          end
      in
        case (if fits publish_by then upload file else NONE) of
            SOME sha =>
              if not (fits publish_by) then (local_fallback file; NONE)
              else
                (* Uploading the blob can outlast another host's repair. *)
                (case HolbuildRemoteCache.required (fn () => lookup key) of
                     SOME current =>
                       if current = broken then replace sha
                       else take_existing module current (fn () => (local_fallback file; NONE))
                   | NONE => (local_fallback file; NONE))
          | NONE => (local_fallback file; NONE)
      end
    fun use_existing module text = take_existing module text (fn () => heal module text)
    fun one (module as (file, key)) =
      if not (fits publish_by) then (local_fallback file; NONE)
      else
        case lookup key of
            SOME text => use_existing module text
          | NONE =>
              case (if fits publish_by then upload file else NONE) of
                  NONE => (local_fallback file; NONE)
                | SOME sha =>
                    let val text = manifest file sha
                    in
                      if not (fits publish_by) then (local_fallback file; NONE)
                      else
                        case HolbuildRemoteCache.revalidating (fn () =>
                               HolbuildRemoteCache.put_action_if (fn () => fits publish_by)
                                 remote HolbuildCacheBackend.PutIfAbsent {key = key, text = text}) of
                            HolbuildCacheBackend.Published => SOME (file, key, text, WrittenModule)
                          | HolbuildCacheBackend.Conflict at =>
                              if at <> hd (HolbuildRemoteCache.action_urls remote key)
                              then (local_fallback file; NONE)
                              else if not (fits publish_by) then NONE
                              else (case lookup key of SOME winner => use_existing module winner | NONE => NONE)
                          | _ => (local_fallback file; NONE)
                    end
    fun read_back (file, key, text, pending) =
      let
        (* A local build keeps a module it couldn't confirm. *)
        fun unconfirmed () =
          if remote_required then ()
          else
            case pending of
                ObservedModule downloaded => install_winner file downloaded
              | WrittenModule => (published_one (); install_own file)
        fun confirmed () =
          case pending of
              ObservedModule downloaded => install_winner file downloaded
            | WrittenModule =>
                (HolbuildRemoteCache.refresh_action_replicas remote key
                   (HolbuildRemoteCache.action_metadata remote key text)
                   (SOME (hd (HolbuildRemoteCache.action_urls remote key)));
                 published_one ();
                 install_own file)
        fun latest () =
          if not (fits deadline) then unconfirmed ()
          else
            case HolbuildRemoteCache.required (fn () => lookup key) of
                SOME found =>
                  if found = text then confirmed ()
                  else (case download deadline file found of
                            DownloadedModule downloaded => install_winner file downloaded
                          | _ => ())
              | NONE => unconfirmed ()
      in
        case pending of
            ObservedModule {src, ...} => ((latest () before remove_file src) handle e => (remove_file src; raise e))
          | WrittenModule => latest ()
      end
    fun guarded limit f file =
      with_module_deadline remote_required limit f
      handle Thread.Interrupt => raise Thread.Interrupt
           | e => (warn ("theory module not published: " ^ General.exnMessage e); local_fallback file)
    val confirm = ref []
    val _ =
      transfer_all (fn module as (file, _) =>
        guarded publish_by (fn () =>
          case one module of
              SOME pending => count (fn () => confirm := pending :: !confirm)
            | NONE => ()) file) modules
  in
    settle_module_actions (fn pending as (file, _, _, _) =>
      guarded deadline (fn () => read_back pending) file) (!confirm);
    {installed = !installed, won = !won, published = !published}
  end

(* The remote keys of the MISSING modules (expected_modules); the
   toolchain is hashed only when some are missing. *)
fun module_remote_keys tc [] = []
  | module_remote_keys tc missing =
      let
        val toolchain = HolbuildToolchain.toolchain_key tc
        val shas = HolbuildHash.files_sha256 (map #2 missing)
      in
        ListPair.mapEq
          (fn ((wanted, _), sha) =>
              (wanted, module_remote_key {toolchain = toolchain, store = module_store_id (#holdir tc),
                                          wanted = wanted, dat_sha256 = sha}))
          (missing, shas)
      end

(* Restore missing or mismatched modules from the heap manifest. These are
   the blobs saved with the heap, even if the action's .dat files changed.
   A blob whose id isn't the one the heap requires isn't installed: the
   files it was found for are returned, with the digests of the blobs
   every cache node answered 404 for. *)
fun fetch_heap_modules remote tc wanted =
  let
    val store = module_store tc
    val staging = store_temp (Path.concat (store, ".heap-modules"))
    val deadline = Time.+ (Time.now (), shared_heap_wait)
    fun fetch ((sha, file, id), other_id, lost) =
      if not (module_request_fits deadline) then ()
      else
        let
          val tmp = Path.concat (staging, file)
          (* The heap entry already names the blob. A replica may have the
             entry before the replica holding the module has uploaded it. *)
          fun get () = HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.retrying_within deadline (fn () =>
            HolbuildRemoteCache.fetch_unlisted_blob_within
                 HolbuildRemoteCache.stall_timeout_seconds remote {hash = sha, dst = tmp}))
        in
          case get () of
              HolbuildCacheBackend.Hit =>
                if module_file_has_id (id, tmp) then FS.rename {old = tmp, new = Path.concat (store, file)}
                else (other_id := true; remove_file tmp)
            | HolbuildCacheBackend.Miss => (lost := true; remove_file tmp)
            | _ => remove_file tmp
        end
        handle e => warn ("theory module not fetched: " ^ General.exnMessage e)
    val fetches = map (fn w => (w, ref false, ref false)) wanted
    fun flagged pick = List.mapPartial (fn (w, other_id, lost) => if !(pick (other_id, lost)) then SOME w else NONE) fetches
  in
    if null wanted then {other_ids = [], lost = []}
    else
      (HolbuildRemoveTree.remove_untrusted staging;
       ensure_dir staging;
       parallel_all remote_probe_width fetch fetches;
       HolbuildRemoveTree.remove_untrusted staging;
       {other_ids = map #2 (flagged #1), lost = map #1 (flagged #2)})
  end
  handle e => (warn ("theory modules not fetched: " ^ General.exnMessage e); {other_ids = [], lost = []})

(* A remote action only reads the host's HOL theory modules (the child
   policy), so that no action can plant one another loads.  After a
   theory action's result, the worker fetches the modules missing from
   the store for the theories the action loads that another host
   published; then a child that runs no project code writes the
   modules still missing, from their restored .dat files alone (HOL's
   Meta.writeTheoryModules), and the worker stores and publishes only
   the modules still missing, named for those theories' current .dat
   files, each as first published (converge_modules), never replacing a
   stored one.  Each theory is given after its parents: the
   project's from the spec, the toolchain's beside their objects in its
   sigobj.  Neither starts when the toolchain's HOL has no module helper,
   when an earlier writer found it cannot write modules, when the store
   has its base theories and lacks fewer than module_writer_min_missing of
   the modules wanted, while another process writes to the store or the
   cache cap's sweep removes it, or with less than module_writer_min_time
   left before DEADLINE.  The child is killed at DEADLINE or after
   module_writer_time; HOL writes each module whole (to a temporary name,
   then renamed), so the modules it finished are stored all the same.  A
   failure leaves later actions to load from .dat files.  The result: how
   many modules were stored by the writer, of how many missing, and how
   many entries were looked up in the remote cache, and how many modules
   were fetched and published. *)
(* The modules a child loading LOADS and the theories DEPS may use, as
   `<theory>-<.dat SHA-1>.pmo` names, each with its theory's base path,
   parents first; and the store's base theories, once a writer recorded
   them. *)
fun expected_modules root tc {deps, loads} =
  let
    val store = module_store tc
    val base_theories_file = Path.concat (store, module_store_base_theories)
    val project =
      map (fn {target, stem, ...} =>
              (theory_name_from_logical (#2 (target_name target)), in_root root stem))
          deps
    fun toolchain_base name =
      let val uo = Path.concat (Path.concat (#holdir tc, "sigobj"), name ^ "Theory.uo")
      in SOME (Path.concat (Path.dir (FS.realPath uo), name ^ "Theory"))
      end
      handle OS.SysErr _ => NONE
    (* A late parent loading ahead waits for has no .dat yet. *)
    fun base name =
      case List.find (fn (n, _) => n = name) project of
          SOME (_, stem) => if file_exists (stem ^ ".dat") then SOME stem else NONE
        | NONE => toolchain_base name
    (* The base state's theories have no modules, so they count as seen. *)
    val base_theories =
      if file_exists base_theories_file
      then SOME (String.tokens Char.isSpace (read_text base_theories_file))
      else NONE
    (* Parents first; a name with no files is no theory of this build. *)
    fun visit (name, (seen, order)) =
      if Binaryset.member (seen, name) then (seen, order)
      else
        case base name of
            NONE => (Binaryset.add (seen, name), order)
          | SOME b =>
              let
                val parents =
                  map #1 (Binarymap.listItems (parse_dat_parent_hashes (read_dat_header (b ^ ".dat"))))
                val (seen', order') = List.foldl visit (Binaryset.add (seen, name), order) parents
              in
                (seen', (name, b) :: order')
              end
    (* The action's direct HOL theory imports, and its project theories. *)
    val roots =
      List.mapPartial
        (fn LoadTheory name =>
              if has_suffix "Theory" name then SOME (drop_suffix "Theory" name) else NONE
          | _ => NONE)
        loads @ map #1 project
    val seen0 = Binaryset.addList (Binaryset.empty String.compare, getOpt (base_theories, []))
    val theories = rev (#2 (List.foldl visit (seen0, []) roots))
    val expected =
      ListPair.mapEq (fn ((name, b), sha1) => (name ^ "-" ^ sha1 ^ ".pmo", b ^ ".dat"))
        (theories, hol_files_sha1 (map (fn (_, b) => b ^ ".dat") theories))
  in
    {expected = expected, theories = theories, base_theories = base_theories}
  end

(* The EXPECTED names (expected_modules) of which no file of LISTING, a
   store's file names, is a module under any id. *)
fun unstored_modules listing expected =
  let
    val stored = Binaryset.addList (Binaryset.empty String.compare, List.mapPartial module_file_theory_part listing)
  in
    List.filter (fn name => not (Binaryset.member (stored, name))) expected
  end

(* The expected module names (expected_modules) of the action's theories,
   once found, by a restore's look at a short heap (declines_short_heap) or
   a published heap's count (captured_missing); and how many of

   them the host's store lacks, for the action's modstoremissn. *)
val cone_modules = ref (NONE : string list option)
val store_missing_modules = ref (NONE : int option)

fun cone_module_names root tc wanted =
  case !cone_modules of
      SOME names => names
    | NONE =>
        let val names = map #1 (#expected (expected_modules root tc wanted))
        in cone_modules := SOME names; names end

fun count_store_missing store names =
  store_missing_modules := SOME (length (unstored_modules (map Path.file (HolbuildCache.children store)) names))

(* The deps heaps a host declined (declines_short_heap), a file
   `<heap key>-<heap SHA-256>` each, in a directory of its toolchain's
   module store. *)
val module_store_declined_heaps = ".declined-heaps"

(* Whether a restore declines the published deps heap HEAP, whose entry
   ENTRY is under KEY, to preload afresh: the entry is short
   (short_heap_entry), the toolchain writes modules, the cone expects at
   least module_writer_min_missing modules, of which this host's store now
   lacks fewer, and no action on the host has declined that heap before.
   The preload then saves a heap that loads them, which replaces the entry
   (publish_shared_checkpoints).  The decline is reserved at once, by
   creating its file exclusively, so that of the actions restoring the
   heap at the same time only one preloads; it stays unless the run
   preloads nothing (release_heap_decline).  Declining only once bounds
   what a heap that comes out short again (HOL refused a module) costs, as
   the host goes on restoring the published one. *)
val declining_heap = ref (NONE : string option)

fun reserve_heap_decline path =
  let
    val mode = Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.iwusr,
                                      Posix.FileSys.S.irgrp, Posix.FileSys.S.iroth]
  in
    ensure_dir (Path.dir path);
    Posix.IO.close (Posix.FileSys.createf (path, Posix.FileSys.O_WRONLY, Posix.FileSys.O.excl, mode));
    true
  end
  handle e as OS.SysErr (_, SOME err) => if err = Posix.Error.exist then false else raise e

fun heap_decline_record tc {key, heap, entry = _} =
  Path.concat (Path.concat (module_store tc, module_store_declined_heaps), key ^ "-" ^ heap)

(* Whether declines_short_heap may decline FOUND, judged without naming
   its cone's modules, which needs the dependencies' files: the entry is
   short, the toolchain writes modules, the host's store holds one at
   least, and no action on the host has declined that heap before. *)
fun may_decline_short_heap tc found =
  module_writer_supported tc andalso short_heap_entry true (#entry found) andalso
  List.exists (Option.isSome o module_file_theory_part o Path.file) (HolbuildCache.children (module_store tc)) andalso
  not (path_exists (heap_decline_record tc found))

fun declines_short_heap root tc wanted found =
  may_decline_short_heap tc found andalso
  let
    val store = module_store tc
    val names = cone_module_names root tc wanted
    val _ = count_store_missing store names
    val record = heap_decline_record tc found
    val min = module_writer_min_missing ()
  in
    length names >= min andalso valOf (!store_missing_modules) < min andalso reserve_heap_decline record andalso
    (declining_heap := SOME record;
     add_restore_step "rstheapdeclinen" 1;
     HolbuildStatus.message_stdout "declined the shared deps-loaded heap: it lacks theory modules this host has\n";
     true)
  end
  handle e => (warn ("kept the shared deps-loaded heap: " ^ General.exnMessage e); false)

(* Gives the restore's decline, if any, back, for a run that preloaded
   nothing: a later action on the host may decline the heap. *)
fun release_heap_decline () =
  case !declining_heap before declining_heap := NONE of
      NONE => ()
    | SOME record => remove_file record

(* What a module writer run did, for module_store_trace: none ran, and
   why (`covered`: no expected module missing; `threshold`: fewer missing
   than module_writer_min_missing; `locked`: another process writes the
   store; `time`: too little left before the deadline; `failed`: an error
   before it started; fill_module_store also traces `unsupported`: no
   module writer for the HOL), or its run failed, or it left
   REPORT (module_writer_report, [] for none), KILLED whether it was
   killed at its deadline, and wrote OUTPUTS, the
   modules (file names) of which were DISCARDED (theory not missing when
   it ran), or INSTALLED, or replaced by the module another writer
   published first (WON), or found stored under its own name (EXISTING),
   or else under another name (OTHER), or still ABSENT. *)
datatype module_writer_run =
    WriterNotRun of string
  | WriterRefused
  | WriterRan of {report : string list, killed : bool, outputs : int, discarded : string list,
                  installed : int, existing : int, other : int, absent : string list, won : int}

(* The trace of an action's module store on the worker's line after the
   result, for telling why expected modules weren't loaded or written:
   the distinct base ids of the store's module FILES when the writer's
   gate last listed them, with how many modules each has; how many of the
   EXPECTED modules (`<theory>-<.dat SHA-1>.pmo`) it held under no id; and
   HOL's base id and how many it held under that id or only under
   another, once a writer reported it; and what the writer RUN did.
   Examples are bounded, and what the writer reported is checked, so the
   line stays short and on one line. *)
fun module_store_trace {files, expected, run} =
  let
    fun short id = String.substring (id, 0, Int.min (12, size id))
    fun clean text =
      let
        val text = String.map (fn c => if Char.isGraph c andalso c <> #"," andalso c <> #";" then c else #"_") text
      in
        String.substring (text, 0, Int.min (80, size text))
      end
    fun hex text = text <> "" andalso CharVector.all Char.isHexDigit text
    fun count key xs =
      List.foldl (fn (x, acc) =>
                     case List.find (fn (k, _) => k = key x) acc of
                         SOME _ => map (fn (k, n) => if k = key x then (k, n + 1) else (k, n)) acc
                       | NONE => acc @ [(key x, 1)])
                 [] xs
    fun most_first (x : string * int, []) = [x]
      | most_first (x, y :: ys) = if #2 x > #2 y then x :: y :: ys else y :: most_first (x, ys)
    val ids = List.foldl most_first [] (count (fn id => id) (List.mapPartial module_file_base_id files))
    val ids_field =
      " modules_ids=" ^ Int.toString (length ids) ^
      (if null ids then ""
       else ":" ^ String.concatWith "," (map (fn (id, n) => short id ^ "x" ^ Int.toString n) (List.take (ids, Int.min (4, length ids)))))
    val report = case run of WriterRan {report, ...} => report | _ => []
    fun fields line = String.tokens (fn c => c = #" ") line
    fun values key = List.mapPartial (fn line => case fields line of k :: rest => if k = key then SOME rest else NONE | [] => NONE) report
    val base = case values "base" of [id] :: _ => if hex id then SOME id else NONE | _ => NONE
    fun set xs = Binaryset.addList (Binaryset.empty String.compare, xs)
    val names = set files
    val stored = set (List.mapPartial module_file_theory_part files)
    val neither = List.filter (fn part => not (Binaryset.member (stored, part))) expected
    val store_fields =
      " modules_expected=" ^ Int.toString (length expected) ^ " modules_neither=" ^ Int.toString (length neither) ^
      (case base of
           NONE => " modules_base=unavailable modules_exact=? modules_foreign=?"
         | SOME id =>
             let
               val exact = List.filter (fn part => Binaryset.member (names, id ^ "-" ^ part)) expected
             in
               " modules_base=" ^ short id ^ " modules_exact=" ^ Int.toString (length exact) ^
               " modules_foreign=" ^ Int.toString (length expected - length exact - length neither)
             end)
    (* A module file as its short base id and theory part. *)
    fun file f =
      case (module_file_base_id f, module_file_theory_part f) of
          (SOME id, SOME part) => short id ^ "-" ^ part
        | _ => f
    val outcomes = ["written", "registered", "refused", "unreadable", "noncanonical", "noroots", "error"]
    fun named key = List.mapPartial (fn rest => case rest of name :: _ => SOME name | [] => NONE) (values key)
    fun examples (key, names) =
      if null names then NONE
      else SOME (key ^ ":" ^ String.concatWith "," (map clean (List.take (names, Int.min (3, length names)))))
    fun with_message (name :: message) = name ^ "(" ^ String.concatWith " " message ^ ")"
      | with_message [] = ""
    val writer_fields =
      case run of
          WriterNotRun why => " modules_writer=none:" ^ why
        | WriterRefused => " modules_writer=refused"
        | WriterRan {killed, outputs, discarded, installed, existing, other, absent, won, ...} =>
            let
              (* The writer leaves its report once its theories are done:
                 one killed at its deadline leaves none. *)
              val status =
                case (killed, report, values "status") of
                    (true, _, _) => "killed"
                  | (_, [], _) => "noreport"
                  | (_, _, (s :: _) :: _) =>
                      if List.exists (fn known => known = s) ["ineligible", "no-base-id", "failed"] then s else "?"
                  | _ => "ran"
              fun number key =
                case values key of
                    [n] :: _ => if n <> "" andalso size n <= 9 andalso CharVector.all Char.isDigit n then n else "?"
                  | _ => "0"
              val counts =
                List.mapPartial (fn key => case length (values key) of 0 => NONE | n => SOME (key ^ ":" ^ Int.toString n))
                  outcomes
              val failed = List.mapPartial (fn "failed" :: message => SOME (String.concatWith " " message) | _ => NONE)
                             (values "status")
              val sample =
                List.mapPartial examples
                  (map (fn key => (key, named key)) ["refused", "unreadable", "noncanonical", "noroots"] @
                   [("error", map with_message (values "error")), ("failed", failed),
                    ("discarded", map file discarded), ("absent", map file absent)])
            in
              " modules_writer=" ^ String.concatWith "," (status :: ("needed:" ^ number "needed") ::
                                                         ("unvisited:" ^ number "unvisited") :: counts) ^
              " modules_outputs=files:" ^ Int.toString outputs ^ ",discarded:" ^ Int.toString (length discarded) ^
              ",installed:" ^ Int.toString installed ^ ",existing:" ^ Int.toString existing ^
              ",other:" ^ Int.toString other ^ ",absent:" ^ Int.toString (length absent) ^
              " modules_won=" ^ Int.toString won ^
              (if null sample then "" else " modules_examples=" ^ String.concatWith ";" sample)
            end
  in
    ids_field ^ store_fields ^ writer_fields
  end

fun write_missing_modules remote root tc wanted deadline =
  let
    val store = module_store tc
    val {expected, theories, base_theories} = expected_modules root tc wanted
    (* The store's files when the writer's gate last listed them, and
       what the writer did, for module_store_trace. *)
    val listing = ref []
    val run = ref (WriterNotRun "failed")
    fun missing_modules () =
      let
        val _ = listing := map Path.file (HolbuildCache.children store)
        val names = Binaryset.addList (Binaryset.empty String.compare, unstored_modules (!listing) (map #1 expected))
      in
        List.filter (fn (e, _) => Binaryset.member (names, e)) expected
      end
    fun worth_writing missing =
      not (null missing) andalso
      not (isSome base_theories andalso length missing < module_writer_min_missing ())
    fun not_worth missing = WriterNotRun (if null missing then "covered" else "threshold")
    (* HOL maps <dir>/xTheory.sml to <dir>/.hol/objs/xTheory.sml itself,
       so it is given the unmapped name of a toolchain theory. *)
    fun hol_name b =
      let val dir = Path.dir b
      in
        if Path.file dir = "objs" andalso Path.file (Path.dir dir) = ".hol"
        then Path.concat (Path.dir (Path.dir dir), Path.file b)
        else b
      end
    (* Inside the store, so that the modules are linked into it on its file
       system, however a worker's containers mount the stores.  The writer
       may write only here, and the store's lock keeps it to one writer. *)
    val output = Path.concat (store, ".writer")
    val script = in_root root ".holbuild/theory-module-writer.sml"
    val log = in_root root ".holbuild/theory-module-writer.log"
    (* Tests prepend newline-separated paths to fixtures for the writer. *)
    val test_theories =
      case OS.Process.getEnv "HOLBUILD_TEST_WRITER_THEORY" of
          SOME paths => String.tokens (fn c => c = #"\n") paths
        | NONE => []
    val call =
      "val _ = Meta.writeTheoryModules {theories = [" ^
      String.concatWith ", " (map HolbuildToolchain.sml_string
                                (test_theories @ map (fn (_, b) => hol_name b ^ ".sml") theories)) ^
      "], directory = " ^ HolbuildToolchain.sml_string store ^
      ", base_state = " ^ HolbuildToolchain.sml_string (HolbuildToolchain.base_state tc) ^
      ", output = " ^ HolbuildToolchain.sml_string output ^
      ", limit = " ^ Int.toString (module_writer_limit ()) ^ "};"
    val expected_names = map #1 expected
    val installed = ref []
    val killed = ref false
    fun move_marker file =
      if file = module_store_unsupported orelse
         (file = module_store_base_theories andalso not (isSome base_theories))
      then FS.rename {old = Path.concat (output, file), new = Path.concat (store, file)}
      else ()
    (* Reserve time to publish and confirm the child's finished modules,
       when the child can still get its minimum running time. *)
    fun child_deadline () =
      let
        val now = Time.now ()
        fun earliest (a, b) = if Time.< (a, b) then a else b
        val limit = earliest (Time.+ (now, module_writer_time), deadline)
        val publish_by =
          Time.- (module_confirmation_reserve (Time.+ (deadline, module_publish_grace)),
                  Time.fromSeconds (Int.toLarge HolbuildRemoteCache.stall_timeout_seconds + 2))
      in
        (* With fail_closed, an open breaker raises rather than says the
           cache is off. *)
        if not (HolbuildRemoteCache.disabled () handle HolbuildRemoteCache.Unavailable _ => true) andalso
           Time.<= (Time.+ (now, module_writer_min_time), publish_by)
        then earliest (limit, publish_by)
        else limit
      end
    (* An action root keeps no file of the writer's. *)
    fun clean () =
      (remove_file script; remove_file log; HolbuildRemoveTree.remove_untrusted output)
    (* Whether the child ran, also one killed or that failed: only then
       are the modules it left in OUTPUT stored. *)
    fun write () =
      if Time.< (Time.- (deadline, Time.now ()), module_writer_min_time) then (run := WriterNotRun "time"; false)
      else
        let
          val _ = HolbuildRemoveTree.remove_untrusted output
          val _ = ensure_dir output
          val _ =
            write_text script
              (module_writer_script {output = output, base_state = HolbuildToolchain.base_state tc,
                                     base_theories = not (isSome base_theories),
                                     call = call})
          val ran =
            (killed := #timed_out (HolbuildToolchain.run_in_dir_to_file_by root
                                     (HolbuildToolchain.hol_subcommand_argv tc "run" @
                                      ["--noconfig", "--holstate", HolbuildToolchain.base_state tc, script])
                                     log child_deadline);
             true)
            handle e => (warn ("theory modules not written: " ^ General.exnMessage e); false)
        in
          if ran then List.app (move_marker o Path.file) (HolbuildCache.children output)
          else run := WriterRefused;
          ran
        end

    val remote_keys = module_remote_keys tc
    val missing = missing_modules ()
    val probed = ref 0
    val fetched = ref 0
    val published = ref 0
    (* Fetch what another host published, write what is still missing,
       and store and publish what the writer wrote of that.  HOL writes
       again a module it refused; the store keeps the one it has. *)
    fun fill () =
      let
        val keys = remote_keys missing handle e => (warn ("theory modules not fetched: " ^ General.exnMessage e); [])
        val _ =
          let
            val {probes, installed, ...} =
              fetch_published_modules remote
                {store = store, staging = output, wanted = keys,
                 deadline = Time.- (deadline, module_writer_min_time)}
          in
            probed := probes;
            fetched := installed
          end
          handle e => warn ("theory modules not fetched: " ^ General.exnMessage e)
        val still = missing_modules ()
        fun key_of file =
          Option.mapPartial
            (fn part => Option.map #2 (List.find (fn (wanted, _) => wanted = part) keys))
            (module_file_theory_part file)
        fun store_written () =
          let
            val report_file = Path.concat (output, module_writer_report)
            (* The child may have left anything under the report's name:
               no more than module_writer_report_bytes of it is read. *)
            val report =
              (if file_exists report_file then
                 let val input = TextIO.openIn report_file
                 in
                   String.tokens (fn c => c = #"\n")
                     (TextIO.inputN (input, module_writer_report_bytes) before TextIO.closeIn input)
                 end
               else [])
              handle IO.Io _ => [] | OS.SysErr _ => []
            val outputs = List.filter (isSome o module_file_theory_part) (map Path.file (HolbuildCache.children output))
            val (written, discarded) = List.partition (module_file_wanted (map #1 still)) outputs
            (* A worker cannot share a module whose .dat could not be
               hashed. Only a standalone writer keeps these files. *)
            val unkeyed =
              if !HolbuildRemoteCache.fail_closed then []
              else List.filter (fn file => install_module store {src = Path.concat (output, file), name = file})
                     (List.filter (not o isSome o key_of) written)
            val result =
              converge_modules remote
                {store = store, staging = output,
                 modules = List.mapPartial (fn file => Option.map (fn key => (file, key)) (key_of file)) written,
                 deadline = Time.+ (deadline, module_publish_grace)}
            val _ = installed := unkeyed @ #installed result
            val _ = fetched := !fetched + length (#won result)
            val _ = published := #published result
            val stored = map Path.file (HolbuildCache.children store)
            fun has_part part = List.exists (fn f => module_file_theory_part f = SOME part) stored
            fun member files f = List.exists (fn x => x = f) files
            (* Convergence may leave a module uninstalled (no time, a
               failed fetch) whose name a restore stored meanwhile. *)
            val (existing, unstored) =
              List.partition (member stored)
                (List.filter (not o member (!installed @ #won result)) written)
            val (other, absent) = List.partition (fn f => has_part (valOf (module_file_theory_part f))) unstored
          in
            run := WriterRan {report = report, killed = !killed, outputs = length outputs, discarded = discarded,
                              installed = length (!installed), existing = length existing,
                              other = length other, absent = absent, won = length (#won result)}
          end
      in
        if worth_writing still then
          (* Tests hold the writer (HOLBUILD_TEST_WRITER_PAUSE) past its
             check for missing modules, for a restore to store one. *)
          ((if write () then (test_pause "HOLBUILD_TEST_WRITER_PAUSE"; store_written ()) else ()) before clean ())
          handle e => (clean (); raise e)
        else run := not_worth still
      end
  in
    if not (worth_writing missing) then run := not_worth missing
    else
      (case HolbuildFileLock.try_acquire_path
              {path = Path.concat (store, module_store_writer_lock), obsolete_kind = NONE} of
           NONE => run := WriterNotRun "locked"
         | SOME lock =>
             ((if HolbuildFileLock.at_path lock then fill () else run := WriterNotRun "locked")
              before HolbuildFileLock.release lock)
             handle e => (HolbuildFileLock.release lock; raise e))
      handle e => warn ("theory modules not written: " ^ General.exnMessage e);
    {installed = length (!installed), missing = length missing, probed = !probed, fetched = !fetched,
     published = !published, trace = module_store_trace {files = !listing, expected = expected_names, run = !run}}
  end

(* A new store takes just the base-theories list from the newest older
   store that has one (v4, v3, then v2).  This lets the first preload fetch
   modules from the remote cache without inheriting older workers' module
   files. *)
fun seed_module_store tc =
  let
    val store = module_store tc
    fun base_theories dir = Path.concat (dir, module_store_base_theories)
    val file = base_theories store
  in
    if file_exists file then ()
    else
      case List.find file_exists
             (map (fn prefix => base_theories (exact_module_store prefix tc))
                  legacy_exact_module_store_prefixes @
              [base_theories (module_store_v2 (#holdir tc))]) of
          NONE => ()
        | SOME old =>
            let val tmp = store_temp file
            in
              ensure_dir store;
              (copy_binary old tmp; FS.rename {old = tmp, new = file})
              handle e => (remove_file tmp; raise e)
            end
  end
  handle e => warn ("theory module store not seeded: " ^ General.exnMessage e)

(* The writer for an action's theories, given until DEADLINE: how long it
   took, how many modules it stored of how many missing, how many entries it
   looked up in the remote cache, and how many modules it fetched and
   published. *)
fun fill_module_store remote root tc wanted deadline =
  let
    val t0 = Time.now ()
    fun none why = {installed = 0, missing = 0, probed = 0, fetched = 0, published = 0,
                    trace = " modules_writer=none:" ^ why}
    val {installed, missing, probed, fetched, published, trace} =
      (if module_writer_supported tc
       then (seed_module_store tc; write_missing_modules remote root tc wanted deadline)
       else none "unsupported")
      handle e => (warn ("theory modules not written: " ^ General.exnMessage e); none "failed")
  in
    {ms = Time.toMilliseconds (Time.- (Time.now (), t0)), installed = installed, missing = missing,
     probed = probed, fetched = fetched, published = published, trace = trace}
  end

(* Before a local build's child (build_theory), with a remote cache that
   is on: fills the store as a worker does after an action, run after run,
   each as long as a worker's (a deep cone takes several), while a run
   shares what it stores: until one fetches and publishes no module, or the
   cache goes off.  Its gates leave a store that
   lacks fewer than module_writer_min_missing of WANTED's modules as it
   is.  Writing the modules costs the run that writes them more than its
   child saves by loading them; only a remote cache spreads that over later
   runs and hosts.  Without one, the child's own loader writes a few as
   before. *)
fun fill_module_store_before_child {root, tc, wanted} =
  case HolbuildRemoteCacheConfig.url () of
      NONE => ()
    | SOME url =>
        let
          val remote = HolbuildRemoteCache.remote url
          fun cache_on () =
            not (HolbuildRemoteCache.disabled () handle HolbuildRemoteCache.Unavailable _ => true)
          fun fill () =
            if not (cache_on ()) then ()
            else
              let
                val {fetched, published, ...} =
                  fill_module_store remote root tc wanted (Time.+ (Time.now (), module_writer_budget))
              in
                if fetched + published > 0 then fill () else ()
              end
        in
          fill ()
        end

val _ = fill_modules_before_child := fill_module_store_before_child

(* The modules of a store whose remote cache entries were looked up and
   found missing (prefetch_modules), one `<theory>-<.dat SHA-1>.pmo` name
   and the time it was looked up, in seconds, per line.  A line older than
   module_probed_missing_life, or with no time, counts for nothing: another
   host may have published the module since. *)
val module_store_probed_missing = ".probed-missing"
val module_probed_missing_life = Time.fromSeconds 600

(* The lines of the probed-missing file TEXT still in force at NOW. *)
fun probed_missing_lines now text =
  let
    val oldest = Time.toSeconds (Time.- (now, module_probed_missing_life))
    fun fresh line =
      case String.tokens Char.isSpace line of
          [_, seconds] => (case LargeInt.fromString seconds of SOME t => t >= oldest | NONE => false)
        | _ => false
  in
    List.filter fresh (String.tokens (fn c => c = #"\n") text)
  end

(* How long prefetch_modules waits for the store's writer lock, and has
   for its requests: time for a stalled one (module_request_fits), and
   then some. *)
val module_prefetch_lock_wait = Time.fromSeconds 15
val module_prefetch_time = Time.fromSeconds (Int.toLarge HolbuildRemoteCache.stall_timeout_seconds + 15)

(* Before a theory action's first child, when it has no deps heap to
   resume from: fetches the modules the store lacks of the theories it
   loads (WANTED, as for fill_module_store) that another host published.
   A new store (for a new toolchain, or under a new name) would otherwise
   leave the action, and the deps heap it saves, without modules, until
   the writer ran after enough results.  Only when the store lacks
   module_writer_min_missing or more modules not already found
   unpublished; before a writer has recorded the store's base theories,
   those count as missing too, and are found unpublished once.  It waits
   a little for the store's writer lock, so that actions starting
   together fetch a module once, and then goes on without it: installs
   are first-wins (install_module), and a writer can hold the lock for a
   minute. *)
fun prefetch_modules remote root tc wanted =
  if not (module_writer_supported tc) then ()
  else
    let
      val store = module_store tc
      val _ = seed_module_store tc
      val probed_file = Path.concat (store, module_store_probed_missing)
      fun probed () =
        if file_exists probed_file then probed_missing_lines (Time.now ()) (read_text probed_file) else []
      fun unprobed () =
        let
          val {expected, ...} = expected_modules root tc wanted
          val known =
            Binaryset.addList
              (Binaryset.empty String.compare,
               List.mapPartial (module_file_theory_part o Path.file) (HolbuildCache.children store) @
               map (hd o String.tokens Char.isSpace) (probed ()))
          val missing = List.filter (fn (e, _) => not (Binaryset.member (known, e))) expected
        in
          if length missing >= module_writer_min_missing () then missing else []
        end
      val give_up = Time.+ (Time.now (), module_prefetch_lock_wait)
      fun acquire () =
        case HolbuildFileLock.try_acquire_path
               {path = Path.concat (store, module_store_writer_lock), obsolete_kind = NONE} of
            SOME lock => SOME lock
          | NONE =>
              if Time.>= (Time.now (), give_up) then NONE
              else (OS.Process.sleep (Time.fromMilliseconds 200); acquire ())
      fun fetch () =
        case unprobed () of
            [] => ()
          | missing =>
              let
                val {unpublished, ...} =
                  fetch_published_modules remote
                    {store = store, staging = store_temp (Path.concat (store, ".prefetch")),
                     wanted = module_remote_keys tc missing,
                     deadline = Time.+ (Time.now (), module_prefetch_time)}
                val now = LargeInt.toString (Time.toSeconds (Time.now ()))
                val tmp = store_temp probed_file
              in
                (* Rewritten whenever there is a record: it drops the
                   expired lines. *)
                if null unpublished andalso not (file_exists probed_file) then ()
                else
                  (write_text tmp (String.concat (map (fn line => line ^ "\n") (probed ()) @
                                                  map (fn name => name ^ " " ^ now ^ "\n") unpublished));
                   FS.rename {old = tmp, new = probed_file})
                  handle e => (remove_file tmp; raise e)
              end
    in
      if null (unprobed ()) then ()
      else
        case acquire () of
            NONE => fetch ()
          | SOME lock =>
              ((if HolbuildFileLock.at_path lock then fetch () else ()) before HolbuildFileLock.release lock)
              handle e => (HolbuildFileLock.release lock; raise e)
    end
    handle e => warn ("theory modules not prefetched: " ^ General.exnMessage e)

(* Tool caches (build --tool-cache NAME).  A theory child may keep files in
   HOLBUILD_TOOL_CACHE_DIR that a later action with the same dependency
   outputs and toolchain can reuse on any worker. The key uses the
   dependency outputs digest, with the spec key as a fallback. The worker
   restores the files before the theory script runs and publishes them after it, whether or
   not the build succeeded. The directory is flat and holds at most
   tool_cache_max_files files of tool_cache_max_bytes in all; a tool writes
   each file whole (to a temporary name, then renamed), as a failed build's
   files are published too; a link or special file there fails the
   publish.  Neither step fails the action: the child starts empty, or the cache keeps its entry. *)
val tool_cache_header = "holbuild-tool-cache-v1"
val tool_cache_max_files = 16
val tool_cache_max_bytes = 256 * 1024 * 1024

(* The previous load-context key is reported only as a diagnostic. *)
fun tool_cache_deps_keys spec_key (cutoff : early_cutoff option) =
  case cutoff of
      SOME {deps_output_key, deps_key, ...} => (deps_output_key, SOME deps_key)
    | NONE => (spec_key, NONE)

fun tool_cache_key (spec : action_spec) deps_key name =
  HolbuildHash.string_sha256
    (String.concat [tool_cache_header, "\nname=", name, "\ndeps_key=", deps_key,
                    "\ntoolchain=", action_text_value spec "toolchain"])

fun tool_cache_failure (Error msg) = msg
  | tool_cache_failure e = General.exnMessage e

fun tool_cache_listing dir =
  let
    val stream = FS.openDir dir
    fun loop acc =
      case FS.readDir stream of
          NONE => acc
        | SOME name => loop (name :: acc)
  in
    sort_strings (loop [] before FS.closeDir stream)
    handle e => (FS.closeDir stream; raise e)
  end

(* The (name, sha256) pairs a tool cache entry's TEXT lists, in its order. *)
fun tool_cache_entry_files text =
  let
    fun file (role, sha, name) =
      if role <> "file" orelse not (plain_file_name name) then
        raise Error ("malformed tool cache entry: " ^ role ^ " " ^ HolbuildHash.quote name)
      else (name, sha)
  in
    map file (shared_manifest_entries text)
  end

(* The files the remote cache holds under KEY, placed in DIR, as
   (name, sha256) pairs in name order; the names of the entry's files whose
   blobs the remote cache no longer holds (lost); and whether the entry is
   stale: it names such a blob, so the next publish replaces it even if
   the files are unchanged.  A cache in front of the remote's store (a
   host's bazel-remote over S3) can keep serving an entry the store has
   since replaced, as another host's publish does, so the entry is read
   from the store. *)
fun restore_tool_cache remote store key dir =
  let
    (* The host store keeps the files under family KEY, so a worker fetches
       each blob from the remote cache once. *)
    fun place (name, sha) =
      (place_shared_blob remote store key {sha = sha, dst = Path.concat(dir, name), save = false};
       SOME (name, sha))
      handle MissingSharedBlob _ =>
        (warn ("the tool cache lost file " ^ HolbuildHash.quote name ^ ": the remote cache has no blob " ^ sha);
         NONE)
  in
    case HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.get_action remote key) of
        NONE => {files = [], lost = [], stale = false}
      | SOME text =>
          let
            val files = tool_cache_entry_files text
            val placed = List.mapPartial place files
            val names = map #1 placed
            val lost = List.filter (fn name => not (member_string name names)) (map #1 files)
          in
            touch_dir (Path.concat(store, key));
            HolbuildStatus.message_stdout
              ("restored tool cache (" ^ Int.toString (length placed) ^ " files)\n");
            {files = placed, lost = lost, stale = not (null lost)}
          end
  end
  handle e => (warn ("not restoring the tool cache: " ^ tool_cache_failure e);
               remove_tree dir; ensure_dir dir; {files = [], lost = [], stale = false})

(* Publishes DIR's files under KEY unless they are the RESTORED ones and
   the entry isn't stale.  Other actions of the same ancestry may have
   published since this one restored, so the entry is read again right
   before it is replaced, and its files are kept unless this action wrote a
   file of the same name or the name is gone from DIR (deleted, dropped
   below, or LOST).  The bounds refuse a publish only for the files this
   action wrote (new, or changed since the restore); the files it kept are
   admitted in name order while they fit, so an entry that grew past the
   bounds from two publishes at once shrinks again.  A publish uploads
   every file of DIR it keeps, restored ones too: a host may have restored
   a file from its store after the remote cache dropped its blob, and the
   upload renews the blob there with the entry that names it.  STOP () says
   to stop before the next upload. *)
fun publish_tool_cache stop remote store key dir {files = restored, lost, stale} =
  let
    fun file name =
      let val path = Path.concat(dir, name)
      in
        if not (plain_file_name name) orelse not (Posix.FileSys.ST.isReg (Posix.FileSys.lstat path)) then
          raise Error ("not a plain file: " ^ HolbuildHash.quote name)
        else (name, path, Position.toInt (FS.fileSize path), HolbuildHash.file_sha256 path)
      end
    val files = map file (tool_cache_listing dir)
    val (kept, touched) =
      List.partition (fn (name, _, _, sha) => List.exists (fn r => r = (name, sha)) restored) files
    fun bytes entries = List.foldl (fn ((_, _, size, _), total) => total + size) 0 entries
    val _ =
      if length touched > tool_cache_max_files orelse bytes touched > tool_cache_max_bytes then
        raise Error (Int.toString (length touched) ^ " files of " ^ Int.toString (bytes touched) ^
                     " bytes exceed the limit of " ^ Int.toString tool_cache_max_files ^ " files of " ^
                     Int.toString tool_cache_max_bytes ^ " bytes")
      else ()
    fun admit (entry as (_, _, size, _), (admitted, count, total)) =
      if count < tool_cache_max_files andalso total + size <= tool_cache_max_bytes then
        (entry :: admitted, count + 1, total + size)
      else (admitted, count, total)
    val (admitted, _, _) = List.foldl admit ([], length touched, bytes touched) kept
    val entries = touched @ admitted
    val names = map #1 entries
    val gone = List.filter (fn name => not (member_string name names)) (map #1 restored @ lost)
    fun upload (name, path, _, sha) =
      (if stop () then raise Error "interrupted" else ();
       case HolbuildRemoteCache.publish_hashed_blob remote {hash = sha, src = path} of
           HolbuildCacheBackend.Published => ()
         | HolbuildCacheBackend.AlreadyPresent => ()
         | _ => raise Error ("could not upload " ^ name);
       store_add store key {sha = sha, src = path, save = false})
    (* The entry's files from other publishes, as the remote's store holds
       them now; none when it holds no entry or one that can't be read. *)
    fun others () =
      case HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.probe_action remote key) of
          {found = SOME text, ...} =>
            (List.filter (fn (name, _) => not (member_string name names orelse member_string name gone))
               (tool_cache_entry_files text)
             handle Error _ => [])
        | _ => []
    fun manifest files =
      shared_manifest tool_cache_header NONE
        (map (fn name => ("file", #2 (valOf (List.find (fn (n, _) => n = name) files)), name))
             (sort_strings (map #1 files)))
  in
    if not stale andalso null touched andalso length admitted = length restored then ()
    else
      let
        val _ = List.app upload entries
        val others = others ()
        val merged =
          map (fn (name, _, _, sha) => (name, sha)) entries @
          List.take (others, Int.min (length others, tool_cache_max_files - length entries))
      in
        case HolbuildRemoteCache.replace_action_everywhere remote {key = key, text = manifest merged} of
            HolbuildCacheBackend.Published =>
              HolbuildStatus.message_stdout
                ("published tool cache (" ^ Int.toString (length merged) ^ " files)\n")
          | HolbuildCacheBackend.AlreadyPresent => ()
          | _ => raise Error "could not publish the entry"
      end
  end
  handle e => warn ("not publishing the tool cache: " ^ tool_cache_failure e)

(* Loading ahead (exec-action --ahead-parent).  A late parent is a
   dependency whose action was still running when this one was claimed.
   The child starts loading at once: each late parent's load manifests are
   stand-ins whose wait step blocks until exec-action, polling the cache,
   has put the parent's real files in place (sml/ahead_load_runtime.sml says
   how the child checks them).  Everything exec-action decides is computed
   from files the child can't write: the late parents are restored in a
   staging directory outside the action root, and the dependencies
   present at the start are hashed before the child starts. *)

(* How long exec-action waits for its late parents; --ahead-wait-seconds.
   Counted from the run's start, so it covers the child's own load too,
   which takes most of an hour for some theories. *)
val ahead_wait_limit = ref (Time.fromSeconds 14400)
val ahead_poll_interval = Time.fromSeconds 2

(* Pipelining on remote workers (exec-action --pipeline, for a spec whose
   theory may pipeline): the theory builds as a pipelined build does
   locally, in one HOL process that defers its proofs.  Its outline goes to
   the remote cache as soon as the child publishes it, as an entry of its
   own under outline_action_key, never under the action's key.  Only a
   child loading ahead of the theory reads it, and only a child that
   pipelines itself.  Such a child keeps waiting for the theory's own
   entry, and installs or publishes nothing until that entry is in and its
   export passes the gate (export_mismatch) against the outline the child
   loaded; else the child is ahead-abandoned and builds again plain.  A
   pipelined build whose dependencies are all built that fails in a way a
   plain build might not builds again plain in the same action. *)
fun outline_action_key input_key = HolbuildHash.string_sha256 ("holbuild-outline-v1\n" ^ input_key ^ "\n")

(* Copies into SNAPSHOT the outline that the theory child in STAGE
   published, and its load metadata, while the child may still write the
   stage: only regular files, from the outline's own directory. *)
fun snapshot_outline stage logical snapshot =
  let
    val names = [logical ^ ".dat", logical ^ ".sig", logical ^ ".sml",
                 "holbuild-theory-parents.txt", "holbuild-theory-mldeps.txt"]
    val sources =
      map (fn name => Path.concat (stage_outline_dir stage, name)) (List.take (names, 3)) @
      map (fn name => Path.concat (stage, name)) (List.drop (names, 3))
    fun is kind path = kind (Posix.FileSys.lstat path) handle OS.SysErr _ => false
  in
    if is Posix.FileSys.ST.isDir (stage_outline_dir stage) andalso List.all (is Posix.FileSys.ST.isReg) sources
    then () else raise Error "could not copy the outline";
    HolbuildRemoveTree.remove_untrusted_strict snapshot;
    ensure_dir snapshot;
    ListPair.appEq (fn (src, name) => copy_binary src (Path.concat (snapshot, name))) (sources, names)
  end

(* Runs one ActionSpec, writes its result record and returns the exit code.
   `toolchain` ensures the spec's HOL toolchain and returns it; AHEAD_PARENTS are
   the late parents (--ahead-parent), each its input key and spec; PIPELINE
   lets the theory build pipelined if its spec allows it; CHECKOUT
   (--checkout) names the client checkout whose failed-prefix record the
   host keeps (local_record_key). *)
fun exec_action {spec_sha256, spec_file, result_file, cache_cap, share_heaps, deps_heap_only, toolchain, ahead_parents, pipeline,
                 last_host, checkout, answer_before_upload} =
  let
    val cancelled = ref false
    val publishing_checkpoints = ref false
    (* Publishing for later actions, which the client fetches neither. The
       tool cache of a passing action goes first, before its result, since
       the next build often starts as soon as the client has the result
       and would miss the entry (publish_tools_now).  A failed action
       publishes both before its result (share).  A passing action's
       shared checkpoints, and anything left over, run after the result:
       DEFERRED. *)
    val deferred = ref (fn () => ())
    (* A failed action that answers before its upload (ANSWER_BEFORE_UPLOAD,
       exec-action --answer-before-upload): STAGE_FAILED ATTEMPT puts the failed
       prefix it left into this host's store and record (StageOnly) and
       publishes its tool cache, and true then, with DEFERRED its upload. *)
    val stage_failed = ref (fn (_ : string) => false)
    val early_result = ref (NONE : (action_failure * string) option)
    val release_prefix_save = ref (fn () => ())
    val attempt_id = HolbuildTempPath.new_token ()
    val tools_first = ref (fn () => ())
    fun publish_tools_now () =
      let val publish = !tools_first
      in
        tools_first := (fn () => ());
        publish () handle e => warn ("tool cache publishing failed: " ^ General.exnMessage e)
      end
    (* The theory-module writer, which runs last after the result, given
       until a deadline (see fill_module_store): the files it reads from the
       action root, and the writer given the root it finds them in. *)
    val write_modules = ref NONE
    fun cancel _ =
      if !cancelled then () else
      (cancelled := true;
       HolbuildRemoteCache.refresh_replicas := false;
       HolbuildRemoteCache.retry_one_node := false;
       if !publishing_checkpoints then () else HolbuildToolchain.cleanup_active_children ())
    (* Keep the driver alive while it stops HOL and cleans up. The worker
       bounds this cleanup with a hard stop. *)
    val _ = Signal.signal (Posix.Signal.term, Signal.SIG_HANDLE cancel)
    val _ = Signal.signal (Posix.Signal.int, Signal.SIG_HANDLE cancel)
    fun check_cancelled () =
      if !cancelled then raise ActionFailed (UnavailableFailure, "interrupted") else ()
    val {acquire = acquire_record, close = close_record_locks} = record_locks cancelled
    val _ = HolbuildOffline.require_online "execute a remote action"
    val _ = HolbuildRemoteCache.fail_closed := true
    val start = Time.now ()
    (* The attempt's place among this host's: when its driver started, not
       when its build began, which hydration and reruns delay. *)
    val _ = run_started := start
    val remote =
      case HolbuildRemoteCacheConfig.url () of
          SOME url => HolbuildRemoteCache.remote url
        | NONE => raise Error "exec-action needs a remote cache: pass --remote-cache URL"
    val cache = cache_root ()
    val root = Path.concat(cache, "action")
    val checkpoint_root = Path.concat(cache, "checkpoints")
    val _ = HolbuildActionSandbox.enable (root, checkpoint_root)
    val _ = HolbuildActionSandbox.result_file :=
              Option.map (fn file => if Path.isAbsolute file then file else FS.getDir () ^ "/" ^ file) result_file
    val input_key = ref ""
    val target = ref ("", "")
    val peak = ref NONE
    (* Each phase's wall time, in the order they ran, for the result. *)
    val phases = ref ([] : (string * LargeInt.int) list)
    (* The hydrate time inside the current hol phase: a light hydrate's
       install before HOL starts from a fresh preload or after it passed,
       which is not HOL's and is left out of the phase's time, not its
       span. *)
    val hol_hydrate_ms = ref (0 : LargeInt.int)
    val hol_phase_start = ref NONE
    fun phase name f =
      let
        val _ = if name = "publish" orelse name = "log" then () else check_cancelled ()
        val t0 = Time.now ()
        val _ = if name = "hol" then (hol_hydrate_ms := 0; hol_phase_start := SOME t0) else ()
        fun record () =
          let val ended = Time.now ()
              val ms = Time.toMilliseconds (Time.-(ended, t0))
              val _ = if name = "hydrate" then hol_hydrate_ms := !hol_hydrate_ms + ms else ()
              val excluded = if name = "hol" then !hol_hydrate_ms else 0
              val spans = if List.exists (fn n => n = name) ["hol", "publish", "log"] then
                  [(name ^ "start", Time.toMilliseconds t0), (name ^ "end", Time.toMilliseconds ended)]
                else []
          in phases := (name, ms - excluded) :: spans @ !phases end
      in
        (f () before record ()) handle e => (record (); raise e)
      end
    val log_unavailable = ref NONE
    val log_required = ref false
    (* Why the pipelined attempt was given up for a plain build, if it was. *)
    val fallback = ref NONE
    (* The records of the dependencies a light hydrate didn't install,
       until they are. *)
    val light_records = ref (NONE : HolbuildActionResident.t option)
    (* A light build that passed though HOL found no file it asked for. *)
    exception LightRerun
    (* The analyser's scan of the action's script, started alongside the
       cache lookups (run_plain) for the build to take (take_early_scan):
       the source it scans, WAIT and STOP as start_in_background gives. *)
    val early_scan = ref NONE
    fun stop_early_scan () =
      case !early_scan of
          SOME {stop, ...} =>
            (* A scan that can't be stopped (no thread to stop it in) ends
               on its own; the action's verdict stands. *)
            (early_scan := NONE; stop () handle _ => ())
        | NONE => ()
    (* The early scan's wait, if it scanned SOURCE_TEXT at SOURCE_FILE and
       POLICY scans that way; the analyser's own time is phase analyserun.
       Any other is stopped.  It stays early_scan until it is waited for,
       so a build stopped before then still stops it. *)
    fun take_early_scan policy source_file source_text =
      case !early_scan of
          SOME (scan as {wait, ...}) =>
            if #source_file scan = source_file andalso #source_text scan = source_text andalso
               scans_with_proof_ir_plans policy then
              SOME (fn () =>
                      let val (scanned, took) = wait ()
                      in
                        early_scan := NONE;
                        phases := ("analyserun", Time.toMilliseconds took) :: !phases;
                        scanned
                      end)
            else (stop_early_scan (); NONE)
        | NONE => NONE
    (* A late parent's entry restores here, outside what the child may write;
       its outline in the other, and this action's own outline is copied to
       the third before it is published. *)
    val ahead_staging = Path.concat(cache, "action-ahead")
    val outline_staging = Path.concat(cache, "action-ahead-outline")
    val outline_snapshot = Path.concat(cache, "action-outline")
    (* The action root keeps its dependencies for the next action, recorded
       here, outside it; a theory child writes only these directories of it.
       Never reuse a writable directory inode across actions.  Shared heaps
       are linked from the store, where the child may only read them. *)
    val resident_file = Path.concat(cache, "action-resident")
    (* Only a root holding this marker is the one the records describe: a
       release that doesn't keep them removes the root, marker included,
       around its actions. *)
    val resident_marker = Path.concat(root, ".holbuild/resident")
    val resident = ref (Resident.empty ())
    (* What the theory child starts with (base_loaded_modules), found
       before any child runs: a load-ahead child holds the memory
       reservation the probe would wait for. *)
    val base_loaded = ref ([] : string list)
    val writable_dirs = map (fn dir => Path.concat(root, ".holbuild/" ^ dir)) ["stage", "logs", "tool-cache", "ahead"]
    (* Everything in the root but the trees the hydrate keeps and its marker:
       the writable directories and the files an action writes beside them. *)
    fun empty_writable strict =
      let
        val holbuild = Path.concat (root, ".holbuild")
        val kept = holbuild :: map (fn dir => Path.concat (holbuild, dir))
                                   ["obj", "packages", "action-src", "action-extra", "resident"]
        fun entries dir =
          map (fn name => Path.concat (dir, name))
              (HolbuildBuildPlan.list_dir dir handle HolbuildBuildPlan.Error _ => [])
      in
        List.app (if strict then HolbuildRemoveTree.remove_untrusted_strict else HolbuildRemoveTree.remove_untrusted)
          (checkpoint_root :: ahead_staging :: outline_staging :: outline_snapshot ::
           List.filter (fn path => not (List.exists (fn k => k = path) kept)) (entries root @ entries holbuild))
      end
    val theory_action = ref false
    (* After the result: only a theory action's root keeps anything. *)
    fun empty_root () =
      (if !theory_action then () else HolbuildRemoveTree.remove_untrusted root;
       empty_writable false)
    (* After the result, the module writer reads its inputs from a root of
       its own, as the worker's next action takes the action root over once
       this one lets go of its lock.  Per process: the previous action's
       writer may still be running. *)
    val writer_root = Path.concat (cache, writer_root_prefix ^ HolbuildFileLock.current_pid_text ())
    val writer_checkpoints = Path.concat (writer_root, "checkpoints")
    (* Links the writer's INPUTS from the action root into the writer root,
       before empty_root, and removes the roots of writers killed before
       they removed their own: SOME WRITE once they are there. *)
    fun stage_writer {inputs, write} =
      let
        fun stale path =
          let val name = Path.file path
          in
            String.isPrefix writer_root_prefix name andalso
            not (path_exists ("/proc/" ^ String.extract (name, size writer_root_prefix, NONE)))
          end
        fun stage path =
          let val (src, dst) = (in_root root path, in_root writer_root path)
          in ensure_parent dst; Posix.FileSys.link {old = src, new = dst} handle OS.SysErr _ => copy_binary src dst end
      in
        List.app HolbuildRemoveTree.remove_untrusted (List.filter stale (HolbuildCache.children cache));
        HolbuildRemoveTree.remove_untrusted writer_root;
        ensure_dir (Path.concat (writer_root, ".holbuild"));
        List.app stage inputs;
        SOME write
      end
      handle e =>
        (warn ("theory modules not written: " ^ General.exnMessage e);
         HolbuildRemoveTree.remove_untrusted writer_root;
         NONE)
    (* The hydrate's steps, after it in the report, also when it fails. *)
    fun add_hydrate_steps () = phases := !hydrate_steps @ !phases
    fun add_restore_steps () = phases := !restore_steps @ !phases
    fun prepare_tool_cache_dir name =
      let val dir = FS.fullPath root ^ "/.holbuild/tool-cache/" ^ name
      in
        ensure_dir dir;
        tool_cache_dir := SOME dir;
        dir
      end
    val tool_cache_restore = ref (NONE : {key : string, context_key : string option, files : int} option)
    (* The inputs of the shared heap key of the action built last, for the
       result's phases: the deps key it hashed, the deps' output key (with
       early cutoff), the loads' digest, how many of the spec's loads the
       cutoff skipped, and a digest of the key's other lines. Diagnostic
       only: when they can't be computed, the phases go without them. *)
    val heap_key_inputs =
      ref (NONE : {deps_key : string, deps_output : string option, preload : string, skipped : int,
                   rest : string} option)
    fun note_heap_key_inputs tc (spec : action_spec) (cutoff : early_cutoff option) (action : theory_action) =
      let val {preload, rest} = shared_heap_key_parts tc root action
      in
        heap_key_inputs :=
          SOME {deps_key = #deps_key action, deps_output = Option.map #deps_output_key cutoff,
                preload = preload, skipped = length (#loads spec) - length (#loads action),
                rest = HolbuildHash.string_sha256 (String.concatWith "\n" rest ^ "\n")}
      end
      handle e => (heap_key_inputs := NONE;
                   warn ("could not compute the shared heap key's inputs: " ^ General.exnMessage e))
    fun setup_tool_cache (spec : action_spec) cutoff =
      case #tool_cache spec of
          NONE => NONE
        | SOME name =>
            let
              val (deps_key, context) = tool_cache_deps_keys (#deps_key spec) cutoff
              val key = tool_cache_key spec deps_key name
              val dir = prepare_tool_cache_dir name
              val restored = phase "toolrestore" (fn () => restore_tool_cache remote (share_store cache) key dir)
              val context_key = Option.map (fn k => tool_cache_key spec k name) context
            in
              tool_cache_restore := SOME {key = key, context_key = context_key, files = length (#files restored)};
              SOME (key, dir, restored)
            end
    (* A theory child reads each scratch input in place, the local cache's
       blob itself, through .holbuild/scratch/<sha> in the root, which it
       may only read: a hard link, or across file systems (a worker
       container's root beside a host-mounted cache) a symbolic link.  The
       blob's hash was checked when it entered the cache, it is read-only
       and no child writes there.  A blob the cache lacks is fetched beside
       its name and linked there: a link, unlike a rename, never replaces a
       blob another action's child may already be reading.  Should that
       fail, the input is fetched into the root as any spec blob.
       scratch_blobs keeps each blob staged in place, touched again after
       each wait for a parent so cache eviction takes it last;
       scratch_symlinked keeps each one read across file systems and its
       identity, so a failure after it left the cache is retried rather
       than reported. *)
    val scratch_blobs : string list ref = ref []
    val scratch_symlinked : (string * (Posix.FileSys.dev * Posix.FileSys.ino) option) list ref = ref []
    fun scratch_input_lost () = List.exists (fn (path, id) => file_id path <> id) (!scratch_symlinked)
    fun touch_scratch_blobs () = List.app HolbuildCache.touch (!scratch_blobs)
    fun stage_scratch_input (spec : action_spec) =
      let
        val read_only = Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.irgrp, Posix.FileSys.S.iroth]
        val copied = ref 0
        fun fetch_into_cache sha blob =
          let val tmp = HolbuildCacheTransfer.temp_blob_path (HolbuildCache.blobs_dir cache) sha
          in
            (ensure_parent blob;
             case HolbuildRemoteCache.required (fn () =>
                    HolbuildRemoteCache.fetch_unlisted_blob remote {hash = sha, dst = tmp}) of
                 HolbuildCacheBackend.Hit =>
                   (Posix.FileSys.chmod (tmp, read_only);
                    (* EEXIST: another action published it first. *)
                    Posix.FileSys.link {old = tmp, new = blob} handle OS.SysErr _ => ())
               | HolbuildCacheBackend.Miss =>
                   raise ActionFailed (InputMissing ["blob " ^ sha], "blob " ^ sha ^ " is not in the cache")
               (* Also a failed write into the cache, so the root is tried. *)
               | HolbuildCacheBackend.Corrupt msg => raise Error ("cannot fetch blob " ^ sha ^ " into the cache: " ^ msg);
             remove_file tmp)
            handle e => (remove_file tmp; raise e)
          end
        fun stage sha =
          let
            val path = FS.fullPath root ^ "/.holbuild/scratch/" ^ sha
            val blob = HolbuildCache.blob_path cache sha
            (* Set when this input is fetched, counted once. *)
            val fetched = ref false
            fun across_mounts () =
              let
                val target = FS.fullPath blob
                (* Gone already: without its identity a later loss would go unseen. *)
                val id = case file_id target of
                             NONE => raise Error ("blob " ^ sha ^ " left the cache")
                           | id => id
              in
                Posix.FileSys.symlink {old = target, new = path};
                scratch_symlinked := (target, id) :: !scratch_symlinked
              end
            fun in_place () =
              (if HolbuildCache.is_regular_entry blob then () else (fetched := true; fetch_into_cache sha blob);
               if HolbuildCache.is_regular_entry blob then () else raise Error ("blob " ^ sha ^ " is not a file of the cache");
               Posix.FileSys.chmod (blob, read_only);
               HolbuildCache.touch blob;
               scratch_blobs := blob :: !scratch_blobs;
               ensure_parent path;
               remove_file path;
               Posix.FileSys.link {old = blob, new = path}
               handle e as OS.SysErr (_, SOME err) => if err = Posix.Error.xdev then across_mounts () else raise e)
            fun in_root () =
              (fetched := true; remove_file path; fetch_spec_blob remote {hash = sha, dst = path};
               Posix.FileSys.chmod (path, read_only))
          in
            (in_place ()
             handle OS.SysErr _ => in_root ()
                  | IO.Io _ => in_root ()
                  | Error _ => in_root ());
            if !fetched then copied := !copied + 1 else ();
            path
          end
      in
        scratch_blobs := [];
        scratch_symlinked := [];
        case #scratch_inputs spec of
            [] => scratch_input_paths := []
          | inputs =>
              phase "scratch" (fn () =>
                (scratch_input_paths := map stage inputs;
                 phases := ("scratchcopyn", LargeInt.fromInt (!copied)) :: !phases))
      end
    val run_log = ref NONE
    fun build_log () =
      case !run_log of
          SOME path => path
        | NONE => current_build_log (current_log_dir root (#1 (!target)) (#2 (!target)))
    (* Why the log upload failed, for the result of an action that didn't. *)
    val log_error = ref NONE
    fun log_failed msg =
      let val msg = "could not upload the action log: " ^ msg
      in warn msg; log_error := SOME msg; NONE end
    fun publish_log path =
      let val sha = HolbuildHash.file_sha256 path
      in
        case HolbuildRemoteCache.publish_blob remote {hash = sha, src = path} of
            HolbuildCacheBackend.Published => SOME (sha, Position.toString (FS.fileSize path))
          | HolbuildCacheBackend.AlreadyPresent => SOME (sha, Position.toString (FS.fileSize path))
          | HolbuildCacheBackend.Conflict msg => log_failed msg
          | HolbuildCacheBackend.Skipped => log_failed "the cache skipped it"
      end
    fun upload_log_from capped path =
      (if not (file_exists path) then NONE
       else if capped orelse FS.fileSize path <= Position.fromInt log_upload_limit then publish_log path
       else
         (* Staged outside the root, where the child could have put a
            link in its place. *)
         let val upload = temp_near (Path.concat (cache, "action-log"))
         in
           (write_truncated_log path upload; publish_log upload) before remove_file upload
           handle e => (remove_file upload; raise e)
         end)
      handle HolbuildRemoteCache.Unavailable msg => (log_unavailable := SOME msg; log_failed msg)
           | e => log_failed (General.exnMessage e)
    fun upload_log () =
      if !HolbuildActionSandbox.child_completed then upload_log_from false (build_log ()) else NONE
    fun append_to_log path line =
      let
        val _ = ensure_parent path
        val out = TextIO.openAppend path
      in
        (HolbuildBoundedOutput.text (out, "\n" ^ line ^ "\n");
         TextIO.closeOut out)
        handle e => (TextIO.closeOut out; raise e)
      end
      handle e => warn ("could not write the action diagnostic: " ^ General.exnMessage e)
    fun dependency_file (spec : action_spec) name =
      let val base = Path.base (Path.file name)
      in List.exists (fn {stem, ...} => Path.file stem = base) (#deps spec) end
    fun needs_light_rerun spec msg log =
      Option.isSome (!light_records) andalso
      (names_missing_file (dependency_file spec) msg orelse
       (log_names_missing_file (dependency_file spec) log handle _ => false))
    fun report_result {status, failure, log, pending, early, log_path, child_start, elapsed,
                       admission = (admitted, admission_ms), extra_phases} =
      let
        val wall_ms = Time.toMilliseconds (Time.- (Time.now (), start))
        val hol_phases =
          if early orelse !HolbuildActionSandbox.child_completed
          then hol_log_phases early log_path child_start (if early then NONE else !last_child_end)
          else []
        fun count (name, n) = if !n > 0 then [(name, LargeInt.fromInt (!n))] else []
        val drops = count ("rstdropn", dropped_checkpoints) @ count ("rstmodrejn", rejected_heap_modules) @
                    count ("pubckptn", published_checkpoints) @ count ("pubgetn", publish_remote_reads) @
                    count ("pubrecwhy", published_record)
        val admission = if admitted = 0 then [] else [("holadmit", admission_ms)]
        val active =
          case if early then !hol_phase_start else NONE of
              SOME t0 => [("holstart", Time.toMilliseconds t0), ("holend", Time.toMilliseconds elapsed),
                          ("hol", Time.toMilliseconds (Time.- (elapsed, t0)) - !hol_hydrate_ms)]
            | NONE => []
        val merged =
          merge_phases (rev (!phases) @ extra_phases @ active @ admission @ hol_phases @ !resume_steps @ drops)
        (* The hol phases' time outside their HOL children: the
           driver's own, around and between the children. *)
        val driver =
          case (List.find (fn (name, _) => name = "hol") merged, !hol_children_ms) of
              (SOME (_, hol), SOME children) =>
                if not early andalso !HolbuildActionSandbox.child_completed
                then [("holdriver", LargeInt.max (0, hol - children))]
                else []
            | _ => []
        (* Report only the last restore, even when a build ran again.
           A 48-bit key prefix fits exactly in a JSON number. *)
        fun key_prefix key =
          valOf (StringCvt.scanString (LargeInt.scan StringCvt.HEX) (String.substring (key, 0, 12)))
        val tool_cache_fields =
          case !tool_cache_restore of
              NONE => []
            | SOME {key, context_key, files} =>
                [("toolcachekey", key_prefix key),
                 ("toolcachefallback", if Option.isSome context_key then 0 else 1),
                 ("toolcachefiles", LargeInt.fromInt files)] @
                (case context_key of SOME k => [("toolcachecontextkey", key_prefix k)] | NONE => [])
        val heap_key_fields =
          case !heap_key_inputs of
              NONE => []
            | SOME {deps_key, deps_output, preload, skipped, rest} =>
                [("heapdepskey", key_prefix deps_key)] @
                (case deps_output of SOME k => [("heapdepsout", key_prefix k)] | NONE => []) @
                [("heaploads", key_prefix preload), ("heapskipn", LargeInt.fromInt skipped),
                 ("heaprest", key_prefix rest)]
        val phases = merged @ driver @ tool_cache_fields @ heap_key_fields @
          [("started", Time.toMilliseconds start),
           ("finished", Time.toMilliseconds (Time.now ()))] @
          (if !theory_action then [("rebuilt", if status = "built" then 1 else 0)] else [])
        val text =
          result_text (spec_sha256, !input_key)
            {status = status, failure = failure, memory_cause = !memory_cause, wall_ms = wall_ms, phases = phases,
             peak = !peak, log = log, log_error = !log_error, fallback = !fallback, pending = pending}
      in
        (case failure of
             SOME (_, msg) => HolbuildStatus.message_stderr ("holbuild: exec-action failed: " ^ msg ^ "\n")
           | NONE => ());
        HolbuildStatus.message_stderr
          ("holbuild: exec-action phases (ms): " ^ phases_text " " "=" (phases @ [("wall", wall_ms)]) ^ "\n");
        (* The worker reports the result as soon as it is written, so
           what follows is off the client's path. *)
        (case result_file of
             SOME path => write_text path text
           | NONE => HolbuildBoundedOutput.print text)
      end
    fun empty_all () =
      (remove_file resident_file;
       resident := Resident.fresh resident_file;
       HolbuildRemoveTree.remove_untrusted_strict root)
    (* The writable directories, empty, and the root's records; with no
       records for it, the root is emptied too. *)
    fun reset () =
      (case if file_exists resident_marker then Resident.read resident_file else NONE of
           SOME records => resident := records
         | NONE => empty_all ();
       empty_writable true;
       List.app ensure_dir (root :: checkpoint_root :: writable_dirs);
       write_text resident_marker "")
    fun run () =
      let
        val _ = phase "reset" reset
        val spec_path = Path.concat(root, ".holbuild/action-spec")
        (* Only a spec the cache doesn't have is rejected; a failed fetch is
           retryable.  The worker hands over the spec it fetched already
           (--spec-file), which must have the digest it was claimed by. *)
        fun fetch_spec () =
          case HolbuildRemoteCache.required (fn () =>
                 HolbuildRemoteCache.fetch_unlisted_blob remote {hash = spec_sha256, dst = spec_path}) of
              HolbuildCacheBackend.Hit => ()
            | HolbuildCacheBackend.Miss => reject_spec ("the cache has no spec " ^ spec_sha256)
            | HolbuildCacheBackend.Corrupt msg => raise action_failed InternalFailure ("cannot fetch the spec: " ^ msg)
        fun take_spec file =
          let val text = read_text file
          in
            if HolbuildHash.string_sha256 text = spec_sha256 then write_text spec_path text
            else reject_spec ("the spec file " ^ file ^ " does not have digest " ^ spec_sha256)
          end
        val _ =
          phase "spec" (fn () =>
            (ensure_parent spec_path;
             case spec_file of SOME file => take_spec file | NONE => fetch_spec ()))
        val spec_text = read_text spec_path
      in
        if String.isPrefix (run_spec_header ^ "\n") spec_text then run_script spec_text
        else run_theory spec_text
      end
    and run_script spec_text =
      let
        (* A run's script may load any theory under the root by name, so
           it starts from an empty one, and leaves no records. *)
        val _ = (empty_all (); resident := Resident.empty (); ensure_dir root)
        val _ = HolbuildActionSandbox.action_write_dirs := NONE
        val _ = check_cancelled ()
        val spec = parse_run_spec spec_text
        val _ = input_key := #run_key spec
        val _ = verify_run_spec spec
      in
        (* The coordinator may have checked the cache already; a run that
           another worker finished since needs no HOL. *)
        if run_already_done remote (#run_key spec) (#outputs spec) then "cached"
        else
          let
            val _ = check_cancelled ()
            val tc =
              toolchain (#toolchain spec)
              handle e as HolbuildRemoteCache.Unavailable _ => raise e
                   | e as ActionFailed _ => raise e
                   | HolbuildActionSandbox.Error msg => raise action_failed InternalFailure msg
                   | e => raise action_failed ToolchainFailure (General.exnMessage e)
            val _ =
              if HolbuildToolchain.action_toolchain_key tc HolbuildToolchain.toolchain_key =
                 run_text_value spec "toolchain" then ()
              else raise ActionFailed (ToolchainFailure, "the toolchain's identity does not match the run text")
            val log = Path.concat(root, ".holbuild/run.log")
          in
            run_log := SOME log;
            exec_run ((fn f => phase "hol" f), (fn f => phase "publish" f)) check_cancelled remote root tc spec log;
            "built"
          end
      end
    and run_theory spec_text =
      let
        val _ = theory_action := true
        val _ = HolbuildActionSandbox.action_write_dirs := SOME writable_dirs
        val spec = parse_action_spec spec_text
        val _ = input_key := #input_key spec
        val _ = verify_action_spec spec
        (* Names the build log, so only once the names are known safe. *)
        val _ = target := (#package spec, #logical spec)
        val _ = source_load_timing_option := #source_load_timing spec
        val forced = #force spec orelse #trace_steps spec
        val _ = log_required := forced
        val _ = publish_builds_remotely := false
        val tc =
          phase "toolchain" (fn () => toolchain (#toolchain spec))
          handle e as HolbuildRemoteCache.Unavailable _ => raise e
               | e as ActionFailed _ => raise e
               (* The host's trust check or a launch, not the toolchain, failed: retryable. *)
               | HolbuildActionSandbox.Error msg => raise action_failed InternalFailure msg
               | e => raise action_failed ToolchainFailure (General.exnMessage e)
        val _ =
          if HolbuildToolchain.action_toolchain_key tc HolbuildToolchain.toolchain_key =
             action_text_value spec "toolchain" then ()
          else raise ActionFailed (ToolchainFailure, "the toolchain's identity does not match the action text")
        (* The client marks what only it knows (targets, --all-checkpoints);
           what the spec shows is checked here too, so an ineligible spec builds plain. *)
        val pipelined =
          pipeline andalso #pipeline spec andalso not forced andalso null (#extra_outputs spec) andalso
          not (#check_only spec) andalso
          (not (#proof_steps spec) orelse #new_ir spec) andalso has_context_tactics tc
        val _ = base_loaded := base_loaded_modules tc
      in
        if forced orelse null ahead_parents then run_plain spec tc forced pipelined else run_ahead spec tc pipelined
      end
    (* ATTEMPT, a pipelined build with every dependency built; PLAIN if it
       fails in a way a plain build might not.  A deferred proof runs after
       the script's later top-level code, which can slow its tactic past the
       step timeout though it ran in time in place. *)
    and or_plain attempt plain =
      attempt ()
      handle ActionFailed (kind, msg) =>
        if kind = ProofFailure orelse kind = TacticTimeoutFailure orelse kind = ScriptFailure then
          (HolbuildStatus.message_stderr ("holbuild: pipeline: building plain: " ^ msg ^ "\n");
           phases := ("fallback", 1) :: !phases;
           fallback := SOME msg;
           plain ())
        else raise ActionFailed (kind, msg)
    and run_plain spec tc forced pipelined =
      (run_plain_scanning spec tc forced pipelined before stop_early_scan ())
      handle e => (stop_early_scan (); raise e)
    and run_plain_scanning spec tc forced pipelined =
      let
        val _ = hydrate_steps := []
        (* A check-only action, or a target, which resumes from a checkpoint
           when it can, reads no dependency file then: they are installed
           only when it doesn't, or once it passes (build_light). *)
        val light_hydrate =
          not forced andalso not pipelined andalso not (#install_dependencies_first spec) andalso
          (#check_only spec orelse (#checkpoint_target spec andalso not (#skip_checkpoints spec) andalso share_heaps))
        val light =
          (phase "hydrate" (fn () => hydrate_action_root remote root (!resident) spec light_hydrate)
           before add_hydrate_steps ())
          handle e => (add_hydrate_steps (); raise e)
        val _ = light_records := Option.map #records light
        (* The script's analysis with proof steps, which the build needs
           before it restores, runs while the lookups below do; one nobody
           takes is stopped.  Without proof steps the boundary scan runs
           after them, as before. *)
        val _ =
          if not (scans_with_proof_ir_plans (spec_policy spec)) then ()
          else
            let
              val source_file = in_root root (action_source_path (#package spec) (#path (#source spec)))
              val source_text = read_text source_file
              val {wait, stop, ...} =
                start_in_background (fn () => HolbuildTheorySpans.scan_with_proof_ir_plans source_file source_text)
            in
              early_scan := SOME {source_file = source_file, source_text = source_text, wait = wait, stop = stop}
            end
            (* The scan is only a head start: if the source can't be read
               or no thread started, the build scans after the lookups, and
               says what is wrong. *)
            handle _ => ()
        fun known path = Option.mapPartial (fn records => Resident.file_hash records path) (!light_records)
        val (done, cutoff, earlier) =
          phase "cutoff" (fn () =>
            let
              val {dat_hash, file_hashes} = resident_hashes ((case light of SOME {records, ...} => [records] | NONE => []) @ [!resident])
              val cutoff =
                spec_early_cutoff_with
                  {dat_hash = dat_hash, file_hashes = file_hashes,
                   skip_loaded = {base_loaded = !base_loaded, follow = true,
                                  known_manifest = case light of SOME {manifest, ...} => manifest | NONE => (fn _ => NONE)}}
                  root spec
              (* The action's own entry and the earlier build's are looked up
                 side by side. *)
              val done = ref false
              val earlier = ref (fn () => NONE)
              fun look_up_earlier ({pair_key, ...} : early_cutoff) =
                let val entry = HolbuildRemoteCache.get_action remote pair_key
                in earlier := (fn () => entry) end
                handle e => earlier := (fn () => raise e)
              val _ =
                if forced then ()
                else
                  parallel_all 2 (fn look_up => look_up ())
                    [fn () => done := action_already_done known remote root spec,
                     fn () => Option.app look_up_earlier cutoff]
              val alias = not (#check_only spec) andalso not (Option.isSome light)
            in
              (* A failed pair lookup raises here, as it did inside
                 reuse_earlier_build, whose handler covers only its last case. *)
              (!done orelse (not forced andalso reuse_earlier_build known remote root spec {alias = alias} (!earlier ())),
               cutoff, !earlier)
            end)
        (* After a light hydrate's install, which empties the action's own
           outputs: restored again, now checked against the installed
           dependencies, and the early cutoff's entry written. *)
        fun restored_again () =
          not (Option.isSome light) orelse
          phase "cutoff" (fn () =>
            action_already_done known remote root spec orelse
            reuse_earlier_build known remote root spec {alias = true} (earlier ()))
      in
        if done then
          (* The entry may have come from the worker's local cache, so make
             sure the remote, where the result counts, holds it too.  A
             light hydrate's dependencies are installed first, which checks
             that each fits its parents, as no heap vouches for them here. *)
          (install_light spec tc cutoff;
           if #check_only spec then "cached"
           else if restored_again () then
             (phase "check" (fn () => phase "publish" (fn () => check_remote_publication remote root spec));
              "cached")
           else build spec tc forced cutoff NONE false)
        else if pipelined then
          or_plain (fn () => build spec tc forced cutoff NONE true) (fn () => build spec tc forced cutoff NONE false)
        else if Option.isSome light then build_light spec tc forced cutoff
        else build spec tc forced cutoff NONE false
      end
    (* A build on a light hydrate: the dependencies are installed before
       HOL starts from a fresh preload, which loads them, and before a
       passing run's outputs are checked and installed (a check-only run
       has none).  A run resuming from a
       checkpoint reads none, unless its script loads one the preload that
       saved its heap didn't: HOL then finds no file, which the child
       writes on a line of its own even for a quiet load (missing_loads_line),
       and the build runs again on every dependency installed.  The installed files must give
       the records' hashes: the context the build restored, and publishes
       a failed prefix under, is keyed by those. *)
    and build_light spec tc forced cutoff =
      let
        fun light () = Option.isSome (!light_records)
        (* A child on every dependency installed finds what a full install
           gives, and writes no more than one. *)
        fun before_preload () =
          (install_light spec tc cutoff;
           report_missing_loads := false;
           if #check_only spec then ()
           else prefetch_modules remote root tc {deps = #deps spec, loads = #loads spec})
        (* A file a full install gives: one of a dependency's, by its
           stem's name, wherever the script looked for it.  A file no
           dependency has stays missing on a full install. *)
        fun after_pass log =
          if light () andalso log_names_missing_file (dependency_file spec) log then raise LightRerun
          else if #check_only spec then ()
          else install_light spec tc cutoff
        fun set_hooks preload passed report =
          (before_fresh_preload := preload; after_child_passed := passed; report_missing_loads := report)
        fun clear_hooks () = set_hooks (fn () => ()) (fn _ => ()) false
        fun light_build () =
          (set_hooks before_preload after_pass true;
           build spec tc forced cutoff NONE false before clear_hooks ())
          handle e => (clear_hooks (); raise e)
        (* Nothing of the light run is kept: its failure, checkpoints and
           publications were of a script that lacked a file. *)
        fun rerun () =
          (deferred := (fn () => ());
           stage_failed := (fn _ => false);
           tools_first := (fn () => ());
           write_modules := NONE;
           drop_heap_snapshot ();
           empty_writable true;
           List.app ensure_dir (checkpoint_root :: writable_dirs);
           install_light spec tc cutoff;
           phases := ("lightrerun", 1) :: !phases;
           build spec tc forced cutoff NONE false)
      in
        light_build ()
        handle LightRerun => rerun ()
             | e as ActionFailed (kind, msg) =>
                 if (kind = ProofFailure orelse kind = TacticTimeoutFailure) andalso
                    needs_light_rerun spec msg (build_log ())
                 then rerun ()
                 else raise e
      end
    (* Installs the dependencies a light hydrate left out, whose files must
       give the records' hashes, and forgets the cone's modules found
       before they were installed. *)
    and install_light spec tc cutoff =
      if not (Option.isSome (!light_records)) then ()
      else
        let
          val _ = light_records := NONE
          val _ = hydrate_steps := []
          fun install () =
            let
              val _ = hydrate_action_root remote root (!resident) spec false
              val {dat_hash, file_hashes} = resident_hashes [!resident]
            in
              spec_early_cutoff_with
                {dat_hash = dat_hash, file_hashes = file_hashes,
                 skip_loaded = {base_loaded = !base_loaded, follow = true, known_manifest = fn _ => NONE}}
                root spec
            end
          val installed =
            (phase "hydrate" install before add_hydrate_steps ())
            handle e => (add_hydrate_steps (); raise e)
        in
          if Option.map #deps_key installed = Option.map #deps_key cutoff then ()
          else raise action_failed InternalFailure "the dependencies installed differ from the records the build started from";
          cone_modules := NONE;
          store_missing_modules := NONE
        end
    (* Publishes the outline the pipelined theory child in STAGE published
       there, for children loading ahead of the theory.  A failure costs
       them only the wait for its entry. *)
    and publish_outline (action : theory_action) policy stage =
      let
        val logical = #logical action
        val key = outline_action_key (#input_key action)
        fun file name = Path.concat (outline_snapshot, name)
        val _ = snapshot_outline stage logical outline_snapshot
        val published_sml = file "published.sml"
        val _ = copy_rewriting_path {src = file (logical ^ ".sml"), dst = published_sml,
                                     replacements = stage_dat_replacements stage logical
                                                      (#data_path (action_outputs root action))}
        val metadata =
          read_generated_load_metadata {parents_report = file "holbuild-theory-parents.txt",
                                        mldeps_report = file "holbuild-theory-mldeps.txt"}
      in
        (* An entry left from an earlier outline would stay in its place. *)
        HolbuildCache.remove_action cache key;
        publish_theory_cache (cache_warning_subject logical (#source_file action)) key (tactic_timeout policy)
          (file (logical ^ ".sig")) published_sml (file (logical ^ ".dat")) NONE [] metadata;
        (case HolbuildRemoteCache.replace_action_unconditionally remote {key = key, text = upload_entry_blobs remote key} of
             HolbuildCacheBackend.Published => ()
           | HolbuildCacheBackend.AlreadyPresent => ()
           | _ => raise Error "the remote cache refused its entry");
        HolbuildStatus.message_stderr "holbuild: pipeline: published the outline\n";
        (* The worker tells the coordinator, which then lets the theory's
           children be claimed ahead beyond the batch's cap. *)
        Option.app (fn file => write_text (file ^ ".outline") "") (!HolbuildActionSandbox.result_file)
      end
      handle e => warn ("not publishing the outline: " ^ General.exnMessage e)
    (* The build of an action whose own entry the cache doesn't hold, from
       the deps context CUTOFF names; AHEAD is the child exec-action started
       ahead of the action's parents, with what it set up before, PIPELINED
       whether the action builds pipelined. *)
    and build spec tc forced cutoff ahead pipelined =
      let
        (* After the result, so that no action waits for the writer: this
           one loads from .dat files what the store lacks, and later ones
           on the host find the modules.  By now a load ahead has its late
           parents in the root too. *)
        fun set_write_modules () =
          if not (!HolbuildActionSandbox.child_completed) orelse not (module_writer_supported tc) then ()
          else
            write_modules :=
              (* holbuild reads a theory's files by their names, HOL by
                 the names it maps them to. *)
              SOME {inputs = List.concat (map (fn {stem, ...} =>
                                                  List.concat (map (fn file => [file, hfs_remapped_path file])
                                                                   [stem ^ ".dat", stem ^ ".sml"]))
                                              (#deps spec)),
                    write = fn writer_root =>
                              fill_module_store remote writer_root tc {deps = #deps spec, loads = #loads spec}}
        val action =
          spec_theory_action root spec (cutoff_context spec cutoff)
        val _ = note_heap_key_inputs tc spec cutoff action
        val _ = (cone_modules := NONE; store_missing_modules := NONE)
        (* A local entry that didn't restore must not stand in for this
           build's when the publication is checked, and, as in a local
           build, its theory's checkpoints may hold parents other than
           the ones now restored.  A forced check-only action replaces no
           entry, so it keeps the one it skipped. *)
        val _ =
          case HolbuildCache.get_action cache (#input_key spec) of
              SOME _ =>
                ((if forced andalso #check_only spec then () else HolbuildCache.remove_action cache (#input_key spec));
                 if forced orelse not (checkpoint_saves_enabled (spec_policy spec)) then ()
                 else remove_checkpoint_family (action_checkpoint_base checkpoint_root action))
            | NONE => ()
        val stage = action_stage root action
        val policy =
          if pipelined then speculative_policy (spec_policy spec)
          else if not share_heaps then unshared_checkpoints_policy false (spec_policy spec)
          else if deps_heap_only then unshared_checkpoints_policy true (spec_policy spec)
          else spec_policy spec
        val log_dir = current_log_dir root (#package spec) (#logical spec)
        val oom_before = cgroup_oom_kills ()
        val _ = last_child_status := NONE
        (* A load ahead's child is already running: it set the start. *)
        val _ = if isSome ahead then () else (last_child_start := NONE; last_child_end := NONE)
        val _ = dropped_checkpoints := 0
        val _ = rejected_heap_modules := 0
        val _ = published_checkpoints := 0
        val _ = published_record := 0
        val _ = record_blobs := []
        val _ = record_attempt := NONE
        (* Tests hold an attempt here, its build not yet begun. *)
        val _ = test_pause "HOLBUILD_TEST_BUILD_PAUSE"
        val _ = publish_remote_reads := 0
        val _ = discarded_deps_heap := false
        val _ = preloaded_deps_heap := false
        (* Built on a late parent's outline, the run is the load ahead's:
           whatever stops it, nothing of it is published, and the action
           builds again plain. *)
        val outlined = case ahead of SOME {outlined, ...} => outlined | NONE => false
        fun abandon_failure e =
          (deferred := (fn () => ());
           stage_failed := (fn _ => false);
           tools_first := (fn () => ());
           raise ActionFailed (AheadAbandoned,
                               "built on an outline: " ^
                               (case e of ActionFailed (_, msg) => msg | _ => General.exnMessage e)))
        val generated_metadata =
          (let
            (* A child loading ahead can write the source by now. *)
            val original_source =
              case ahead of SOME {source_text, ...} => source_text | NONE => read_text (#source_file action)
            val source_text =
              if not pipelined orelse proof_steps_enabled policy then original_source
              else
                deferred_source (has_suspension_pruning tc) original_source
                  (discover_theorem_boundaries_strict (#source_file action) original_source)
                handle Error msg => raise ActionFailed (ScriptFailure, "cannot defer the proofs: " ^ msg)
            val early = take_early_scan policy (#source_file action) source_text
            val checkpoints =
              phase "analyse" (fn () => action_checkpoints_with early policy checkpoint_root action source_text)
            val shared =
              if not share_heaps orelse not (checkpoint_enabled policy) then NONE
              else
                SOME (shared_context deps_heap_only checkout cache checkpoint_root tc root policy action checkpoints)
                handle e => (warn ("not sharing heaps: " ^ General.exnMessage e); NONE)
            val _ = capture_deps_heap := Option.isSome shared
            (* Loading ahead found no heap to restore before it went on. *)
            val restored =
              case (shared, ahead) of
                  (SOME ctx, NONE) =>
                    let
                      (* The restore turns its failures into a fresh
                         preload; a failed install fails the action. *)
                      val install_failure = ref (NONE : exn option)
                      fun install () =
                        (install_light spec tc cutoff; true)
                        handle e => (install_failure := SOME e; raise e)
                      val restored =
                        (restore_steps := [];
                         declining_heap := NONE;
                         (phase "restore" (fn () =>
                            restore_shared_checkpoints acquire_record remote ctx (resumes_from_checkpoints policy action)
                              (* A throwaway run only reads the host's records. *)
                              last_host (not (checkpoint_saves_enabled policy))
                              (fetch_heap_modules remote tc)
                              (* A check-only action has no store to
                                 judge, and a non-target, or a run under
                                 --no-checkpoint-saves, publishes no heap:
                                 they restore it.  A light action's
                                 dependencies, whose files name the
                                 modules the decline counts, are installed
                                 first, only for a heap it may decline. *)
                              (fn found =>
                                 not (#check_only spec) andalso saves_progress policy andalso
                                 (not (Option.isSome (!light_records)) orelse
                                  not (may_decline_short_heap tc found) orelse
                                  install ()) andalso
                                 declines_short_heap root tc {deps = #deps spec, loads = #loads spec} found))
                          before add_restore_steps ())
                         handle e => (add_restore_steps (); release_heap_decline (); raise e))
                    in
                      case !install_failure of
                          SOME e => raise e
                        | NONE => restored
                    end
                | _ => nothing_restored
            (* How many of its cone's expected modules the heap this run's
               preload saved doesn't load, and how many the cone expects. *)
            fun captured_missing () =
              case !captured_heap_modules of
                  SOME {modules, ...} =>
                    (let val names = cone_module_names root tc {deps = #deps spec, loads = #loads spec}
                     in SOME {missing = length (unstored_modules (map (Path.file o #2) modules) names),
                              cone = length names}
                     end
                     handle e => (warn ("theory modules not counted: " ^ General.exnMessage e); NONE))
                | NONE => NONE

            (* The deps heap the run started from, the one its preload
               saved or else the one restored: how many of its cone's
               modules it doesn't load (depsmissn), when known, and its
               size (rstdepskb); and how many of the cone's modules the
               host's store lacked when it was looked at (modstoremissn). *)
            fun deps_heap_phases () =
              let
                val captured = Option.isSome (!captured_deps_heap)
                val deps_loaded = deps_loaded_path (action_checkpoint_base checkpoint_root action) (#deps_key action)
                (* A restored heap discarded at load isn't the one the
                   action ran on. *)
                val missing =
                  if captured then Option.map #missing (captured_missing ())
                  else if !discarded_deps_heap then NONE
                  else Option.mapPartial heap_entry_missing (#entry restored)
                val kb =
                  if !preloaded_deps_heap orelse Option.isSome (#heap restored)
                  then SOME (file_kb deps_loaded) handle OS.SysErr _ => NONE
                  else NONE
                fun count name = Option.map (fn n => (name, LargeInt.fromInt n))
              in
                List.mapPartial (fn p => p)
                  [count "depsmissn" missing, Option.map (fn kb => ("rstdepskb", kb)) kb,
                   count "modstoremissn" (!store_missing_modules)]
              end
            fun finish_deps_heap_phases () =
              (if !preloaded_deps_heap then declining_heap := NONE else release_heap_decline ();
               if Option.isSome (!early_result) then () else phases := deps_heap_phases () @ !phases)
            (* It fills the host's module store for later actions, which a
               check-only action leaves to them: it takes only the modules a
               checkpoint it restores needs.  A light action, whose
               dependencies' files aren't there yet, does so once they are
               installed before a fresh preload (build_light).  A decline is
               given back if the run fails before HOL starts. *)
            val _ =
              if not (Option.isSome ahead) andalso not (Option.isSome (#heap restored)) andalso
                 not (#check_only spec) andalso not (Option.isSome (!light_records))
              then prefetch_modules remote root tc {deps = #deps spec, loads = #loads spec}
                   handle e => (release_heap_decline (); raise e)
              else ()
            (* Under --no-checkpoint-saves the action restores shared
               checkpoints but publishes none, nor refreshes an index. *)
            fun publish_line verdict =
              case shared of
                  SOME ctx =>
                    shared_heap_line "publish" (#theory ctx) (#heap_key ctx)
                      (verdict ^ " checkpoints=" ^ Int.toString (!published_checkpoints))
                | NONE => ()
            fun publish_shared failed mode =
              ((if not (!HolbuildActionSandbox.child_completed) then publish_line "unvalidated"
                else if not (checkpoint_saves_enabled policy) then publish_line "no-checkpoint-saves" else
                case shared of
                    SOME ctx =>
                      (publishing_checkpoints := true;
                       publish_line (phase "publish" (fn () =>
                                       publish_shared_checkpoints acquire_record remote ctx restored (captured_missing ()) failed mode)
                                     before publishing_checkpoints := false)
                       handle e => (publishing_checkpoints := false; publish_line "failed"; raise e))
                  | NONE => ())
               before drop_heap_snapshot ())
              handle e => (drop_heap_snapshot (); raise e)
            (* Only a run that left a failed prefix on the heap it restored
               stages it; anything else publishes before its result, as
               before. *)
            fun stage_shared attempt =
              !HolbuildActionSandbox.child_completed andalso checkpoint_saves_enabled policy andalso
              (case shared of
                   SOME ctx =>
                     let
                       val verdict =
                         phase "stage" (fn () =>
                           publish_shared_checkpoints acquire_record remote ctx restored (captured_missing ()) true (StageOnly attempt))
                     in
                       verdict = "staged" andalso (publish_line verdict; true)
                     end
                 | NONE => false)
            (* A load-ahead child is still behind the preload barrier.
               Restore using the dependency outputs before its join lets
               it run the theory script. *)
            val tool_cache = setup_tool_cache spec cutoff
              handle e => (release_heap_decline (); raise e)
            val _ = (if Option.isSome ahead then () else stage_scratch_input spec)
                    handle e => (release_heap_decline (); raise e)
            fun publish_tools completed =
              if not completed then () else
              case tool_cache of
                  SOME (key, dir, restored) =>
                    phase "toolpublish" (fn () => publish_tool_cache (fn () => !cancelled) remote (share_store cache) key dir restored)
                | NONE => ()
            val _ = set_attached_child (Option.map #join ahead)
            fun early_report lock_path record_path {ready, log, resume, detail, timed_out, admission_ms, admission} =
              let
                val ready_at = Time.now ()
                val child_start = Option.map (fn began => began + admission_ms) (!last_child_start)
                val failure as (kind, msg) =
                  classify_run_failure_with_status (true, NONE) stage log oom_before detail
                (* Classify this as if the already failed proof had just
                   exited. A missing input still takes the ordinary retry. *)
                val final = (kind = ProofFailure orelse kind = TacticTimeoutFailure) andalso
                  (not timed_out orelse kind = TacticTimeoutFailure) andalso
                  not (needs_light_rerun spec msg log orelse lost_restored_file (!resident) root msg log orelse
                       scratch_input_lost ())
                fun report () =
                  let
                    val snapshot = temp_near (Path.concat (cache, "action-log"))
                    fun publish () =
                      let
                        val capped = file_size log > Position.fromInt log_upload_limit
                        val _ = if capped then write_truncated_log log snapshot else copy_binary log snapshot
                        val _ = append_to_log snapshot ("holbuild: exec-action failed: " ^ msg)
                        (* The diagnostic is stable and the host will wait
                           for the new prefix. Let HOL start saving now. *)
                      in
                        if not (file_exists ready) then ()
                        else
                          let
                            val _ = resume ()
                            val uploaded = phase "log" (fn () => upload_log_from capped snapshot)
                          in
                            if Option.isSome uploaded andalso not (!cancelled) then
                              (if checks_only policy orelse not (Option.isSome tool_cache) then ()
                               else (tools_first := (fn () => publish_tools true); publish_tools_now ());
                               check_cancelled ();
                               report_result {status = "failed", failure = SOME failure, log = uploaded,
                                              pending = true, early = true, log_path = snapshot,
                                              child_start = child_start, elapsed = ready_at, admission = admission,
                                              extra_phases = deps_heap_phases ()};
                               early_result := SOME failure;
                               write_text (ready ^ ".reported") "")
                            else ()
                          end
                      end
                  in
                    (publish () before remove_file snapshot)
                    handle e => (remove_file snapshot; raise e)
                  end
              in
                if not final orelse !cancelled then ()
                else
                  case acquire_record lock_path 0 Posix.IO.F_WRLCK true of
                      NONE => ()
                    | SOME release =>
                        (release_prefix_save := release;
                         if file_exists ready andalso not (!cancelled) andalso
                            not (later_run (read_text record_path) handle _ => false)
                         then report () else ())
              end
            val early_failure =
              case (shared, #heap restored, result_file) of
                  (SOME ctx, SOME heap, SOME _) =>
                    if answer_before_upload andalso not pipelined andalso not outlined andalso
                       not (Option.isSome (!fallback)) andalso
                       (* The older publication tests pause before staging only. *)
                       not (Option.isSome (OS.Process.getEnv "HOLBUILD_TEST_SHARE_PAUSE")) andalso
                       not (Option.isSome ahead) andalso not (#heap_only ctx) andalso
                       (FS.access (Path.concat (#store ctx, heap), [FS.A_WRITE]) handle OS.SysErr _ => false)
                    then SOME (early_report (local_record_lock_path (#store ctx) heap (#record_key ctx))
                                            (local_record_path (#store ctx) heap (#record_key ctx)))
                    else NONE
                | _ => NONE
            (* A pipelined run leaves its outputs in the stage. *)
            fun run_hol () =
              run_theory_action_checkpoints check_cancelled early_failure (if pipelined then SOME log_dir else NONE) true policy tc
                root checkpoint_root (toolchain_base_context tc) action
                {original_source = original_source, script_source = source_text} checkpoints
            val metadata =
              phase "hol" (fn () =>
                if pipelined then with_outline_watch stage (fn () => publish_outline action policy stage) run_hol
                else run_hol ())
              handle e =>
                (finish_deps_heap_phases ();
                 set_attached_child NONE;
                 tools_first := (fn () => ());
                 deferred :=
                   (fn () =>
                      (publish_shared true PublishNow;
                       if !cancelled orelse checks_only policy orelse Option.isSome (!early_result)
                       then () else publish_tools (!HolbuildActionSandbox.child_completed)));
                 (* Its tool cache goes before its result either way. *)
                 stage_failed :=
                   (fn attempt =>
                      stage_shared attempt andalso
                      (deferred := (fn () => publish_shared true (PublishStaged attempt));
                       if !cancelled orelse checks_only policy orelse Option.isSome (!early_result)
                       then () else publish_tools (!HolbuildActionSandbox.child_completed);
                       (* Interrupted meanwhile, it answers with nothing
                          pending and publishes after its result. *)
                       not (!cancelled)));
                 (* An abandoned load ahead is built plain later, which
                    writes the modules after its own result. *)
                 (case e of
                      ActionFailed (AheadAbandoned, _) => ()
                    | _ => if outlined orelse checks_only policy orelse Option.isSome (!light_records) then ()
                           else set_write_modules ());
                 raise e)
          in
            finish_deps_heap_phases ();
            tools_first := (fn () => if !cancelled orelse checks_only policy then ()
                                    else publish_tools (!HolbuildActionSandbox.child_completed));
            deferred :=
              (fn () =>
                 ((* A passing non-target has no checkpoint to share. *)
                  if checkpoint_target_enabled policy then publish_shared false PublishNow
                  else (publish_line "non-target"; drop_heap_snapshot ());
                  if !cancelled orelse not (checkpoint_saves_enabled policy) then () else
                  (* After the publish: the checkpoints saved after
                     resuming from a failed prefix are its children. *)
                  remove_failed_prefix_checkpoints (#theorem_checkpoints checkpoints)));
            metadata
          end
          handle Error msg =>
            (* The child's exporter may have recorded its peak before
               a later step failed. *)
            (peak := peak_rss_mb stage;
             if not (!HolbuildActionSandbox.child_completed) then
               raise action_failed InternalFailure msg
             else
             let
               val log_path = build_log ()
               val (failure, text) = classify_run_failure stage log_path oom_before msg
             in
               (* HOL found a file of the root missing, which the hydrate
                  left in place: no fault of the proof.  The records can't
                  be trusted, so the next action starts from an empty root. *)
               if failure = ProofFailure andalso lost_restored_file (!resident) root msg log_path then
                 (remove_file resident_file;
                  raise ActionFailed (InternalFailure, "the action root lost a file the hydrate restored:\n" ^ text))
               (* The child may have failed for want of it; the retry
                  fetches it again. *)
               else if (failure = ProofFailure orelse failure = TacticTimeoutFailure) andalso scratch_input_lost () then
                 raise ActionFailed (InternalFailure, "a scratch input left the worker's cache while the action ran:\n" ^ text)
               else raise ActionFailed (failure, text)
             end))
          handle e => if outlined then abandon_failure e else raise e
        val _ = peak := peak_rss_mb stage
        val cutoff =
          (if not pipelined orelse file_exists (stage_finalized_marker stage) then ()
           else raise ActionFailed (ProofFailure, "the pipelined build ended before its deferred proofs were finalized");
           case ahead of SOME {finals, ...} => finals cutoff | NONE => cutoff)
          handle e => if outlined then abandon_failure e else raise e
        val _ =
          if not pipelined then ()
          else
            install_theory_stage check_cancelled true policy
              {stage = stage, logical = #logical action, source_file = #source_file action,
               input_key = #input_key action, outputs = action_outputs root action, staged_extra_outputs = [],
               generated_metadata = generated_metadata, log_dir = log_dir}
        (* A check-only run's verdict is its result: it publishes no
           outputs, and writes no modules from them. *)
        val _ = if checks_only policy then () else
          phase "check" (fn () =>
            (* Outputs built against out-of-date local copies of the parents
               never reach the remote; the retry restores the remote's. *)
            (if drop_stale_dep_copies false remote (theory_spec_deps spec) (dat_records_parent (in_root root (#data_path (#outputs spec))))
             then raise ActionFailed (PublishFailure, "built against out-of-date local copies of its parents")
             else ();
             phase "publish" (fn () => check_remote_publication remote root spec);
             case cutoff of
                 SOME {pair_key, ...} => publish_early_cutoff remote pair_key (#input_key spec)
               | NONE => ()))
        val _ = if checks_only policy then () else set_write_modules ()
      in
        "built"
      end
    (* Ahead of the late parents the claim named: built plain when none is
       late any more, and given up when the action is built already, since
       the coordinator then finds it in the cache once its parents are. *)
    and run_ahead spec tc pipelined =
      let
        fun dependency key =
          case List.find (fn dep => #key dep = key) (#deps spec) of
              SOME dep => dep
            | NONE => reject_spec ("ahead parent " ^ key ^ " is not a dependency of the action")
        val named = map (fn {input_key, spec_sha256} => (dependency input_key, spec_sha256)) ahead_parents
        fun cached key = Option.isSome (HolbuildRemoteCache.get_action remote key)
        val _ = if action_built remote spec then raise ActionFailed (AheadAbandoned, "the action is built already")
                else ()
        val late = List.filter (fn (dep, _) => not (cached (#key dep))) named
      in
        if null late then run_plain spec tc false pipelined
        else if #check_only spec then
          raise ActionFailed (AheadAbandoned, "a check-only action does not load ahead of its parents")
        else load_ahead spec tc late pipelined
      end
    (* PIPELINED: the action builds pipelined, so it may load a late
       parent's outline (see outline_action_key). *)
    and load_ahead spec tc late pipelined =
      let
        val package = #package spec
        fun abandon msg = raise ActionFailed (AheadAbandoned, msg)
        fun is_late key = List.exists (fn (dep, _) => #key dep = key) late
        val present = List.filter (fn dep => not (is_late (#key dep))) (#deps spec)
        fun file {path, sha256, ...} = {hash = sha256, dst = in_root root (action_source_path package path)}
        val _ = hydrate_steps := []
        val _ =
          (phase "hydrate" (fn () =>
             hydrate_spec_deps remote root (!resident)
               (own_scratch spec :: map (fn ({stem, key, ...}, _) => (stem, key)) late)
               (map file (#source spec :: #inputs spec))
               {libraries = #libraries spec, deps = present, libs = #libs spec, orders = #orders spec}
               (fn {stem, ...} => List.exists (fn loaded => loaded = stem) (spec_loaded_stems spec)) false)
           before add_hydrate_steps ())
          handle e => (add_hydrate_steps (); raise e)
        (* A dependency built on an earlier build of a late parent names it
           in its manifest; its parents are checked by a plain build. *)
        val _ =
          List.app
            (fn {stem, target, ...} =>
               let val uo = in_root root stem ^ ".uo"
               in
                 if not (file_exists uo) then () else
                 if List.exists
                      (fn line => List.exists (fn (dep, _) => line = Path.file (#stem dep) orelse
                                                              line = in_root root (#stem dep)) late)
                      (String.tokens (fn c => c = #"\n") (read_text uo))
                 then abandon ("dependency " ^ target ^ " was built on an earlier build of a late parent")
                 else ()
               end)
            present
        (* What the cutoff and the parent checks read, by the paths a plain
           build has: the hydrate's records, and the late parents' files,
           hashed as they arrive. *)
        val hashes = ref (Binarymap.mkDict String.compare)
        fun record path hash = hashes := Binarymap.insert (!hashes, path, hash)
        fun known_hash path =
          case Binarymap.peek (!hashes, path) of
              SOME hash => SOME hash
            | NONE => Resident.file_hash (!resident) path
        fun hash_of path =
          case known_hash path of
              SOME hash => hash
            | NONE => raise Error ("no hash recorded for " ^ path)
        val source_text = read_text (in_root root (action_source_path package (#path (#source spec))))
        val _ = Option.app (ignore o prepare_tool_cache_dir) (#tool_cache spec)
        val _ = stage_scratch_input spec
        (* The stage's names don't depend on the deps context. *)
        val action = spec_theory_action root spec (cutoff_context spec NONE)
        val stage = action_stage root action
        val dir = in_root root ".holbuild/ahead"
        val _ = (prepare_theory_stage pipelined false tc root action; remove_tree dir; ensure_dir dir)
        val dir = FS.fullPath dir
        val staging = ahead_staging
        val _ = List.app (fn dir => (HolbuildRemoveTree.remove_untrusted_strict dir; ensure_dir dir))
                         [staging, outline_staging]
        fun fetch_spec (dep as {stem, ...} : {target : string, stem : string, key : string}, parent_sha) =
          let
            val name = Path.file stem
            val parent_spec = Path.concat (staging, name ^ ".spec")
          in
            case HolbuildRemoteCache.required (fn () =>
                   HolbuildRemoteCache.fetch_unlisted_blob remote {hash = parent_sha, dst = parent_spec}) of
                HolbuildCacheBackend.Hit => ()
              | _ => abandon ("the cache has no spec " ^ parent_sha ^ " for " ^ name);
            (dep, parse_action_spec (read_text parent_spec))
          end
        val late = map fetch_spec late
        (* The late parents each late parent depends on.  Dependencies are
           transitive, so an ancestor has fewer: ordered by their count, each
           comes after its ancestors, in the claim's order otherwise. *)
        fun late_ancestors ((_, parent) : {target : string, stem : string, key : string} * action_spec) =
          List.filter (fn ({key, ...}, _) => List.exists (fn dep => #key dep = key) (#deps parent)) late
        val late =
          List.concat
            (List.tabulate (length late, fn n => List.filter (fn parent => length (late_ancestors parent) = n) late))
        fun marker name = Path.concat (dir, name)
        fun drop name = write_text (marker name) ""
        val _ =
          write_ahead_preload
            {load_lines = map (theory_load_line root) (#loads spec), dir = dir,
             (* As the plain preload's heap save: none unless it saves one,
                and an action that shares no heap saves none. *)
             share = not pipelined andalso share_heaps andalso saves_progress (spec_policy spec) andalso
                     env_bool "HOLBUILD_SHARE_COMMON_DATA" true,
             path = Path.concat (stage, "holbuild-ahead-preload.sml")}
        val files =
          map (fn name => Path.concat (stage, name))
            ["holbuild-child-policy.sml", "holbuild-ahead-preload.sml", "holbuild-preload.sml",
             script_start_file, "holbuild-export-theory.sml"]
        val outcome : exn option option ref = ref NONE
        val started = Time.now ()
        val admission_before = !HolbuildMachineMemory.admission_ms
        val _ = prefetch_modules remote root tc {deps = #deps spec, loads = #loads spec}

        val _ =
          Thread.fork
            (fn () =>
                outcome :=
                  SOME ((run_hol_files_to_log tc (source_load_context (not pipelined andalso #checkpoint_target spec) "cold")
                           ahead_child_oom_score stage stage (toolchain_base_context tc) files "holbuild-build.log"
                           (SOME (current_build_log (current_log_dir root package (#logical spec))))
                           "hol run failed while building theory script";
                         NONE)
                        handle e => SOME e),
             [])
        fun child_done () = Option.isSome (!outcome)
        fun await_child () = if child_done () then () else (OS.Process.sleep (Time.fromMilliseconds 50); await_child ())
        fun stop_child () = if child_done () then () else (HolbuildToolchain.cleanup_active_children (); await_child ())
        fun abandoned () = if file_exists (marker "abandoned") then SOME (read_text (marker "abandoned")) else NONE
        (* When each late parent arrived, and when the child was let past
           the preload's barrier. *)
        val arrivals = ref ([] : (string * Time.time) list)
        val released = ref (NONE : Time.time option)
        val waited_ms = ref (0 : LargeInt.int)
        (* aheadwait: the time the child spent in its waits, each from its
           entry (waiting-P, finishing) to its marker (or to now, for one
           still waiting); aheadload: the rest of its preload, less its wait
           for admission, which holadmit reports. *)
        fun record_timings () =
          let
            val now = Time.now ()
            fun entered name = if file_exists (marker name) then SOME (FS.modTime (marker name)) else NONE
            fun ms (a, b) = LargeInt.max (0, Time.toMilliseconds (Time.- (a, b)))
            fun waited (name, ended) = case entered name of SOME t => ms (ended, t) | NONE => 0
            val parents =
              map (fn (dep, _) =>
                     let val name = Path.file (#stem dep)
                     in waited ("waiting-" ^ name, getOpt (Option.map #2 (List.find (fn (n, _) => n = name) (!arrivals)), now)) end)
                  late
            val wait = List.foldl op+ (waited ("finishing", getOpt (!released, now))) parents
            (* The child is the only one this process admits meanwhile. *)
            val admission = !HolbuildMachineMemory.admission_ms - admission_before
          in
            waited_ms := wait;
            phases := ("aheadwait", wait) ::
                      ("aheadload", LargeInt.max (0, ms (getOpt (!released, now), started) - wait - admission)) :: !phases
          end
        val deadline = Time.+ (started, !ahead_wait_limit)
        (* Polls READY every INTERVAL while the child runs. *)
        fun wait_until ready interval =
          (check_cancelled ();
           if ready () then ()
           else if child_done () then
             (record_timings ();
              case (abandoned (), !outcome) of
                  (SOME reason, _) => abandon reason
                | (NONE, SOME (SOME e)) => abandon ("the child stopped before its parents arrived: " ^ General.exnMessage e)
                | _ => abandon "the child stopped before its parents arrived")
           else if Time.>= (Time.now (), deadline) then abandon "a late parent did not arrive in time"
           else (OS.Process.sleep interval; wait_until ready interval))
        val resolver = spec_resolver (theory_spec_deps spec)
        fun resolve name = Option.map (fn (s, order) => (in_root root s, order)) (resolver name)
        fun lib_load load = if CharVector.exists (fn c => c = #"/") load then in_root root load else load
        fun stand_in ({stem, ...} : {target : string, stem : string, key : string}, parent : action_spec) base parents_memo =
          let
            val name = Path.file stem
            val parent_source = Path.concat (staging, name ^ ".source")
            (* Missing only for loading ahead: a plain run never fetches it. *)
            val _ =
              fetch_spec_blob remote {hash = #sha256 (#source parent), dst = parent_source}
              handle ActionFailed (InputMissing _, msg) => abandon ("cannot fetch the source of " ^ name ^ ": " ^ msg)
            val predicted =
              predicted_theory_loads
                {root = root, cwd = FS.fullPath stage, holdir = FS.fullPath (#holdir tc), base = base,
                 resolve = resolve, parents_memo = parents_memo,
                 parent = {logical = #logical parent, loads = #loads parent,
                           lib_manifests = map (fn {stem, suffix, loads, ...} =>
                                                  (in_root root stem ^ suffix, map lib_load loads))
                                               (#libs parent)},
                 source_text = read_text parent_source}
          in
            write_stand_in {dir = dir, name = name, stem = in_root root stem, predicted = predicted}
          end
          handle e as ActionFailed _ => raise e
               | e as HolbuildRemoteCache.Unavailable _ => raise e
               | e => abandon ("cannot predict the load manifest of " ^ Path.file stem ^ ": " ^ General.exnMessage e)
        (* Each late parent's own manifests in place of its stand-in's, once
           the preload is past the stand-ins, for a script that loads a late
           parent itself. *)
        (* The late parents loaded from their outlines, and those whose
           outline doesn't match the parents in the root. *)
        val outlined = ref ([] : string list)
        val ignored = ref ([] : string list)
        fun is_outlined key = List.exists (fn k => k = key) (!outlined)
        fun replace_stand_ins () =
          List.app
            (fn ({stem, key, ...}, _) =>
               List.app
                 (fn suffix =>
                    let
                      val staged = in_root (if is_outlined key then outline_staging else staging) stem ^ suffix
                      val base = in_root root stem ^ suffix
                    in copy_binary staged base; copy_binary staged (hfs_remapped_path base) end)
                 [".ui", ".uo"])
            late
        fun await_preload () =
          if file_exists (marker "finishing") orelse child_done () then ()
          else (check_cancelled (); OS.Process.sleep (Time.fromMilliseconds 50); await_preload ())
        val arrived = ref ([] : string list)
        (* Restores the entry KEY of a late parent, its own or its outline's,
           in DIR: true if it records the parents the root has. *)
        fun restore_late dir ({target, stem, ...} : {target : string, stem : string, key : string}) key =
          let
            val staged = in_root dir stem
            val _ =
              (ensure_parent staged;
               HolbuildRemoteCache.required (fn () =>
                 restore_spec_theory_in remote {files = dir, named = root} resolver
                   {key = key, subject = target, stem = stem, extra_outputs = NONE, requested_timeout = NONE}))
              handle e as HolbuildRemoteCache.Unavailable _ => raise e
                   | e as ActionFailed (DiskFailure, _) => raise e
                   | e as ActionFailed (InternalFailure, _) => raise e
                   | e => raise action_failed (InputMissing ["theory " ^ key])
                                  ("dependency " ^ target ^ " (" ^ key ^ ") is not restorable from the cache: " ^
                                   General.exnMessage e)
            val recorded = parse_dat_parent_hashes (read_dat_header (staged ^ ".dat"))
          in
            List.all
              (fn dep =>
                 case Binarymap.peek (recorded, theory_name_from_logical (#2 (target_name (#target dep)))) of
                     NONE => true
                   | SOME hash => known_hash (in_root root (#stem dep) ^ ".dat") = SOME hash)
              (#deps spec)
          end
        (* Puts the entry of STEM restored in DIR in the action root,
           recording its files' hashes. *)
        fun place dir stem =
          let
            val staged = in_root dir stem
            val base = in_root root stem
            fun copy suffix =
              if not (file_exists (staged ^ suffix)) then () else
              (copy_binary (staged ^ suffix) (base ^ suffix);
               if file_exists (hfs_remapped_path (staged ^ suffix)) then
                 (ensure_parent (hfs_remapped_path (base ^ suffix));
                  copy_binary (hfs_remapped_path (staged ^ suffix)) (hfs_remapped_path (base ^ suffix)))
               else ())
          in
            record (base ^ ".dat") (hol_dat_hash (staged ^ ".dat"));
            List.app (fn suffix => record (base ^ suffix) (HolbuildHash.file_sha256 (staged ^ suffix)))
              [".sig", ".sml", ".ui", ".uo"];
            List.app copy [".dat", ".sig", ".sml", ".tr.gz"]
          end
        (* A late parent's entry restored in DIR, given to the child. *)
        fun arrive_from dir ({stem, key, ...} : {target : string, stem : string, key : string}) =
          let val name = Path.file stem
          in
            place dir stem;
            copy_binary (in_root dir stem ^ ".ui") (marker (name ^ ".ui"));
            copy_binary (in_root dir stem ^ ".uo") (marker (name ^ ".uo"));
            drop ("arrived-" ^ name);
            arrived := key :: !arrived;
            arrivals := (name, Time.now ()) :: !arrivals;
            touch_scratch_blobs ()
          end
        fun arrive (dep as {target, key, ...}, _) =
          if restore_late staging dep key then arrive_from staging dep
          else abandon ("dependency " ^ target ^ " does not match its parents")
        (* An outline that can't be restored or doesn't match the parents
           in the root is ignored: the child waits for the entry. *)
        fun arrive_outline (dep as {key, ...}, _) =
          let val outline = outline_action_key key
          in
            (* A copy the host kept may be of an earlier outline. *)
            HolbuildCache.remove_action cache outline;
            if restore_late outline_staging dep outline then (arrive_from outline_staging dep; outlined := key :: !outlined)
            else ignored := key :: !ignored
          end
          handle ActionFailed (InputMissing _, _) => ignored := key :: !ignored
        (* A late parent arrives after its late ancestors, whose .dat hashes
           its own .dat is checked against.  An outline arrives only while
           the entry is not in. *)
        fun poll () =
          (List.app (fn parent as (dep, _) =>
                       if List.exists (fn k => k = #key dep) (!arrived) orelse
                          not (List.all (fn ({key, ...}, _) => List.exists (fn k => k = key) (!arrived))
                                        (late_ancestors parent))
                       then ()
                       else if cached (#key dep) then arrive parent
                       else if pipelined andalso not (List.exists (fn k => k = #key dep) (!ignored)) andalso
                               cached (outline_action_key (#key dep))
                       then arrive_outline parent
                       else ())
                    late;
           length (!arrived) = length late)
        and cached key = Option.isSome (HolbuildRemoteCache.get_action remote key)
        (* The late parents loaded from their outlines, now from their own
           entries, each checked against its parents and then against the
           outline the child loaded (export_mismatch); and CUTOFF, the deps
           context the outlines gave, for these.  Any of it failing
           abandons the action, which builds again plain. *)
        (* finalswait: the time the child, its run done, waited for the
           final entries of the parents it loaded from outlines, also when
           a wait gives the attempt up. *)
        val finals_waited = ref (0 : LargeInt.int)
        fun finals cutoff =
          if null (!outlined) then cutoff
          else
            (List.app
               (fn (dep as {target, stem, key}, _) =>
                  let
                    fun await () =
                      (check_cancelled ();
                       if cached key then ()
                       else if Time.>= (Time.now (), deadline) then abandon ("the entry of " ^ target ^ " did not arrive in time")
                       else (OS.Process.sleep ahead_poll_interval; await ()))
                    fun timed_await () =
                      let
                        val t0 = Time.now ()
                        fun record () = finals_waited := !finals_waited + Time.toMilliseconds (Time.- (Time.now (), t0))
                      in
                        (await () before record ()) handle e => (record (); raise e)
                      end
                    fun files dir =
                      let val staged = in_root dir stem
                      in
                        {sig_path = staged ^ ".sig", sml_path = staged ^ ".sml", data_path = staged ^ ".dat",
                         uo_lines = fn () => lines_of (read_text (staged ^ ".uo"))}
                      end
                  in
                    if not (is_outlined key) then ()
                    else
                      (timed_await ();
                       if restore_late staging dep key then ()
                       else abandon ("dependency " ^ target ^ " does not match its parents");
                       case export_mismatch (files staging) (files outline_staging) of
                           SOME why => abandon ("the outline of " ^ target ^ " failed the gate: " ^ why)
                         | NONE => place staging stem)
                  end)
               late
             handle e => (phases := ("finalswait", !finals_waited) :: !phases; raise e);
             phases := ("finalswait", !finals_waited) :: ("outlined", LargeInt.fromInt (length (!outlined))) :: !phases;
             spec_early_cutoff_with
               {dat_hash = hash_of, file_hashes = map hash_of,
                skip_loaded = {base_loaded = !base_loaded, follow = false, known_manifest = fn _ => NONE}}
               root spec)
        fun continue_ahead () =
          let
            val cutoff =
              (wait_until (fn () => file_exists (marker "base-loaded")) (Time.fromMilliseconds 50);
               let
                 val base = read_base_report (marker "base-loaded")
                 val parents_memo = ref (Binarymap.mkDict String.compare)
               in
                 List.app (fn parent => stand_in parent base parents_memo) late
               end;
               drop "stand-ins";
               wait_until poll ahead_poll_interval;
               (* The late parents' manifests in the root are stand-ins. *)
               spec_early_cutoff_with
                 {dat_hash = hash_of, file_hashes = map hash_of,
                  skip_loaded = {base_loaded = !base_loaded, follow = false, known_manifest = fn _ => NONE}}
                 root spec)
            val built_action =
              spec_theory_action root spec (cutoff_context spec cutoff)
            val _ = note_heap_key_inputs tc spec cutoff built_action
            (* What a plain build would take instead of running the script:
               the action's own entry, an earlier build's, a shared heap
               (whose checkpoints may resume inside the script), or a failed
               prefix a theory with no heap shared.  A plain run starts over
               from an empty root. *)
            val shared_key = shared_heap_key tc root built_action
            val probes_shared = share_heaps andalso checkpoint_enabled (spec_policy spec)
            val built =
              action_built remote spec orelse
              (* Only an earlier build's key: a record naming the action's
                 own key is what action_built judged. *)
              (case cutoff of
                   SOME {pair_key, ...} =>
                     Option.isSome (Option.mapPartial (earlier_build_key spec)
                                      (HolbuildRemoteCache.get_action remote pair_key))
                 | NONE => false)
            val heap_label = #package built_action ^ ":" ^ #logical built_action
            val heap_hit =
              not built andalso probes_shared andalso
              (Option.isSome (read_heap_entry remote shared_key)
               handle e as HolbuildRemoteCache.Unavailable _ =>
                 (shared_heap_line "lookup" heap_label shared_key "unavailable"; raise e))
            (* Probed only when no build was found to reuse.  The line is
               the heap's: a failed prefix published without one is a miss.
               On a hit the plain build that follows reports its own lookup. *)
            val _ =
              if probes_shared andalso not built then
                shared_heap_line "lookup" heap_label shared_key (if heap_hit then "hit" else "miss")
              else ()
            val hit =
              built orelse heap_hit orelse
              (probes_shared andalso not deps_heap_only andalso
               resumes_from_checkpoints (spec_policy spec) built_action andalso
               (* Only a restore that checks its key= line records its blobs. *)
               Option.isSome (HolbuildRemoteCache.revalidating (fn () =>
                                HolbuildRemoteCache.fetch_action remote
                                  (shared_standalone_key shared_key built_action))))
            (* The root's records still hold: the child wrote none of it,
               and the stems written here are the hydrate's scratch. *)
            fun restart () =
              (stop_child ();
               empty_writable true;
               List.app ensure_dir (checkpoint_root :: writable_dirs);
               run_plain spec tc false false)
            fun build_ahead pipelined =
              build spec tc false cutoff
                (SOME {source_text = source_text,
                       outlined = not (null (!outlined)), finals = finals,
                       join = fn () =>
                         (await_preload ();
                          (* Stopping before the barrier is the load ahead
                             failing, whatever stopped it; a plain retry
                             reports what a plain build would. *)
                          if file_exists (marker "finishing") then () else
                            (record_timings ();
                             case (abandoned (), !outcome) of
                                 (SOME reason, _) => abandon reason
                               | (NONE, SOME (SOME e)) =>
                                   abandon ("the child stopped before the end of its preload: " ^ General.exnMessage e)
                               | _ => abandon "the child stopped before the end of its preload");
                          replace_stand_ins ();
                          drop "ready";
                          released := SOME (Time.now ());
                          await_child ();
                          record_timings ();
                          (* holload leaves out the waits aheadwait reports. *)
                          last_child_start := Option.map (fn start => start + !waited_ms) (!last_child_start);
                          hol_children_ms := NONE;
                          case (abandoned (), !outcome) of
                              (SOME reason, _) => abandon reason
                            | (NONE, SOME (SOME e)) => raise e
                            | _ => ())})
                pipelined
          in
            (* What a hit takes may not be what the parents' outlines
               suggest: the action builds plain once they are built. *)
            if hit andalso not (null (!outlined)) then
              (stop_child ();
               record_timings ();
               abandon "loading ahead found a build to reuse on its parents' outlines")
            else if hit then
              (stop_child ();
               record_timings ();
               HolbuildStatus.message_stderr "holbuild: loading ahead found a build to reuse; building plain\n";
               restart ())
            else if pipelined andalso null (!outlined) then or_plain (fn () => build_ahead true) restart
            else build_ahead pipelined
          end
      in
        (* The child never outlives the run, whatever stops it before the
           build joins the child; after that, stopping it does nothing.  Any
           failure once an outline is loaded gives the action up. *)
        continue_ahead ()
        handle e =>
          (stop_child ();
           case e of
               ActionFailed (AheadAbandoned, _) => raise e
             | ActionFailed (_, msg) => if null (!outlined) then raise e else abandon ("built on an outline: " ^ msg)
             | _ => if null (!outlined) then raise e else abandon ("built on an outline: " ^ General.exnMessage e))
      end
    fun attempt () =
      let
        val result =
          ((run (), NONE)
           handle ActionFailed failure => ("failed", SOME failure)
                | HolbuildRemoteCache.Unavailable msg => ("failed", SOME (classify_failure UnavailableFailure msg))
                | e => ("failed", SOME (exception_failure e)))
      in
        if !cancelled then ("failed", SOME (UnavailableFailure, "interrupted")) else result
      end
    val (failure, t0, writer) =
      with_action_root_lock cache
        (fn () =>
            let
              val _ =
                let val {limit_bytes, reserve_bytes, min_free_bytes} = cache_cap
                in
                  phase "cap" (fn () =>
                    enforce_worker_cache_cap
                      {cache = cache, checkpoint_root = checkpoint_root, limit_bytes = limit_bytes,
                       reserve_bytes = reserve_bytes, min_free_bytes = min_free_bytes, refresh = false})
                end
              val (status, normal_failure) = attempt ()
              val reported = Option.isSome (!early_result)
              val failure = if reported then !early_result else normal_failure
              (* The plain build's child rewrote the log, so the reason its
                 pipelined attempt was given up goes after it. *)
              val _ =
                if reported orelse not (!HolbuildActionSandbox.child_completed) then () else
                (Option.app (fn msg => append_to_log (build_log ()) ("holbuild: pipeline: building plain: " ^ msg)) (!fallback);
                 Option.app (fn (_, msg) => append_to_log (build_log ()) ("holbuild: exec-action failed: " ^ msg)) failure)
              fun share () =
                let val t0 = Time.now ()
                in
                  (* Tests hold an upload before the result here. *)
                  test_pause "HOLBUILD_TEST_UPLOAD_PAUSE";
                  !deferred () handle e => warn ("deferred publishing failed: " ^ General.exnMessage e);
                  deferred := (fn () => ());
                  (* A run that failed after its HOL passed still holds its
                     tool cache; it goes after the checkpoints. *)
                  publish_tools_now ();
                  phases := ("share", Time.toMilliseconds (Time.-(Time.now (), t0))) :: !phases
                end
              val log = if reported then NONE else phase "log" upload_log
              (* A failed action's go after its log, whose upload they could
                 otherwise stop by tripping the breaker, but before its
                 result: the next build, which often starts as soon as the
                 client has the result, resumes from them.  One that left a
                 failed prefix on a heap it restored, with
                 --answer-before-upload, only stages it into this host's
                 store and record first (the next build here resumes from
                 that), and uploads it after its result, which says
                 publication=pending: the coordinator holds the theory's
                 next builds for this host meanwhile.  An interrupted
                 action's go after its result: it has a few seconds to stop
                 in and is killed once they pass, so its log and result go
                 first. *)
              (* Tests hold a failed attempt here, before it stages or
                 uploads, while a later one fails. *)
              val _ = if not reported andalso Option.isSome failure andalso not (!cancelled)
                      then test_pause "HOLBUILD_TEST_SHARE_PAUSE" else ()
              val staged =
                answer_before_upload andalso Option.isSome failure andalso not (!cancelled) andalso
                let val t0 = Time.now ()
                in
                  (!stage_failed attempt_id handle e => (warn ("could not stage the failed prefix: " ^ General.exnMessage e); false))
                  before phases := ("share", Time.toMilliseconds (Time.-(Time.now (), t0))) :: !phases
                end
              val _ = !release_prefix_save ()
              val pending = reported orelse staged
              val _ = if Option.isSome failure andalso not (!cancelled) andalso not pending then share () else ()
              (* A final failure's log is its only diagnostic and nothing
                 retries the action to recover it. *)
              val failure =
                if reported then failure else
                case (failure, log) of
                    (SOME (kind, msg), NONE) =>
                      if List.exists (fn final => kind = final)
                           [ProofFailure, TacticTimeoutFailure, ScriptFailure, TimeoutFailure] andalso
                         file_exists (build_log ()) then
                        SOME (if Option.isSome (!log_unavailable) then UnavailableFailure else PublishFailure,
                              "could not upload the build log of a " ^ failure_name kind ^ " failure: " ^ msg)
                      else failure
                  | (NONE, NONE) =>
                      if status = "built" andalso !log_required then
                        SOME (if Option.isSome (!log_unavailable) then UnavailableFailure else PublishFailure,
                              "could not upload the required build log")
                      else NONE
                  | _ => failure
              val status = if Option.isSome failure then "failed" else status
              (* A passing action's tool cache goes before its result, as a
                 failed one's does. *)
              val _ = if Option.isSome failure orelse !cancelled then () else publish_tools_now ()
              val _ =
                if Option.isSome (!early_result) then ()
                else (report_result {status = status, failure = failure, log = log, pending = pending,
                                     early = false, log_path = build_log (), child_start = !last_child_start,
                                     elapsed = Time.now (), extra_phases = [],
                                     admission = (!hol_children_admitted, !hol_children_admission_ms)}
                      handle e => (drop_heap_snapshot () handle _ => (); raise e))
            in
              let
                val t0 = Time.now ()
                val _ = staged_prefix_published := false
                (* Tests hold a pending upload (HOLBUILD_TEST_PUBLISH_PAUSE)
                   to run followers, or kill the action, before it starts;
                   any other action's publish after its result, a passing
                   one's, with HOLBUILD_TEST_DEFERRED_PAUSE. *)
                val _ = test_pause (if pending then "HOLBUILD_TEST_PUBLISH_PAUSE" else "HOLBUILD_TEST_DEFERRED_PAUSE")
                val _ = !deferred () handle e => warn ("deferred publishing failed: " ^ General.exnMessage e)
                (* The worker tells the coordinator how the upload ended. *)
                val _ =
                  case (pending, result_file) of
                      (true, SOME path) =>
                        (let val tmp = path ^ ".published.tmp"
                         in
                           write_text tmp (if !staged_prefix_published then "ok\n" else "failed\n");
                           FS.rename {old = tmp, new = path ^ ".published"}
                         end
                         handle e => warn ("could not report the upload's end: " ^ General.exnMessage e))
                    | _ => ()
                (* After the checkpoints, as in share (): this is a passing
                   action whose log upload failed, or one with no tool cache
                   to publish. *)
                val _ = publish_tools_now ()
                (* An abandoned or unpublished run's snapshot goes too. *)
                val _ = drop_heap_snapshot () handle _ => ()
                val writer = if !cancelled then NONE else Option.mapPartial stage_writer (!write_modules)
              in
                empty_root ();
                (failure, t0, writer)
              end
            end)
    val _ = close_record_locks ()
    (* Past the action-root lock, the worker's next action can start in the
       root.  A worker draining after the result has a few seconds left for
       the publish, not for a cache scan or the writer.  The writer goes
       last: it only saves later actions loading time, and stops before the
       worker's kill. *)
    (* Why no writer ran: `cancelled`; `busy`: the previous action's work
       after its result held the lock; `unscheduled`: this action set up
       no writer (its outputs weren't validated, the HOL can't write
       modules, or its writer couldn't be staged). *)
    fun none why =
      {ms = LargeInt.fromInt 0, installed = 0, missing = 0, probed = 0, fetched = 0, published = 0,
       trace = " modules_writer=none:" ^ why}
    (* One exec-action of a worker at a time sweeps and writes modules after
       its result: the previous one may still be at it, until the worker
       stops it once it has this one's result. *)
    val post_result_path = Path.concat (cache, "post-result.lock")
    fun post_result_lock deadline =
      case HolbuildFileLock.try_acquire_path {path = post_result_path, obsolete_kind = NONE} of
          SOME lock => SOME lock
        | NONE =>
            if !cancelled then NONE
            else if Time.>= (Time.now (), deadline) then
              (warn "the previous action's work after its result still runs: skipping the cache sweep and the module writer";
               NONE)
            else (OS.Process.sleep (Time.fromMilliseconds 100); post_result_lock deadline)
    val post_result = if !cancelled then NONE else post_result_lock (Time.+ (t0, module_writer_budget))
    val {ms, installed, missing, probed, fetched, published, trace} =
      if not (Option.isSome post_result) then none (if !cancelled then "cancelled" else "busy") else
      let val {limit_bytes, reserve_bytes, min_free_bytes} = cache_cap
      in
        (* The checkpoint root is the next action's now: this sweep is
           given an empty one instead. *)
        enforce_worker_cache_cap
          {cache = cache, checkpoint_root = writer_checkpoints, limit_bytes = limit_bytes,
           reserve_bytes = reserve_bytes, min_free_bytes = min_free_bytes, refresh = true};
        case writer of
            SOME write =>
              if !cancelled then none "cancelled"
              else (HolbuildActionSandbox.enable (writer_root, writer_checkpoints);
                    write writer_root (Time.+ (t0, module_writer_budget)))
          | NONE => none (if !cancelled then "cancelled" else "unscheduled")
      end
    val _ = if Option.isSome writer then HolbuildRemoveTree.remove_untrusted writer_root else ()
    val _ = Option.app HolbuildFileLock.release post_result
    val _ =
      HolbuildStatus.message_stderr
        ("holbuild: exec-action after the result (ms): " ^
         LargeInt.toString (Time.toMilliseconds (Time.-(Time.now (), t0))) ^
         " modules_ms=" ^ LargeInt.toString ms ^
         " modules_installed=" ^ Int.toString installed ^ "/" ^ Int.toString missing ^
         " modules_probed=" ^ Int.toString probed ^ " modules_fetched=" ^ Int.toString fetched ^
         " modules_published=" ^ Int.toString published ^ trace ^ "\n")
  in
    case failure of
        NONE => 0
      | SOME (kind, _) => failure_exit_code kind
  end

fun buildheap_arg heap_kind node =
  case #kind (HolbuildBuildPlan.source_of node) of
      HolbuildSourceIndex.TheoryScript => load_stem node
    | HolbuildSourceIndex.Sml => load_stem node
    | HolbuildSourceIndex.Sig =>
      (case heap_kind of
           HolbuildProject.ExecutableImage _ => #source_path (HolbuildBuildPlan.source_of node)
         | HolbuildProject.HeapImage =>
           raise Error ("heap objects cannot be signature targets: " ^
                        HolbuildBuildPlan.logical_name node))

fun buildheap_external_args plan =
  unique_strings
    (List.concat
      (map (direct_external_loads plan)
           (HolbuildBuildPlan.selected_nodes plan)))

fun buildheap_args heap_kind plan =
  buildheap_external_args plan @
  map (buildheap_arg heap_kind) (HolbuildBuildPlan.selected_nodes plan)

fun export_heap tc (project : HolbuildProject.t) plan output heap_kind =
  let
    val stage = Path.concat(Path.concat(project_artifact_root project, ".holbuild/stage"), "heap")
    val log = Path.concat(stage, "holbuild-heap.log")
    val base_args = HolbuildToolchain.hol_subcommand_argv tc "buildheap" @
                    ["--noconfig", "--holstate", HolbuildToolchain.base_state tc, "-F"]
    val exe_args =
      case heap_kind of
          HolbuildProject.HeapImage => []
        | HolbuildProject.ExecutableImage {main} => ["--exe=" ^ main]
    val argv = base_args @ exe_args @ ["-o", output] @ buildheap_args heap_kind plan
    val _ = ensure_dir stage
    val _ = ensure_parent output
    val status = HolbuildToolchain.run_in_dir_to_file (#root project) argv log
                 handle HolbuildToolchain.Error msg => raise Error msg
  in
    if HolbuildToolchain.success status then
      (if echo_child_logs () then HolbuildStatus.message_stdout (read_text log handle _ => "") else ();
       remove_tree stage;
       HolbuildStatus.count_project_work ())
    else
      raise Error (String.concatWith "\n"
        ["hol buildheap failed while exporting heap: " ^ output,
         child_log_detail log])
  end

end

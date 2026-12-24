(* The proof runtime, compiled once per toolchain and holbuild version.

   A script run from a deps heap needs the proof runtime, which takes about a
   second to compile.  The toolchain's theory-module store keeps it compiled,
   as a Poly/ML module that depends on the base state only.  Without the
   module, or when it doesn't load, the script compiles the sources.

   The module holds no reference, mutex, condition variable or exception
   outside a functor.  A plain saveChild copies what a process uses of a
   loaded module and points the names at the copies, while code already
   running keeps the originals: what it wrote next would be lost.  Applying a
   functor makes its state the script's own.  The functors also take the
   heap's HolbuildRuntime and HolbuildCheckpointSaveRuntime, whose hooks and
   context gate the module would otherwise hold a second copy of. *)
structure HolbuildProofRuntimeModule : sig
  val sources : string list
  val proof_runtime_prelude : HolbuildToolchain.t -> string
  val probe_points_prelude : HolbuildToolchain.t -> string
  val deferred_proofs_prelude : HolbuildToolchain.t -> string
  (* Whether write_if_missing has a module to write. *)
  val missing : HolbuildToolchain.t -> bool
  (* Runs HOL, which reserves its own memory: the caller holds no
     reservation.  Tries once per process, until the time given. *)
  val write_if_missing : HolbuildToolchain.t -> Time.time -> unit
end =
struct

structure Path = OS.Path
structure Base = HolbuildBuildExecBase
structure TC = HolbuildToolchain
structure Checkpoints = HolbuildTheoryCheckpoints

val probe_points_source = "sml/probe_points_runtime.sml"
val deferred_source = "sml/deferred_proofs_runtime.sml"
val proof_sources =
  ["sml/diagnostic_limits.sml", "sml/proof_ir_types.sml", probe_points_source,
   "sml/tactic_compat_runtime.sml", "sml/proof_runtime.sml"]
val sources = proof_sources @ [deferred_source]

fun module_sources context_tactics = if context_tactics then sources else proof_sources

fun source_path source = Path.concat (HolbuildRuntimePaths.runtime_root (), source)

(* With inlining on, Poly/ML compiles a functor's body where the functor is
   applied.  The module needs it compiled before.  A script that compiles the
   sources itself keeps inlining on, so as to compile each body only once.
   The names the generated code binds are ones no script's heap makes a
   constructor or an infix. *)
fun compile_code uses =
  "let val holbuild_inline = !PolyML.Compiler.inlineFunctors \
  \fun holbuild_restore () = PolyML.Compiler.inlineFunctors := holbuild_inline \
  \in PolyML.Compiler.inlineFunctors := false; \
  \(" ^ String.concatWith "; " uses ^ ") handle holbuild_exn => \
  \(holbuild_restore (); PolyML.Exception.reraise holbuild_exn); \
  \holbuild_restore () end"

(* The code is compiled when it is reached: it names what earlier code of the
   same declaration binds, or what some Poly/ML versions lack. *)
fun evaluate_code code =
  "let val holbuild_code = TextIO.openString " ^ TC.sml_string code ^
  " in PolyML.compiler (fn () => TextIO.input1 holbuild_code, [PolyML.Compiler.CPOutStream (fn _ => ())]) () end"

fun writer_script {context_tactics, base_state, output, unsupported} =
  let
    val save =
      "val _ = let val base = OS.FileSys.fullPath " ^ TC.sml_string base_state ^
      " val (id, _) = valOf (List.find (fn (_, path) => OS.FileSys.fullPath path = base) \
      \(PolyML.SaveState.showHierarchyWithIds ())) \
      \in PolyML.SaveState.saveDependentModule (" ^ TC.sml_string output ^
      ", {sigs = [], structs = " ^
      TC.sml_list ["HolbuildDiagnosticLimits", "HolbuildProofIr", "HolbuildProbeContext", "HolbuildTacticCompat"] ^
      ", functors = " ^
      TC.sml_list (["HolbuildProbePointsOf", "HolbuildProofRuntimeOf"] @
                   (if context_tactics then ["HolbuildDeferredOf"] else [])) ^
      ", onStartup = NONE}, [(id, \"\")]) end;"
  in
    TC.runtime_line () ^ "\n\
    \val _ = " ^ Checkpoints.use_checkpoint_save_runtime () ^ ";\n\
    \val _ = if List.all (Option.isSome o HolbuildRuntime.lookup_value [\"PolyML\", \"SaveState\"]) \
    \[\"showHierarchyWithIds\", \"saveDependentModule\"] then (" ^
    compile_code (map Checkpoints.use_runtime_source (module_sources context_tactics)) ^ "; " ^
    evaluate_code save ^ ") else TextIO.closeOut (TextIO.openOut " ^ TC.sml_string unsupported ^ ");\n"
  end

(* From the files as they are now. *)
fun current_name context_tactics =
  "proof-runtime-" ^
  TC.hash_text (String.concatWith "\n"
    ("holbuild-proof-runtime-module-v1" ::
     writer_script {context_tactics = context_tactics, base_state = "", output = "", unsupported = ""} ::
     map (fn source => source ^ " " ^ TC.file_hash (source_path source))
       (TC.runtime_files @ ["sml/checkpoint_save_runtime.sml"] @ module_sources context_tactics))) ^
  ".module"

local
  val names : (bool * string) list ref = ref []
in
  fun name context_tactics =
    case List.find (fn (key, _) => key = context_tactics) (!names) of
        SOME (_, name) => name
      | NONE =>
          let val name = current_name context_tactics
          in names := (context_tactics, name) :: !names; name end
end

fun module_path tc = Path.concat (Base.module_store tc, name (TC.has_context_tactics tc))

(* Each use runs only if the structure isn't bound: a saved context already
   holds the runtime, and reinstalls it.  The script's own opens can come
   first, so the code names nothing of the Basis unqualified. *)
fun prelude {structure_name, functor_name, prerequisites, sources, application} module =
  let
    val bound =
      "Option.isSome (#lookupFunct PolyML.globalNameSpace " ^ TC.sml_string functor_name ^ ")"
    fun load path =
      "if " ^ bound ^ " then () else if OS.FileSys.access (" ^ TC.sml_string path ^ ", []) \
      \then (General.ignore (PolyML.SaveState.loadModule " ^ TC.sml_string path ^
      ") handle holbuild_exn as Portable.Interrupt => PolyML.Exception.reraise holbuild_exn \
      \| holbuild_exn => TextIO.output (TextIO.stdErr, String.concat \
      \[\"holbuild: compiling the proof runtime, as its module didn't load: \", \
      \General.exnMessage holbuild_exn, \"\\n\"])) else ()"
    val compile = "(" ^ String.concatWith "; " sources ^ ")"
    val functors =
      case module of
          SOME path => [load path, "if " ^ bound ^ " then () else " ^ compile]
        | NONE => [compile]
    val steps = prerequisites @ functors @ [evaluate_code application]
  in
    "val _ = " ^
    Checkpoints.if_structure_missing structure_name ("(" ^ String.concatWith "; " steps ^ ")") ^ ";\n"
  end

fun save_runtime_prerequisites () =
  [Checkpoints.if_structure_missing "HolbuildSha256" (Checkpoints.use_runtime_source "sml/sha256.sml"),
   Checkpoints.use_checkpoint_save_runtime ()]

val uses = map Checkpoints.use_runtime_source

fun proof_runtime_prelude tc =
  let
    val (sources, module) =
      case OS.Process.getEnv "HOLBUILD_PROOF_IR_RUNTIME" of
          SOME path => (uses (List.filter (fn source => source <> "sml/proof_runtime.sml") proof_sources) @
                        [Checkpoints.use_runtime path], NONE)
        | NONE => (uses proof_sources, SOME (module_path tc))
  in
    prelude
      {structure_name = "HolbuildProofRuntime", functor_name = "HolbuildProofRuntimeOf",
       prerequisites = save_runtime_prerequisites (), sources = sources,
       application =
         "structure HolbuildProofRuntime = HolbuildProofRuntimeOf \
         \(structure HolbuildRuntime = HolbuildRuntime \
         \structure HolbuildCheckpointSaveRuntime = HolbuildCheckpointSaveRuntime) \
         \structure HolbuildProbePoints = HolbuildProofRuntime.HolbuildProbePoints;"}
      module
  end

fun probe_points_prelude tc =
  prelude
    {structure_name = "HolbuildProbePoints", functor_name = "HolbuildProbePointsOf",
     prerequisites = save_runtime_prerequisites (), sources = uses [probe_points_source],
     application =
       "structure HolbuildProbePoints = HolbuildProbePointsOf \
       \(structure HolbuildCheckpointSaveRuntime = HolbuildCheckpointSaveRuntime);"}
    (SOME (module_path tc))

fun deferred_proofs_prelude tc =
  prelude
    {structure_name = "HolbuildDeferred", functor_name = "HolbuildDeferredOf",
     prerequisites = [], sources = uses [deferred_source],
     application = "structure HolbuildDeferred = HolbuildDeferredOf (structure HolbuildRuntime = HolbuildRuntime);"}
    (SOME (module_path tc))

fun write_module tc store path deadline =
  let
    val directory = Path.concat (store, ".proof-runtime")
    fun file name = Path.concat (directory, name)
    val (script, log, output, unsupported) =
      (file "writer.sml", file "writer.log", file "module", file "unsupported")
    val context_tactics = TC.has_context_tactics tc
    fun clean () = HolbuildRemoveTree.remove_untrusted directory
    fun write () =
      let
        val _ = clean ()
        val _ = Base.ensure_dir directory
        val _ = Base.write_text script
          (writer_script {context_tactics = context_tactics, base_state = TC.base_state tc,
                          output = output, unsupported = unsupported})
        val {status, ...} =
          TC.run_in_dir_to_file_by directory
            (TC.hol_subcommand_argv tc "run" @ ["--noconfig", "--holstate", TC.base_state tc, script])
            log (fn () => deadline)
      in
        if not (OS.Process.isSuccess status) then
          raise Base.Error ("HOL failed: " ^ Base.read_text log)
        else if HolbuildFileUtil.path_exists unsupported then
          OS.FileSys.rename {old = unsupported, new = Path.concat (store, ".proof-runtime-unsupported")}
        (* The sources may have changed since the name was made. *)
        else if current_name context_tactics = Path.file path then OS.FileSys.rename {old = output, new = path}
        else ()
      end
  in (write () handle e => (clean (); raise e)); clean () end

fun missing tc =
  not (List.exists HolbuildFileUtil.path_exists
    [module_path tc, Path.concat (Base.module_store tc, ".proof-runtime-unsupported")])

val tried = HolbuildSyncSet.create ()

fun write_if_missing tc deadline =
  let
    val store = Base.module_store tc
    val path = module_path tc
  in
    if not (missing tc) orelse not (HolbuildSyncSet.try_add tried path) then ()
    else
      HolbuildCache.with_module_store_writer store
        {busy = fn () => (),
         held = fn lock =>
           if HolbuildFileLock.at_path lock andalso missing tc then write_module tc store path deadline else ()}
  end
  handle Thread.Interrupt => raise Thread.Interrupt
       | e => Base.warn ("proof runtime module not written: " ^ General.exnMessage e)

end

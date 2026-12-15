open Thread;

structure HolbuildRuntimePaths =
struct
  fun runtime_root () = OS.FileSys.getDir ()
  fun executable_path () = CommandLine.name ()
end;

val () = List.app (fn path => use ("vendor/hol/" ^ path))
  ["tools-poly/poly/Binarymap.sig",
   "tools-poly/poly/Binarymap.sml",
   "tools-poly/poly/Binaryset.sig",
   "tools-poly/poly/Binaryset.sml",
   "tools/Holmake/toml/TOMLvalue_dtype.sml",
   "tools/Holmake/toml/TOMLvalue.sig",
   "tools/Holmake/toml/TOMLvalue.sml",
   "tools/Holmake/toml/TOMLerror.sml",
   "tools/Holmake/toml/parseTOMLUtil.sml",
   "tools/Holmake/toml/parseTOMLFunctor.sml",
   "tools/Holmake/toml/parseTOML.sml",
   "tools/Holmake/toml/TOML.sig",
   "tools/Holmake/toml/TOML.sml",
   "tools/Holmake/util/terminal_primitives.sig",
   "tools/Holmake/util/poly-terminal-prims.ML",
   "src/portableML/poly/SHA1_ML.sig",
   "src/portableML/poly/w64-SHA1.ML",
   "src/portableML/Redblackset.sig",
   "src/portableML/Redblackset.sml",
   "src/portableML/Redblackmap.sig",
   "src/portableML/Redblackmap.sml"];

val () = List.app use
  ["sml/sha256.sml",
   "sml/bounded_output.sml",
   "sml/spawn.sml",
   "sml/temp_path.sml",
   "sml/hash.sml",
   "sml/core/process_group.sml",
   "sml/core/remove_tree.sml",
   "sml/core/file_util.sml",
   "sml/core/kv_codec.sml",
   "sml/core/stat_cache.sml",
   "sml/version.sml",
   "sml/diagnostic_limits.sml",
   "sml/core/suggest.sml",
   "sml/cache/hol_toolchain_config.sml",
   "sml/cache/builtin_manifests.sml",
   "sml/cache/hol_source_manifest.sml",
   "sml/cache/cache_config.sml",
   "sml/core/offline.sml",
   "sml/core/http.sml",
   "sml/core/zstd.sml",
   "sml/cache/remote_cache_config.sml",
   "sml/cache/cache_discovery.sml",
   "sml/core/file_lock.sml",
   "sml/cache/git_cache.sml",
   "sml/cache/cache_backend.sml",
   "sml/analyser/analysis_protocol.sml",
   "sml/cache/theory_cache_manifest.sml",
   "sml/cache/fs_cache_backend.sml",
   "sml/cache/cache_transfer.sml",
   "sml/core/status.sml",
   "sml/core/machine_memory.sml",
   "sml/cache/remote_cache.sml",
   "sml/core/tar_archive.sml",
   "sml/cache/toolchain_archive.sml",
   "sml/cache/action_sandbox.sml",
   "sml/cache/hol_shared_cache.sml",
   "sml/core/manifest_util.sml",
   "sml/project/package_definition.sml",
   "sml/project/package_provenance.sml",
   "sml/project/local_config.sml",
   "sml/project/project.sml",
   "sml/project/project_graph.sml",
   "sml/project/toolchain.sml",
   "sml/project/generators.sml",
   "sml/project/package_prepare.sml",
   "sml/project/dependencies.sml",
   "sml/project/source_index.sml",
   "sml/project/names.sml",
   "sml/project/package_component.sml",
   "sml/project/component_provider.sml",
   "sml/plan/build_plan.sml",
   "sml/plan/theory_checkpoints.sml",
   "sml/plan/theory_diagnostics.sml"];

structure Diagnostics = HolbuildTheoryDiagnostics;

fun expect needle text =
  if String.isSubstring needle text then ()
  else raise Fail ("expected " ^ needle ^ " in:\n" ^ text);

fun check_unclosed source location opening =
  let
    val error = "HOL source parse error: expected close delimiter\nsource: AScript.sml:" ^ location
  in
    expect ("note: unclosed " ^ opening)
      (Diagnostics.annotate_analyser_parse_error "AScript.sml" source error)
  end;

val () = check_unclosed
  "Theorem broken:\n  T\nProof\n  (ALL_TAC >> Q.SUBGOAL_THEN `(\nval )` ASSUME_TAC\nQED\n"
  "6:1" "'(' opened at AScript.sml:4:3";
val () = List.app (fn entry =>
  check_unclosed ("Theory A[bare\n" ^ entry ^ "\nval next = [1];\n]\n")
    "2:1" "'[' opened at AScript.sml:1:9") ["Ancestors list", "Libs bossLib"];
val () = check_unclosed "Proof\n  (fn _ => ALL_TAC) \"\\^\\\" >> (ALL_TAC\nQED\n"
  "3:1" "'(' opened at AScript.sml:2:30";

val log = valOf (OS.Process.getEnv "HOLBUILD_DIAGNOSTICS_LOG");
val () = HolbuildFileUtil.write_text log
  ("holbuild failed theorem: example\n" ^
   "holbuild goal state at failed fragment: branch close\n" ^
   "holbuild failed fragment span: 0 7\n" ^
   "holbuild plan position: 00 end >- solved\n");

fun branch_note limit source =
  let
    val boundary : HolbuildTheoryCheckpoints.boundary =
      {boundary = size source, in_local = false, kind = "theorem",
       name = "example", prefix_hash = "", proof_attrs = [], safe_name = "example",
       tactic_end = limit, tactic_start = 0, tactic_text = String.substring (source, 0, limit),
       theorem_start = 0, theorem_stop = size source}
  in
    case Diagnostics.summarize_failed_fragment_source "AScript.sml" source [boundary] [] log of
        SOME text => text
      | NONE => raise Fail "no branch-close diagnostic"
  end;

fun check_branch tail note =
  let val source = "ALL_TAC " ^ tail
  in expect note (branch_note (size source) source) end;
val branch_end = "note: branch body at 1:1-1:8";
val continuation = "the '>> ...' tactics after it are outside this branch";
val () = List.app (fn tail => check_branch tail branch_end) ["THEN_FOO", ">>~"];
val () = List.app (fn tail => check_branch tail continuation)
  [">>\226\128\152T\226\128\153", ">>\226\128\156T\226\128\157"];
val () = expect branch_end (branch_note 7 "ALL_TAC >> ACCEPT_TAC TRUTH");

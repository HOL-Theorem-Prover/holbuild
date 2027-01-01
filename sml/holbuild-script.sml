structure HolbuildRuntimePaths =
struct
  val compile_source_root = OS.FileSys.getDir ()
  val compile_datadir = OS.Process.getEnv "HOLBUILD_COMPILE_DATADIR"
  val resolved_root = ref NONE

  fun executable_path () =
    OS.FileSys.fullPath "/proc/self/exe"
    handle OS.SysErr _ =>
      let
        val name = CommandLine.name ()
        val path = Option.getOpt (OS.Process.getEnv "PATH", "")
        fun executable dir =
          let val file = OS.Path.concat (if dir = "" then "." else dir, name)
          in OS.FileSys.access (file, [OS.FileSys.A_EXEC]) end
          handle OS.SysErr _ => false
      in
        OS.FileSys.fullPath
          (if OS.Path.dir name <> "" then name
           else case List.find executable (String.fields (fn c => c = #":") path) of
                    SOME dir => OS.Path.concat (if dir = "" then "." else dir, name)
                  | NONE => name)
      end

  fun runtime_candidates executable =
    let val prefix = OS.Path.dir (OS.Path.dir executable)
    in [OS.Path.concat (prefix, "share/holbuild"), prefix] @
       (case compile_datadir of SOME dir => [dir] | NONE => []) end

  fun runtime_marker root = OS.Path.concat (root, "sml/holbuild_runtime.sml")

  fun runtime_selection executable =
    let
      fun has_runtime root = OS.FileSys.access (runtime_marker root, [OS.FileSys.A_READ])
        handle OS.SysErr _ => false
      fun select tried [] = {root = compile_source_root, tried = rev (compile_source_root :: tried)}
        | select tried (dir :: rest) =
            if has_runtime dir then {root = OS.FileSys.fullPath dir, tried = rev (dir :: tried)}
            else select (dir :: tried) rest
    in
      select [] (runtime_candidates executable)
    end handle OS.SysErr _ => {root = compile_source_root, tried = [compile_source_root]}

  fun select_runtime_root executable = #root (runtime_selection executable)

  (* Exported executables retain compile-time values; resolve data only when run. *)
  fun runtime_root () =
    case !resolved_root of
        SOME root => root
      | NONE =>
          let val root = select_runtime_root (executable_path ()) handle OS.SysErr _ => compile_source_root
          in resolved_root := SOME root; root end
end

fun path_join (a, b) = OS.Path.concat(a, b);

val vendored_hol_source = path_join(HolbuildRuntimePaths.compile_source_root, "vendor/hol");

fun use_hol rel = use (path_join(vendored_hol_source, rel));

use_hol("tools-poly/poly/Binarymap.sig");
use_hol("tools-poly/poly/Binarymap.sml");
use_hol("tools-poly/poly/Binaryset.sig");
use_hol("tools-poly/poly/Binaryset.sml");
use_hol("tools/Holmake/toml/TOMLvalue_dtype.sml");
use_hol("tools/Holmake/toml/TOMLvalue.sig");
use_hol("tools/Holmake/toml/TOMLvalue.sml");
use_hol("tools/Holmake/toml/TOMLerror.sml");
use_hol("tools/Holmake/toml/parseTOMLUtil.sml");
use_hol("tools/Holmake/toml/parseTOMLFunctor.sml");
use_hol("tools/Holmake/toml/parseTOML.sml");
use_hol("tools/Holmake/toml/TOML.sig");
use_hol("tools/Holmake/toml/TOML.sml");
use_hol("tools/Holmake/util/terminal_primitives.sig");
use_hol("tools/Holmake/util/poly-terminal-prims.ML");
use_hol("src/portableML/poly/SHA1_ML.sig");
use_hol("src/portableML/poly/w64-SHA1.ML");
use_hol("src/portableML/SHA1.sig");
use_hol("src/portableML/SHA1.sml");
use_hol("src/portableML/DatHeader.sig");
use_hol("src/portableML/DatHeader.sml");
use_hol("src/portableML/poly/ConcIsaLib.sml");
use_hol("src/portableML/Redblackset.sig");
use_hol("src/portableML/Redblackset.sml");
use_hol("src/portableML/Redblackmap.sig");
use_hol("src/portableML/Redblackmap.sml");
use_hol("src/portableML/json/JSON.sml");
use_hol("src/portableML/json/JSONSource.sml");
use_hol("src/portableML/json/JSONParser.sig");
use_hol("src/portableML/json/JSONParser.sml");

use "sml/sha256.sml";
use "sml/bounded_output.sml";

use "sml/spawn.sml";
use "sml/temp_path.sml";
use "sml/hash.sml";
use "sml/core/process_group.sml";
use "sml/core/remove_tree.sml";
use "sml/core/file_util.sml";
use "sml/core/kv_codec.sml";
use "sml/core/sync_set.sml";
use "sml/core/stat_cache.sml";
use "sml/core/loader_witness.sml";
use "sml/core/module_verification.sml";
use "sml/version.sml";
use "sml/diagnostic_limits.sml";
use "sml/mismatch_report.sml";
use "sml/core/suggest.sml";
use "sml/cache/hol_toolchain_config.sml";
use "sml/cache/builtin_manifests.sml";
use "sml/cache/hol_source_manifest.sml";
use "sml/cache/cache_config.sml";
use "sml/core/offline.sml";
use "sml/core/cache_request_stats.sml";
use "sml/core/http.sml";
use "sml/core/zstd.sml";
use "sml/cache/remote_cache_config.sml";
use "sml/cache/cache_discovery.sml";
use "sml/core/file_lock.sml";
use "sml/cache/git_cache.sml";
use "sml/cache/cache_backend.sml";
use "sml/cache/manifest_journal.sml";
use "sml/analyser/analysis_protocol.sml";
use "sml/sml_dependency_scan.sml";
use "sml/cache/theory_cache_manifest.sml";
use "sml/cache/fs_cache_backend.sml";
use "sml/cache/cache_transfer.sml";
use "sml/core/mismatch_notes.sml";
use "sml/core/status.sml";
use "sml/core/machine_memory.sml";
use "sml/cache/remote_cache.sml";
use "sml/core/tar_archive.sml";
use "sml/cache/toolchain_archive.sml";
use "sml/cache/action_sandbox.sml";
use "sml/cache/action_resident.sml";
use "sml/cache/toolchain_probe_cache.sml";
use "sml/cache/hol_shared_cache.sml";
use "sml/core/manifest_util.sml";
use "sml/cache/cache_archive.sml";
use "sml/cache/action_aux_keys.sml";
use "sml/project/package_definition.sml";
use "sml/project/package_provenance.sml";
use "sml/project/local_config.sml";
use "sml/project/project.sml";
use "sml/project/project_graph.sml";
use "sml/project/toolchain.sml";
use "sml/project/generators.sml";
use "sml/project/package_prepare.sml";
use "sml/project/dependencies.sml";
use "sml/project/source_index.sml";
use "sml/project/names.sml";
use "sml/project/package_component.sml";
use "sml/project/component_provider.sml";
use "sml/plan/build_plan.sml";
use "sml/plan/generated_inputs.sml";
use "sml/plan/plan_record.sml";
use "sml/plan/theory_checkpoints.sml";
use "sml/plan/checkpoint_store.sml";
use "sml/plan/theory_diagnostics.sml";
use "sml/project/project_lock.sml";
use "sml/plan/theory_spans.sml";
use "sml/cache/cache.sml";
use "sml/plan/tactic_timeout_policy.sml";
use "sml/exec/build_exec_base.sml";
use "sml/exec/proof_runtime_module.sml";
use "sml/exec/build_exec_checkpoint_storage.sml";
use "sml/exec/build_exec_theory_cache.sml";
use "sml/exec/build_exec_proof_setup.sml";
use "sml/exec/theory_failure_scan.sml";
use "sml/exec/theory_run_log.sml";
use "sml/exec/build_exec_theory_actions.sml";
use "sml/exec/run_theory_dependencies.sml";
use "sml/exec/build_attempt_progress.sml";
use "sml/exec/build_exec_local_build.sml";
use "sml/exec/build_schedule.sml";
use "sml/exec/build_exec_scheduling.sml";
use "sml/exec/run_inputs.sml";
use "sml/exec/build_exec_remote_client.sml";
use "sml/exec/build_exec_worker_inputs.sml";
use "sml/cache/cache_maintenance.sml";
use "sml/exec/build_exec_worker_cache.sml";
use "sml/exec/build_exec_worker_diagnostics.sml";
use "sml/exec/reported_points.sml";
use "sml/exec/build_exec_shared_checkpoints.sml";
use "sml/exec/build_exec_worker_run.sml";
use "sml/exec/local_run.sml";
use "sml/exec/build_exec_worker_modules.sml";
use "sml/exec/remote_call_state.sml";
use "sml/exec/edit_check_request.sml";
use "sml/exec/edit_check_publication.sml";
use "sml/exec/call_request.sml";
use "sml/exec/call_channel.sml";
use "sml/exec/call_results.sml";
use "sml/exec/saved_point.sml";
use "sml/exec/build_exec_worker_action.sml";
use "sml/exec/session_checkpoints.sml";
use "sml/exec/replay.sml";
use "sml/exec/call_replay.sml";
use "sml/exec/call_worker.sml";
use "sml/proof_ir_types.sml";
use "sml/cli/watch.sml";
use "sml/remote/remote_exec.sml";
use "sml/remote/command_summary.sml";
use "sml/remote/resubmit_record.sml";
use "sml/remote/build_follow.sml";
use "sml/remote/build_recovery.sml";
use "sml/remote/build.sml";
use "sml/cli/theory_handoff.sml";
use "sml/cli/options.sml";
use "sml/cli/machine_output.sml";
use "sml/cli/theory_descriptor.sml";
use "sml/cli/machine_plan_records.sml";
use "sml/cli/help.sml";
use "sml/cli/cancel_batch.sml";
use "sml/cli/build_options.sml";
use "sml/cli/gc.sml";
use "sml/cli/exec_action.sml";
use "sml/cli/exec_call.sml";
use "sml/cli/execution_plan.sml";
use "sml/cli/run_action.sml";
use "sml/cli/project_context.sml";
use "sml/cli/library_warnings.sml";
use "sml/cli/theory_cone.sml";
use "sml/cli/plan_deps.sml";
use "sml/cli/descriptor_dependencies.sml";
use "sml/cli/machine_plan_rows.sml";
use "sml/cli/machine_plan_edit.sml";
use "sml/cli/machine_plan.sml";
use "sml/cli/build_planner.sml";
use "sml/cli/build.sml";
use "sml/cli/theory_control.sml";
use "sml/remote/call.sml";
use "sml/cli/call.sml";
use "sml/cli/theory_run_report.sml";
use "sml/cli/planned_dependencies.sml";
use "sml/cli/late_parents.sml";
use "sml/cli/run_theory.sml";
use "sml/cli/run_script.sml";
use "sml/cli/write_modules.sml";
use "sml/cli/archive.sml";
use "sml/cli/session.sml";
use "sml/cli/check.sml";
use "sml/cli/artifact.sml";
use "sml/commands.sml";
use "sml/cli/complete.sml";

fun main () =
  let
    val _ = Option.app (HolbuildStatus.edit_check_timing "exec")
      (Option.mapPartial LargeInt.fromString (OS.Process.getEnv "HOLBUILD_REMOTE_EDIT_EXEC_START_US"))
  in case CommandLine.arguments () of
      "__complete" :: words => HolbuildComplete.main words
    | args => HolbuildCommands.main args
  end

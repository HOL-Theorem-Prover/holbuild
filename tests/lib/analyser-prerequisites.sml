use "tests/lib/remote-cache-prerequisites.sml";

structure HolbuildRuntimePaths =
struct
  fun runtime_root () = OS.FileSys.getDir ()
  fun executable_path () = CommandLine.name ()
end;

val () = List.app use
  ["sml/sml_dependency_scan.sml",
   "sml/core/stat_cache.sml",
   "sml/core/loader_witness.sml",
   "sml/cache/toolchain_probe_cache.sml",
   "sml/cache/hol_toolchain_config.sml",
   "sml/cache/builtin_manifests.sml",
   "sml/cache/hol_source_manifest.sml",
   "sml/cache/git_cache.sml",
   "sml/core/machine_memory.sml",
   "sml/cache/remote_cache.sml",
   "sml/core/tar_archive.sml",
   "sml/cache/toolchain_archive.sml",
   "sml/cache/action_sandbox.sml",
   "sml/cache/hol_shared_cache.sml"];

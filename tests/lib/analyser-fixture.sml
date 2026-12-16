(* HOLBUILD_CACHE must be private to this fixture. *)
fun configure_test_analyser executable =
  let
    val holdir = HolbuildHolSharedCache.holdir_for_key "fixture"
    val installed = HolbuildHolSharedCache.analyser_path_for_holdir holdir
  in
    HolbuildFileUtil.ensure_parent installed;
    HolbuildFileUtil.write_text (HolbuildHolSharedCache.theory_toolchain_for_holdir holdir)
      "hol_source=fixture\n";
    HolbuildFileUtil.remove_file installed;
    Posix.FileSys.symlink {old = executable, new = installed};
    HolbuildDependencies.configure_analyser_for_holdir holdir
  end;

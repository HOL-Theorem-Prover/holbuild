(* HOLBUILD_CACHE must be private to this fixture. *)
fun configure_test_analyser executable =
  let
    val holdir = OS.Path.concat (HolbuildHolSharedCache.entry_dir_for_key "fixture", "hol")
  in
    HolbuildFileUtil.ensure_dir (OS.Path.dir holdir);
    HolbuildFileUtil.write_text (HolbuildHolSharedCache.theory_toolchain_for_holdir holdir)
      "hol_source=fixture\n";
    let val {path = installed, ...} = HolbuildHolSharedCache.analyser_for_holdir holdir
    in
      HolbuildFileUtil.ensure_parent installed;
      HolbuildFileUtil.remove_file installed;
      Posix.FileSys.symlink {old = executable, new = installed}
    end;
    HolbuildDependencies.configure_analyser_for_holdir holdir
  end;

val _ =
  let
    val {sizeHeap, sizeHeapFreeLastGC, ...} = PolyML.Statistics.getLocalStats ()
    val in_use = sizeHeap - sizeHeapFreeLastGC
    val threshold = Option.getOpt
      (Option.mapPartial LargeInt.fromString (OS.Process.getEnv "HOLBUILD_PROMOTE_PRELOAD_BYTES"), 1073741824)
    val scratch = "holbuild-preload.sml.promote.save"
    fun report text = TextIO.output (TextIO.stdErr,
      "holbuild preload in_use=" ^ LargeInt.toString in_use ^ " threshold=" ^
      LargeInt.toString threshold ^ " " ^ text ^ "\n")
    fun seconds (a, b) = Real.fmt (StringCvt.FIX (SOME 3)) (Time.toReal (Time.- (b, a)))
    fun remove_scratch () = OS.FileSys.remove scratch handle OS.SysErr _ => ()
    val step = ref "write"
    fun promote () =
      let
        val share = HolbuildRuntime.deps_save_shares true
        val save = case HolbuildRuntime.save_child_with_modules of
                     SOME save => if share then PolyML.SaveState.saveChild else save
                   | NONE => PolyML.SaveState.saveChild
        val t0 = Time.now ()
        val _ = if share then PolyML.shareCommonData PolyML.rootFunction else ()
        val t1 = Time.now ()
        val _ = remove_scratch ()
        val _ = save (scratch, HolbuildRuntime.save_hierarchy_depth ())
        val _ = step := "fileSize"
        val size = OS.FileSys.fileSize scratch
        val _ = step := "remove"
        val _ = OS.FileSys.remove scratch
      in
        report ("promoted share=" ^ Bool.toString share ^ " share_s=" ^ seconds (t0, t1) ^
                " save_s=" ^ seconds (t1, Time.now ()) ^ " size=" ^ Position.toString size)
      end
      handle error as OS.SysErr (msg, SOME code) =>
        if List.exists (fn known => known = code)
             ([Posix.Error.nospc, Posix.Error.fbig, Posix.Error.acces, Posix.Error.perm, Posix.Error.rofs, Posix.Error.io] @
              List.mapPartial Posix.Error.syserror ["EDQUOT"])
        then
          let
            val saved = !step <> "write" orelse (OS.FileSys.access (scratch, []) handle OS.SysErr _ => false)
            val _ = remove_scratch ()
          in
            report ((if saved then "promoted, then " else "not promoted: ") ^ !step ^ " failed: " ^ msg)
          end
        else raise error
  in
    if in_use < threshold then report "not promoted" else promote ()
  end;

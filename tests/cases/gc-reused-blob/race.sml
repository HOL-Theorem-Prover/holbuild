(* Reuse a stale blob after GC has collected its candidates. A FIFO
   manifest holds the scan while the publisher refreshes the blob. *)
val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";
structure Cache = HolbuildCache;
val root = valOf (OS.Process.getEnv "HOLBUILD_CACHE");
val hash = valOf (OS.Process.getEnv "BLOB_HASH");
val src = valOf (OS.Process.getEnv "BLOB_SRC");
val blob = Cache.blob_path root hash;
val aged = OS.FileSys.modTime blob;
val gate = Cache.action_manifest root "scan-gate";
val _ = HolbuildFileUtil.ensure_parent gate;
val _ = Posix.FileSys.mkfifo (gate, Posix.FileSys.S.irwxu);

fun sweep_during publish =
  let
    val result = ref NONE
    val _ = Thread.fork (fn () =>
      result := SOME ((Cache.gc_root root Cache.default_retention_days; NONE) handle e => SOME e), [])
    val out = TextIO.openOut gate
    val _ = publish () before TextIO.closeOut out
      handle e => (TextIO.closeOut out; raise e)
    fun wait () =
      case !result of
          SOME NONE => ()
        | SOME (SOME e) => raise e
        | NONE => (OS.Process.sleep (Time.fromMilliseconds 10); wait ())
  in wait () end;

val key = "reuser";
fun reuse () =
  (case Cache.publish_blob root {hash = hash, src = src} of
       HolbuildCacheBackend.AlreadyPresent => ()
     | _ => raise Fail "expected publish_blob to reuse the cached blob";
   ignore (Cache.put_action root HolbuildCacheBackend.PutIfAbsentOrSame
     {key = key, text = "holbuild-cache-action-v2\nblob dat " ^ hash ^ "\n"}));
val _ = sweep_during reuse;
val _ = if HolbuildFileUtil.path_exists blob then print "blob-kept\n" else raise Fail "GC swept the reused blob";

(* Restore an existing action after GC takes its manifest snapshot. *)
val action = Cache.action_dir root key;
val held = OS.Path.concat (OS.Path.dir src, "reuser-held");
val _ = OS.FileSys.rename {old = action, new = held};
val _ = OS.FileSys.setTime (blob, SOME aged);
val _ = sweep_during (fn () => (OS.FileSys.rename {old = held, new = action}; Cache.touch_action root key));
val _ =
  if HolbuildFileUtil.path_exists blob andalso Time.> (OS.FileSys.modTime blob, aged)
  then print "touched-blob-kept\n" else raise Fail "GC swept the touched blob";

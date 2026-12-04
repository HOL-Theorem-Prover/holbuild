val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";

structure Cache = HolbuildCache;
structure FS = OS.FileSys;
val cache = Cache.cache_root ();
val old = Time.fromSeconds 10000000;
val later = Time.+ (old, Time.fromSeconds 10);
val owner = Cache.action_dir cache "owner";
val rebuild = Cache.action_dir cache "rebuild";
val shared = Cache.blob_path cache "shared";
val orphan = Cache.blob_path cache "orphan";
fun write_action key text =
  Cache.with_action_publish_lock_wait cache key (fn () => Cache.write_action cache {key = key, text = text});

val _ = Cache.ensure_layout cache;
val _ = List.app (fn path => HolbuildBuildExecBase.write_text path "blob contents") [shared, orphan];
val _ = write_action "owner" "blob sig shared\n";
val _ = List.app (fn path => FS.setTime (path, SOME old)) [Cache.manifest_path owner, shared, orphan];
val _ = FS.mkDir rebuild;
val _ = FS.setTime (rebuild, SOME later);
val (families, []) = HolbuildBuildExecWorkerCache.local_cache_families cache;
val ([old_owner, old_orphan], [rebuilding]) =
  List.partition (fn family => #mtime family = old) families;

val _ = write_action "rebuild" "blob sig shared\nblob dat orphan\n";
val evicted_rebuild = #evict rebuilding ();
val _ = List.app (fn family => ignore (#evict family ())) [old_owner, old_orphan];
val checks =
  [(#mtime rebuilding = later, "manifest-less action did not use its directory mtime"),
   (not (Option.isSome evicted_rebuild) andalso Cache.path_exists (Cache.manifest_path rebuild),
    "eviction removed a manifest published after the snapshot"),
   (not (Cache.path_exists owner), "eviction kept the unchanged old action"),
   (Cache.path_exists shared, "eviction removed a blob reused by the new manifest"),
   (Cache.path_exists orphan, "eviction removed a newly referenced orphan")];
val failures = List.mapPartial (fn (ok, message) => if ok then NONE else SOME message) checks;
val _ = if null failures then () else raise Fail (String.concatWith "\n" failures);

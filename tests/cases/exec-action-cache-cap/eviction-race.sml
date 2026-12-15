val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";

structure Cache = HolbuildCache;
structure FS = OS.FileSys;
val cache = Cache.cache_root ();
val old = Time.fromSeconds 10000000;
val later = Time.+ (old, Time.fromSeconds 10);
val owner = Cache.action_dir cache "owner";
val rebuild = Cache.action_dir cache "rebuild";
val shared_hash = HolbuildHash.string_sha256 "shared";
val orphan_hash = HolbuildHash.string_sha256 "orphan";
val shared = Cache.blob_path cache shared_hash;
val orphan = Cache.blob_path cache orphan_hash;
val transfer_text = "delayed transfer";
val transfer_hash = HolbuildHash.string_sha256 transfer_text;
val transfer_ref = "blob trace " ^ transfer_hash ^ "\n";
val transfer_blob = Cache.blob_path cache transfer_hash;
val staged_transfer = OS.Path.concat (cache, "staged-transfer");
val blobs_dir = Cache.blobs_dir cache;
val rebuild_lock = HolbuildFSCacheBackend.action_lock (Cache.filesystem_cache cache) "rebuild";
fun write_action key text =
  Cache.with_action_publish_lock_wait cache key (fn () => Cache.write_action cache {key = key, text = text});

val _ = Cache.ensure_layout cache;
val _ = List.app (fn path => HolbuildBuildExecBase.write_text path "blob contents") [shared, orphan];
val _ = List.app (fn path => HolbuildBuildExecBase.write_text path transfer_text) [staged_transfer, transfer_blob];
val _ = write_action "owner" ("blob sig " ^ shared_hash ^ "\n" ^ transfer_ref);
(* The old manifest still names the blob after its cache file is lost. *)
val _ = FS.remove transfer_blob;
val _ = List.app (fn path => FS.setTime (path, SOME old)) [Cache.manifest_path owner, shared, orphan];
val _ = FS.setTime (staged_transfer, SOME old);
val _ = FS.mkDir rebuild;
val _ = FS.setTime (rebuild, SOME later);
val _ = FS.setTime (blobs_dir, SOME old);
val {entries, old_orphans, young_orphans = []} = HolbuildCacheMaintenance.local_cache_families cache (Time.now ());
val families = old_orphans @ entries;
val scan_tick = FS.modTime blobs_dir;
val ([old_owner, old_orphan], [rebuilding]) =
  List.partition (fn family => #mtime family = old) families;

val _ = write_action "rebuild" ("blob sig " ^ shared_hash ^ "\nblob dat " ^ orphan_hash ^ "\n");
val HolbuildCacheBackend.Published = HolbuildFSCacheBackend.consume_verified_blob (Cache.filesystem_cache cache)
  {hash = transfer_hash, src = staged_transfer};
val _ = List.app (fn blob => FS.setTime (blob, SOME scan_tick)) [shared, orphan];
val _ = if HolbuildFileUtil.path_exists rebuild_lock then () else raise Fail "publisher left no lock to reclaim";
val evicted_rebuild = #evict rebuilding ();
val _ = List.app (fn family => ignore (#evict family ())) [old_owner, old_orphan];
val checks =
  [(#mtime rebuilding = later, "manifest-less action did not use its directory mtime"),
   (Time.> (scan_tick, old), "inventory did not sample the blob filesystem clock"),
   (not (Option.isSome evicted_rebuild) andalso HolbuildFileUtil.path_exists (Cache.manifest_path rebuild),
    "eviction removed a manifest published after the snapshot"),
   (not (HolbuildFileUtil.path_exists rebuild_lock), "eviction left the skipped action's lock"),
   (not (HolbuildFileUtil.path_exists owner), "eviction kept the unchanged old action"),
   (HolbuildFileUtil.path_exists shared, "eviction removed a blob refreshed at the inventory timestamp"),
   (Cache.verify_blob cache transfer_hash andalso Time.>= (FS.modTime transfer_blob, scan_tick),
    "delayed transfer did not refresh the blob and survive eviction"),
   (HolbuildFileUtil.path_exists orphan, "eviction removed an orphan refreshed at the inventory timestamp")];
val failures = List.mapPartial (fn (ok, message) => if ok then NONE else SOME message) checks;
val _ = if null failures then () else raise Fail (String.concatWith "\n" failures);

val source = OS.Path.concat (cache, "staged.sig");
val _ = HolbuildBuildExecBase.write_text source "staged output";
val hash = HolbuildHash.file_sha256 source;
fun publish () = Cache.publish_blob cache {hash = hash, src = source};
val HolbuildCacheBackend.Published = publish ();
val text = "blob sig " ^ hash ^ "\n";
val _ = write_action "prior" text;
val HolbuildCacheBackend.AlreadyPresent = publish ();
(* The publisher accepted this blob before a later inventory started. *)
val _ = FS.setTime (Cache.blob_path cache hash, SOME old);
val _ = FS.setTime (Cache.action_manifest cache "prior", SOME old);
val {entries = families, ...} = HolbuildCacheMaintenance.local_cache_families cache (Time.now ());
val [prior] = List.filter (fn family => #mtime family = old) families;
val SOME _ = #evict prior ();
val _ = if Cache.has_blob cache hash then raise Fail "cap did not evict the reused blob" else ();
fun repair missing = if missing = hash then SOME source else NONE;
val _ = Cache.with_action_publish_lock_wait cache "next" (fn () =>
  Cache.write_action_repair cache repair {key = "next", text = text});
val _ = if Cache.verify_blob cache hash andalso Cache.get_action cache "next" = SOME text then ()
        else raise Fail "the repaired blob or its new manifest is missing";

val next_manifest = Cache.action_manifest cache "next";
val tick = FS.modTime next_manifest;
val scan_start = Time.+ (tick, Time.fromMilliseconds 500);
val {entries = families, ...} = HolbuildCacheMaintenance.local_cache_families cache scan_start;
val [racy] = List.filter (fn family => #mtime family = tick) families;
val _ =
  if Option.isSome (#evict racy ()) orelse not (HolbuildFileUtil.path_exists next_manifest)
  then raise Fail "eviction removed a manifest with a racy timestamp"
  else ();

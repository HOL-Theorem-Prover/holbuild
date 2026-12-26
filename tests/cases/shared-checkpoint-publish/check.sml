val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";
structure Base = HolbuildBuildExecBase;
structure SharedCheckpoints = HolbuildBuildExecSharedCheckpoints;
structure RC = HolbuildRemoteCache;
val {acquire = acquire_record, ...} = SharedCheckpoints.record_locks (ref false);
fun env name = valOf (OS.Process.getEnv name);
fun assert message ok = if ok then () else raise Fail message;
val dir = env "PUBLISH_DIR";
val url = env "PUBLISH_URL";
val failing = env "PUBLISH_FAIL" = "1";
val tree = dir ^ "/checkpoints";
val store = dir ^ "/store";
val deps = tree ^ "/deps.save";
val base = dir ^ "/base.save";
val count = if failing then 24 else 451;
fun path i = tree ^ "/c" ^ Int.toString i ^ ".save";
fun sidecar i = Base.checkpoint_ok_text "theorem_context"
  [("proof_timeout", "none"), ("test", "checkpoint-" ^ Int.toString i)];
val _ = Base.ensure_dir tree;
val _ = PolyML.SaveState.saveState base;
fun save p = PolyML.SaveState.saveChild (p, length (PolyML.SaveState.showHierarchy ()));
val _ = save deps;
val _ = Base.write_text (deps ^ ".ok") (HolbuildBuildExecProofSetup.deps_checkpoint_ok_text "deps");
val _ = List.app (fn i => (save (path i); Base.write_text (path i ^ ".ok") (sidecar i)))
                 (List.tabulate (count, fn i => i + 1));
(* An interrupted final save is neither uploaded nor advertised. *)
val partial = "partial-uncommitted-save";
val _ = Base.remove_file (path count ^ ".ok");
val _ = Base.write_text (path count ^ ".ok.tmp") "not committed";
val _ = Base.write_text (path count) partial;
fun candidate i : SharedCheckpoints.shared_candidate =
  {kind = "theorem_context", key = Int.toString i, boundary = i,
   path = path i, sidecars = [".ok"], proof_span = NONE, accepts = fn () => true,
   repeats_timeout = fn () => false};
val candidates = rev (List.tabulate (count, fn i => candidate (i + 1)));
val ctx : SharedCheckpoints.shared_context =
  {store = store, checkpoint_root = tree, heap_key = "heap", index_key = "index", record_key = "index", standalone_key = "standalone",
   prefix_hint = "", base_state = base,
   deps_key = "deps", deps_loaded = deps, requested_timeout = NONE,
   candidates = candidates @ [candidate 1], module_store = "", heap_only = false, modules = false, theory = "pkg:T", scope = SharedCheckpoints.OrdinaryHeap};
val heap = HolbuildHash.file_sha256 deps;
val bad = HolbuildHash.file_sha256 (path 12 ^ ".ok");
val cache = RC.remote url;
val _ = HolbuildRemoteCacheConfig.set_url url;
val _ = RC.fail_closed := true;
val _ = assert "heap upload" (RC.publish_hashed_blob cache {hash = heap, src = deps} = HolbuildCacheBackend.Published);
val heap_manifest = SharedCheckpoints.shared_manifest "holbuild-shared-heap-v1" NONE [("heap", heap, "")];
val _ = ignore (RC.publish_action cache {key = "heap", text = heap_manifest});
fun restored missing : SharedCheckpoints.shared_restore =
  {heap = SOME heap, files = [], stale = [], missing = missing, poisoned = NONE, entry = SOME heap_manifest, prefix = NONE, staged = false};
(* Reproduce has_blob=true for a blob a previous restore found missing. *)
val _ = if failing then RC.remember_blob cache {sha256 = bad, size = Position.toString (OS.FileSys.fileSize (path 12 ^ ".ok"))} else ();
fun checkpoint name =
  let
    fun wait () = if HolbuildBuildExecCheckpointStorage.file_exists (dir ^ "/" ^ name ^ ".release") then ()
                  else (OS.Process.sleep (Time.fromMilliseconds 10); wait ());
  in Base.write_text (dir ^ "/" ^ name ^ ".ready") "ready"; wait () end;
val _ = checkpoint "publish";
val _ = SharedCheckpoints.publish_shared_checkpoints (fn () => false) acquire_record cache ctx
  (restored (if failing then [bad] else [])) NONE false SharedCheckpoints.PublishNow;
(* An edit can request the next action immediately after publication. Do
   this before repeat publication or repair, with no local files or store. *)
fun restore_latest () =
  let
    val _ = Base.remove_tree tree
    val _ = Base.remove_tree store
    val restored = SharedCheckpoints.restore_shared_checkpoints acquire_record (RC.remote url) ctx true false false (fn _ => {other_ids = [], lost = [], blocked = []}) (fn _ => false)
    val latest = if failing then 11 else count - 1
  in
    assert "restored latest complete candidate"
      (List.exists (fn (p, _) => p = path latest) (#files restored));
    assert "restored heap" (#heap restored = SOME heap)
  end;
val _ = restore_latest ();
val _ = checkpoint "published";
(* Existing manifests skip all uploads. *)
val _ = if failing then () else ignore (SharedCheckpoints.publish_shared_checkpoints (fn () => false) acquire_record cache ctx
  (restored []) NONE false SharedCheckpoints.PublishNow);
val _ = checkpoint "repeated";
val _ = if failing then () else
  let
    (* A present manifest names a lost CAS blob; a different, missing
       manifest still needs that blob. Probes must not poison has_blob. *)
    val sha = HolbuildHash.file_sha256 (path 5 ^ ".ok")
    val key = SharedCheckpoints.shared_checkpoint_key "heap" "theorem_context" "6"
    val _ = Base.remove_file (dir ^ "/remote/cas/" ^ sha)
    val _ = Base.remove_file (dir ^ "/remote/ac/" ^ RC.remote_action_key key)
    val fresh = RC.remote url
    val _ = RC.remember_blob fresh {sha256 = heap, size = Position.toString (OS.FileSys.fileSize deps)}
    val _ = SharedCheckpoints.publish_shared_checkpoints (fn () => false) acquire_record fresh ctx
      (restored []) NONE false SharedCheckpoints.PublishNow
  in assert "un-restored manifests must not hide a missing blob" (HolbuildBuildExecCheckpointStorage.file_exists (dir ^ "/remote/cas/" ^ sha)) end;
val _ = checkpoint "repaired";
val _ = restore_latest ();
val _ = print "shared checkpoint publication passed\n";

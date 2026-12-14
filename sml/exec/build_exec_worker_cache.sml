structure HolbuildBuildExecWorkerCache =
struct

fun with_action_root_lock cache f =
  let
    val _ = HolbuildFileUtil.ensure_dir cache
    val lock = HolbuildFileLock.acquire_exclusive_path_wait {path = OS.Path.concat(cache, "action.lock")}
  in
    (f () before HolbuildFileLock.release lock)
    handle e => (HolbuildFileLock.release lock; raise e)
  end

fun enforce_cache_cap options =
  HolbuildCacheMaintenance.enforce_worker_cache_cap false options
  handle e => HolbuildBuildExecBase.warn ("worker cache sweep failed: " ^ General.exnMessage e)

(* exec-action --sweep-only: the sweep an action starts with, for a worker
   short of disk space that has no action to start. *)
fun sweep_worker_cache {limit_bytes, reserve_bytes, min_free_bytes} =
  let val cache = HolbuildCache.cache_root ()
  in
    with_action_root_lock cache (fn () =>
      enforce_cache_cap
        {cache = cache, checkpoint_root = OS.Path.concat(cache, "checkpoints"), limit_bytes = limit_bytes,
         reserve_bytes = reserve_bytes, min_free_bytes = min_free_bytes, refresh = false})
  end
end

structure HolbuildBuildExecWorkerCache =
struct

local
fun enforce_cap stores evict_checkpoints options =
  HolbuildCacheMaintenance.enforce_worker_cache_cap stores evict_checkpoints options
  handle e => HolbuildBuildExecBase.warn ("worker cache sweep failed: " ^ General.exnMessage e)
in
val enforce_cache_cap = enforce_cap [] true
fun enforce_call_cache_cap stores = enforce_cap stores false
end

(* exec-action --sweep-only: the sweep an action starts with, for a worker
   short of disk space that has no action to start. *)
fun sweep_worker_cache {limit_bytes, reserve_bytes, min_free_bytes} =
  let val cache = HolbuildCache.cache_root ()
  in
    HolbuildCacheMaintenance.with_action_root_lock cache (fn () =>
      enforce_cache_cap
        {cache = cache, private_root = OS.Path.concat(cache, "checkpoints"), limit_bytes = limit_bytes,
         reserve_bytes = reserve_bytes, min_free_bytes = min_free_bytes, refresh = false})
  end
end

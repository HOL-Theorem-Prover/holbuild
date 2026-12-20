structure HolbuildBuildExecWorkerCache :
sig
  val enforce_cache_cap :
    {cache : string, private_root : string, limit_bytes : Position.int, reserve_bytes : Position.int,
     min_free_bytes : Position.int, refresh : bool} -> unit
  val enforce_call_cache_cap : string list ->
    {cache : string, private_root : string, limit_bytes : Position.int, reserve_bytes : Position.int,
     min_free_bytes : Position.int, refresh : bool} -> unit
  val sweep_worker_cache :
    {limit_bytes : Position.int, reserve_bytes : Position.int, min_free_bytes : Position.int} -> unit
  val fill_cone_hints :
    {cache : string, remote : HolbuildRemoteCache.t, hints : HolbuildBuildExecWorkerInputs.manifest_hints,
     deadline : Time.time, cancelled : unit -> bool, attempt : string} -> unit
end =
struct

fun fill_cone_hints {cache, remote, hints, deadline, cancelled, attempt} =
  let
    val timer = Timer.startRealTimer ()
    val local_cache = HolbuildFSCacheBackend.filesystem cache
    val mutex = Mutex.mutex ()
    val stop_reason = ref NONE
    val bytes = ref (0 : Position.int)
    val blobs = ref 0
    val installed = ref 0
    val skipped = ref 0
    val failed = ref 0
    val fetch_time = ref Time.zeroTime
    val lock_time = ref Time.zeroTime
    val publish_time = ref Time.zeroTime
    fun with_lock f =
      (Mutex.lock mutex; (f () before Mutex.unlock mutex) handle e => (Mutex.unlock mutex; raise e))
    fun update f =
      let
        val (result, noted) = with_lock (fn () =>
          let
            val was_stopped = isSome (!stop_reason)
            val _ = if was_stopped then ()
                    else if cancelled () then stop_reason := SOME "cancelled"
                    else if Time.>= (Time.now (), deadline) then stop_reason := SOME "deadline"
                    else ()
            val result = f ()
          in (result, if was_stopped then NONE else !stop_reason) end)
      in
        Option.app (fn reason => HolbuildStatus.cache_trace ("holbuild: cone fill stopping reason=" ^ reason)) noted;
        result
      end
    fun active () = update (fn () => not (isSome (!stop_reason)))
    fun stopped () = update (fn () => Option.getOpt (!stop_reason, "done"))
    exception Stopped
    fun stop reason =
      (update (fn () => if isSome (!stop_reason) then () else stop_reason := SOME reason);
       raise Stopped)
    fun count_if_active counter =
      if update (fn () => if isSome (!stop_reason) then false else (counter := !counter + 1; true))
      then () else raise Stopped
    fun downloaded n = with_lock (fn () => (bytes := !bytes + n; blobs := !blobs + 1))
    fun add_time counter elapsed = with_lock (fn () => counter := Time.+ (!counter, elapsed))
    fun copy_failed message =
      if String.isSubstring HolbuildCacheTransfer.no_space message then stop "disk-full"
      else count_if_active failed
    fun copy (key, {text, reason = _}) =
      if not (active ()) then raise Stopped
      else if HolbuildCacheTransfer.below_disk_floor cache then stop "disk-full"
      else
        (if HolbuildBuildExecTheoryCache.copy_hinted_cache_entry
              {active = active, downloaded = downloaded, fetch_time = add_time fetch_time,
               lock_time = add_time lock_time, publish_time = add_time publish_time}
             local_cache remote {key = key, text = text}
         then with_lock (fn () => installed := !installed + 1)
         else count_if_active skipped)
        handle HolbuildCacheTransfer.Error msg => copy_failed msg
             | HolbuildFSCacheBackend.Error msg => copy_failed msg
             | HolbuildFileLock.Error msg => copy_failed msg
             | HolbuildRemoteCache.Error msg => copy_failed msg
             | HolbuildRemoteCache.Unavailable _ => stop "unavailable"
             | HolbuildHttp.Error msg => copy_failed msg
             | OS.SysErr (msg, _) => copy_failed msg
             | IO.Io {cause, ...} => copy_failed (General.exnMessage cause)
    fun log fields =
      HolbuildStatus.message_stderr ("holbuild: exec-action cone fill attempt=" ^ attempt ^ " " ^ fields ^ "\n")
    fun worker entry =
      HolbuildHttp.with_deadline (SOME deadline) (fn () =>
        HolbuildRemoteCache.retrying_within deadline (fn () => copy entry))
    fun fill () =
      (log "status=started";
       HolbuildBuildExecScheduling.transfer_all worker (Binarymap.listItems hints);
       stopped ())
      handle Stopped => stopped ()
    val status =
      if not (active ()) then stopped ()
      else if HolbuildCacheTransfer.below_disk_floor cache then (stop "disk-full" handle Stopped => stopped ())
      else
        case HolbuildFileLock.try_acquire_path
               {path = OS.Path.concat (HolbuildCache.locks_dir cache, "cone-fill.lock"), obsolete_kind = NONE} of
            NONE => "busy"
          | SOME lock =>
              ((fill () before HolbuildFileLock.release lock)
               handle e => (HolbuildFileLock.release lock; raise e))
  in
    log ("status=" ^ status ^ " ms=" ^ IntInf.toString (Time.toMilliseconds (Timer.checkRealTimer timer)) ^
         " installed=" ^ Int.toString (!installed) ^ " skipped=" ^ Int.toString (!skipped) ^
         " failed=" ^ Int.toString (!failed) ^ " downloaded_bytes=" ^ Position.toString (!bytes) ^
         " downloaded_blobs=" ^ Int.toString (!blobs) ^
         " thread_fetch_ms=" ^ IntInf.toString (Time.toMilliseconds (!fetch_time)) ^
         " thread_lock_ms=" ^ IntInf.toString (Time.toMilliseconds (!lock_time)) ^
         " thread_publish_ms=" ^ IntInf.toString (Time.toMilliseconds (!publish_time)))
  end
  handle HolbuildFileLock.Error msg => HolbuildBuildExecBase.warn ("cone fill lock failed: " ^ msg)

local
fun enforce_cap policy options =
  HolbuildCacheMaintenance.enforce_worker_cache_cap policy options
  handle e => HolbuildBuildExecBase.warn ("worker cache sweep failed: " ^ General.exnMessage e)
in
val enforce_cache_cap = enforce_cap {pinned_module_stores = [], evict_checkpoints = true, include_completions = false}
fun enforce_call_cache_cap stores =
  enforce_cap {pinned_module_stores = stores, evict_checkpoints = false, include_completions = false}

(* A dedicated sweep for a worker short of disk space. *)
fun sweep_worker_cache {limit_bytes, reserve_bytes, min_free_bytes} =
  let val cache = HolbuildCache.cache_root ()
  in
    HolbuildCacheMaintenance.with_action_root_lock cache (fn () =>
      enforce_cap {pinned_module_stores = [], evict_checkpoints = true, include_completions = true}
        {cache = cache, private_root = OS.Path.concat(cache, "checkpoints"), limit_bytes = limit_bytes,
         reserve_bytes = reserve_bytes, min_free_bytes = min_free_bytes, refresh = false})
  end
end
end

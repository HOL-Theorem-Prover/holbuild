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
    val started = Time.now ()
    val local_cache = HolbuildFSCacheBackend.filesystem cache
    val bytes = ref (0 : Position.int)
    val installed = ref 0
    val skipped = ref 0
    val failed = ref 0
    fun active () = not (cancelled ()) andalso Time.< (Time.now (), deadline)
    fun stopped () = if cancelled () then "cancelled" else "deadline"
    fun downloaded n = bytes := !bytes + n
    exception Stopped of string
    fun copy_failed message =
      if not (active ()) then raise Stopped (stopped ())
      else if String.isSubstring HolbuildCacheTransfer.no_space message then raise Stopped "disk-full"
      else failed := !failed + 1
    fun copy (key, {text, reason = _}) =
      if not (active ()) then raise Stopped (stopped ())
      else if HolbuildCacheTransfer.below_disk_floor cache then raise Stopped "disk-full"
      else
        (if HolbuildBuildExecTheoryCache.copy_hinted_cache_entry {active = active, downloaded = downloaded}
             local_cache remote {key = key, text = text}
         then installed := !installed + 1
         else skipped := !skipped + 1)
        handle HolbuildCacheTransfer.Error msg => copy_failed msg
             | HolbuildFSCacheBackend.Error msg => copy_failed msg
             | HolbuildFileLock.Error msg => copy_failed msg
             | HolbuildRemoteCache.Error msg => copy_failed msg
             | HolbuildRemoteCache.Unavailable _ => raise Stopped (if active () then "unavailable" else stopped ())
             | HolbuildHttp.Error msg => copy_failed msg
             | OS.SysErr (msg, _) => copy_failed msg
             | IO.Io {cause, ...} => copy_failed (General.exnMessage cause)
    fun log fields =
      HolbuildStatus.message_stderr ("holbuild: exec-action cone fill attempt=" ^ attempt ^ " " ^ fields ^ "\n")
    fun fill () =
      (log "status=started";
       HolbuildHttp.with_deadline (SOME deadline) (fn () =>
         HolbuildRemoteCache.retrying_within deadline (fn () => Binarymap.app copy hints));
       if active () then "done" else stopped ())
      handle Stopped reason => reason
    val status =
      if not (active ()) then stopped ()
      else if HolbuildCacheTransfer.below_disk_floor cache then "disk-full"
      else
        case HolbuildFileLock.try_acquire_path
               {path = OS.Path.concat (HolbuildCache.locks_dir cache, "cone-fill.lock"), obsolete_kind = NONE} of
            NONE => "busy"
          | SOME lock =>
              ((fill () before HolbuildFileLock.release lock)
               handle e => (HolbuildFileLock.release lock; raise e))
  in
    log ("status=" ^ status ^ " ms=" ^ IntInf.toString (Time.toMilliseconds (Time.- (Time.now (), started))) ^
         " installed=" ^ Int.toString (!installed) ^ " skipped=" ^ Int.toString (!skipped) ^
         " failed=" ^ Int.toString (!failed) ^ " downloaded_bytes=" ^ Position.toString (!bytes))
  end
  handle HolbuildFileLock.Error msg => HolbuildBuildExecBase.warn ("cone fill lock failed: " ^ msg)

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

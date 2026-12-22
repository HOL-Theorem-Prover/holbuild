structure HolbuildCacheBackend =
struct

type action_key = string
type blob_hash = string
type manifest_text = string
type local_path = string

datatype publish_result = Published | AlreadyPresent | Conflict of string | Skipped

datatype action_publish_policy = PutIfAbsent | PutIfAbsentOrSame

datatype fetch_result = Hit | Miss | Corrupt of string

datatype manifest_bump =
    Evict | Replace | Stale | Outline | OutlinePublish | Rerun | Mismatch | BlobMissing | BadParent | Retired
  | Transient | Rejected | Settle | Forget | Drop

datatype manifest_entry = Key of action_key | Reset

type manifest_fence = {epoch : string, ordinal : IntInf.int, generation : string}

datatype manifest_check =
    ManifestsBusy
  | ManifestUnfenced of string
  | ManifestFenced of {fence : manifest_fence, refusal : string option}

fun manifest_bump_name Evict = "evict"
  | manifest_bump_name Replace = "replace"
  | manifest_bump_name Stale = "stale"
  | manifest_bump_name Outline = "outline"
  | manifest_bump_name OutlinePublish = "outlinepub"
  | manifest_bump_name Rerun = "rerun"
  | manifest_bump_name Mismatch = "mismatch"
  | manifest_bump_name BlobMissing = "blobmiss"
  | manifest_bump_name BadParent = "badparent"
  | manifest_bump_name Retired = "retired"
  | manifest_bump_name Transient = "transient"
  | manifest_bump_name Rejected = "rejected"
  | manifest_bump_name Settle = "settle"
  | manifest_bump_name Forget = "forget"
  | manifest_bump_name Drop = "drop"

end

signature HOLBUILD_CACHE_BACKEND =
sig
  type t

  val get_action : t -> HolbuildCacheBackend.action_key -> HolbuildCacheBackend.manifest_text option
  val put_action : t -> HolbuildCacheBackend.action_publish_policy ->
                    {key : HolbuildCacheBackend.action_key,
                     text : HolbuildCacheBackend.manifest_text} -> HolbuildCacheBackend.publish_result

  val has_blob : t -> HolbuildCacheBackend.blob_hash -> bool

  (* Blob transfer crosses the backend/local-filesystem boundary.  dst and src
     are local filesystem paths, not backend object names. *)
  val fetch_blob : t -> {hash : HolbuildCacheBackend.blob_hash,
                         dst : HolbuildCacheBackend.local_path} -> HolbuildCacheBackend.fetch_result
  val publish_blob : t -> {hash : HolbuildCacheBackend.blob_hash,
                           src : HolbuildCacheBackend.local_path} -> HolbuildCacheBackend.publish_result
end

signature HOLBUILD_FS_CACHE_BACKEND =
sig
  include HOLBUILD_CACHE_BACKEND

  exception Error of string

  val filesystem : string -> t
  val default : unit -> t
  val root : t -> string

  val actions_dir : t -> string
  val blobs_dir : t -> string
  val tmp_dir : t -> string
  val locks_dir : t -> string
  val action_locks_dir : t -> string
  val action_lock : t -> string -> string
  val action_present : t -> string -> bool
  val action_dir : t -> string -> string
  val action_manifest : t -> string -> string
  val blob_path : t -> string -> string
  (* The blob hash a manifest line references, if any. *)
  val blob_ref : string -> string option

  val copy_binary : string -> string -> unit
  val link_or_copy : {src : string, dst : string} -> unit
  val fetch_blob_in_directory : t -> {hash : string, dst : string} -> HolbuildCacheBackend.fetch_result
  val restore_blob : t -> {hash : string, dst : string} -> HolbuildCacheBackend.fetch_result
  (* Runs INSTALL only with a verified temporary copy for every request.
     The callback consumes each copy by passing its request to PLACE. *)
  val with_staged_blobs : t -> {hash : string, dst : string} list ->
    (({hash : string, dst : string} -> unit) -> 'a) -> 'a option
  val verify_blob : t -> string -> bool
  (* Return the hashes whose resident blobs pass content verification. *)
  val verified_blobs : t -> string list -> string list
  (* Takes ownership of a temporary file whose bytes have already been
     verified against hash. Other publishers must use publish_blob. *)
  val consume_verified_blob : t -> {hash : string, src : string} -> HolbuildCacheBackend.publish_result

  val ensure_layout : t -> unit
  val touch : string -> unit
  (* Waits for ongoing cache commits before taking the worker inventory cutoff. *)
  val action_inventory_time : t -> Time.time
  val try_evict_action_blobs : t -> (unit -> 'a) -> 'a option
  (* Operations that do not acquire the per-key publication lock.
     put_action acquires that lock itself and must not be nested inside it. *)
  val write_action : t -> {key : string, text : string} -> unit
  val write_action_repair : t -> (string -> string option) -> {key : string, text : string} -> unit
  val remove_action : t -> HolbuildCacheBackend.manifest_bump -> string -> unit
  val check_manifest_fence : t -> HolbuildCacheBackend.manifest_fence option ->
    (string Binaryset.set -> bool) -> HolbuildCacheBackend.manifest_check
  val settle_manifest_fence : t -> HolbuildCacheBackend.manifest_check
  (* Replaces the generation and journals the mutation before the callback, under the manifest lock. *)
  val with_manifest_mutation : t -> {cause : HolbuildCacheBackend.manifest_bump,
                                    entry : HolbuildCacheBackend.manifest_entry} -> (unit -> 'a) -> 'a
  (* The generation bumps this process made, by cause, in first-bump order. *)
  val manifest_bumps : unit -> (HolbuildCacheBackend.manifest_bump * int) list
  val touch_action : t -> string -> unit
  val with_action_publish_lock : bool -> t -> string -> (unit -> 'a) -> (unit -> 'a) -> 'a
  (* Waits for a concurrent publisher before running the callback. *)
  val with_action_publish_lock_wait : t -> string -> (unit -> 'a) -> 'a
  (* put_action, which skips the put (Skipped) unless FITS (), asked under
     the action publication lock. *)
  val put_action_if : (unit -> bool) -> t -> HolbuildCacheBackend.action_publish_policy ->
                      {key : string, text : string} -> HolbuildCacheBackend.publish_result
  val put_run_action : (unit -> unit) -> t -> {key : string, text : string} ->
    HolbuildCacheBackend.publish_result
  (* Unlinks an action lock file under action_locks_dir unless a process or one
     of this process's threads holds it; true if it did. *)
  val remove_unheld_action_lock : string -> bool

  (* Bytes written into the cache since its last GC, counting this process's
     writes not yet flushed. *)
  val growth_since_gc : t -> Position.int
  (* Appends this process's writes to each cache's growth journal. *)
  val flush_growth : unit -> unit
  (* Called by every cache GC: the cache counts as just collected. *)
  val reset_growth : t -> unit
  (* Drops this process's unflushed writes, for a throwaway cache that is
     removed before the process exits. *)
  val discard_growth : t -> unit
end

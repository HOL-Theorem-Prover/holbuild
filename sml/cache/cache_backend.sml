structure HolbuildCacheBackend : sig
  type action_key = string
  datatype action_publish_policy = PutIfAbsent | PutIfAbsentOrSame
  type blob_hash = string
  datatype fetch_result = Corrupt of string | Hit | Miss
  type local_path = string
  datatype manifest_bump =
      BadParent
    | BlobMissing
    | Drop
    | Evict
    | Forget
    | Mismatch
    | Outline
    | OutlinePublish
    | Rejected
    | Replace
    | Rerun
    | Retired
    | Settle
    | Stale
    | Transient
  type manifest_fence = {epoch: string, generation: string, ordinal: IntInf.int}
  datatype manifest_check =
      ManifestFenced of {fence: manifest_fence, refusal: string option}
    | ManifestUnfenced of string
    | ManifestsBusy
  datatype manifest_entry = Key of action_key | Reset
  type manifest_text = string
  datatype publish_result = AlreadyPresent | Conflict of string | Published | Skipped
  val manifest_bump_name : manifest_bump -> string
end =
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

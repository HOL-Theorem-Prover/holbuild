structure HolbuildBuildExecSharedCheckpoints =
struct
local
  structure Base = HolbuildBuildExecBase
  structure Stats = HolbuildCacheRequestStats
  structure CheckpointStorage = HolbuildBuildExecCheckpointStorage
  structure TheoryCache = HolbuildBuildExecTheoryCache
  structure ProofSetup = HolbuildBuildExecProofSetup
  structure TheoryActions = HolbuildBuildExecTheoryActions
  structure Scheduling = HolbuildBuildExecScheduling
  structure WorkerInputs = HolbuildBuildExecWorkerInputs
  structure FS = OS.FileSys
  structure Path = OS.Path
  structure KV = HolbuildKVCodec
in
exception MissingSharedBlob of string

(* Parallel blob timings can sum to more than restore wall time. *)
val restore_steps = ref ([] : (string * LargeInt.int) list)
val restore_steps_mutex = Mutex.mutex ()

fun add_restore_step name amount =
  (Mutex.lock restore_steps_mutex;
   restore_steps :=
     (name, amount + (case List.find (fn (n, _) => n = name) (!restore_steps) of SOME (_, e) => e | NONE => 0))
     :: List.filter (fn (n, _) => n <> name) (!restore_steps);
   Mutex.unlock restore_steps_mutex)

fun restore_step name f =
  let
    val t0 = Time.now ()
    fun record () = add_restore_step name (Time.toMilliseconds (Time.-(Time.now (), t0)))
  in
    (f () before record ()) handle e => (record (); raise e)
  end

fun file_kb path = Position.toLarge (FS.fileSize path) div 1024

fun place_shared_blob remote store heap {sha, dst, save} =
  let
    val stored = TheoryActions.store_path store heap sha
    fun fetch () =
      let
        val tmp = TheoryActions.store_temp stored
        fun get () =
          HolbuildRemoteCache.required (fn () =>
            HolbuildRemoteCache.fetch_unlisted_blob remote {hash = sha, dst = tmp})
      in
        Base.ensure_parent tmp;
        case restore_step "rstfetch" (fn () => if sha = heap then restore_step "rstheap" get else get ()) of
            HolbuildCacheBackend.Hit =>
              let val kb = file_kb tmp
              in
                add_restore_step "rstfetchn" 1;
                add_restore_step "rstfetchkb" kb;
                if sha = heap then add_restore_step "rstheapkb" kb else ();
                Stats.timed Stats.Place (fn () => FS.rename {old = tmp, new = stored})
              end
          | HolbuildCacheBackend.Miss => (Base.remove_file tmp; raise MissingSharedBlob sha)
          | HolbuildCacheBackend.Corrupt msg =>
              (Base.remove_file tmp; raise Base.Error ("could not fetch shared checkpoint blob " ^ sha ^ ": " ^ msg))
      end
    fun copy () =
      (restore_step "rstcopy" (fn () => Base.copy_binary stored dst);
       add_restore_step "rstcopykb" (file_kb dst))
    fun place () = Stats.timed Stats.Place (fn () => if save then TheoryActions.place_state stored dst else copy ())
    (* A cap sweep can evict the family between checking and linking a blob. *)
    fun from_store () =
      CheckpointStorage.file_exists stored andalso ((place (); Stats.local_hits Stats.Blob 1; add_restore_step "rsthitn" 1; true) handle Base.Error _ => false)
  in
    CheckpointStorage.lease_store_family store heap;
    Base.ensure_parent dst;
    if from_store () then () else (fetch (); place ())
  end

fun shared_heap_key_parts tc root (action : Base.theory_action) =
  {preload = HolbuildHash.string_sha256 (KV.render (map (Base.theory_load_line root) (#loads action))),
   rest = ["toolchain-exact=" ^ Base.exact_toolchain_key tc,
           "holdir=" ^ FS.fullPath (#holdir tc),
           "action-root=" ^ FS.fullPath root,
           "platform=" ^
             (let val {os, arch, libc} = HolbuildHolSharedCache.platform_identity ()
              in String.concatWith " " [os, arch, libc] end),
           "runtime=" ^ ProofSetup.heap_runtime_identity ()]}

fun shared_heap_key tc root (action : Base.theory_action) =
  let val {preload, rest} = shared_heap_key_parts tc root action
  in
    HolbuildHash.string_sha256
      (KV.render (["holbuild-shared-heap-v1", "deps-key=" ^ #deps_key action, "preload=" ^ preload] @ rest))
  end

fun checked_preload_family heap_key = CheckpointStorage.probe_family_prefix ^ "deps-" ^ heap_key

(* A dependency library can capture a staged input path while loading. *)
fun checked_preload_family_for portable heap_key =
  if portable then CheckpointStorage.probe_family_prefix ^ "portable-deps-" ^ heap_key
  else checked_preload_family heap_key

fun source_heap_key heap_key (action : Base.theory_action) =
  HolbuildHash.string_sha256
    (KV.render ["holbuild-source-deps-v2", heap_key, #package action, #relative_path action])

fun source_preload_family heap_key action =
  CheckpointStorage.probe_family_prefix ^ "source-deps-" ^ source_heap_key heap_key action

fun source_script digest (action : Base.theory_action) =
  {digest = digest, directory = #script_dir action, name = Path.file (#source_file action)}

(* Bind the source to the installed heap inode. Links made during restore
   preserve this stamp, and replacing the store entry invalidates it. *)
fun preload_stamp path =
  Option.map (fn (dev, ino, modified) =>
    HolbuildAnalysisProtocol.join
      [SysWord.toString (Posix.FileSys.devToWord dev), SysWord.toString (Posix.FileSys.inoToWord ino),
       LargeInt.toString (Time.toNanoseconds modified)])
    (HolbuildBuildExecLocalBuild.file_stamp path)

fun preload_source stored restored =
  (case HolbuildKVCodec.lines (HolbuildFileUtil.read_regular_text (stored ^ ".source")) of
      [stamp, sha, source] =>
        if preload_stamp restored = SOME stamp orelse
           (preload_stamp stored = SOME stamp andalso HolbuildHash.file_sha256 restored = sha)
        then SOME (HolbuildCallSource.decode source) else NONE
    | _ => NONE)
  handle IO.Io _ => NONE | OS.SysErr _ => NONE | HolbuildCallSource.Unavailable => NONE

fun stamp_source_preload stored source sha verified =
  case preload_stamp verified of
      SOME stamp => HolbuildFileUtil.write_text_atomic (stored ^ ".source")
        (KV.render [stamp, sha, HolbuildCallSource.encode source])
    | NONE => raise HolbuildCallSource.Unavailable

fun with_verified_source_preload {store, heap, stored} script use =
  if not (CheckpointStorage.file_exists stored) then NONE
  else CheckpointStorage.with_store_family_lease store heap (fn () =>
    Option.mapPartial (fn source => if HolbuildCallSource.matches_identity script source then use source else NONE)
      (preload_source stored stored))

fun with_source_preload pin (location as {stored, ...}) script installed place use =
  with_verified_source_preload location script (fn source =>
    let
      val running = ref false
      fun restore view =
        (running := true;
         case place () of
             NONE => NONE
           | SOME placed =>
               case preload_source stored installed of
                   SOME actual =>
                     if HolbuildCallSource.encode actual = HolbuildCallSource.encode source
                     then SOME (use view placed)
                     else (Base.remove_checkpoint installed; NONE)
                 | NONE => (Base.remove_checkpoint installed; NONE))
    in
      pin source restore
      handle HolbuildCallSource.Unavailable =>
        if !running then raise HolbuildCallSource.Unavailable else NONE
    end)

fun shared_checkpoint_key heap_key kind checkpoint_key =
  HolbuildHash.string_sha256
    (KV.render ["holbuild-shared-checkpoint-v1", "heap=" ^ heap_key, "kind=" ^ kind,
                "checkpoint-key=" ^ checkpoint_key])

val shared_heap_claim_header = "holbuild-shared-heap-claim-v1"

(* The cache has no conditional write. Recheck ownership before publishing or releasing. *)
fun shared_heap_claim_key heap_key =
  HolbuildHash.string_sha256 (KV.render [shared_heap_claim_header, "heap=" ^ heap_key])

val shared_heap_claim_seconds = 300

fun shared_heap_claim_text owner seconds =
  KV.render [shared_heap_claim_header, "owner=" ^ owner, "time=" ^ LargeInt.toString seconds]

fun shared_heap_claim_holds lapse owner now text =
  case KV.lines text of
      [header, owner_line, time_line] =>
        header = shared_heap_claim_header andalso
        (case KV.value "owner" owner_line of
             SOME holder =>
               holder <> owner andalso
               (case Option.mapPartial LargeInt.fromString (KV.value "time" time_line) of
                    SOME time => time <= now + 60 andalso now - time < LargeInt.fromInt lapse
                  | NONE => false)
           | NONE => false)
    | _ => false

fun shared_heap_claim_active owner now text = shared_heap_claim_holds shared_heap_claim_seconds owner now text

val shared_heap_wait = Time.fromSeconds 60
(* The worker allows two minutes after the result. Ignore claims from uploads that should be dead. *)
val shared_heap_upload_seconds = 125
val shared_heap_poll = Time.fromMilliseconds 500

fun read_heap_entry remote key =
  HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.get_action remote key)

fun read_shared_heap_claim remote key =
  HolbuildRemoteCache.revalidating (fn () =>
    Option.map #manifest (HolbuildRemoteCache.fetch_action remote key))

fun shared_heap_claim_live (SOME text) =
      shared_heap_claim_holds shared_heap_upload_seconds "" (Time.toSeconds (Time.now ())) text
  | shared_heap_claim_live NONE = false

fun shared_heap_claimed remote heap_key =
  shared_heap_claim_live (read_shared_heap_claim remote (shared_heap_claim_key heap_key))

fun lookup_heap remote heap_key =
  if isSome (read_heap_entry remote heap_key) then "hit"
  else if shared_heap_claimed remote heap_key then "claimed"
  else "miss"

fun await_shared_heap counted remote heap_key deadline =
  let
    fun heap () = counted (fn () => read_heap_entry remote heap_key)
    fun claimed () = shared_heap_claim_live (counted (fn () => read_shared_heap_claim remote (shared_heap_claim_key heap_key)))
    (* Reread the heap after the claim disappears: the claimant publishes before releasing. *)
    fun found seen heap =
      (heap, case (seen, heap) of
                 (false, NONE) => "miss"
               | (false, SOME _) => "hit"
               | (true, NONE) => "wait-miss"
               | (true, SOME _) => "wait-hit")
    fun wait seen =
      if not (claimed ()) then found seen (heap ())
      else if Time.>= (Time.now (), deadline) then (NONE, "wait-timeout")
      else (OS.Process.sleep shared_heap_poll;
            case heap () of
                NONE => wait true
              | some => found true some)
  in
    wait false
  end

type shared_candidate =
  {kind : string, key : string, boundary : int, path : string, sidecars : string list,
   proof_span : (int * int) option, accepts : unit -> bool, repeats_timeout : unit -> bool}

fun shared_candidate_key heap_key (c : shared_candidate) = shared_checkpoint_key heap_key (#kind c) (#key c)

val shared_sidecar_suffixes = [".ok", ".meta", ".prefix"]

(* Match local resume priority: later boundaries first, then failed prefixes before their contexts. *)
fun shared_candidates policy base {theorem_checkpoints, declaration_checkpoints, termination_diagnostics = _, boundaries = _, declarations = _, deps = _} =
  let
    val timeout = ProofSetup.tactic_timeout policy
    val theorem_checkpoints = List.filter (not o #in_local) theorem_checkpoints
    fun theorem (cp : HolbuildTheoryCheckpoints.checkpoint) : shared_candidate =
      {kind = "theorem_context", key = #checkpoint_key cp, boundary = #boundary cp,
       path = #context_path cp, sidecars = [".ok"], proof_span = NONE,
       accepts = fn () => ProofSetup.theorem_context_checkpoint_exists timeout base cp,
       repeats_timeout = fn () => false}
    fun declaration (cp : HolbuildTheoryCheckpoints.declaration_checkpoint) : shared_candidate =
      {kind = "definition_context", key = #checkpoint_key cp, boundary = #boundary cp,
       path = #context_path cp, sidecars = [".ok"], proof_span = NONE,
       accepts = fn () => ProofSetup.declaration_context_checkpoint_exists timeout base cp,
       repeats_timeout = fn () => false}
    (* Timeout is checked on restore and excluded from the failed-prefix key. *)
    fun failed (cp : HolbuildTheoryCheckpoints.checkpoint) : shared_candidate =
      {kind = "failed_prefix",
       key = HolbuildHash.string_sha256
               (KV.join
                  (List.filter (fn line => not (Option.isSome (KV.value "proof_timeout" line)))
                               (String.fields (fn c => c = #"\n") (#failed_prefix_ok cp)))),
       boundary = #boundary cp, path = #failed_prefix_path cp,
       sidecars = [".ok", ".meta", ".prefix"],
       proof_span = SOME (#theorem_start cp, #tactic_start cp),
       accepts = fn () => Option.isSome (ProofSetup.failed_prefix_checkpoint timeout NONE cp),
       repeats_timeout = fn () => ProofSetup.failed_prefix_repeats_timeout (ProofSetup.heavy_tactic_timeout policy) cp}
    fun before_ (a : shared_candidate) (b : shared_candidate) =
      #boundary a > #boundary b orelse
      (#boundary a = #boundary b andalso #kind a = "failed_prefix")
    fun insert c [] = [c]
      | insert c (d :: ds) = if before_ c d then c :: d :: ds else d :: insert c ds
  in
    if not (ProofSetup.theorem_checkpoints_enabled policy) then [] else
    List.foldl (fn (c, sorted) => insert c sorted) []
      ((if ProofSetup.proof_steps_enabled policy then map failed theorem_checkpoints else []) @
       map theorem (List.filter (fn cp => #context_path cp <> "") theorem_checkpoints) @
       map declaration declaration_checkpoints)
  end

type shared_manifest_entry = string * string * string

(* The remote cache treats blob= lines as references. *)
fun shared_manifest_blob_line ((role, sha, arg) : shared_manifest_entry) =
  "blob=" ^ sha ^ " " ^ role ^ (if arg = "" then "" else " " ^ arg)

fun shared_manifest header kind entries =
  KV.render (header :: (case kind of SOME k => ["kind=" ^ k] | NONE => []) @ map shared_manifest_blob_line entries)

(* Starting a module writer costs about as much as loading sixteen small theories. *)
val default_module_writer_min_missing = 16

fun module_writer_min_missing_override () =
  Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_TEST_MODULE_MIN_MISSING")

fun module_writer_min_missing () =
  getOpt (module_writer_min_missing_override (), default_module_writer_min_missing)

fun shared_manifest_entries text : shared_manifest_entry list =
  let
    fun entry line blob =
      case String.fields (fn c => c = #" ") blob of
          sha :: role :: arg =>
            if WorkerInputs.sha256_text sha then (role, sha, String.concatWith " " arg)
            else raise Base.Error ("malformed shared checkpoint manifest line: " ^ line)
        | _ => raise Base.Error ("malformed shared checkpoint manifest line: " ^ line)
  in
    List.mapPartial (fn line => Option.map (entry line) (KV.value "blob" line)) (KV.lines text)
  end

fun shared_manifest_files role file entries =
  List.mapPartial (fn (r, sha, arg) => if r = role then SOME (file (sha, arg)) else NONE) entries

fun shared_manifest_file role entries =
  case shared_manifest_files role (fn file => file) entries of
      [file] => file
    | _ => raise Base.Error ("shared checkpoint manifest needs one " ^ role)

(* Why the shared heap HEAP_KEY is not restorable from REMOTE, or NONE when
   it is: its entry, awaited while a live claim says it is on its way, names
   one heap, and every blob it names fetches whole. *)
fun shared_heap_unrestorable remote heap_key =
  let
    val (entry, verdict) =
      await_shared_heap (fn read => read ()) remote heap_key (Time.+ (Time.now (), shared_heap_wait))
    fun unfetched (_, sha, _) =
      let val dst = HolbuildTempPath.temporary "heap-blob"
      in
        (case HolbuildRemoteCache.fetch_unlisted_blob remote {hash = sha, dst = dst} of
             HolbuildCacheBackend.Hit => NONE
           | HolbuildCacheBackend.Miss => SOME ("blob " ^ sha ^ " is missing")
           | HolbuildCacheBackend.Corrupt msg => SOME ("blob " ^ sha ^ " is corrupt: " ^ msg))
        before Base.remove_file dst
      end
  in
    case entry of
        NONE => SOME ("no heap entry (" ^ verdict ^ ")")
      | SOME text =>
          let val entries = shared_manifest_entries text
          in
            ignore (shared_manifest_file "heap" entries);
            TheoryCache.first_some unfetched entries
          end
          handle Base.Error msg => SOME msg
  end
  handle HolbuildRemoteCache.Unavailable msg => SOME ("the remote cache is unavailable: " ^ msg)

fun shared_manifest_has_blob role matches entries =
  List.exists (fn (r, sha, _) => r = role andalso matches sha) entries

val module_store_unsupported = "unsupported"
val module_store_base_theories = "base-theories"

fun module_writer_supported tc =
  CheckpointStorage.file_exists (Path.concat (#holdir tc, "tools-poly/poly/theory_modules.ML")) andalso
  not (CheckpointStorage.path_exists (Path.concat (Base.module_store tc, module_store_unsupported)))

(* Older readers ignore missing=, and older writers omit it. *)
fun heap_entry_missing text = Option.mapPartial Int.fromString (KV.find "missing" (KV.lines text))

fun heap_entry_missing_with infer text =
  case heap_entry_missing text of
      SOME n => SOME n
    | NONE => infer text

fun short_heap_entry unknown missing =
  case missing of
      SOME n => n >= module_writer_min_missing ()
    | NONE => unknown

(* The index is advisory. Every checkpoint is validated on restore. *)
val shared_index_header = "holbuild-shared-checkpoint-index-v1"
val shared_index_limit = 1024

fun shared_theory_key header heap_key (action : Base.theory_action) =
  HolbuildHash.string_sha256
    (KV.render [header, "heap=" ^ heap_key, "package=" ^ #package action, "path=" ^ #relative_path action])

val shared_index_key = shared_theory_key shared_index_header

fun shared_index_text keys =
  KV.render (shared_index_header :: map (fn key => "checkpoint=" ^ key) keys)

fun shared_index_keys text =
  case KV.lines text of
      header :: lines => if header = shared_index_header then SOME (KV.values "checkpoint" lines) else NONE
    | [] => NONE

(* A front cache can still hold the previous index after another publisher replaces it. *)
fun read_shared_index read remote key =
  Option.mapPartial (shared_index_keys o #manifest)
    (read (fn () => HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.fetch_action remote key)))

val shared_standalone_header = "holbuild-shared-failed-prefix-v1"

val shared_standalone_key = shared_theory_key shared_standalone_header

val local_record_header = "holbuild-local-prefix-record-v1"
(* Older readers must reject staged records because their blobs may not be uploaded yet. *)
val local_staged_record_header = "holbuild-local-staged-prefix-record-v1"

fun local_record_path store heap record_key =
  Path.concat (Path.concat (Path.concat (store, heap), "records"), record_key)

(* Byte 0 protects selection while an early failure saves its prefix.
   Byte 1 orders uploads. Older drivers lock the whole file for uploads. *)
fun local_record_lock_path store heap record_key =
  Path.concat (Path.concat (Path.concat (store, heap), "record-locks"), record_key)

fun record_lock_range fd byte ltype =
  ignore (Posix.IO.setlk (fd, Posix.IO.FLock.flock
    {ltype = ltype, whence = Posix.IO.SEEK_SET, start = byte, len = 1, pid = NONE}))

(* Closing any descriptor of an fcntl lock file drops every range this process holds on it. *)
fun record_locks cancelled =
  let
    fun check_cancelled () =
      if !cancelled then raise WorkerInputs.ActionFailed (WorkerInputs.UnavailableFailure, "interrupted") else ()
    val record_fds = ref []
    fun acquire_record path byte ltype wait =
      let
        val fd =
          case List.find (fn (name, _) => name = path) (!record_fds) of
              SOME (_, fd) => fd
            | NONE =>
                let
                  val _ = Base.ensure_parent path
                  val fd = HolbuildFileLock.open_lock_file path
                in
                  HolbuildFileLock.set_close_on_exec fd;
                  record_fds := (path, fd) :: !record_fds;
                  fd
                end
        val follower = byte = 0 andalso ltype = Posix.IO.F_RDLCK
        fun lock warned =
          (if follower then check_cancelled () else ();
           record_lock_range fd byte ltype;
           SOME (fn () => record_lock_range fd byte Posix.IO.F_UNLCK))
          handle OS.SysErr (_, SOME err) =>
            if wait andalso not (!cancelled) andalso
               (err = Posix.Error.acces orelse err = Posix.Error.again orelse err = Posix.Error.intr)
            then
              (if follower andalso not warned then
                 HolbuildStatus.message_stdout "holbuild resume: waiting for this host's failed prefix\n"
               else ();
               ignore (Posix.Process.sleep (Time.fromMilliseconds 1));
               lock true)
            else (if follower then check_cancelled () else (); NONE)
      in lock false end
      handle OS.SysErr _ => NONE
  in
    {acquire = acquire_record, close = fn () => List.app (HolbuildFileLock.close_fd o #2) (!record_fds)}
  end

fun with_record_range acquire path (byte : Position.int) ltype wait f =
  case acquire path byte ltype wait of
      NONE => NONE
    | SOME release => (SOME (f ()) before release ()) handle e => (release (); raise e)

(* The write lock lets staging update the record without waiting for the upload. *)
fun local_record_write_lock_path store heap record_key =
  local_record_lock_path store heap record_key ^ ".write"

fun under_lock path f =
  case (SOME (HolbuildFileLock.acquire_exclusive_path_wait {path = path}) handle _ => NONE) of
      NONE => NONE
    | SOME lock =>
        (SOME (f ()) before HolbuildFileLock.release lock)
        handle e => (HolbuildFileLock.release lock; raise e)

(* Compare under the write lock so a record from a newer run survives. *)
fun remove_record_if_unchanged path text =
  if ((Base.read_text path = text) handle _ => false) then Base.remove_file path else ()

fun prefix_hint_path store checkout action =
  Path.concat (Path.concat (store, ".preloads"), CheckpointStorage.local_record_key (shared_index_key "" action) checkout)

fun prefix_record_fields {theory, deps, root, heap} =
  [("theory", theory), ("deps", deps), ("root", root), ("heap", heap), ("kind", "failed_prefix")]

fun prefix_record_matches lines identity =
  List.all (fn (key, value) => KV.find key lines = SOME value) (prefix_record_fields identity)

fun local_record_text {theory, deps, root, heap, key, attempt, run, proof_span} entries =
  KV.render
    ((case attempt of SOME _ => local_staged_record_header | NONE => local_record_header) ::
     map KV.field (prefix_record_fields {theory = theory, deps = deps, root = root, heap = heap}) @
     ["key=" ^ key, "run=" ^ run] @
     (case attempt of SOME a => ["attempt=" ^ a] | NONE => []) @
     (case proof_span of
          SOME (start, tactic) => ["proof_span=" ^ Int.toString start ^ " " ^ Int.toString tactic]
        | NONE => []) @
     map shared_manifest_blob_line (List.filter (fn (role, _, _) => role <> "heap") entries))

fun promoted_record_text attempt text =
  let
    val attempt_line = KV.field ("attempt", attempt)
    val lines = KV.lines text
    fun promote line =
      if isSome (KV.value "attempt" line) then NONE
      else SOME (if line = local_staged_record_header then local_record_header else line)
  in
    if List.exists (fn line => line = attempt_line) lines then
      SOME (case List.mapPartial promote lines of [] => "" | kept => KV.render kept)
    else NONE
  end
structure Checked :
sig
  type slot
  type inputs
  type module_references
  datatype state_kind = Context of ProofSetup.proof_timeouts | FailedStep of ProofSetup.proof_timeouts |
                        FailedPoint of ProofSetup.proof_timeouts | Hole
  datatype context_use = CheckedOnly | LocationOnly of {input_key : string, sources : HolbuildCallSource.t list} |
    Portable of HolbuildCallSource.t list |
                         EditOnly of HolbuildCallSource.t list
  type state = {start : int, boundary : int, prefix : string, reference : string, id : string,
                kind : state_kind, deps_key : string, deps_output_key : string, parents : (string * string) list,
                files : (string * string) list, modules : module_references, context_use : context_use}
  type declaration = {start : int, boundary : int, prefix : string, elapsed_us : LargeInt.int,
                      finished : bool, kept : bool, timing_complete : bool}
  type record = {input_key : string, attempt : string, source_hash : string, family : string, inputs : inputs option, runtime : string,
                 deps_key : string, deps_output_key : string, heap_key : string option, preload_family : string option,
                 prefix_complete : bool, declarations : declaration list, contexts : state list, points : state list}
  type evidence
  val read_evidence : string -> evidence
  val cached_evidence : (string * string) list -> evidence
  val recorded_parents : evidence -> state list -> (string * string) list
  val read_points : string -> string ->
    {action : Base.theory_action, deps_output_key : string, handles : string list,
     continuations : (int * string) list} -> state list
  val with_slot : string -> string option -> {package : string, relative_path : string} -> (slot -> 'a) -> 'a
  val inputs : {edit_goal_differences : bool option, edit_scan_failures : real option option} -> string -> WorkerInputs.action_spec -> HolbuildDependencies.t -> inputs
  val edit_dependencies : slot -> {input_key : string, source_hash : string} -> HolbuildDependencies.t option
  val state_sources : state -> HolbuildCallSource.t list
  val state_modules : state -> TheoryActions.module_reference list
  val context_modules_available : string -> string -> state -> bool
  val assemble : inputs -> {source_hash : string, source_size : Position.int} ->
                 {input_key : string, action_text : string, spec : string}
  val with_record : slot -> (record -> 'a) -> 'a option
  val offer_preparation : slot -> {attempt : string, spec : string} ->
    (string -> unit) -> unit
  val with_retained_paths : slot -> (string list -> 'a) -> 'a option
  val replay_contexts : slot -> record ->
    {action : Base.theory_action, source : string, first_changed : int, deps_output_key : string,
     heap_key : string, declaration_ends : int list, requested_timeouts : ProofSetup.proof_timeouts} -> state list
  val select_context : slot -> record ->
    {action : Base.theory_action, source : string, first_changed : int, deps_output_key : string,
     heap_key : string, declaration_ends : int list, requested_timeouts : ProofSetup.proof_timeouts} -> state option
  type edit_state =
    {resume : TheoryActions.edit_resume, modules : TheoryActions.module_reference list, parents : (string * string) list,
     id : string, sources : HolbuildCallSource.t list}
  val with_edit_resume : slot -> string ->
    {action : Base.theory_action, source : string, first_changed : int, deps_output_key : string, heap_key : string,
     declaration_ends : int list, requested_timeouts : ProofSetup.proof_timeouts,
     theorem_checkpoints : HolbuildTheoryCheckpoints.checkpoint list,
     parents_match : (string * string) list -> bool} ->
    {resume : edit_state -> 'a option, replay : unit -> 'a} -> 'a
  val generation : slot -> string option
  (* Adds a context to the record of ATTEMPT and, if given, GENERATION.
     Calls REPORT right before the rename from PENDING that adds it. *)
  val retain_prepared : slot -> {attempt : string, generation : string option, sources : HolbuildCallSource.t list,
      action : Base.theory_action, source : string,
      base : string, restored : string list, deps_heap : string option, declaration : declaration,
      path : string, parents : (string * string) list, timeouts : ProofSetup.proof_timeouts,
      staging : string,
      report : {state : string, boundary : int, bytes : Position.int, pending : string} -> unit}
      -> state option
  val accept_cached : slot -> {generation : string, deps_output_key : string, heap_key : string} ->
                      string -> WorkerInputs.action_spec -> bool
  (* Returns the installed index when the slot accepts the write. *)
  val write : slot -> {generation : string, carry_previous : bool, edit_base : string option,
                       attempt : string, inputs : inputs option, context_use : context_use,
                       action : Base.theory_action, base_state : string, source : string, source_hash : string,
                       context_paths : {start : int, boundary : int, path : string} list,
                       resumed : TheoryActions.edit_resume option, resume_before : int, prefix_complete : bool, declaration_ends : int list,
                       theorem_checkpoints : HolbuildTheoryCheckpoints.checkpoint list, evidence : evidence, points : state list,
                       deps_output_key : string, heap_key : string, timeouts : ProofSetup.proof_timeouts, preload_family : string option}
      -> record option
end =
struct
  structure Protocol = HolbuildAnalysisProtocol
  structure Remote = HolbuildBuildExecRemoteClient
  structure Plan = HolbuildBuildPlan
  structure Deps = HolbuildDependencies

  type slot = {store : string, path : string}
  type inputs = {action_parts : {head : string list, tail : string list}, spec_parts : Remote.spec_parts,
                 scratch_hashes : string list, deps : Deps.t}
  datatype module_references = SavedModules of Substring.substring | NewModules of TheoryActions.module_reference list
  datatype state_kind = Context of ProofSetup.proof_timeouts | FailedStep of ProofSetup.proof_timeouts |
                        FailedPoint of ProofSetup.proof_timeouts | Hole
  datatype context_use = CheckedOnly | LocationOnly of {input_key : string, sources : HolbuildCallSource.t list} |
    Portable of HolbuildCallSource.t list |
                         EditOnly of HolbuildCallSource.t list
  type state = {start : int, boundary : int, prefix : string, reference : string, id : string,
                kind : state_kind, deps_key : string, deps_output_key : string, parents : (string * string) list,
                files : (string * string) list, modules : module_references, context_use : context_use}
  type declaration = {start : int, boundary : int, prefix : string, elapsed_us : LargeInt.int,
                      finished : bool, kept : bool, timing_complete : bool}
  type record = {input_key : string, attempt : string, source_hash : string, family : string, inputs : inputs option, runtime : string,
                 deps_key : string, deps_output_key : string, heap_key : string option, preload_family : string option,
                 prefix_complete : bool, declarations : declaration list, contexts : state list, points : state list}

  fun with_slot cache checkout source f =
    let
      val store = CheckpointStorage.share_store cache
      val indexes = CheckpointStorage.checked_index_store store
      val identity = CheckpointStorage.checked_index_identity checkout source
      val family = CheckpointStorage.checked_index_prefix ^ identity
      val path = Path.concat (Path.concat (indexes, family), "current")
    in
      CheckpointStorage.with_store_family_lease indexes family (fn () => f {store = store, path = path})
    end

  fun inputs {edit_goal_differences, edit_scan_failures} spec_text (spec : WorkerInputs.action_spec) deps : inputs =
    let
      val (header, _) = WorkerInputs.split_spec_text "action-text" spec_text
      val lines = KV.lines header
      fun split predicate values =
        let
          fun loop (text :: rest, before_lines) =
                if predicate text then (rev before_lines, text :: rest) else loop (rest, text :: before_lines)
            | loop ([], before_lines) = (rev before_lines, [])
        in loop (values, []) end
      val (head, source_and_tail) = split (String.isPrefix "source-sha256=") (KV.lines (#action_text spec))
      val (_, source_and_body) = split (String.isPrefix "source ") lines
      val (body, option_lines) = split (String.isPrefix "option ") (tl source_and_body)
      val options = List.filter (fn line => not (String.isPrefix "option scratch-input=" line orelse
                                                String.isPrefix "option source-load-timing=" line)) option_lines
      val options =
        case edit_scan_failures of
            NONE => options
          | SOME seconds =>
              List.filter (not o String.isPrefix "option scan-failures=") options @
              Remote.scan_failure_options seconds
      val options =
        case edit_goal_differences of
            NONE => options
          | SOME enabled =>
              List.filter (not o String.isPrefix "option goal-differences=") options @
              (if enabled then [Remote.goal_differences_option] else [])
      val timing = List.filter (String.isPrefix "option source-load-timing=") option_lines
      val {git, rev = revision, kernel} = #toolchain spec
      val source = "source " ^ #package spec ^ " " ^ #path (#source spec)
    in
      {action_parts = {head = head, tail = tl source_and_tail},
       spec_parts = {runtime = #runtime spec, toolchain_line = String.concatWith " "
                       ["toolchain", "git=" ^ git, "rev=" ^ revision, "kernel=" ^ kernel],
                     deps_key = #deps_key spec, target = ["target " ^ #package spec ^ ":" ^ #logical spec, source],
                     body = body, options = options, timing = timing, files = []},
       scratch_hashes = #scratch_inputs spec, deps = deps}
    end

  fun assemble ({action_parts, spec_parts, scratch_hashes, ...} : inputs) {source_hash, source_size} =
    let
      val action_text = Plan.action_text_of action_parts source_hash
      val input_key = HolbuildToolchain.hash_text action_text
      val spec = Remote.action_spec_assemble spec_parts {input_key = input_key, action_text = action_text,
                                                          source_hash = source_hash, source_size = source_size,
                                                          scratch_hashes = scratch_hashes}
    in {input_key = input_key, action_text = action_text, spec = spec} end

  fun row key fields = Protocol.join (key :: fields)
  fun rows key fields = map (fn field => row key [field]) fields

  fun field lines key =
    let val prefix = key ^ "="
    in Option.map (Substring.string o Substring.triml (size prefix))
         (List.find (Substring.isPrefix prefix) lines) end

  fun required lines key = valOf (field lines key)
  fun number text = valOf (Int.fromString text)

  fun parse_parent row =
    case Protocol.split row of [name, hash] => (name, hash) | _ => raise Base.Error "invalid saved-state parent"

  fun parent_text (name, hash) = Protocol.join [name, hash]

  fun module_reference text =
    case Protocol.split text of
        [id, digest, file] => {id = id, digest = digest, file = file} : TheoryActions.module_reference
      | _ => raise Base.Error "invalid saved-state module"

  fun unpack _ "" = []
    | unpack parse text = map parse (Protocol.split text)

  fun decode field = Protocol.unescape (Substring.string field)

  fun state_sources ({context_use = Portable sources, ...} : state) = sources
    | state_sources ({context_use = EditOnly sources, ...}) = sources
    | state_sources ({context_use = LocationOnly {sources, ...}, ...}) = sources
    | state_sources _ = []

  fun state_modules ({modules, ...} : state) =
    case modules of
        SavedModules text => unpack module_reference (decode text)
      | NewModules refs => refs

  fun read_index read_text parse ({path, ...} : slot) =
    let
      fun read text =
        case Substring.fields (fn c => c = #"\n") (Substring.full text) of
            lines as header :: run :: _ =>
              if isSome (CheckpointStorage.parse_checked_generation (Substring.string header) (Substring.string run))
              then parse lines else NONE
          | _ => NONE
    in
      if CheckpointStorage.file_exists path then Option.mapPartial read (read_text path) else NONE
    end handle IO.Io _ => NONE | OS.SysErr _ => NONE | Base.Error _ => NONE
             | HolbuildCallSource.Unavailable => NONE | Option.Option => NONE | Empty => NONE | Overflow => NONE

  fun past_inputs text =
    String.isPrefix (CheckpointStorage.checked_index_header ^ "\n") text andalso
    List.exists (fn start => String.isSubstring start text)
      ["\ncontext ", "\ncontext-ref ", "\ncontext-id ", "\nfailed-step ", "\nfailed-point ",
       "\nhole ", "\ndeclaration ", "\nmodules "]

  fun index_rows lines key =
    let val prefix = key ^ " "
    in List.mapPartial (fn line =>
         if Substring.isPrefix prefix line then SOME (Substring.triml (size prefix) line) else NONE) lines end

  fun row_fields row = Substring.fields (fn c => c = #" ") row
  fun values lines key = map (decode o hd o row_fields) (index_rows lines key)

  fun dependency_facts lines : Deps.t =
    {loads = values lines "load", uses = values lines "use", extra_deps = values lines "extra-dep",
     extra_outputs = values lines "extra-output", holdep_mentions = values lines "holdep-mention"}

  fun read slot =
    read_index (SOME o Base.read_text) (fn lines =>
      let
        val deps_key = required lines "deps_key"
        val deps_output_key = required lines "deps_output_key"
        fun context_id (row, ids) =
          case map decode (row_fields row) of
              [prefix, id] => Binarymap.insert (ids, prefix, id)
            | _ => raise Base.Error "invalid checked context ID"
        val context_ids = foldl context_id (Binarymap.mkDict String.compare) (index_rows lines "context-id")
        fun location_context (row, contexts) =
          case map decode (row_fields row) of
              reference :: input_key :: sources =>
                Binarymap.insert (contexts, reference, LocationOnly
                  {input_key = input_key, sources = map HolbuildCallSource.decode sources})
            | _ => raise Base.Error "invalid checked location context"
        val location_only = foldl location_context (Binarymap.mkDict String.compare) (index_rows lines "location-context")
        fun source_context scope (row, contexts) =
          case map decode (row_fields row) of
              reference :: sources =>
                Binarymap.insert (contexts, reference, scope (map HolbuildCallSource.decode sources))
            | _ => raise Base.Error "invalid checked source context"
        val proven = foldl (source_context EditOnly)
          (foldl (source_context Portable) (Binarymap.mkDict String.compare) (index_rows lines "source-context"))
          (index_rows lines "edit-source")
        fun context_use reference =
          case Binarymap.peek (proven, reference) of
              SOME use => use
            | NONE => getOpt (Binarymap.peek (location_only, reference), CheckedOnly)
        fun module_list (row, lists) =
          case row_fields row of
              [key, encoded] =>
                let val id = Substring.string key
                in
                  if id = "" orelse Substring.isEmpty encoded orelse isSome (Binarymap.peek (lists, id))
                  then raise Base.Error "invalid checked module list"
                  else Binarymap.insert (lists, id, encoded)
                end
            | _ => raise Base.Error "invalid checked module list"
        val module_lists = foldl module_list (Binarymap.mkDict String.compare) (index_rows lines "modules")
        fun module_list_ref key =
          if Substring.isEmpty key then SavedModules key
          else
            case Binarymap.peek (module_lists, Substring.string key) of
                SOME encoded => SavedModules encoded
              | NONE => raise Base.Error "missing checked module list"
        fun state_id (Context _) prefix reference = getOpt (Binarymap.peek (context_ids, prefix), reference)
          | state_id _ _ reference = reference
        fun state modules_of kind [start, boundary, prefix, reference, parents, files, modules] =
          {start = number (decode start), boundary = number (decode boundary),
           prefix = decode prefix, reference = decode reference, id = state_id kind (decode prefix) (decode reference),
           kind = kind, deps_key = deps_key, deps_output_key = deps_output_key,
           parents = unpack parse_parent (decode parents), files = unpack parse_parent (decode files),
           modules = modules_of modules, context_use = context_use (decode reference)} : state
          | state _ _ _ = raise Base.Error "invalid checked state"
        fun parse_timeout timeout = valOf (TheoryCache.parse_timeout_text timeout)
        fun timed_state modules_of kind (timeouts :: fields) =
              (case String.fields (fn c => c = #":") (decode timeouts) of
                   [normal, heavy] => state modules_of (kind {normal = parse_timeout normal, heavy = parse_timeout heavy}) fields
                 | [normal] => state modules_of (kind {normal = parse_timeout normal, heavy = NONE}) fields
                 | _ => raise Base.Error "invalid checked state timeouts")
          | timed_state _ _ _ = raise Base.Error "invalid checked state"
        fun kind key parse = map (parse o row_fields) (index_rows lines key)
        val values = values lines
        fun value key = hd (values key)
        val runtime = required lines "runtime"
        val inputs = Option.map (fn spec_deps =>
          {action_parts = {head = values "action-head", tail = values "action-tail"},
           spec_parts = {runtime = runtime, deps_key = spec_deps,
                         toolchain_line = value "toolchain", target = values "target", body = values "spec-body",
                         options = values "spec-option", timing = values "spec-timing", files = []},
           scratch_hashes = values "scratch",
           deps = dependency_facts lines}) (field lines "spec-deps")
        val prefix_complete = field lines "prefix_complete" = SOME "true"
        val untimed = Option.map
          (fn text => Redblackset.addList (Redblackset.empty Int.compare, map number (String.tokens (fn c => c = #",") text)))
          (field lines "untimed")
        fun timing_complete start =
          case untimed of SOME starts => not (Redblackset.member (starts, start))
                        | NONE => prefix_complete
        fun declaration [start, boundary, prefix, elapsed, finished, kept] =
              {start = number start, boundary = number boundary, prefix = prefix, elapsed_us = valOf (LargeInt.fromString elapsed),
               finished = finished = "true", kept = kept = "true", timing_complete = timing_complete (number start)} : declaration
          | declaration _ = raise Base.Error "invalid checked declaration"
      in
        SOME
             ({input_key = required lines "input-key", attempt = required lines "attempt", source_hash = required lines "source",
              family = required lines "family", inputs = inputs, runtime = runtime, deps_key = deps_key, deps_output_key = deps_output_key,
              heap_key = field lines "heap_key", preload_family = field lines "preload_family",
              prefix_complete = prefix_complete,
              declarations = kind "declaration" (declaration o map decode),
              contexts = kind "context" (timed_state SavedModules Context) @
                         kind "context-ref" (timed_state module_list_ref Context),
              points = kind "failed-step" (timed_state SavedModules FailedStep) @
                       kind "failed-point" (timed_state SavedModules FailedPoint) @
                       kind "hole" (state SavedModules Hole)} : record)
      end) slot

  fun with_record_family ({store, path} : slot) family f =
    CheckpointStorage.with_store_family_lease store family (fn () =>
      let val dir = Path.concat (store, family)
      in
        if CheckpointStorage.path_exists dir
        then (TheoryActions.touch_dir dir; TheoryActions.touch_dir (Path.dir path); SOME (f ()))
        else NONE
      end)

  fun with_record slot f =
    Option.mapPartial (fn record => with_record_family slot (#family record) (fn () => f record)) (read slot)

  fun offer_preparation slot {attempt, spec} emit =
    ignore (with_record slot (fn current =>
      if #attempt current <> attempt orelse null (#declarations current) then ()
      else
        let val field = HolbuildStatus.json_string_field
        in emit ("{" ^ String.concatWith ","
          [field "file" (#source_hash current), field "attempt" attempt, field "spec" spec] ^ "}") end))

  fun edit_dependencies slot {input_key, source_hash} =
    let
      fun parse lines =
        if field lines "input-key" = SOME input_key andalso field lines "source" = SOME source_hash andalso
           isSome (field lines "spec-deps") then
          SOME (required lines "family", dependency_facts lines)
        else NONE
    in
      Option.mapPartial (fn (family, deps) => with_record_family slot family (fn () => deps))
        (read_index (Base.read_prefix (fn text => if past_inputs text then SOME text else NONE)) parse slot)
    end

  fun with_record_paths store ({family, preload_family, contexts, points, ...} : record) f =
    let
      val names = map (fn point => #reference point ^ ".gen") points @
                  List.concat (map (map #2 o #files) (contexts @ points))
      val paths = map (TheoryActions.store_path store family)
                    (Redblackset.listItems (Redblackset.addList (Redblackset.empty String.compare, names)))
    in
      case preload_family of
          SOME heap =>
            CheckpointStorage.with_store_family_lease store heap
              (fn () => f (TheoryActions.store_path store heap "deps_loaded.save" :: paths))
        | NONE => f paths
    end

  fun with_retained_paths (slot as {store, ...} : slot) f =
    let
      fun retain ({family, points, contexts, preload_family, ...} : record) paths =
        let
          fun role point =
            TheoryActions.probe_deps_path (TheoryActions.probe_generation_path store family (#reference point))
          val preload = Option.mapPartial (fn heap =>
            let val stored = TheoryActions.store_path store heap "deps_loaded.save"
            in Option.map (fn source => (source, stored ^ ".source")) (preload_source stored stored) end)
            preload_family
          val sources = List.concat (map state_sources (contexts @ points)) @
            (case preload of SOME (source, _) => [source] | NONE => [])
          val files = map (HolbuildCallSource.path store) sources
          val paths = map role points @ paths @ files @ (case preload of SOME (_, sidecar) => [sidecar] | NONE => [])
          val families = Redblackset.listItems (Redblackset.addList (Redblackset.empty String.compare,
                            map HolbuildCallSource.family sources))
          fun leased [] = f paths
            | leased (family :: rest) = CheckpointStorage.with_store_family_lease store family (fn () => leased rest)
        in leased families end
    in
      Option.map (fn record => CheckpointStorage.with_store_family_lease store (#family record)
                                (fn () => with_record_paths store record (retain record))) (read slot)
    end

  fun prefix_key (action : Base.theory_action) =
    ProofSetup.script_prefix_key (#inputs_key action) (ProofSetup.nondefault_source_name action)

  fun matches_request (prior : record) heap_key runtime =
    #heap_key prior = SOME heap_key andalso #runtime prior = runtime

  fun context_files_available store family (context : state) =
    List.all (fn (_, sha) => CheckpointStorage.file_exists (TheoryActions.store_path store family sha)) (#files context)

  fun context_modules_available store family (context : state) =
    let
      val {restored, ...} = TheoryActions.checked_context_ancestry (TheoryActions.store_path store family) (#files context)
    in List.all TheoryActions.module_file_has_id (TheoryActions.chain_module_ids (rev restored)) end
    handle Fail _ => false | OS.SysErr _ => false

  fun matching_contexts allow_edited store (prior as {contexts, family, ...} : record)
                        {action, source, first_changed, deps_output_key, heap_key, declaration_ends, requested_timeouts} =
    if not (null (#extra_outputs action)) orelse not (matches_request prior heap_key (ProofSetup.runtime_identity ())) then []
    else
    let
      val ends = Redblackset.addList (Redblackset.empty Int.compare, declaration_ends)
      val candidates =
        List.filter (fn (context : state) =>
          #boundary context <= first_changed andalso Redblackset.member (ends, #boundary context) andalso
          #deps_key context = #deps_key action andalso #deps_output_key context = deps_output_key andalso
          (case #kind context of Context timeouts => ProofSetup.proof_timeouts_satisfy requested_timeouts timeouts
                               | _ => false)) contexts
      val hashes = HolbuildHash.prefix_sha256s source (map #boundary candidates)
      val digest = if not allow_edited andalso List.exists (not o null o state_sources) candidates
                   then SOME (HolbuildHash.string_sha256 source) else NONE
      fun matches_source saved = HolbuildCallSource.matches_script
        (source_script (getOpt (digest, HolbuildCallSource.digest saved)) action) saved
      fun allowed ({context_use = EditOnly _, ...} : state) = allow_edited
        | allowed _ = true
      fun matches (context : state, hash) =
        allowed context andalso #prefix context = prefix_key action hash andalso List.all matches_source (state_sources context) andalso
        context_files_available store family context
    in
      map #1 (List.filter matches (ListPair.zipEq (candidates, hashes)))
    end

  fun replay_contexts ({store, ...} : slot) record identity =
    let
      fun add (context : state, contexts) = Binarymap.insert (contexts, #boundary context, context)
      val contexts = foldl add (Binarymap.mkDict Int.compare) (matching_contexts false store record identity)
    in List.rev (map #2 (Binarymap.listItems contexts)) end

  fun select_context slot record identity =
    Option.map #1 (List.getItem (replay_contexts slot record identity))

  fun bindings pairs = Protocol.join (map parent_text pairs)

  fun encoded_modules (state : state) =
    case #modules state of
        SavedModules text => text
      | NewModules refs => Substring.full (Protocol.escape (Protocol.join
          (map (fn {id, digest, file} => Protocol.join [id, digest, file]) refs)))

  fun state_rows modules (state : state) =
    let
      fun timed kind ({normal, heavy} : ProofSetup.proof_timeouts) =
        (kind, [TheoryCache.timeout_text normal ^ ":" ^ TheoryCache.timeout_text heavy])
      val (kind, timeout) =
        case #kind state of
            Context timeouts => timed "context-ref" timeouts
          | FailedStep timeouts => timed "failed-step" timeouts
          | FailedPoint timeouts => timed "failed-point" timeouts
          | Hole => ("hole", [])
      val identity =
        if #id state = #reference state then []
        else [row "context-id" [#prefix state, #id state]]
      val replay =
        case #context_use state of
            Portable sources => [row "source-context" (#reference state :: map HolbuildCallSource.encode sources)]
          | EditOnly sources => [row "edit-source" (#reference state :: map HolbuildCallSource.encode sources)]
          | LocationOnly {input_key, sources} =>
              [row "location-context" (#reference state :: input_key :: map HolbuildCallSource.encode sources)]
          | CheckedOnly => []
    in
      (row kind (timeout @
        [Int.toString (#start state), Int.toString (#boundary state), #prefix state, #reference state,
         bindings (#parents state), bindings (#files state)]) ^ " " ^ modules) :: identity @ replay
    end

  fun input_rows ({action_parts = {head, tail}, spec_parts, scratch_hashes, deps} : inputs) =
    rows "action-head" head @ rows "action-tail" tail @
    ["spec-deps=" ^ #deps_key spec_parts,
     row "toolchain" [#toolchain_line spec_parts]] @
    rows "target" (#target spec_parts) @ rows "spec-body" (#body spec_parts) @
    rows "spec-option" (#options spec_parts) @ rows "spec-timing" (#timing spec_parts) @
    rows "scratch" scratch_hashes @
    rows "load" (#loads deps) @ rows "use" (#uses deps) @ rows "extra-dep" (#extra_deps deps) @
    rows "extra-output" (#extra_outputs deps) @ rows "holdep-mention" (#holdep_mentions deps)

  fun write_index_with write path generation inputs
      ({input_key, attempt, source_hash, family, runtime, deps_key, deps_output_key, heap_key, preload_family,
        contexts, points, declarations, prefix_complete, ...} : record) =
    let
      fun declaration_row ({start, boundary, elapsed_us, finished, prefix, kept, ...} : declaration) =
        row "declaration" [Int.toString start, Int.toString boundary, prefix, LargeInt.toString elapsed_us,
                           Bool.toString finished, Bool.toString kept]
      val untimed = List.mapPartial (fn (d : declaration) =>
        if #timing_complete d then NONE else SOME (Int.toString (#start d))) declarations
      val module_ids = ref (Binarymap.mkDict Substring.compare)
      val module_rows = ref ([] : string list)
      fun context_modules state =
        let val encoded = encoded_modules state
        in
          if Substring.isEmpty encoded then ""
          else
            case Binarymap.peek (!module_ids, encoded) of
                SOME id => id
              | NONE =>
                  let val id = Int.toString (Binarymap.numItems (!module_ids))
                  in
                    module_ids := Binarymap.insert (!module_ids, encoded, id);
                    module_rows := ("modules " ^ id ^ " " ^ Substring.string encoded) :: !module_rows;
                    id
                  end
        end
      val state_lines = List.concat
        (map (fn state => state_rows (context_modules state) state) contexts @
         map (fn state => state_rows (Substring.string (encoded_modules state)) state) points)
      (* The dependency reader stops at the first state or declaration row. *)
      val index =
        KV.render ([CheckpointStorage.checked_index_header, "run=" ^ generation, "input-key=" ^ input_key,
                    "attempt=" ^ attempt, "source=" ^ source_hash, "family=" ^ family,
                    "deps_key=" ^ deps_key, "deps_output_key=" ^ deps_output_key,
                    "prefix_complete=" ^ Bool.toString prefix_complete, "untimed=" ^ String.concatWith "," untimed] @
          (case heap_key of SOME heap => ["heap_key=" ^ heap] | NONE => []) @
          (case preload_family of SOME heap => ["preload_family=" ^ heap] | NONE => []) @
          ["runtime=" ^ runtime] @ getOpt (Option.map input_rows inputs, []) @
          state_lines @ map declaration_row declarations @ rev (!module_rows))
    in write path index end

  val write_index = write_index_with HolbuildFileUtil.write_text_atomic

  type evidence =
    {declarations : HolbuildStatus.declaration_timing list,
     context_parents : (int, (string * string) list) Binarymap.dict,
     parents : (string * string) Redblackset.set}

  fun parent_compare ((a, b), (c, d)) =
    case String.compare (a, c) of EQUAL => String.compare (b, d) | order => order

  fun cached_evidence parents : evidence =
    {declarations = [], context_parents = Binarymap.mkDict Int.compare,
     parents = Redblackset.addList (Redblackset.empty parent_compare, parents)}

  fun read_evidence path : evidence =
    let
      val context_parents = ref (Binarymap.mkDict Int.compare)
      val recorded = ref (Redblackset.empty parent_compare)
      fun parents start fields =
        let val pairs = map parse_parent fields
        in recorded := Redblackset.addList (!recorded, pairs);
           Option.app (fn offset => context_parents := Binarymap.insert (!context_parents, offset, pairs)) start
        end
      val declarations = case Base.read_declaration_timings path parents of
          SOME rows => rows | NONE => raise Base.Error "checked declaration evidence is incomplete"
    in
      {declarations = declarations, context_parents = !context_parents, parents = !recorded}
    end

  fun state_parents ({parents, ...} : evidence) points =
    List.foldl (fn (point : state, all) => Redblackset.addList (all, #parents point)) parents points

  fun recorded_parents evidence points = Redblackset.listItems (state_parents evidence points)

  fun failed_step_start ({start, kind, ...} : state) =
    case kind of FailedStep _ => SOME start | _ => NONE

  fun point_generation_matches action (point : state) {parents, states, sources} =
    #parents point = parents andalso #files point = map (fn state => ("state", state)) states andalso
    map HolbuildCallSource.encode sources = map HolbuildCallSource.encode (state_sources point) andalso
    List.all (fn source => HolbuildCallSource.matches_script
      (source_script (HolbuildCallSource.digest source) action) source) sources

  fun carry_failed_steps allow_edited store family prior action theorem_checkpoints timeouts points evidence =
    let
      val fresh_starts = Redblackset.addList (Redblackset.empty Int.compare, List.mapPartial failed_step_start points)
      val parents = state_parents evidence points
      fun compatible (point : state) =
        case failed_step_start point of
            NONE => false
          | SOME start =>
              let
                val reference = #reference point
                val blobs = reference ^ ".gen" :: map #2 (#files point)
              in
                not (Redblackset.member (fresh_starts, start)) andalso
                List.all (fn binding => Redblackset.member (parents, binding)) (#parents point) andalso
                List.all (CheckpointStorage.file_exists o TheoryActions.store_path store family) blobs andalso
                (case TheoryActions.probe_generation store family reference of
                     {continuation_ok = SOME ok, source_name_key, timeouts = saved, parents, states, sources, ...} =>
                       (allow_edited orelse null sources) andalso
                       point_generation_matches action point {parents = parents, states = states, sources = sources} andalso
                       TheoryActions.failed_point_matches action theorem_checkpoints timeouts
                         {start = start, timeouts = saved, source_name_key = source_name_key, continuation_ok = ok}
                   | _ => false)
              end handle Base.Error _ => false | HolbuildCallSource.Unavailable => false
                       | IO.Io _ => false | OS.SysErr _ => false
    in
      if null (#extra_outputs (action : Base.theory_action)) then List.filter compatible prior else []
    end

  fun read_points store family {action : Base.theory_action, deps_output_key, handles, continuations} =
    let
      val expected_source_name = TheoryActions.point_source_name_key action
      fun saved start reference hole : state =
        let
          val {continuation_ok, timeouts, source_name_key, parents, states, sources, ...} =
            TheoryActions.probe_generation store family reference
          val _ = if source_name_key = expected_source_name then ()
                  else raise Base.Error "probe point generation has a different source name"
          val kind = if hole then Hole
                     else if isSome continuation_ok then FailedStep timeouts else FailedPoint timeouts
        in {start = start, boundary = start, prefix = "", reference = reference, id = reference, kind = kind,
            deps_key = #deps_key action, deps_output_key = deps_output_key,
            parents = parents, files = map (fn sha => ("state", sha)) states, modules = NewModules [],
            context_use = if null sources then CheckedOnly else EditOnly sources} end
      fun point line =
        let val fields = String.fields (fn c => c = #"\t") line
        in
          if KV.find "state" fields = SOME "saved" then
            SOME (saved (number (valOf (KV.find "decl_start" fields))) (TheoryActions.probe_generation_reference fields)
                    (valOf (KV.find "kind" fields) = "hole"))
          else NONE
        end
    in List.mapPartial point handles @ map (fn (start, reference) => saved start reference false) continuations end

  type edit_state =
    {resume : TheoryActions.edit_resume, modules : TheoryActions.module_reference list, parents : (string * string) list,
     id : string, sources : HolbuildCallSource.t list}

  fun with_edit_resume (slot as {store, ...} : slot) base
        {action, source, first_changed, deps_output_key, heap_key, declaration_ends, requested_timeouts, theorem_checkpoints,
         parents_match} {resume = run, replay} =
    let
      fun use (prior : record) =
        let
          val family = #family prior
          fun path sha = TheoryActions.store_path store family sha
          fun resume_context (state as {boundary, files, parents, id, ...} : state) =
            let val {restored, deps_heap} = TheoryActions.checked_context_ancestry path files
            in SOME ({resume = TheoryActions.CheckedContext {boundary = boundary, chain = restored, deps_heap = deps_heap},
                      modules = state_modules state, parents = parents, id = id, sources = state_sources state} : edit_state)
            end handle Base.Error _ => NONE
          fun context_candidates () =
            let
              fun add (state : state, ordered) =
                if parents_match (#parents state) then Binarymap.insert (ordered, #boundary state, state)
                else ordered
              val contexts = matching_contexts true store prior
                {action = action, source = source, first_changed = first_changed, deps_output_key = deps_output_key,
                 heap_key = heap_key, declaration_ends = declaration_ends, requested_timeouts = requested_timeouts}
            in List.rev (map #2 (Binarymap.listItems (foldl add (Binarymap.mkDict Int.compare) contexts))) end
          fun failed_resume (point as {start, reference, kind, parents, ...} : state, best) =
            case kind of
                FailedStep _ =>
                  if start > first_changed orelse start < #1 best orelse not (parents_match parents) then best
                  else
                    (let val {continuation_ok, timeouts, source_name_key, states, modules, parents, sources} =
                           TheoryActions.probe_generation store family reference
                         val chain = map path states
                    in
                      case continuation_ok of
                          SOME ok =>
                            if point_generation_matches action point {parents = parents, states = states, sources = sources} andalso
                               not (null chain) andalso List.all CheckpointStorage.file_exists chain andalso
                               parents_match parents andalso TheoryActions.failed_point_matches action theorem_checkpoints requested_timeouts
                                 {start = start, timeouts = timeouts, source_name_key = source_name_key, continuation_ok = ok}
                            then
                              let
                                val generation = TheoryActions.probe_generation_path store family reference
                                val deps_heap = TheoryActions.restored_probe_deps_heap generation path states
                              in (start, SOME {resume = TheoryActions.CheckedFailedPoint
                                {start = start, chain = chain, deps_heap = deps_heap, timeouts = timeouts,
                                 source_name_key = source_name_key, continuation_ok = ok},
                               modules = modules, parents = parents, id = reference, sources = sources}) end
                            else best
                        | NONE => best
                    end handle CheckpointStorage.UnusableState _ => best
                             | IO.Io _ => best | OS.SysErr _ => best | Base.Error _ => best
                             | HolbuildCallSource.Unavailable => best)
              | _ => best
          fun try_contexts [] = replay ()
            | try_contexts (state :: rest) =
                case Option.mapPartial run (resume_context state) of
                    SOME result => result
                  | NONE => try_contexts rest
          fun select () =
            if #source_hash prior <> base orelse #deps_key prior <> #deps_key action orelse
               #deps_output_key prior <> deps_output_key orelse #heap_key prior <> SOME heap_key orelse
               #runtime prior <> ProofSetup.runtime_identity () then replay ()
            else
              let
                val contexts = context_candidates ()
                val boundary = case contexts of state :: _ => #boundary state | [] => 0
                val failed = #2 (List.foldl failed_resume (boundary, NONE) (#points prior))
              in
                case Option.mapPartial run failed of
                    SOME result => result
                  | NONE => try_contexts contexts
              end
        in select () end
    in
      case Option.mapPartial (fn prior => with_record_family slot (#family prior) (fn () => use prior)) (read slot) of
          SOME result => result
        | NONE => replay ()
    end

  fun generation ({path, ...} : slot) = CheckpointStorage.checked_generation false (Path.dir path)

  fun new_generation ({path, ...} : slot) generation replace =
    let
      val dir = Path.dir path
      fun current () = CheckpointStorage.checked_generation false dir
        handle IO.Io _ => NONE | OS.SysErr _ => NONE
      fun stale () =
        Option.getOpt (CheckpointStorage.evicted_checked_generation false dir, "") >= generation orelse
        Option.getOpt (current (), "") >= generation
    in
      if stale () then NONE
      else
        let
          val lock = HolbuildFileLock.acquire_exclusive_path_wait {path = Path.concat (dir, ".write.lock")}
          fun update () = if stale () then NONE else SOME (replace ())
        in
          (update () before HolbuildFileLock.release lock)
          handle e => (HolbuildFileLock.release lock; raise e)
        end
    end

  fun retain_prepared (slot as {store, path = index} : slot)
        {attempt, generation = expected, sources, action, source, base, restored, deps_heap, declaration, path, parents, timeouts,
         staging, report} =
    let
      fun same_boundary (state : state) = #boundary state = #boundary declaration
      (* What killed runs left. A worker clears its own through the markers. *)
      fun remove_pending () =
        Base.remove_trees (map (fn name => Path.concat (Path.dir index, name))
          (List.filter (String.isPrefix ".retain-") (HolbuildFileUtil.directory_names (Path.dir index))))
      val ancestry = {restored = restored, deps_heap = deps_heap}
      fun missing_from (record as {family, contexts, ...} : record) =
        if #attempt record <> attempt orelse (isSome expected andalso generation slot <> expected) orelse
           List.exists (fn state => same_boundary state andalso
             (null sources orelse (case #context_use state of Portable _ => true | _ => false)) andalso
             context_files_available store family state andalso
             context_modules_available store family state) contexts then NONE
        else SOME record
      fun commit ({start, boundary, prefix, state, files, modules} : TheoryActions.context_reference)
                 (record as {family, contexts, declarations, ...} : record) =
        let
          val retained : state =
            {start = start, boundary = boundary, prefix = prefix_key action prefix,
             reference = state, id = state, kind = Context timeouts, deps_key = #deps_key record,
             deps_output_key = #deps_output_key record, parents = parents, files = files,
             modules = NewModules modules, context_use = if null sources then CheckedOnly else Portable sources}
          fun kept (d : declaration) =
            if #boundary d = boundary then
              {start = #start d, boundary = boundary, prefix = #prefix d,
               elapsed_us = #elapsed_us d, finished = #finished d, kept = true, timing_complete = #timing_complete d}
            else d
          val merged : record =
            {input_key = #input_key record, attempt = attempt, source_hash = #source_hash record,
             family = family, inputs = #inputs record, runtime = #runtime record,
             deps_key = #deps_key record, deps_output_key = #deps_output_key record, heap_key = #heap_key record,
             preload_family = #preload_family record, prefix_complete = #prefix_complete record,
             declarations = map kept declarations,
             contexts = retained :: List.filter (not o same_boundary) contexts, points = #points record}
          val marker = Path.concat (staging, "retain-" ^ Int.toString boundary)
          val pending_dir = Path.concat (Path.dir index, ".retain-" ^ HolbuildTempPath.suffix ())
          val pending = Path.mkAbsolute {path = Path.concat (pending_dir, "index"), relativeTo = OS.FileSys.getDir ()}
          (* Keep the replacement on the index mount. The directory
             distinguishes a completed rename from slot eviction. *)
          val _ = if isSome expected then remove_pending () else ()
          val _ = Posix.FileSys.symlink {old = pending, new = marker}
          val _ = OS.FileSys.mkDir pending_dir
          val _ = write_index_with HolbuildFileUtil.write_text pending (valOf (generation slot)) (#inputs record) merged
          val _ = report {state = state, boundary = boundary, bytes = OS.FileSys.fileSize path, pending = pending}
          val _ = OS.FileSys.rename {old = pending, new = index}
          val _ = if isSome expected then Base.remove_tree pending_dir else ()
        in retained end
      (* Storing a state can take long. A check writing its own record waits
         only for the index. *)
      fun retain ({family, ...} : record) =
        let
          val publish = TheoryActions.checkpoint_publisher store family base
          val saved = TheoryActions.store_checked_contexts store family publish source
            ancestry
            [{start = #start declaration, boundary = #boundary declaration, path = path}]
          fun update context = Option.map (commit context) (Option.mapPartial missing_from (read slot))
        in
          Option.mapPartial (fn (context, _) =>
            HolbuildFileLock.with_exclusive_path_wait {path = Path.concat (Path.dir index, ".write.lock")}
              (fn () => update context)) (List.getItem saved)
        end
    in Option.mapPartial retain (Option.mapPartial missing_from (read slot)) end

  fun trace_declarations generation ({prefix_complete, declarations, ...} : record) =
    HolbuildStatus.preparation_declarations {generation = generation, prefix_complete = prefix_complete}
      (fn ({start, boundary, elapsed_us, finished, kept, ...} : declaration) =>
        ({start = start, boundary = boundary, elapsed_us = elapsed_us, finished = finished}, kept)) declarations

  fun accept_cached (slot as {store, path} : slot) {generation, deps_output_key, heap_key} spec_text
                    (spec : WorkerInputs.action_spec) =
    let
      fun replace () =
        Option.join (with_record slot (fn prior =>
          if #input_key prior <> #input_key spec orelse #deps_output_key prior <> deps_output_key orelse
             not (matches_request prior heap_key (#runtime spec)) then NONE
          else Option.mapPartial (fn previous => with_record_paths store prior (fn paths =>
            if List.all CheckpointStorage.file_exists paths then
              (write_index path generation
                 (SOME (inputs {edit_goal_differences = NONE, edit_scan_failures = NONE} spec_text spec (#deps previous))) prior;
               SOME prior)
            else NONE)) (#inputs prior)))
    in
      case new_generation slot generation replace of
          NONE => true
        | SOME NONE => false
        | SOME (SOME prior) => (trace_declarations generation prior; true)
    end

  fun write (slot as {store, path} : slot)
            {generation, carry_previous, edit_base, attempt, inputs, context_use, action : Base.theory_action, base_state, source, source_hash, context_paths, resumed,
             resume_before, prefix_complete, declaration_ends, theorem_checkpoints, evidence : evidence, points,
             deps_output_key, heap_key, timeouts, preload_family} =
    let
      val family = TheoryActions.probe_family (#deps_key action) source_hash
      val directory = Path.concat (store, family)
      val runtime = getOpt (Option.map (#runtime o #spec_parts) inputs, ProofSetup.runtime_identity ())
      val {declarations, context_parents, ...} = evidence
      fun matches_prior runtime (prior : record) =
        matches_request prior heap_key runtime andalso
        #deps_key prior = #deps_key action andalso #deps_output_key prior = deps_output_key
      fun context use ({start, boundary, prefix, state, files, modules} : TheoryActions.context_reference) =
        {start = start, boundary = boundary, prefix = prefix_key action prefix, reference = state, id = state,
         deps_key = #deps_key action, deps_output_key = deps_output_key, files = files,
         modules = NewModules modules, kind = Context timeouts, context_use = use,
         parents = valOf (Binarymap.peek (context_parents, start))} : state
      fun publish previous =
        let
          val _ = Base.ensure_dir directory
          val publish_chain = TheoryActions.checkpoint_publisher store family base_state
          val completed = List.filter (fn {start, ...} => isSome (Binarymap.peek (context_parents, start))) context_paths
          val ancestry = TheoryActions.resume_ancestry resumed
          val fresh = map (context context_use) (TheoryActions.store_checked_contexts store family publish_chain source ancestry completed)
          val fresh_boundaries = Redblackset.addList (Redblackset.empty Int.compare, map #boundary fresh)
          fun carried (prior as {family = previous, source_hash = origin, ...} : record) =
            CheckpointStorage.with_store_family_lease store previous (fn () =>
              let
                val remaining_ends = List.filter (fn boundary =>
                  not (Redblackset.member (fresh_boundaries, boundary))) declaration_ends
                val allow_edited = origin = source_hash orelse
                  (case edit_base of SOME base => origin = base | NONE => carry_previous)
                val valid = matching_contexts allow_edited store prior {action = action, source = source,
                      first_changed = size source, deps_output_key = deps_output_key, heap_key = heap_key,
                      declaration_ends = remaining_ends, requested_timeouts = timeouts}
                val prior_points =
                  if matches_prior (ProofSetup.runtime_identity ()) prior
                  then carry_failed_steps allow_edited store previous (#points prior) action theorem_checkpoints timeouts points evidence
                  else []
                fun carried_use (Portable sources) =
                      if origin = source_hash then Portable sources else EditOnly sources
                  | carried_use use = use
                fun transfer copy ({start, boundary, prefix, kind, deps_key, deps_output_key, parents, modules,
                                    files, reference, id, context_use} : state) : state option =
                  let val (reference, files) = copy (reference, files)
                  in SOME {start = start, boundary = boundary, prefix = prefix, kind = kind, deps_key = deps_key,
                           deps_output_key = deps_output_key, parents = parents, modules = modules,
                           files = files, reference = reference, id = id, context_use = carried_use context_use} end
                  handle CheckpointStorage.UnusableState _ => NONE
                fun copy_context (_, files) =
                  let
                    val (sidecars, states) = List.partition (String.isSuffix ".ok" o #1) files
                    val chain = map (TheoryActions.store_path store previous o #2) states
                    val shas = map Path.file (publish_chain chain)
                    val _ = List.app (TheoryActions.carry_checked_blob store previous family o #2) sidecars
                  in (hd shas, ListPair.zipEq (map #1 states, shas) @ sidecars) end
                fun copy_point (reference, _) =
                  let val shas = TheoryActions.carry_probe_generation store previous family publish_chain reference
                  in (reference, map (fn sha => ("state", sha)) shas) end
                fun keep_current () =
                  let
                    val checked = ref (Redblackset.empty String.compare)
                    fun check (name, sha) =
                      if String.isSuffix ".ok" name orelse Redblackset.member (!checked, sha) then ()
                      else
                        (ignore (CheckpointStorage.state_parent (TheoryActions.store_path store family sha));
                         checked := Redblackset.add (!checked, sha))
                    fun readable (state : state) =
                      (List.app check (#files state); true)
                      handle CheckpointStorage.UnusableState _ => false
                  in (List.filter readable valid, List.filter readable prior_points) end
              in
                if previous = family then keep_current ()
                else (List.mapPartial (transfer copy_context) valid, List.mapPartial (transfer copy_point) prior_points)
              end)
          val (carried_contexts, carried_points) = Option.getOpt (Option.map carried previous, ([], []))
          val contexts = fresh @ carried_contexts
          val points = points @ carried_points
          val kept = Redblackset.addList (Redblackset.empty Int.compare, map #start contexts)
          val updated = Redblackset.addList (Redblackset.empty Int.compare, map #start declarations)
          val ends = Redblackset.addList (Redblackset.empty Int.compare, declaration_ends)
          val prefix_rows =
            case previous of
                SOME prior =>
                  if matches_prior runtime prior then
                    List.filter (fn (d : declaration) => #finished d andalso
                      #boundary d <= resume_before andalso Redblackset.member (ends, #boundary d) andalso
                      not (Redblackset.member (updated, #start d))) (#declarations prior)
                  else []
              | NONE => []
          val hashes = HolbuildHash.prefix_sha256s source (map #boundary prefix_rows @ map #boundary declarations)
          val prefix_hashes = List.take (hashes, length prefix_rows)
          val declaration_hashes = List.drop (hashes, length prefix_rows)
          fun declaration start boundary elapsed_us finished prefix timing_complete : declaration =
            {start = start, boundary = boundary, elapsed_us = elapsed_us, finished = finished,
             prefix = prefix, kept = Redblackset.member (kept, start), timing_complete = timing_complete}
          val prefix_rows = List.mapPartial (fn (d, hash) =>
            if #prefix d = prefix_key action hash
            then SOME (declaration (#start d) (#boundary d) (#elapsed_us d) (#finished d) (#prefix d) (#timing_complete d))
            else NONE)
            (ListPair.zipEq (prefix_rows, prefix_hashes))
          val declaration_rows = ListPair.mapEq (fn ({start, boundary, elapsed_us, finished}, hash) =>
            declaration start boundary elapsed_us finished (prefix_key action hash)
              (prefix_complete orelse start <> resume_before))
            (declarations, declaration_hashes)
          val complete = prefix_complete andalso List.all #timing_complete prefix_rows
          val record =
            {input_key = #input_key action, attempt = attempt, source_hash = source_hash, family = family, inputs = inputs, runtime = runtime,
             deps_key = #deps_key action, deps_output_key = deps_output_key, heap_key = SOME heap_key,
             preload_family = preload_family, contexts = contexts, points = points,
             prefix_complete = complete, declarations = prefix_rows @ declaration_rows}
        in
          write_index path generation inputs record;
          TheoryActions.touch_dir directory;
          record
        end
      val record = CheckpointStorage.with_store_family_lease store family
        (fn () => new_generation slot generation
          (fn () => publish (if carry_previous then read slot else NONE)))
    in
      Option.app (trace_declarations generation) record;
      record
    end handle CheckpointStorage.UnusableState msg => raise Base.Error msg
end

datatype heap_scope = OrdinaryHeap | SourceHeap of
  {script : HolbuildCallSource.script, captured : HolbuildCallSource.t option}

type shared_context =
  {store : string, checkpoint_root : string, heap_key : string, index_key : string, record_key : string,
   standalone_key : string, prefix_hint : string,
   base_state : string, deps_key : string, deps_loaded : string, requested_timeout : real option,
   candidates : shared_candidate list, module_store : string, modules : bool, heap_only : bool,
   theory : string, scope : heap_scope}

fun shared_heap_line what theory heap_key result =
  HolbuildStatus.message_stdout
    (String.concat ["holbuild shared-heap ", what, " theory=", theory, " heap=", heap_key, " result=", result, "\n"])

(* The deps-only mode excludes script checkpoints, which may contain state outside their keys. *)
fun shared_context scope heap_only checkout cache checkpoint_root tc root policy (action : Base.theory_action) checkpoints
    : shared_context =
  let
    val base = TheoryActions.action_checkpoint_base checkpoint_root action
    val ordinary_key = shared_heap_key tc root action
    val heap_key = case scope of OrdinaryHeap => ordinary_key
      | SourceHeap _ => source_heap_key ordinary_key action
    val index_key = shared_index_key heap_key action
  in
    {store = CheckpointStorage.share_store cache, checkpoint_root = checkpoint_root,
     heap_key = heap_key, index_key = index_key, record_key = CheckpointStorage.local_record_key index_key checkout,
     standalone_key = shared_standalone_key heap_key action,
     prefix_hint = prefix_hint_path (CheckpointStorage.share_store cache) checkout action,
     base_state = FS.fullPath (HolbuildToolchain.base_state tc),
     deps_key = #deps_key action,
     deps_loaded = CheckpointStorage.deps_loaded_path base (#deps_key action),
     requested_timeout = ProofSetup.tactic_timeout policy,
     candidates = if heap_only then [] else shared_candidates policy base checkpoints,
     module_store = Base.module_store tc, modules = module_writer_supported tc, heap_only = heap_only,
     theory = #package action ^ ":" ^ #logical action, scope = scope}
  end

fun heap_source store script text =
  let
    val encoded = valOf (KV.find "source-ref" (KV.lines text))
    val source = HolbuildCallSource.decode encoded
    val (digest, _) = shared_manifest_file "source" (shared_manifest_entries text)
  in
    if HolbuildCallSource.matches_identity script source andalso digest = HolbuildCallSource.digest source
    then (ignore (HolbuildCallSource.path store source); SOME source)
    else NONE
  end
  handle Option => NONE | Base.Error _ => NONE | HolbuildCallSource.Unavailable => NONE | OS.SysErr _ => NONE

fun checkpoint_sources scope entries =
  let
    val sources = shared_manifest_files "call-source" (fn (digest, encoded) =>
      let val source = HolbuildCallSource.decode encoded
      in if HolbuildCallSource.digest source = digest then source else raise HolbuildCallSource.Unavailable end) entries
  in
    case scope of
        OrdinaryHeap => if null sources then [] else raise HolbuildCallSource.Unavailable
      | SourceHeap {script, ...} =>
          if not (null sources) andalso List.all (HolbuildCallSource.matches_identity script) sources
          then sources else raise HolbuildCallSource.Unavailable
  end

fun heap_parent_ok base_state heap =
  case TheoryActions.saved_parent heap of
      SOME parent => (FS.fullPath parent = base_state handle OS.SysErr _ => false)
    | NONE => false

fun shared_heap_parent_ok ({deps_loaded, base_state, ...} : shared_context) = heap_parent_ok base_state deps_loaded

fun standalone_failed_prefix direct_only ({heap_only, base_state, candidates, ...} : shared_context) =
  if heap_only then NONE
  else List.find (fn c => #kind c = "failed_prefix" andalso CheckpointStorage.checkpoint_exists (#path c) andalso
                           #accepts c () andalso (not direct_only orelse heap_parent_ok base_state (#path c))) candidates

fun staged_heap_dir store heap_key = TheoryActions.store_path store heap_key "pending"

fun has_source_prefix remote (ctx : shared_context) =
  let
    val {candidates, store, heap_key, index_key, standalone_key, record_key, ...} = ctx
    fun candidate c = List.exists (fn key => key = shared_candidate_key heap_key c)
    fun standalone () =
      case HolbuildRemoteCache.get_action remote standalone_key of
          NONE => false
        | SOME text => List.exists (fn (c : shared_candidate) =>
            #kind c = "failed_prefix" andalso SOME (#key c) = KV.find "key" (KV.lines text)) candidates
    fun staged marker =
      case String.tokens Char.isSpace (Base.read_text marker) of
          [heap, _] =>
            if not (WorkerInputs.sha256_text heap) then false
            else
              let val key = KV.find "key" (KV.lines (Base.read_text (local_record_path store heap record_key)))
              in List.exists (fn (c : shared_candidate) => SOME (#key c) = key) candidates end
        | _ => false
      handle IO.Io _ => false | OS.SysErr _ => false
  in
    not (null candidates) andalso
    (case read_shared_index (fn read => read ()) remote index_key of
         SOME keys => List.exists (fn c => candidate c keys) candidates
       | NONE => false)
    orelse standalone () orelse
    List.exists staged (CheckpointStorage.children (staged_heap_dir store heap_key))
  end

fun local_heap_modules_present store heap =
  List.all (fn (id, path) => TheoryActions.store_module_file store path andalso TheoryActions.module_file_id path = SOME id)
           (TheoryActions.saved_module_ids heap)

fun plain_heap path = Posix.FileSys.ST.isReg (Posix.FileSys.lstat path) handle OS.SysErr _ => false

fun with_verified_deps_heap {deps_loaded, base_state, module_store, sha} file install =
  let
    val tmp = TheoryActions.store_temp file
    fun verify () =
      if not (plain_heap deps_loaded) then NONE
      else
        (Base.copy_binary deps_loaded tmp;
         if HolbuildHash.file_sha256 tmp = sha andalso heap_parent_ok base_state tmp andalso
            local_heap_modules_present module_store tmp
         then SOME (install tmp)
         else NONE)
  in
    (verify () before Base.remove_file tmp) handle e => (Base.remove_file tmp; raise e)
  end

fun retain_checked_deps_heap verified location {deps_loaded, source, deps_key, base_state, module_store, sha, placed} =
  let
    fun matches () = plain_heap source andalso HolbuildHash.file_sha256 source = sha
  in
    ProofSetup.deps_checkpoint_exists deps_loaded deps_key andalso
    (case location of
         SOME {store, heap, stored} =>
           CheckpointStorage.with_store_family_lease store heap (fn () =>
             if isSome placed andalso CheckpointStorage.file_id stored = placed then matches ()
             else
               isSome (with_verified_deps_heap {deps_loaded = source, base_state = base_state,
                         module_store = module_store, sha = sha} stored
                         (fn tmp => (verified tmp; Base.rename_replace {old = tmp, new = stored}))))
       | NONE => matches ())
  end

(* The parent snapshots and checks the child's heap before trusting it.
   Lease the marker and verified bytes through publication and sibling restore, including across mounts. *)
fun stage_deps_heap ({store, heap_key, deps_key, deps_loaded, base_state, module_store, ...} : shared_context) attempt =
  case (!TheoryActions.captured_deps_heap, !TheoryActions.captured_heap_modules) of
      (SOME sha, SOME _) =>
        if not (ProofSetup.deps_checkpoint_exists deps_loaded deps_key) then NONE
        else
          let
            val _ = CheckpointStorage.lease_store_family store heap_key
            val _ = CheckpointStorage.lease_store_family store sha
            val file = TheoryActions.store_path store sha sha
            val marker = Path.concat (staged_heap_dir store heap_key, attempt)
            fun stage tmp =
              (Base.rename_replace {old = tmp, new = file};
               Base.write_text marker (sha ^ " " ^ LargeInt.toString (Time.toSeconds (Time.now ())) ^ "\n");
               ({file = file, sha = sha}, fn () => Base.remove_file marker))
          in
            with_verified_deps_heap {deps_loaded = deps_loaded, base_state = base_state,
              module_store = module_store, sha = sha} file stage
          end
    | _ => NONE

fun tree_relative root path =
  if String.isPrefix (root ^ "/") path then SOME (String.extract(path, size root + 1, NONE)) else NONE

fun tree_path root rel =
  if rel = "" orelse WorkerInputs.escapes rel then raise Base.Error ("shared checkpoint path leaves the checkpoint tree: " ^ rel)
  else Path.concat(root, rel)

fun prefix_preload acquire_record store checkout checkpoint_root tc (action : Base.theory_action) =
  let
    fun pair [a, b] = (a, b) | pair _ = raise TheoryCache.PreloadUnavailable
    fun only [a] = a | only _ = raise TheoryCache.PreloadUnavailable
    val (heap, key) = pair (String.tokens Char.isSpace (Base.read_text (prefix_hint_path store checkout action)))
    val _ = if WorkerInputs.sha256_text heap andalso WorkerInputs.sha256_text key then () else raise TheoryCache.PreloadUnavailable
    val _ = if CheckpointStorage.try_lease_store_family store heap then () else raise TheoryCache.PreloadUnavailable
    val record =
      valOf (with_record_range acquire_record (local_record_lock_path store heap key)
               0 Posix.IO.F_RDLCK false (fn () => Base.read_text (local_record_path store heap key)))
    val lines = KV.lines record
    fun field name = valOf (KV.find name lines)
    val deps_key = field "deps"
    val _ = if WorkerInputs.sha256_text deps_key andalso
               prefix_record_matches lines {theory = #package action ^ ":" ^ #logical action,
                                            deps = deps_key, root = checkpoint_root, heap = heap}
            then () else raise TheoryCache.PreloadUnavailable
    val (start, tactic) = pair (String.tokens Char.isSpace (field "proof_span"))
    val (start, tactic) = (valOf (ProofSetup.strict_nonnegative_int start), valOf (ProofSetup.strict_nonnegative_int tactic))
    val entries = shared_manifest_entries record
    val ok = only (List.mapPartial (fn ("sidecar", sha, ".ok") => SOME sha | _ => NONE) entries)
    val base = TheoryActions.action_checkpoint_base checkpoint_root action
    val deps = CheckpointStorage.deps_loaded_path base deps_key
    val theory_root = CheckpointStorage.theorem_checkpoints_for_deps_root base deps_key
    fun state_path rel =
      let val path = tree_path checkpoint_root rel
      in if String.isPrefix (theory_root ^ "/") path andalso String.isSuffix ".save" path
         then path else raise TheoryCache.PreloadUnavailable end
    fun state (sha, rel) = (state_path rel, sha)
    val leaf = only (shared_manifest_files "leaf" state entries)
    val spine = shared_manifest_files "spine" state entries
    val states = (deps, heap) :: spine @ [leaf]
    fun blob sha = TheoryActions.store_path store heap sha
    fun place (path, sha) =
      let val saved = blob sha
      in
        if not (CheckpointStorage.file_exists saved) orelse CheckpointStorage.path_exists path
        then raise TheoryCache.PreloadUnavailable
        else (Base.ensure_parent path; TheoryActions.place_state saved path)
             handle e => (Base.remove_file path; raise e)
      end
    val placed = ref []
    fun discard () = List.app (Base.remove_file o #1) (!placed)
    val _ = (List.app (fn state => (place state; placed := state :: !placed)) states;
             if heap_parent_ok (FS.fullPath (HolbuildToolchain.base_state tc)) deps
             then () else raise TheoryCache.PreloadUnavailable)
            handle e => (discard (); raise e)
    val prefix_ok = KV.lines (Base.read_text (blob ok)) handle e => (discard (); raise e)
    fun predict source =
      let val (pre, header) = HolbuildHash.file_prefix_parts_sha256 source start tactic
      in
        if KV.find "pre_theorem_key" prefix_ok =
             SOME (ProofSetup.script_prefix_key (#inputs_key action) (ProofSetup.nondefault_source_name action) pre) andalso
           KV.find "header_key" prefix_ok = SOME header
        then (#1 leaf, "prefix") else (deps, "deps")
      end handle Subscript => (deps, "deps")
  in
    SOME {states = states, predict = predict}
  end
  handle _ => NONE

type shared_restore =
  {heap : string option, files : (string * string) list, stale : string list, missing : string list,
   poisoned : string option, entry : string option,
   prefix : {key : string, entries : shared_manifest_entry list} option,
   sources : HolbuildCallSource.t list, staged : bool}

val nothing_restored : shared_restore =
  {heap = NONE, files = [], stale = [], missing = [], poisoned = NONE, entry = NONE, prefix = NONE,
   sources = [], staged = false}

datatype heap_module_state = ModuleMatches | ModuleWrong | ModulePoisoned

(* With resumes off, only restore the heap so a linked checkpoint cannot block a fresh save. *)
fun restore_shared_checkpoints_with_preload keep stop preload_start acquire_record remote (ctx as {store, checkpoint_root, heap_key, index_key, standalone_key, base_state,
                                              deps_key, deps_loaded, module_store,
                                              requested_timeout, candidates, theory, scope, ...} : shared_context) resumes
                               last_host record_read_only fetch_modules declines =
  let
    val lookup = ref "miss"
    val stale = ref ([] : string list)
    val missing = ref ([] : string list)
    val heap_entry = ref (NONE : string option)
    val heap_rechecked = ref false
    val poisoned = ref (NONE : string option)
    val restored_prefix = ref (NONE : {key : string, entries : shared_manifest_entry list} option)
    val restored_sources = ref ([] : HolbuildCallSource.t list)
    val refused = ref ([] : string list)
    fun was_refused key = List.exists (fn k => k = key) (!refused)
    (* Stale, so a fresh failure of this proof replaces the entry. *)
    fun refuse_repeated_timeout key =
      (refused := key :: !refused; stale := key :: !stale; add_restore_step "rstrepeatn" 1;
       HolbuildStatus.message_stdout
         ("holbuild resume: not resuming shared failed_prefix checkpoint " ^ key ^
          ": this proof already timed out from it\n"))
    exception RefreshHeap of string option
    fun remote_read f = (add_restore_step "rstgetn" 1; f ())
    fun missing_blob key sha =
      (Base.warn ("the cache lost blob " ^ sha ^ " of shared entry " ^ key);
       stale := key :: !stale; missing := sha :: !missing)
    val no_files = {heap = NONE, files = []}
    fun wipe () = (stop (); CheckpointStorage.remove_checkpoint_tree false checkpoint_root)
    fun place heap (sha, dst) =
      if keep (dst, sha) then (Stats.local_hits Stats.Blob 1; add_restore_step "rsthitn" 1)
      else place_shared_blob remote store heap {sha = sha, dst = dst, save = true}
    (* States are replaced on save. Failed-prefix .meta and .prefix are written in place and must be copied. *)
    fun place_sidecar heap (sha, dst) = place_shared_blob remote store heap {sha = sha, dst = dst, save = false}
    fun heap_placed heap =
      (Base.write_text (Base.checkpoint_ok_path deps_loaded) (ProofSetup.deps_checkpoint_ok_text deps_key);
       TheoryActions.touch_dir (Path.concat(store, heap)))
    fun place_heap heap = (place heap (heap, deps_loaded); heap_placed heap)
    val heap_modules = ref (Redblackmap.mkDict String.compare : (string, string) Redblackmap.dict)
    fun add_digest (("module", sha, file), digests) =
          if not (TheoryActions.heap_module_name file) then digests
          else
            (case Redblackmap.peek (digests, file) of
                 NONE => Redblackmap.insert (digests, file, sha)
               | SOME old => if old = sha then digests
                             else raise Base.Error ("conflicting theory module digests for " ^ file))
      | add_digest (_, digests) = digests
    fun digest path =
      if Path.dir path = module_store then Redblackmap.peek (!heap_modules, Path.file path) else NONE
    fun sha256 path = (add_restore_step "rstmodhashn" 1; Stats.timed Stats.Hash (fn () => HolbuildHash.file_sha256 path))
    val inspect = HolbuildModuleVerification.inspect_with_stamp
      {store = module_store, read_id = HolbuildModuleVerification.read_id, read_sha256 = sha256}
    val changed_since_preload = ref false
    (* A private link rules out replacement between reading a module's digest and ID. *)
    fun module_state (id, path) =
      case digest path of
          NONE => ModuleWrong
        | SOME sha =>
            let
              fun observed NONE = ModuleWrong
                | observed (SOME {sha256, id = found}) =
                    if sha256 <> sha then ModuleWrong
                    else case found of SOME other => if other = id then ModuleMatches else ModulePoisoned
                                     | NONE => ModuleMatches
              fun confirm () =
                let val link = TheoryActions.store_temp path
                in
                  (Posix.FileSys.link {old = path, new = link};
                   observed (HolbuildModuleVerification.read_uncached sha256 link) before Base.remove_file link)
                  handle e => (Base.remove_file link; raise e)
                end
            in
              case inspect (Path.file path) of
                  NONE => ModuleWrong
                | SOME (stamp, value) =>
                    (Option.app (fn start =>
                       if HolbuildStatCache.racy_at start stamp then changed_since_preload := true else ()) preload_start;
                     case observed (SOME value) of ModulePoisoned => confirm () | state => state)
            end
            handle OS.SysErr _ => ModuleWrong | IO.Io _ => ModuleWrong
    fun module_states modules = Stats.modules (fn () =>
      let val checks = map (fn module => (module, ref ModuleWrong)) modules
      in
        restore_step "rstmodhash" (fn () =>
          Scheduling.transfer_all (fn (module, state) => state := module_state module) checks);
        map (fn (module, state) => (module, !state)) checks
      end)
    fun in_state state checks = List.mapPartial (fn (module, s) => if s = state then SOME module else NONE) checks
    val modules_ok = ref (NONE : bool option)
    fun drop_heap why module =
      (poisoned := !heap_entry; add_restore_step "rstmoddropn" 1; Base.warn (why ^ ": " ^ module); false)
    fun drop_poisoned module =
      drop_heap "the shared deps-loaded heap's entry names a theory module of another id" module
    (* Recheck the heap entry once before rejecting it for a module mismatch. *)
    fun refresh_heap_on_mismatch checks =
      if !heap_rechecked orelse List.all (fn (_, state) => state = ModuleMatches) checks then ()
      else
        let
          val fresh = restore_step "rstprobe" (fn () =>
            Stats.retry (fn () =>
              HolbuildRemoteCache.required (fn () => remote_read (fn () => read_heap_entry remote heap_key))))
          val _ = heap_rechecked := true
        in
          if fresh = !heap_entry then () else raise RefreshHeap fresh
        end
    fun heap_modules_ok () =
      case !modules_ok of
          SOME ok => ok
        | NONE =>
            let
              val checks = module_states (TheoryActions.saved_module_ids deps_loaded)
              val _ = if !changed_since_preload orelse List.exists (fn (_, state) => state <> ModuleMatches) checks
                      then stop () else ()
              val _ = refresh_heap_on_mismatch checks
              val poisoned = in_state ModulePoisoned checks
              val wrong = in_state ModuleWrong checks
              val _ = Stats.modules (fn () => Stats.local_hits Stats.Module (length checks - length poisoned - length wrong))
              val ok =
                case (poisoned, wrong) of
                    ((_, path) :: _, _) => drop_poisoned path
                  | ([], []) => true
                  | ([], wrong) =>
                      let
                        fun want (id, path) = Option.map (fn sha => (sha, Path.file path, id)) (digest path)
                        val {other_ids, lost, blocked} =
                          restore_step "rstmodfetch" (fn () => Stats.modules (fn () => fetch_modules (List.mapPartial want wrong)))
                        val _ =
                          List.app (fn sha => Base.warn ("the cache lost blob " ^ sha ^ " of shared entry " ^ heap_key))
                                   lost
                        val rechecked = module_states wrong
                        val still = in_state ModuleWrong rechecked
                        val blocked_files = Redblackset.addList (Redblackset.empty String.compare, blocked)
                        val missing = List.find (fn (_, path) =>
                          not (Redblackset.member (blocked_files, Path.file path))) still
                        val poisoned = in_state ModulePoisoned rechecked
                        val fetched = length wrong - length still - length poisoned
                      in
                        add_restore_step "rstmodn" (LargeInt.fromInt fetched);
                        case (other_ids, poisoned, missing) of
                            (file :: _, _, _) => drop_poisoned file
                          | ([], (_, path) :: _, _) => drop_poisoned path
                          | ([], [], NONE) => null still
                          | ([], [], SOME (_, path)) =>
                              drop_heap "the shared deps-loaded heap needs a missing or unverifiable theory module" path
                      end
            in
              modules_ok := SOME ok;
              ok
            end
    fun modules_given_up () = !modules_ok = SOME false
    fun is_base_state path = (FS.fullPath path = base_state handle OS.SysErr _ => false)
    fun chain_ok heap paths =
      case paths of
          [] => true
        | [last] =>
            (case (heap, TheoryActions.saved_parent last) of
                 (SOME _, parent) => parent = SOME deps_loaded
               | (NONE, SOME parent) => is_base_state parent
               | (NONE, NONE) => false)
        | p :: (rest as q :: _) => TheoryActions.saved_parent p = SOME q andalso chain_ok heap rest
    val candidate_key = shared_candidate_key heap_key
    fun restore_chain key heap (c : shared_candidate) entries =
      let
        val sources = checkpoint_sources scope entries
        val (leaf, leaf_rel) = shared_manifest_file "leaf" entries
        val _ = if tree_path checkpoint_root leaf_rel = #path c then ()
                else raise Base.Error "shared checkpoint manifest names another checkpoint"
        val spine = shared_manifest_files "spine" (fn (sha, rel) => (sha, tree_path checkpoint_root rel)) entries
        (* Keep the spine's records in case HOL rejects the leaf and resumes from an ancestor. *)
        fun spine_sidecar (sha, rel) =
          let val path = tree_path checkpoint_root rel
          in
            if List.exists (fn (_, p) => List.exists (fn suffix => path = p ^ suffix) shared_sidecar_suffixes) spine
            then (sha, path)
            else raise Base.Error ("unexpected shared checkpoint sidecar " ^ rel)
          end
        val spine_sidecars = shared_manifest_files "spine-sidecar" spine_sidecar entries
        val sidecars =
          shared_manifest_files "sidecar"
            (fn (sha, suffix) =>
              if List.exists (fn s => s = suffix) (#sidecars c) then (sha, #path c ^ suffix)
              else raise Base.Error ("unexpected shared checkpoint sidecar " ^ suffix))
            entries
        val family = case (heap, spine) of
                         (SOME heap, _) => heap
                       | (NONE, (bottom, _) :: _) => bottom
                       | (NONE, []) => leaf
        val heap_files = case heap of SOME heap => [(heap, deps_loaded)] | NONE => []
        val restored = heap_files @ spine @ spine_sidecars @ ((leaf, #path c) :: sidecars)
      in
        (* Check the timeout before fetching the chain. *)
        (restore_step "rstplace" (fn () => List.app (place_sidecar family) sidecars);
        if not (ProofSetup.checkpoint_timeout_satisfies requested_timeout (#path c)) then (wipe (); NONE)
        else if #repeats_timeout c () then (refuse_repeated_timeout key; wipe (); NONE)
        else
          (restore_step "rstplace" (fn () =>
             (Scheduling.transfer_all (fn (placer, file) => placer family file)
                (map (fn file => (place, file)) (heap_files @ spine @ [(leaf, #path c)]) @
                 map (fn f => (place_sidecar, f)) spine_sidecars);
              Option.app heap_placed heap));
           if (not (Option.isSome heap) orelse shared_heap_parent_ok ctx andalso heap_modules_ok ()) andalso
              chain_ok heap (#path c :: rev (map #2 spine)) andalso #accepts c () then
             (HolbuildStatus.message_stdout
                ("restored shared " ^ (if Option.isSome heap then "" else "standalone ") ^ #kind c ^
                 " checkpoint " ^ leaf_rel ^ "\n");
              HolbuildStatus.message_stdout
                ("holbuild resume: selected shared " ^ #kind c ^ " checkpoint " ^ key ^ "\n");
              restored_sources := sources;
              if Option.isSome heap andalso #kind c = "failed_prefix" then
                restored_prefix := SOME {key = #key c, entries = entries}
              else ();
              SOME {heap = heap, files = map (fn (sha, path) => (path, sha)) restored})
           else (Base.warn ("shared checkpoint failed validation: " ^ leaf_rel); wipe (); NONE)))
      end
    fun restore_entry key restore =
      restore ()
      handle e as RefreshHeap _ => raise e
           | MissingSharedBlob sha => (missing_blob key sha; wipe (); NONE)
           | e => (Base.warn ("could not restore shared checkpoint: " ^ General.exnMessage e);
                   wipe (); NONE)
    fun counting_rejection kind key restored =
      case restored of
          NONE => if was_refused key then NONE else
            (add_restore_step "rstrejectn" 1;
             HolbuildStatus.message_stdout
               ("holbuild resume: rejected shared " ^ kind ^ " checkpoint " ^ key ^ "\n");
             NONE)
        | SOME _ => restored
    fun try_candidate published_heap (c : shared_candidate, fetched) =
      case fetched of
          NONE => NONE
        | SOME action =>
          if modules_given_up () then NONE
          else
            let
              val restored =
                restore_entry (candidate_key c) (fn () =>
                  let
                    fun on_published {blobs = _, manifest} =
                      #1 (shared_manifest_file "heap" (shared_manifest_entries manifest)) = published_heap
                    (* Revalidate before rejecting a manifest chained to a heap the cache has replaced. *)
                    val current =
                      if on_published action then SOME action
                      else Stats.retry (fn () => remote_read (fn () => HolbuildRemoteCache.revalidating (fn () =>
                             HolbuildRemoteCache.fetch_action remote (candidate_key c))))
                  in
                    case current of
                        SOME found =>
                          if not (on_published found) then NONE
                          else restore_chain (candidate_key c) (SOME published_heap) c
                                 (shared_manifest_entries (HolbuildRemoteCache.remember_action remote found))
                      | NONE => NONE
                  end)
            in
              if modules_given_up () then NONE else counting_rejection (#kind c) (candidate_key c) restored
            end
    fun try_standalone () =
      case restore_step "rstprobe" (fn () =>
             remote_read (fn () => HolbuildRemoteCache.revalidating (fn () =>
               HolbuildRemoteCache.fetch_action remote standalone_key))) of
          NONE => NONE
        | SOME action =>
            counting_rejection "standalone failed_prefix" standalone_key (restore_entry standalone_key (fn () =>
              let
                (* Remember blobs only for a prefix the action recognizes. *)
                val text = #manifest action
                val entries = shared_manifest_entries text
                val path = tree_path checkpoint_root (#2 (shared_manifest_file "leaf" entries))
                val key = KV.find "key" (KV.lines text)
              in
                case List.find (fn c => #kind c = "failed_prefix" andalso #path c = path andalso key = SOME (#key c))
                               candidates of
                    SOME c => (ignore (HolbuildRemoteCache.remember_action remote action);
                               restore_chain standalone_key NONE c entries)
                  | NONE => NONE
              end))
    (* Fetching in parallel leaves candidate order intact. Only tried manifests register blobs. *)
    fun first_window heap all_candidates =
      case List.filter (not o was_refused o candidate_key) all_candidates of
          [] => NONE
        | candidates => if modules_given_up () then NONE else
            let
              val n = Int.min (Scheduling.remote_probe_width, length candidates)
              val window = map (fn c => (c, ref NONE)) (List.take (candidates, n))
              val _ = restore_step "rstprobe" (fn () =>
                        ProofSetup.parallel_all n (fn (c, fetched) =>
                                          let
                                            val fetch = fn () =>
                                              HolbuildRemoteCache.fetch_action remote (candidate_key c)
                                          in
                                            fetched := remote_read (fn () =>
                                              if #kind c = "failed_prefix" then
                                                HolbuildRemoteCache.revalidating fetch
                                              else fetch ())
                                          end)
                                       window)
            in
              case TheoryCache.first_some (try_candidate heap) (map (fn (c, fetched) => (c, !fetched)) window) of
                  SOME restored => SOME restored
                | NONE => first_window heap (List.drop (candidates, n))
            end
    (* A missing index falls back to all candidates for older publishers. *)
    fun listed [] = ([], false)
      | listed candidates =
          let val count = Int.toString (length candidates)
          in
            case read_shared_index (fn read => restore_step "rstprobe" (fn () => remote_read read)) remote index_key of
                NONE =>
                  (add_restore_step "rstindexn" 0;
                   HolbuildStatus.message_stdout
                     ("no shared checkpoint index: probing all " ^ count ^ " candidates\n");
                   (candidates, false))
              | SOME keys =>
                  let
                    val _ = add_restore_step "rstindexn" 1
                    val published = Redblackset.addList (Redblackset.empty String.compare, keys)
                    val kept = List.filter (fn c => Redblackset.member (published, candidate_key c)) candidates
                  in
                    HolbuildStatus.message_stdout
                      ("shared checkpoint index lists " ^ Int.toString (length kept) ^ " of " ^ count ^
                       " candidates\n");
                    (kept, true)
                  end
          end
    fun try_heap heap =
      (restore_step "rstplace" (fn () => place_heap heap);
       if shared_heap_parent_ok ctx andalso ProofSetup.deps_checkpoint_exists deps_loaded deps_key andalso heap_modules_ok () then
         (HolbuildStatus.message_stdout "restored shared deps-loaded heap\n";
          {heap = SOME heap, files = [(deps_loaded, heap)]})
       else (lookup := "stale"; Base.warn "shared deps-loaded heap failed validation"; wipe (); no_files))
      handle e as RefreshHeap _ => raise e
           | MissingSharedBlob sha => (lookup := "stale"; missing_blob heap_key sha; wipe (); no_files)
           | e => (lookup := (case e of HolbuildRemoteCache.Unavailable _ => "unavailable" | _ => "stale");
                   Base.warn ("could not restore the shared heap: " ^ General.exnMessage e);
                   wipe (); no_files)
    fun resumable_standalone () =
      if resumes andalso not (#heap_only ctx) then try_standalone () else NONE
    fun or_standalone (restored as {files = [], ...}) =
          (case resumable_standalone () of
               SOME standalone => standalone
             | NONE => restored)
      | or_standalone restored = restored
    fun restore_record heap text =
      let
        val path = local_record_path store heap (#record_key ctx)
        (* Leave a refused record in place while an upload might be reading it. *)
        fun remove_refused heap text =
          ignore (with_record_range acquire_record (local_record_lock_path store heap (#record_key ctx))
            1 Posix.IO.F_WRLCK false (fn () =>
              under_lock (local_record_write_lock_path store heap (#record_key ctx)) (fn () =>
                remove_record_if_unchanged path text)))
        (* rstlocalrejwhy: identity (1), unknown key (2), failed restore (3). *)
        fun refuse key code why =
          (if record_read_only then add_restore_step "rstlocalrorejn" 1
           else (Option.app (remove_refused heap) text; add_restore_step "rstlocalrejn" 1);
           add_restore_step "rstlocalrejwhy" code;
           HolbuildStatus.message_stdout
             ("holbuild resume: refused local failed_prefix record " ^ key ^ ": " ^ why ^ "\n");
           NONE)
      in
        case text of
            NONE => (add_restore_step "rstlocalmissn" 1; NONE)
          | SOME text =>
              let
                val lines = KV.lines text
                fun field name = KV.find name lines
                val record_key = field "key"
                val key = getOpt (record_key, "?")
                val fits =
                  (case lines of header :: _ => header = local_record_header orelse header = local_staged_record_header
                               | [] => false) andalso
                  prefix_record_matches lines {theory = theory, deps = deps_key, root = checkpoint_root, heap = heap}
                val candidate =
                  if fits then List.find (fn c => #kind c = "failed_prefix" andalso SOME (#key c) = record_key)
                                         candidates
                  else NONE
              in
                case candidate of
                    NONE => if fits then refuse key 2 "not this action's" else refuse key 1 "not this action's"
                  | SOME c =>
                      let
                        val restored =
                          restore_chain (candidate_key c) (SOME heap) c (shared_manifest_entries text)
                          handle e as RefreshHeap _ => raise e
                               | e => (Base.warn ("could not restore the local failed prefix record: " ^
                                             General.exnMessage e);
                                       wipe (); NONE)
                      in
                        if modules_given_up () then NONE
                        else
                          case restored of
                              NONE => if was_refused (candidate_key c) then NONE
                                      else (wipe (); refuse key 3 "failed validation")
                            | SOME found =>
                                (TheoryActions.record_blobs := map #2 (List.filter (fn (_, sha) => sha <> heap) (#files found));
                                 TheoryActions.record_attempt := field "attempt";
                                 add_restore_step "rstlocaln" 1;
                                 HolbuildStatus.message_stdout
                                   ("holbuild resume: restored local failed_prefix record " ^ key ^ "\n");
                                 SOME found)
                      end
              end
      end
    fun try_record heap =
      let
        val _ = CheckpointStorage.lease_store_family store heap
        fun read () =
          let val text = SOME (Base.read_text (local_record_path store heap (#record_key ctx))) handle _ => NONE
          in TheoryActions.test_pause "HOLBUILD_TEST_PREFIX_SELECTED_PAUSE"; text end
        val text = Option.join (with_record_range acquire_record (local_record_lock_path store heap (#record_key ctx))
                     0 Posix.IO.F_RDLCK true read)
      in
        (* Keep the family's blobs pinned after releasing the selection lock. *)
        restore_record heap text
      end
      handle OS.SysErr _ => NONE | HolbuildFileLock.Error _ => NONE
    fun try_local_record heap =
      if last_host andalso resumes andalso not (#heap_only ctx) then try_record heap else NONE
    fun valid_scope text =
      case scope of
          OrdinaryHeap => not (isSome (KV.find "source-ref" (KV.lines text)))
        | SourceHeap {script, ...} =>
            (Base.ensure_dir store; isSome (heap_source store script text))
    fun restore_heap text =
      if not (valid_scope text) then (lookup := "stale"; no_files)
      else
      (heap_entry := SOME text;
       case (let val entries = shared_manifest_entries text
             in
               heap_modules := List.foldl add_digest (Redblackmap.mkDict String.compare) entries;
               SOME (#1 (shared_manifest_file "heap" entries))
             end
             handle e => (lookup := "stale";
                          Base.warn ("could not restore the shared heap: " ^ General.exnMessage e); NONE)) of
           NONE => no_files
         | SOME heap =>
             case try_local_record heap of
                 SOME restored => restored
               | NONE =>
             if modules_given_up () then (lookup := "stale"; no_files) else
             let
               fun given_up () = (lookup := "stale"; no_files)
               fun declined () = declines {key = heap_key, heap = heap, entry = text}
               fun deps_only () =
                 case scope of
                     OrdinaryHeap => try_heap heap
                   | SourceHeap _ =>
                       (* A marked check can publish its standalone prefix and dependency heap together. *)
                       (case resumable_standalone () of
                            SOME standalone => standalone
                          | NONE => try_heap heap)
               fun rest resumable =
                 case first_window heap resumable of
                     SOME restored => restored
                   | NONE => if modules_given_up () then given_up () else deps_only ()
               fun leading_prefixes (c :: cs) =
                     if #kind c = "failed_prefix"
                     then let val (prefixes, others) = leading_prefixes cs in (c :: prefixes, others) end
                     else ([], c :: cs)
                 | leading_prefixes [] = ([], [])
               (* An uncounted heap may be short. Try a leading failed prefix before deciding whether to decline. *)
               val short_listed =
                 if resumes andalso short_heap_entry (#modules ctx) (heap_entry_missing text)
                 then SOME (listed candidates) else NONE
               val (prefixes, others) =
                 case short_listed of
                     SOME (listed_candidates, true) => leading_prefixes listed_candidates
                   | SOME (listed_candidates, false) => ([], listed_candidates)
                   | NONE => ([], [])
             in
               if null prefixes then
                 if declined () then (lookup := "declined"; no_files)
                 else rest (if Option.isSome short_listed then others
                            else if resumes then #1 (listed candidates) else [])
               else
                 case first_window heap prefixes of
                     SOME restored => restored
                   | NONE =>
                       if modules_given_up () then given_up ()
                       else if declined () then (lookup := "declined"; no_files)
                       else rest others
             end)
      handle RefreshHeap fresh =>
        (wipe ();
         case fresh of
             NONE => (lookup := "stale"; no_files)
           | SOME text => restore_heap text)
    (* A sibling can resume from the staged heap while its upload is in flight. *)
    fun try_staged_heap () =
      let
        val dir = staged_heap_dir store heap_key
        fun restore heap =
          let
            val _ = CheckpointStorage.lease_store_family store heap
            val file = TheoryActions.store_path store heap heap
          in
            if not (CheckpointStorage.file_exists file andalso heap_parent_ok base_state file andalso
                    local_heap_modules_present module_store file) then NONE
            else
              let
                val _ = modules_ok := SOME true
                val restored = case (try_local_record heap, scope) of
                                   (SOME restored, _) => restored
                                 | (NONE, OrdinaryHeap) => try_heap heap
                                 | (NONE, SourceHeap _) => no_files
              in
                if Option.isSome (#heap restored) then
                  (lookup := "staged"; add_restore_step "rststagedn" 1; SOME restored)
                else (modules_ok := NONE; NONE)
              end
          end
        fun try_marker marker =
          (case String.tokens Char.isSpace (Base.read_text marker) of
               [heap, created] =>
                 (case LargeInt.fromString created of
                      SOME sec =>
                        if Time.toSeconds (Time.now ()) - sec >= LargeInt.fromInt shared_heap_upload_seconds
                        then (Base.remove_file marker; NONE)
                        else if WorkerInputs.sha256_text heap then restore heap else NONE
                    | NONE => NONE)
             | _ => NONE)
          handle e as WorkerInputs.ActionFailed _ => raise e
               | _ => (modules_ok := NONE; wipe (); NONE)
      in
        if not (CheckpointStorage.path_exists dir) then NONE
        else (CheckpointStorage.lease_store_family store heap_key;
              TheoryCache.first_some try_marker (List.filter (not o Base.has_suffix ".tmp") (CheckpointStorage.children dir)))
      end
      handle e as WorkerInputs.ActionFailed _ => raise e
           | _ => (modules_ok := NONE; wipe (); NONE)
    val initial =
      case restore_step "rstprobe" (fn () => remote_read (fn () => read_heap_entry remote heap_key)) of
          NONE =>
            (case restore_step "rststage" try_staged_heap of
                 SOME restored => restored
               | NONE =>
                 let
                   val (heap, verdict) = restore_step "rstwait" (fn () =>
                     await_shared_heap remote_read remote heap_key (Time.+ (Time.now (), shared_heap_wait)))
                   val _ = lookup := verdict
                 in
                   case heap of NONE => no_files | SOME entry => restore_heap entry
                 end)
        | SOME entry => (lookup := "hit"; restore_heap entry)
    val {heap, files} = or_standalone initial
    val entry = if isSome heap then !heap_entry else NONE
    val sources =
      case (scope, Option.isSome heap, null files) of
          (_, _, true) => []
        | (SourceHeap {script, ...}, true, false) =>
            (case Option.mapPartial (heap_source store script) entry of
                 SOME source => HolbuildCallSource.add source (!restored_sources)
               | NONE => !restored_sources)
        | _ => !restored_sources
  in
    shared_heap_line "lookup" theory heap_key (!lookup);
    {heap = heap, files = files, stale = !stale, missing = !missing, poisoned = !poisoned,
     entry = entry, sources = sources,
     prefix = if Option.isSome heap then !restored_prefix else NONE,
     staged = Option.isSome heap andalso !lookup = "staged"}
  end
  handle e as WorkerInputs.ActionFailed _ => raise e
       | e => (Base.warn ("shared checkpoint restore failed: " ^ General.exnMessage e);
               shared_heap_line "lookup" (#theory ctx) (#heap_key ctx)
                 (case e of HolbuildRemoteCache.Unavailable _ => "unavailable" | _ => "error");
               stop (); CheckpointStorage.remove_checkpoint_tree false (#checkpoint_root ctx); nothing_restored)

fun restore_source_preload check acquire remote fetch_modules
      (ctx as {store, scope, checkpoint_root, deps_loaded, deps_key, base_state, module_store, ...} : shared_context)
      (location as {stored, ...}) =
  let
    fun retain script =
      let
        val restored = restore_shared_checkpoints_with_preload (fn _ => false) (fn () => ()) NONE
          acquire remote ctx false false true fetch_modules (fn _ => false)
        val _ = check ()
        fun keep sha source =
          retain_checked_deps_heap (stamp_source_preload stored source sha) (SOME location)
            {deps_loaded = deps_loaded, source = FS.fullPath deps_loaded, deps_key = deps_key, base_state = base_state,
             module_store = module_store, sha = sha, placed = NONE}
      in
        case (#heap restored, Option.mapPartial (heap_source store script) (#entry restored)) of
            (SOME sha, SOME source) => keep sha source
          | _ => false
      end
    fun cleanup () = CheckpointStorage.remove_checkpoint_tree false checkpoint_root
  in
    case scope of
        OrdinaryHeap => false
      | SourceHeap {script, ...} => (retain script before cleanup ()) handle e => (cleanup (); raise e)
  end
  handle HolbuildCallSource.Unavailable => false | IO.Io _ => false | OS.SysErr _ => false | Base.Error _ => false

val restore_shared_checkpoints = restore_shared_checkpoints_with_preload (fn _ => false) (fn () => ()) NONE

fun owns_shared_heap_claim read remote heap_key text =
  HolbuildRemoteCache.required (fn () => read (fn () => read_shared_heap_claim remote (shared_heap_claim_key heap_key)))
  = SOME text

fun claim_shared_heap read remote heap_key owner =
  let
    val now = Time.toSeconds (Time.now ())
    val text = shared_heap_claim_text owner now
    fun claim_new () =
      case HolbuildRemoteCache.publish_action remote {key = shared_heap_claim_key heap_key, text = text} of
          HolbuildCacheBackend.Published => SOME text
        | _ => NONE
  in
    case read (fn () => read_shared_heap_claim remote (shared_heap_claim_key heap_key)) of
        SOME held => if shared_heap_claim_active owner now held then NONE else claim_new ()
      | NONE => claim_new ()
  end

fun release_shared_heap_claim read remote heap_key owner text =
  (if owns_shared_heap_claim read remote heap_key text
   then ignore (HolbuildRemoteCache.publish_action remote
                  {key = shared_heap_claim_key heap_key, text = shared_heap_claim_text owner 0})
   else ())
  handle HolbuildRemoteCache.Unavailable _ => ()

(* A passing build claims its fresh heap's upload before it answers, so a
   sibling claimed on its result waits for the heap rather than building it.
   The publish takes the claim over; the worker releases one left behind. *)
val held_heap_claim = ref (NONE : {heap_key : string, owner : string, text : string} option)

fun claim_heap_upload remote ({heap_key, deps_key, deps_loaded, ...} : shared_context) ({heap, ...} : shared_restore) =
  if not (Option.isSome (!TheoryActions.captured_deps_heap)) orelse !TheoryActions.captured_deps_heap = heap orelse
     not (ProofSetup.deps_checkpoint_exists deps_loaded deps_key) orelse
     Option.isSome (read_heap_entry remote heap_key)
  then ()
  else
    let val owner = HolbuildTempPath.new_token ()
    in
      held_heap_claim :=
        Option.map (fn text => {heap_key = heap_key, owner = owner, text = text})
          (claim_shared_heap (fn read => read ()) remote heap_key owner)
    end

fun release_heap_claim remote =
  case !held_heap_claim of
      NONE => ()
    | SOME {heap_key, owner, text} =>
        (held_heap_claim := NONE; release_shared_heap_claim (fn read => read ()) remote heap_key owner text)

(* Stage before answering a failed action. Order the later upload by its record lock. *)
datatype publish_mode = PublishNow | PublishEarly | PublishStandalone
                      | StageOnly of string * string option | PublishStaged of string
                      | PublishStagedHeap of {file : string, sha : string, attempt : string, prefix : bool}

fun publish_shared_checkpoints cancelled acquire_record remote (ctx as {store, checkpoint_root, heap_key, index_key, standalone_key, base_state,
                                              deps_key, deps_loaded, candidates, module_store, scope, ...} : shared_context)
                               ({heap = restored_heap, files = restored, stale, missing, poisoned, prefix, entry, ...} : shared_restore)
                               {sources : HolbuildCallSource.t list, commit_sources : HolbuildCallSource.t list -> unit}
                               (captured : {missing : int, cone : int, infer : string -> int option} option) failed mode =
  let
    val heap_verdict = ref "none"
    fun verdict v = heap_verdict := v
    fun member x xs = List.exists (fn y => y = x) xs
    fun remote_read f =
      (Mutex.lock TheoryActions.publish_remote_reads_mutex;
       TheoryActions.publish_remote_reads := !TheoryActions.publish_remote_reads + 1;
       Mutex.unlock TheoryActions.publish_remote_reads_mutex;
       f ())
    fun present key = not (member key stale) andalso Option.isSome (HolbuildRemoteCache.get_action remote key)
    val replaces_short =
      case captured of
          SOME {missing, cone, infer} =>
            let val min = module_writer_min_missing ()
            in
              if missing < min andalso cone >= min
              then short_heap_entry false o heap_entry_missing_with infer
              else fn _ => false
            end
        | NONE => fn _ => false
    (* A stale key can name a different heap by the time the publisher revalidates it. *)
    fun names_lost text =
      List.exists (fn (_, sha, _) => member sha missing) (shared_manifest_entries text) handle Base.Error _ => true
    fun heap_present () =
      let
        val lost = member heap_key stale
        fun read () = remote_read (fn () => read_heap_entry remote heap_key)
        val found =
          if Option.isSome poisoned then HolbuildRemoteCache.required read else read ()
      in
        case found of
            NONE => false
          | found as SOME text =>
              not (lost andalso names_lost text) andalso found <> poisoned andalso
              not (replaces_short text handle Base.Error _ => false)
      end
    (* A restored state still linked to the store keeps its old hash.
       Saving replaces the link, leaving the store blob immutable. *)
    fun linked path =
      let val st = Posix.FileSys.lstat path
      in Posix.FileSys.ST.isLink st orelse Posix.FileSys.ST.nlink st > 1 end
      handle OS.SysErr _ => false
    val hashes =
      ref (List.foldl (fn ((path, sha), dict) => if linked path then Redblackmap.insert (dict, path, sha) else dict)
                      (Redblackmap.mkDict String.compare) restored)
    fun hash path =
      case Redblackmap.peek (!hashes, path) of
          SOME sha => sha
        | NONE =>
            let val sha = HolbuildHash.file_sha256 path
            in hashes := Redblackmap.insert (!hashes, path, sha); sha end
    val uploaded = ref (Redblackset.empty String.compare)
    (* has_blob records references seen by this process, which can outlive the blobs themselves. *)
    val absent_blobs = ref missing
    val absent_mutex = Mutex.mutex ()
    fun needs_upload sha =
      not (Redblackset.member (!uploaded, sha) orelse
           HolbuildRemoteCache.has_blob remote sha andalso not (member sha (!absent_blobs)))
    fun put path sha =
      case HolbuildRemoteCache.publish_hashed_blob remote {hash = sha, src = path} of
          HolbuildCacheBackend.Published => ()
        | HolbuildCacheBackend.AlreadyPresent => ()
        | _ => raise Base.Error ("could not upload " ^ path)
    (* One failed transfer must not prevent manifests built from the other blobs. *)
    fun upload_all pairs =
      let
        val pending =
          #2 (List.foldl (fn ((path, sha), (seen, kept)) =>
                             if Redblackset.member (seen, sha) orelse not (needs_upload sha) then (seen, kept)
                             else (Redblackset.add (seen, sha), (path, sha, ref false) :: kept))
                         (Redblackset.empty String.compare, []) pairs)
        (* Only probe-confirmed blobs can be remembered without a PUT. *)
        fun confirm (path, sha, succeeded) =
          if member sha (!TheoryActions.record_blobs) andalso
             (HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.blob_confirmed remote sha)
              handle HolbuildRemoteCache.Unavailable _ => false)
          then
            (HolbuildRemoteCache.remember_blob remote {sha256 = sha, size = Position.toString (FS.fileSize path)};
             succeeded := true)
            handle OS.SysErr _ => ()
          else ()
        val _ = ProofSetup.parallel_all Scheduling.remote_probe_width confirm pending
        fun upload (path, sha, succeeded) =
          if !succeeded then ()
          else
            (put path sha; succeeded := true)
            handle e => Base.warn ("could not publish shared checkpoint blob " ^ path ^ ": " ^ General.exnMessage e)
      in
        Scheduling.transfer_all upload (rev pending);
        uploaded := Redblackset.addList
          (!uploaded, List.mapPartial (fn (_, sha, succeeded) => if !succeeded then SOME sha else NONE) pending)
      end
    (* The child controls the heap's module paths. Only files in the host's module store may be read. *)
    fun modules_ok heap_file =
      case List.find (not o TheoryActions.store_module_file module_store) (TheoryActions.saved_modules heap_file) of
          NONE => true
        | SOME path =>
            (Base.warn ("not publishing the shared deps-loaded heap: it loads " ^ path ^
                   ", outside the theory module store");
             false)
    fun upload_sources sources =
      let
        fun upload source =
          let val digest = HolbuildCallSource.digest source
          in
            if needs_upload digest then
              WorkerInputs.with_call_source_blob (SOME remote) digest (fn copy => upload_all [(copy, digest)])
            else ()
          end
      in List.app upload sources; List.all (not o needs_upload o HolbuildCallSource.digest) sources end
    val source_entries =
      map (fn source => ("call-source", HolbuildCallSource.digest source, HolbuildCallSource.encode source)) sources
    (* Claims are advisory. Verify ownership again after the upload, before replacing the manifest. *)
    fun publish_heap_file heap_file sha =
      if not (heap_parent_ok base_state heap_file) orelse not (modules_ok heap_file) then (verdict "refused"; NONE)
      else
        let
          val owner =
            case !held_heap_claim of
                SOME {owner, ...} => owner
              | NONE => HolbuildTempPath.new_token ()
          (* An early claim stays the worker's to release until this refresh owns it. *)
          fun claim () =
            case claim_shared_heap remote_read remote heap_key owner of
                SOME text => (held_heap_claim := NONE; SOME text)
              | NONE => NONE
          val owns_claim = owns_shared_heap_claim remote_read remote heap_key
          val release = release_shared_heap_claim remote_read remote heap_key owner
          (* Use the captured module snapshot when present so uploads match the saved heap. *)
          fun with_snapshot f =
            case !TheoryActions.captured_heap_modules of
                SOME {modules, ...} => f modules
              | NONE => (verdict "refused";
                         Base.warn "not publishing the shared deps-loaded heap: its theory modules weren't linked"; NONE)
          fun upload_modules claim_text modules =
            let
              val source =
                case scope of
                    OrdinaryHeap => NONE
                  | SourceHeap {captured = SOME source, script} =>
                      if HolbuildCallSource.matches_script script source
                      then SOME source
                      else raise Base.Error "the shared heap's source has a different script identity"
                  | SourceHeap _ => raise Base.Error "the shared heap's source was not captured"
              val blobs = (heap_file, sha) :: modules
              val manifest =
                shared_manifest "holbuild-shared-heap-v1" NONE
                  (("heap", sha, "") :: map (fn (path, module) => ("module", module, Path.file path)) modules @
                   (case source of NONE => [] | SOME file => [("source", HolbuildCallSource.digest file, "")])) ^
                (case source of NONE => "" | SOME file => "source-ref=" ^ HolbuildCallSource.encode file ^ "\n") ^
                (case captured of SOME {missing, ...} => "missing=" ^ Int.toString missing ^ "\n" | NONE => "")
              (* A store-confirmed missing module refuses worker publication.
                 Keep the probe optional so an inconclusive node still allows the upload. *)
              val lost_modules = ref []
              fun absent module =
                (Mutex.lock absent_mutex; absent_blobs := module :: !absent_blobs; Mutex.unlock absent_mutex)
              fun probe (path, module) =
                if Redblackset.member (!uploaded, module) then ()
                else
                  case HolbuildRemoteCache.blob_probe remote module of
                      HolbuildRemoteCache.BlobPresent =>
                        HolbuildRemoteCache.remember_blob remote
                          {sha256 = module, size = Position.toString (FS.fileSize path)}
                    | HolbuildRemoteCache.BlobMissing =>
                        (Mutex.lock absent_mutex; lost_modules := path :: !lost_modules;
                         Mutex.unlock absent_mutex; absent module)
                    | HolbuildRemoteCache.BlobUnknown => absent module
              val _ = ProofSetup.parallel_all Scheduling.remote_probe_width probe modules
            in
              case (!HolbuildRemoteCache.fail_closed, !lost_modules) of
                  (true, path :: _) =>
                    (verdict "refused";
                     Base.warn ("not publishing the shared deps-loaded heap: the remote cache's store lost its theory module " ^
                           Path.file path);
                     NONE)
                | _ =>
              let
                val refs = List.mapPartial (fn file => file) [source]
                val _ = if upload_sources refs then ()
                        else raise Base.Error "could not upload the shared heap's source"
                val _ = upload_all blobs
              in
              if not (owns_claim claim_text) then (verdict "claim-lost"; NONE)
              else
                let
                  val _ =
                    case List.find (fn (_, blob) => needs_upload blob) blobs of
                        SOME (path, _) => raise Base.Error ("could not upload " ^ path)
                      | NONE => ()
                  val _ = HolbuildRemoteCache.replace_action_everywhere remote {key = heap_key, text = manifest}
                in
                  if HolbuildRemoteCache.required (fn () => remote_read (fn () => read_heap_entry remote heap_key))
                     = SOME manifest then
                    (commit_sources refs;
                     verdict "published"; TheoryActions.store_add store sha {sha = sha, src = heap_file, save = true}; SOME sha)
                  else (verdict "failed"; NONE)
                end
              end
            end
          fun upload claim_text =
            if heap_present () then (verdict "present"; NONE)
            else with_snapshot (fn snapshot =>
              case List.find (not o TheoryActions.module_file_has_id) snapshot of
                  SOME (_, copy) =>
                    (verdict "refused";
                     Base.warn ("not publishing the shared deps-loaded heap: its theory module " ^ Path.file copy ^
                           " was replaced by one of another id");
                     NONE)
                | NONE => upload_modules claim_text (map (fn (_, copy) => (copy, HolbuildHash.file_sha256 copy)) snapshot))
        in
          if cancelled () then (verdict "cancelled"; NONE)
          else case claim () of
              SOME text => ((upload text before release text) handle e => (release text; raise e))
            | NONE =>
                (verdict "skipped-claimed";
                 HolbuildStatus.message_stdout "another worker is publishing the shared deps-loaded heap\n";
                 NONE)
        end
    fun publish_heap sha =
      if heap_present () then (verdict "present"; NONE)
      else
        let val copy = TheoryActions.store_temp (TheoryActions.store_path store sha sha)
        in
          (Base.copy_binary deps_loaded copy;
           (if HolbuildHash.file_sha256 copy = sha then publish_heap_file copy sha
            else (verdict "refused"; Base.warn "not publishing the shared deps-loaded heap: it changed while being published"; NONE))
           before Base.remove_file copy)
          handle e => (Base.remove_file copy; raise e)
        end
    fun on_heap heap text =
      shared_manifest_has_blob "heap" (fn sha => sha = heap) (shared_manifest_entries text)
      handle _ => false
    (* A locally staged heap only gets remote checkpoints once the remote manifest names it. *)
    fun current heap =
      case remote_read (fn () =>
             HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.fetch_action remote heap_key)) of
          SOME action => on_heap heap (#manifest action)
        | NONE => false
    fun publish_deps_heap () =
      if not (ProofSetup.deps_checkpoint_exists deps_loaded deps_key) then NONE
      else if restored_heap = NONE andalso cancelled () then (verdict "cancelled"; NONE)
      else
        let val sha = hash deps_loaded
        in
          (* Only share a new heap if it matches the parent-captured preload. *)
          if restored_heap = SOME sha then
            if Option.isSome entry orelse current sha then (verdict "restored"; restored_heap)
            else (verdict "awaiting-heap"; NONE)
          else if cancelled () then (verdict "cancelled"; NONE)
          else if !TheoryActions.captured_deps_heap = SOME sha then
            (case mode of
                 PublishStagedHeap staged => if sha = #sha staged then publish_heap_file (#file staged) sha else NONE
               | _ => publish_heap sha)
          else (verdict "refused"; Base.warn "not publishing the shared deps-loaded heap: it isn't the one the preload saved"; NONE)
        end
        handle e => (verdict "failed"; raise e)
    fun restored_path path = List.exists (fn (p, _) => p = path) restored
    fun restored_unchanged path =
      List.exists (fn (p, sha) => p = path andalso (hash path = sha handle _ => false)) restored
    (* A resume that timed out again marks its prefix's .meta, which must be republished. *)
    fun was_restored path =
      (not (restored_path (path ^ ".meta")) orelse restored_unchanged (path ^ ".meta")) andalso
      restored_unchanged path
    (* Put used keys first to retain the common prefix. A replacement heap starts a new index. *)
    fun update_index heap used =
      let
        val old =
          if SOME heap <> restored_heap then NONE
          else read_shared_index remote_read remote index_key
        val merged = Base.unique_strings (used @ getOpt (old, []))
        val keys = if length merged > shared_index_limit then List.take (merged, shared_index_limit) else merged
      in
        if old = SOME keys then ()
        else ignore (HolbuildRemoteCache.replace_action_everywhere remote
                       {key = index_key, text = shared_index_text keys})
      end
      handle e => Base.warn ("could not update the shared checkpoint index: " ^ General.exnMessage e)
    val spines = ref (Redblackmap.mkDict String.compare)
    (* Only one base is used per publish. Memoized tails make shared parent walks linear. *)
    fun ancestors on_base path =
      let
        fun loop p n =
          case Redblackmap.peek (!spines, p) of
              SOME (depth, paths) => if n + depth <= 100000 then SOME (depth, paths) else NONE
            | NONE =>
                if n > 100000 then NONE
                else
                  let
                    val result =
                      case TheoryActions.saved_parent p of
                          NONE => NONE
                        | SOME q =>
                            if q = deps_loaded then (if on_base then NONE else SOME (0, []))
                            else if on_base andalso (FS.fullPath q = base_state handle OS.SysErr _ => false) then
                              SOME (0, [])
                            else if Option.isSome (tree_relative checkpoint_root q) then
                              Option.map (fn (depth, paths) => (depth + 1, q :: paths)) (loop q (n + 1))
                            else NONE
                  in
                    case result of
                        NONE => NONE
                      | SOME spine => (spines := Redblackmap.insert (!spines, p, spine); result)
                  end
      in
        Option.map #2 (loop path 0)
      end
    (* A longer failed prefix, or one marked with a repeated timeout, replaces the same key. *)
    fun replaces_restored path = restored_path path andalso not (was_restored path)
    fun warning (c : shared_candidate) e =
      Base.warn ("could not publish shared checkpoint " ^ #path c ^ ": " ^ General.exnMessage e)
    (* A restored staged record may still need uploading. *)
    fun from_staged_record path =
      Option.isSome (!TheoryActions.record_attempt) andalso was_restored path andalso
      (member (hash path) (!TheoryActions.record_blobs) handle _ => false)
    fun eligible (c : shared_candidate) =
      if CheckpointStorage.checkpoint_exists (#path c) andalso
         (not (was_restored (#path c)) orelse from_staged_record (#path c)) andalso
         #accepts c ()
      then
        SOME (c, shared_candidate_key heap_key c, ref false)
      else NONE
      handle e => (warning c e; NONE)
    val replaced = ref (Redblackset.empty String.compare)
    val replaced_mutex = Mutex.mutex ()
    fun replace key =
      (Mutex.lock replaced_mutex; replaced := Redblackset.add (!replaced, key); Mutex.unlock replaced_mutex; true)
    fun prefix_in_cache heap (c : shared_candidate) =
      case remote_read (fn () =>
             HolbuildRemoteCache.revalidating (fn () =>
               HolbuildRemoteCache.fetch_action remote (shared_candidate_key heap_key c))) of
          SOME action =>
            let
              val entries = shared_manifest_entries (#manifest action) handle _ => []
              fun held (_, sha, _) =
                remote_read (fn () =>
                  HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.blob_confirmed remote sha))
            in
              on_heap heap (#manifest action) andalso
              shared_manifest_has_blob "leaf" (fn sha => sha = hash (#path c)) entries andalso
              List.exists (fn (role, sha, suffix) => role = "sidecar" andalso suffix = ".meta" andalso
                                                     sha = hash (#path c ^ ".meta")) entries andalso
              List.all held entries
            end
        | NONE => false
    fun probe heap (c, key, absent) =
      (* An action entry can outlive its blobs. Probing must not register them as present. *)
      absent := (member key stale andalso replace key orelse
                 (if from_staged_record (#path c) then not (prefix_in_cache heap c) andalso replace key
                  else
                    case remote_read (fn () => HolbuildRemoteCache.fetch_action remote key) of
                        NONE => true
                      | SOME action =>
                          (not (on_heap heap (#manifest action)) andalso current heap orelse
                           #kind c = "failed_prefix" andalso replaces_restored (#path c)) andalso replace key))
      handle e => warning c e
    fun prepare on_base (c : shared_candidate, key, absent) =
      if not (!absent) then NONE
      else
        case ancestors on_base (#path c) of
            NONE => (Base.warn ("shared checkpoint chain is not on the heap: " ^ #path c); NONE)
          | SOME nearest_first =>
              let
                val rel = valOf o tree_relative checkpoint_root
                val spine = rev nearest_first
                val sidecars = List.filter (fn suffix => CheckpointStorage.file_exists (#path c ^ suffix)) (#sidecars c)
                fun sidecars_of role p =
                  List.mapPartial
                    (fn suffix => if CheckpointStorage.file_exists (p ^ suffix) then SOME (role, p ^ suffix, rel (p ^ suffix))
                                  else NONE)
                    shared_sidecar_suffixes
                val files =
                  map (fn p => ("spine", p, rel p)) spine @
                  List.concat (map (sidecars_of "spine-sidecar") spine) @
                  [("leaf", #path c, rel (#path c))] @
                  map (fn suffix => ("sidecar", #path c ^ suffix, suffix)) sidecars
                val entries = map (fn (role, path, arg) => (role, hash path, arg)) files
                val blobs = ListPair.map
                  (fn ((role, path, _), (_, sha, _)) =>
                    (path, sha, role = "spine" orelse role = "leaf")) (files, entries)
              in
                SOME (c, key, entries @ source_entries, blobs)
              end
      handle e => (warning c e; NONE)
    fun prehash paths =
      let
        val (_, unique) = List.foldl
          (fn (path, (seen, kept)) =>
            if Redblackset.member (seen, path) orelse Option.isSome (Redblackmap.peek (!hashes, path)) then (seen, kept)
            else (Redblackset.add (seen, path), (path, ref NONE) :: kept))
          (Redblackset.empty String.compare, []) paths
        (* Leave failures to hash, which reports them. *)
        val _ = Scheduling.transfer_all (fn (path, sha) => sha := SOME (HolbuildHash.file_sha256 path) handle _ => ()) unique
      in
        List.app (fn (path, ref (SOME sha)) => hashes := Redblackmap.insert (!hashes, path, sha) | _ => ()) unique
      end
    fun accepted HolbuildCacheBackend.Published = true
      | accepted HolbuildCacheBackend.AlreadyPresent = true
      | accepted _ = false
    (* A later context supersedes an earlier failed-prefix record. *)
    fun latest_checkpoint () = List.find (fn c => CheckpointStorage.checkpoint_exists (#path c) andalso #accepts c ()) candidates
    fun write_record heap (c : shared_candidate) entries attempt why =
      let
        val refs = checkpoint_sources scope entries
        val path = local_record_path store heap (#record_key ctx)
        val tmp = TheoryActions.store_temp path
      in
        TheoryActions.published_record := 6;
        CheckpointStorage.lease_store_family store heap;
        Base.ensure_parent tmp;
        (Base.write_text tmp (local_record_text {theory = #theory ctx, deps = deps_key, root = checkpoint_root,
                                            heap = heap, key = #key c, attempt = attempt,
                                            run = TheoryActions.run_stamp (!TheoryActions.run_started),
                                            proof_span = #proof_span c} entries);
         FS.rename {old = tmp, new = path};
         commit_sources refs;
         TheoryActions.published_record := why;
         case scope of SourceHeap _ => () | OrdinaryHeap => let
           val hint = #prefix_hint ctx
           val tmp = TheoryActions.store_temp hint
         in
           (Base.ensure_parent hint;
            Base.write_text tmp (heap ^ " " ^ #record_key ctx ^ "\n");
            FS.rename {old = tmp, new = hint})
           handle _ => Base.remove_file tmp
         end)
        handle e => (Base.remove_file tmp; raise e)
      end
    fun record_prefix heap accepted_entries =
      let
        val path = local_record_path store heap (#record_key ctx)
        val latest = latest_checkpoint ()
        val (entries, why) =
          case latest of
              SOME (c as {kind = "failed_prefix", ...}) =>
                if not failed then (NONE, 3)
                else
                  (case List.find (fn (p : shared_candidate, _, _, _) => #path p = #path c) accepted_entries of
                       SOME (_, _, entries, _) => (SOME (c, entries), 1)
                     | NONE =>
                         case prefix of
                             SOME {key, entries} =>
                               if key = #key c andalso was_restored (#path c) then (SOME (c, entries), 2)
                               else (NONE, 5)
                           | NONE => (NONE, 5))
            | _ => (NONE, if failed then 4 else 3)
        (* A newer run's record wins, even if an older upload finishes afterward. *)
        fun staged_later () = TheoryActions.later_run (Base.read_text path) handle _ => false
      in
        ignore (under_lock (local_record_write_lock_path store heap (#record_key ctx)) (fn () =>
          if staged_later () then TheoryActions.published_record := 8
          else
            case entries of
                NONE => (TheoryActions.published_record := why; Base.remove_file path)
              | SOME (c, entries) =>
                  (* Keep the attempt on a restored prefix that still needs uploading. *)
                  write_record heap c entries
                    (if why = 2 andalso from_staged_record (#path c) then !TheoryActions.record_attempt else NONE) why))
      end
      handle e => Base.warn ("could not record the failed prefix this host left: " ^ General.exnMessage e)
    (* Mutate the store on the main thread, once per physical file. *)
    fun store_once heap stored (path, sha, save) =
      if Redblackset.member (!stored, path) then ()
      else
        (stored := Redblackset.add (!stored, path);
         TheoryActions.store_add store heap {sha = sha, src = path, save = save})
    fun add_to_store heap stored (item as (path, _, _)) =
      store_once heap stored item
      handle e => Base.warn ("could not store shared checkpoint " ^ path ^ ": " ^ General.exnMessage e)
    fun stage heap attempt =
      case latest_checkpoint () of
          SOME (c as {kind = "failed_prefix", ...}) =>
            (let
              val entries =
                if was_restored (#path c) then
                  case prefix of
                      SOME {key, entries} => if key = #key c then SOME entries else NONE
                    | NONE => NONE
                else
                  (prehash (#path c :: getOpt (ancestors false (#path c), []));
                   case prepare false (c, shared_candidate_key heap_key c, ref true) of
                       SOME (_, _, entries, blobs) =>
                         (List.app (store_once heap (ref (Redblackset.empty String.compare))) blobs;
                          SOME entries)
                     | NONE => NONE)
            in
              case entries of
                  NONE => "unstaged"
                | SOME entries =>
                    (* If staging cannot write its record, the action must upload before answering. *)
                    if (under_lock (local_record_write_lock_path store heap (#record_key ctx)) (fn () =>
                          if (TheoryActions.later_run (Base.read_text (local_record_path store heap (#record_key ctx)))
                              handle _ => false)
                          then (TheoryActions.published_record := 8; false)
                          else (write_record heap c entries (SOME attempt) 7; true))) = SOME true
                    then "staged" else "unstaged"
            end
            handle e => (Base.warn ("could not stage the failed prefix this host left: " ^ General.exnMessage e); "unstaged"))
        | _ => "no-prefix"
    fun publish_candidates heap staged =
      let
        val probes = Base.unique_by #2 (List.mapPartial eligible candidates)
        val _ = ProofSetup.parallel_all Scheduling.remote_probe_width (probe heap) probes
        val _ = prehash (List.concat (map (fn (c : shared_candidate, _, absent) =>
                                              if not (!absent) then []
                                              else #path c :: getOpt (ancestors false (#path c), []))
                                          probes))
        val prepared = List.mapPartial (prepare false) probes
        val _ = upload_all (List.concat (map (fn (_, _, _, blobs) =>
                                  map (fn (path, sha, _) => (path, sha)) blobs) prepared))
        val complete =
          if null prepared orelse not (upload_sources sources) then []
          else List.filter (fn (_, _, _, blobs) => List.all (fn (_, sha, _) => not (needs_upload sha)) blobs) prepared
        fun publish ((c : shared_candidate, key, entries, _), sent) =
          (* Refresh every node when an older entry can still be cached there. *)
          sent := accepted
            ((if #kind c = "failed_prefix" orelse Redblackset.member (!replaced, key)
              then HolbuildRemoteCache.replace_action_everywhere
              else HolbuildRemoteCache.replace_action_unconditionally) remote
             {key = key, text = shared_manifest "holbuild-shared-checkpoint-v1" (SOME (#kind c))
                                  (("heap", heap, "") :: entries)})
          handle e => warning c e
        val sending = map (fn item => (item, ref false)) complete
        (* Keep checkpoints on a replaced heap local: remote restore follows the current heap. *)
        val publishing = null complete orelse (current heap handle HolbuildRemoteCache.Unavailable _ => false)
        val _ =
          if publishing then
            (Scheduling.transfer_all publish sending;
             List.app (fn ((_, _, entries, _), sent) =>
               if !sent then commit_sources (checkpoint_sources scope entries) else ()) sending;
             TheoryActions.published_checkpoints := !TheoryActions.published_checkpoints + length (List.filter (! o #2) sending))
          else HolbuildStatus.message_stdout "the shared deps-loaded heap was replaced: not publishing its checkpoints\n"
        val add = add_to_store heap (ref (Redblackset.empty String.compare))
        fun prefix_published () =
          case latest_checkpoint () of
              SOME (c as {kind = "failed_prefix", ...}) =>
                publishing andalso
                (List.exists (fn ((p : shared_candidate, _, _, _), sent) => #path p = #path c andalso !sent) sending
                 orelse (prefix_in_cache heap c handle _ => false))
            | _ => false
      in
        List.app (fn (_, _, _, blobs) => List.app add blobs) complete;
        if not publishing then ()
        else
          update_index heap
            (List.mapPartial (fn c => if was_restored (#path c) then SOME (shared_candidate_key heap_key c) else NONE)
                             candidates @
             List.mapPartial (fn (_, key, absent) => if !absent then NONE else SOME key) probes @
             map (fn (_, key, _, _) => key) complete);
        if staged orelse mode = PublishEarly then TheoryActions.pending_checkpoint_published := prefix_published () else ();
        if staged then ()
        else record_prefix heap (if publishing then map #1 (List.filter (! o #2) sending) else [])
      end
    fun changed_standalone direct_only =
      case standalone_failed_prefix direct_only ctx of
          NONE => NONE
        | SOME c => if was_restored (#path c) then NONE else SOME c
    fun standalone_without_deps () =
      not (#heap_only ctx orelse ProofSetup.deps_checkpoint_exists deps_loaded deps_key)
    fun publish_standalone direct_only =
      case changed_standalone direct_only of
          NONE => ()
        | SOME c =>
            case prepare true (c, standalone_key, ref true) of
                NONE => ()
              | SOME (_, _, entries, blobs) =>
                  let
                    val _ = upload_all (map (fn (path, sha, _) => (path, sha)) blobs)
                  in
                    if List.exists (fn (_, sha, _) => needs_upload sha) blobs orelse not (upload_sources sources) then ()
                    else
                      let
                        (* A standalone checkpoint's store family is its lowest blob. *)
                        val family = #2 (hd blobs)
                      in
                        if accepted (HolbuildRemoteCache.replace_action_everywhere remote
                                       {key = standalone_key,
                                        text = shared_manifest shared_standalone_header (SOME (#kind c)) entries ^
                                               "key=" ^ #key c ^ "\n"})
                        then (commit_sources (checkpoint_sources scope entries);
                              TheoryActions.published_checkpoints := !TheoryActions.published_checkpoints + 1;
                              TheoryActions.pending_checkpoint_published := true)
                        else ();
                        List.app (fn (path, sha, save) => TheoryActions.store_add store family {sha = sha, src = path, save = save})
                                 blobs
                      end
                  end
    fun with_record_lock heap f =
      with_record_range acquire_record (local_record_lock_path store heap (#record_key ctx))
        1 Posix.IO.F_WRLCK true (fn () => (TheoryActions.test_pause "HOLBUILD_TEST_PUBLISH_LOCK_PAUSE"; f ()))
    fun skip_unlocked () =
      (verdict "unlocked";
       Base.warn "could not lock this host's failed-prefix record: not uploading this check's checkpoints")
    fun skip_superseded () =
      (verdict "superseded";
       HolbuildStatus.message_stdout
         "holbuild publish: a later check's failed prefix is recorded here: not uploading this one's\n")
    fun promote_record heap attempt =
      let
        val path = local_record_path store heap (#record_key ctx)
      in
        ignore (under_lock (local_record_write_lock_path store heap (#record_key ctx)) (fn () =>
          case promoted_record_text attempt (Base.read_text path) of
              NONE => ()
            | SOME text =>
                let val tmp = TheoryActions.store_temp path
                in
                  (Base.write_text tmp text; FS.rename {old = tmp, new = path})
                  handle e => (Base.remove_file tmp; raise e)
                end))
      end
      handle e => Base.warn ("could not mark the uploaded failed prefix in this host's record: " ^ General.exnMessage e)
    (* Old records without a run stamp cannot supersede an upload. *)
    fun recorded_later heap =
      TheoryActions.later_run (Base.read_text (local_record_path store heap (#record_key ctx))) handle _ => false
    fun publish staged =
      case publish_deps_heap () of
          NONE => if standalone_without_deps () then publish_standalone false else ()
        | SOME heap => if #heap_only ctx then () else publish_candidates heap staged
    fun publish_staged_prefix heap attempt upload =
      case with_record_lock heap (fn () =>
             if recorded_later heap then skip_superseded ()
             else (upload (); if !TheoryActions.pending_checkpoint_published then promote_record heap attempt else ())) of
          SOME () => ()
        | NONE => skip_unlocked ()
    fun publish_now () =
      case restored_heap of
          NONE => publish false
        | SOME heap =>
            (case with_record_lock heap (fn () => if recorded_later heap then skip_superseded () else publish false) of
                 SOME () => ()
               | NONE => skip_unlocked ())
  in
    (case mode of
         PublishNow => publish_now ()
       | PublishEarly => publish_now ()
       | PublishStandalone =>
           (publish_standalone true;
            case scope of SourceHeap {captured = SOME _, ...} => ignore (publish_deps_heap ()) | _ => ())
       | StageOnly (attempt, fresh) =>
           let
             val heap =
               case fresh of
                   SOME heap => SOME heap
                 | NONE =>
                     if Option.isSome entry andalso ProofSetup.deps_checkpoint_exists deps_loaded deps_key andalso
                        restored_heap = SOME (hash deps_loaded)
                     then restored_heap else NONE
           in
             verdict (if #heap_only ctx then "no-prefix"
                      else
                        case heap of
                            SOME h => stage h attempt
                          | NONE =>
                              if standalone_without_deps () andalso
                                 Option.isSome (Option.mapPartial (ancestors true o #path) (changed_standalone false))
                              then "standalone" else "unstaged")
           end
       | PublishStaged attempt =>
           (case restored_heap of
                NONE => publish false
              | SOME heap => publish_staged_prefix heap attempt (fn () => publish true))
       | PublishStagedHeap {sha, attempt, prefix, ...} =>
           let
             val _ = ignore (publish_deps_heap ())
             val verdict = !heap_verdict
             val ready = verdict = "published" orelse (verdict = "present" andalso current sha)
           in
             (if not ready then ()
              else if prefix then publish_staged_prefix sha attempt (fn () => publish_candidates sha true)
              else
                (TheoryActions.pending_checkpoint_published := true;
                 if #heap_only ctx then ()
                 else ignore (with_record_lock sha (fn () =>
                        if recorded_later sha then () else publish_candidates sha false))));
             heap_verdict := verdict
           end)
    handle e => Base.warn ("shared checkpoint publish failed: " ^ General.exnMessage e);
    !heap_verdict
  end
  handle e => (Base.warn ("shared checkpoint publish failed: " ^ General.exnMessage e); "failed")

end
end

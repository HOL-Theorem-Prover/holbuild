structure HolbuildBuildExecTheoryCache =
struct
local
  open HolbuildBuildExecBase
       HolbuildBuildExecCheckpointStorage
in
datatype hol_context = HolState of string

fun hol_context_path (HolState path) = path

fun hol_context_args (HolState path) = ["--holstate", path]

fun validate_hol_context context =
  let val path = hol_context_path context
  in
    if file_exists path then ()
    else
      raise Error
        (String.concat
           ["selected HOL base-state checkpoint is missing\n",
            "checkpoint: ", path, "\n",
            "checkpoint metadata is stale or the checkpoint family was partially removed; remove .holbuild/checkpoints and retry.\n"])
  end

fun tail_text path =
  if not (file_exists path) then ""
  else
    let
      val tmp = HolbuildTempPath.temporary "log-tail"
      val _ = OS.Process.system ("tail -c 65536 " ^ HolbuildToolchain.quote path ^
                                 " 2>/dev/null | tail -n 80 > " ^ HolbuildToolchain.quote tmp)
      val text = read_text tmp handle _ => ""
      val _ = remove_file tmp
    in
      text
    end

fun current_logs_enabled () = not (HolbuildStatus.json_mode ())

fun create_current_log_link src NONE = ()
  | create_current_log_link src (SOME dst) =
      if HolbuildActionSandbox.active () orelse not (current_logs_enabled ()) then ()
      else
        (ensure_parent dst;
         remove_file dst;
         ignore (OS.Process.system
           ("ln -s " ^ HolbuildToolchain.quote (absolute_path src) ^ " " ^ HolbuildToolchain.quote dst)))
        handle _ => ()

fun finalize_current_log src NONE = src
  | finalize_current_log src (SOME dst) =
      if not (current_logs_enabled ()) then src
      else (copy_binary src dst; dst) handle _ => src

fun child_log_detail path =
  if file_exists path then
    if HolbuildStatus.json_mode () then
      String.concatWith "\n"
        ["--- child log tail ---",
         tail_text path,
         "--- end child log tail ---"]
    else
      String.concatWith "\n"
        ["--- child log tail ---",
         tail_text path,
         "--- end child log tail ---",
         "child log: " ^ path]
  else if HolbuildStatus.json_mode () then
    "child log was not created"
  else
    "child log was not created: " ^ path

fun echo_child_logs () = env_bool "HOLBUILD_ECHO_CHILD_LOGS" false
val cache_trace = HolbuildStatus.cache_trace

fun hol_run_file_arg stage file =
  if canonical_path (Path.dir file) = canonical_path stage then Path.file file else file

(* The exit status of the latest HOL child, NONE while one is starting.
   exec-action tells a failure of the HOL run itself from an error around
   it, and an OOM kill from another failure, by this. *)
val last_child_status : OS.Process.status option ref = ref NONE

(* When the latest HOL child of run_hol_files_to_log started (ms since the
   epoch), for its holload: when its machine memory reservation was granted,
   so a wait for memory is not HOL's; NONE for a child started otherwise.  A
   load ahead's join moves it past the child's waits for late parents. *)
val last_child_start : LargeInt.int option ref = ref NONE

(* When that child ended, as its parent saw it; NONE until it has. *)
val last_child_end : LargeInt.int option ref = ref NONE

(* How long the children run_hol_files_to_log started have run in all, for
   exec-action's holdriver; NONE once a load ahead's child, started before
   the hol phase, has joined it. *)
val hol_children_ms : LargeInt.int option ref = ref (SOME 0)

(* How many of those children were admitted under machine memory
   reservations, and the milliseconds they waited for it, which their
   holload leaves out: exec-action's holadmit. *)
val hol_children_admitted = ref 0
val hol_children_admission_ms = ref (0 : LargeInt.int)

(* HOL's `use` remembers a source parse error in the heap and, with
   failOnError set as `hol run` sets it, exits with failure after the next
   top-level declaration.  A checkpoint saved after such an error (holbuild
   before 0.13.7 saved them) carries it, so a run from it exits on its first
   declaration before printing anything.
   A failure exit with an empty log is reported with this marker; a death by
   signal (the shell's 128 + n) is not. *)
val hol_silent_exit_marker = "HOL exited without output"

(* A child that dies by signal prints nothing about it, and an OOM kill or a
   kill from outside often leaves a log with nothing after the preload.  The
   failure says how it died, with this marker. *)
val hol_signal_marker = "HOL was killed by signal"

(* The shell running the child reports its death by signal n as 128 + n. *)
fun death_signal status =
  case Posix.Process.fromStatus status of
      Posix.Process.W_SIGNALED s => SOME s
    | Posix.Process.W_EXITSTATUS w =>
        if w > 0w128 then SOME (Posix.Signal.fromWord (SysWord.fromInt (Word8.toInt w - 128))) else NONE
    | _ => NONE

fun signal_text s =
  let
    val names = [(Posix.Signal.kill, "SIGKILL"), (Posix.Signal.term, "SIGTERM"),
                 (Posix.Signal.int, "SIGINT"), (Posix.Signal.segv, "SIGSEGV"),
                 (Posix.Signal.abrt, "SIGABRT"), (Posix.Signal.bus, "SIGBUS")]
    val number = SysWord.fmt StringCvt.DEC (Posix.Signal.toWord s)
  in
    case List.find (fn (signal, _) => signal = s) names of
        SOME (_, name) => number ^ " (" ^ name ^ ")"
      | NONE => number
  end

fun exit_detail status log =
  case death_signal status of
      SOME s => [hol_signal_marker ^ " " ^ signal_text s]
    | NONE =>
        case Posix.Process.fromStatus status of
            Posix.Process.W_EXITSTATUS w =>
              if file_size log = 0 then
                [hol_silent_exit_marker ^ " (exit status " ^ Word8.fmt StringCvt.DEC w ^ ")"]
              else []
          | _ => []

(* build --tool-cache NAME: the name, which exported specs carry, and the
   directory theory children see as HOLBUILD_TOOL_CACHE_DIR, where a tool
   keeps files that live longer than one build. *)
val tool_cache_name : string option ref = ref NONE
val tool_cache_dir : string option ref = ref NONE

(* build --scratch-input FILE, given once or more: files theory children
   read through HOLBUILD_SCRATCH_INPUT, their paths in order, separated by
   ":".  The client's FILEs, which exported specs name by their SHA-256, and
   the paths children see (on a worker, the staged copies).  Nothing keys
   them: what they hold must not change what a build produces. *)
val scratch_input_files : string list ref = ref []
val scratch_input_paths : string list ref = ref []

(* A theory child's source-load context: whether it is a checkpoint target,
   and whether it starts from the base state (cold), the deps heap (deps)
   or a script prefix's checkpoint (prefix). *)
fun source_load_context policy_target start =
  (if policy_target then "target-" else "nontarget-") ^ start

(* A name safe as one path component: a tool cache's, or a file's in it. *)
fun plain_file_name name =
  name <> "" andalso name <> "." andalso name <> ".." andalso
  CharVector.all (fn c => Char.isAlphaNum c orelse c = #"." orelse c = #"_" orelse c = #"-") name

(* The oom_score_adj of theory children (HolbuildToolchain.oom_score_setup),
   best effort: when a host runs out of memory, these bias the kernel, which
   also weighs each process's size, to kill a child loading ahead, which holds
   its loaded heap while it waits, before another theory child, and either
   before exec-action or the worker, which report the kill and retry the
   action. *)
val theory_child_oom_score = 200
val ahead_child_oom_score = 700

fun admission_totals () = (!HolbuildMachineMemory.admissions, !HolbuildMachineMemory.admission_ms)

fun admission_since (count_before, ms_before) =
  let val (count, ms) = admission_totals ()
  in (count - count_before, ms - ms_before) end

exception PreloadUnavailable

fun run_hol_files_to_log_prepared {token, on_lease, child_time, tools, scratch, ready, missing_loads}
                                     tc oom_score stage workdir prepare log_name current_log error_message =
  let
    val log = Path.concat(stage, log_name)
    val _ = ensure_parent log
    val _ = create_current_log_link log current_log
    val _ = last_child_status := NONE
    val started = Time.toMilliseconds (Time.now ())
    val _ = last_child_start := SOME started
    val _ = last_child_end := NONE
    (* The child is the only one this process admits meanwhile: a load
       ahead's driver starts none while its child runs. *)
    val before_run = admission_totals ()
    fun start_at_admission () =
      let val (count, ms) = admission_since before_run
      in
        last_child_start := Option.map (fn start => start + ms) (!last_child_start);
        hol_children_admitted := !hol_children_admitted + count;
        hol_children_admission_ms := !hol_children_admission_ms + ms
      end
    fun argv () =
      let
        val (load_context, context, files) = prepare ()
        val failure_env = "HOLBUILD_EARLY_FAILURE"
        val clear_failure =
          if isSome ready orelse not (isSome (OS.Process.getEnv failure_env)) then []
          else ["-u", failure_env]
        val tool_env =
          clear_failure @
          (case tools of SOME dir => ["HOLBUILD_TOOL_CACHE_DIR=" ^ dir] | NONE => []) @
          (case scratch of
               [] => []
             | paths => ["HOLBUILD_SCRATCH_INPUT=" ^ String.concatWith ":" paths]) @
          (if timing_source_loads ()
           then ["HOLBUILD_TIMING_SOURCE_LOADS=1", "HOLBUILD_SOURCE_LOAD_CONTEXT=" ^ load_context]
           else []) @
          (if missing_loads then [report_missing_loads_env ^ "=1"] else []) @
          (case ready of SOME path => [failure_env ^ "=" ^ path] | NONE => [])
      in
        (if null tool_env then [] else "env" :: tool_env) @
        HolbuildToolchain.theory_run_argv tc @ ["--noconfig"] @
        hol_context_args context @ map (hol_run_file_arg workdir) files
      end
    val status =
      (case HolbuildToolchain.run_scored_in_dir_to_file_prepared token on_lease (SOME oom_score) workdir argv log of
           SOME status => status
         | NONE => raise PreloadUnavailable)
      before start_at_admission ()
      handle HolbuildToolchain.Error msg =>
        (start_at_admission ();
         if HolbuildActionSandbox.active () andalso not (!HolbuildActionSandbox.child_completed) then
           raise HolbuildActionSandbox.Error msg
         else raise Error msg)
    val _ = last_child_status := SOME status
    val ended = Time.toMilliseconds (Time.now ())
    val _ = last_child_end := SOME ended
    val _ = hol_children_ms := Option.map (fn ms => ms + child_time (started, ended)) (!hol_children_ms)
    val detail_log = finalize_current_log log current_log
  in
    if HolbuildToolchain.success status then
      if echo_child_logs () then HolbuildStatus.message_stdout (read_text log handle _ => "") else ()
    else
      raise Error (String.concatWith "\n"
        ([error_message] @ exit_detail status log @ [child_log_detail detail_log]))
  end

fun run_hol_files_to_log_with_failure ready tc load_context oom_score stage workdir context files log_name current_log error_message =
  run_hol_files_to_log_prepared
    {token = NONE, on_lease = fn _ => (), child_time = fn (started, ended) => ended - started,
     tools = !tool_cache_dir, scratch = !scratch_input_paths, ready = ready,
     missing_loads = !report_missing_loads}
    tc oom_score stage workdir (fn () => (load_context, context, files)) log_name current_log error_message

val run_hol_files_to_log = run_hol_files_to_log_with_failure NONE

fun toolchain_base_context tc = HolState (HolbuildToolchain.base_state tc)

val cache_sml_token = "__HOLBUILD_THEORY_DAT_LOAD__"

fun first_some f values =
  case values of
      [] => NONE
    | x :: xs =>
        case f x of
            SOME y => SOME y
          | NONE => first_some f xs

fun find_substring needle haystack =
  let
    val n = size needle
    val h = size haystack
    fun at i = i + n <= h andalso String.substring(haystack, i, n) = needle
    fun loop i = if i + n > h then NONE else if at i then SOME i else loop (i + 1)
  in
    if n = 0 then NONE else loop 0
  end

fun hol_state_load_failure text =
  Option.isSome (find_substring "Couldn't load HOL base-state" text)

fun selected_hol_state_missing_failure text =
  Option.isSome (find_substring "selected HOL base-state checkpoint is missing" text)

fun holbuild_runtime_missing_failure text =
  Option.isSome (find_substring "Structure (HolbuildRuntime) has not been declared" text)

(* The markers are on the line after the first, where run_hol_files_to_log
   puts them; the child's own output comes later, after
   "--- child log tail ---". *)
fun hol_exit_line marker text =
  case String.fields (fn c => c = #"\n") text of
      _ :: second :: _ =>
        if String.isPrefix marker second then SOME second else NONE
    | _ => NONE

val hol_silent_exit_line = hol_exit_line hol_silent_exit_marker

fun hol_silent_exit_failure text = Option.isSome (hol_silent_exit_line text)

(* Defensive recovery for already-invalid checkpoint artifacts. Holbuild should
   preserve parent/child heap families atomically; this path is not a substitute
   for that invariant. It keeps old/manual/interrupted artifacts from surfacing
   as source proof failures.  A stale/manual checkpoint can load as a valid
   PolyML heap while still missing holbuild's runtime prelude; retry that case
   from a fresh dependency context too.  Other ML static errors are not retried:
   they come from the source run after the checkpoint, and retrying from earlier
   contexts repeats them after discarding valid checkpoints. *)
fun invalid_checkpoint_retryable base_context run_context msg =
  (hol_state_load_failure msg orelse selected_hol_state_missing_failure msg orelse
   holbuild_runtime_missing_failure msg) andalso
  hol_context_path run_context <> hol_context_path base_context

fun theorem_context_path_matches path
      ({context_path, ...} : HolbuildTheoryCheckpoints.checkpoint) =
  path = context_path

fun theorem_failed_prefix_path_matches path
      ({failed_prefix_path, ...} : HolbuildTheoryCheckpoints.checkpoint) =
  path = failed_prefix_path

fun declaration_context_path_matches path ({context_path, ...} : HolbuildTheoryCheckpoints.declaration_checkpoint) =
  path = context_path

fun remove_source_checkpoints_for_deps base deps_key =
  (remove_theorem_checkpoints_for_deps base deps_key;
   remove_declaration_checkpoints_for_deps base deps_key)

fun remove_loaded_checkpoint_descendants base deps_key deps_loaded theorem_checkpoints declaration_checkpoints loaded_path =
  if loaded_path = deps_loaded then
    remove_deps_checkpoint_family base deps_key deps_loaded
  else
    case List.find (theorem_failed_prefix_path_matches loaded_path) theorem_checkpoints of
        SOME checkpoint => remove_checkpoint (#failed_prefix_path checkpoint)
      | NONE =>
          case List.find (theorem_context_path_matches loaded_path) theorem_checkpoints of
              SOME _ => remove_source_checkpoints_for_deps base deps_key
            | NONE =>
                case List.find (declaration_context_path_matches loaded_path) declaration_checkpoints of
                    SOME _ => remove_source_checkpoints_for_deps base deps_key
                  | NONE => remove_checkpoint loaded_path

fun preserve_log src dst =
  if file_exists src then
    (ensure_parent dst; copy_binary src dst; SOME dst)
    handle _ => SOME src
  else NONE

fun preserve_debug_log src dst =
  if file_exists src then
    (ensure_parent dst; copy_binary src dst; SOME dst)
    handle _ => NONE
  else NONE

datatype captured_output = RetainedLog of string | EphemeralSpool of string

fun captured_output_path (RetainedLog path) = path
  | captured_output_path (EphemeralSpool path) = path

fun captured_output_retained (RetainedLog _) = true
  | captured_output_retained (EphemeralSpool _) = false

fun stage_build_output stage = Path.concat(stage, "holbuild-build.log")

fun available_output path = if file_exists path then SOME path else NONE

fun retained_or_ephemeral_output retain src dst =
  if HolbuildStatus.json_mode () then
    if retain then
      case preserve_debug_log src dst of
          SOME path => SOME (RetainedLog path)
        | NONE => Option.map EphemeralSpool (available_output src)
    else Option.map EphemeralSpool (available_output src)
  else Option.map RetainedLog (preserve_log src dst)

fun checkpoint_failure_output log_dir stage =
  retained_or_ephemeral_output
    (HolbuildStatus.retain_debug_artifacts ())
    (stage_build_output stage)
    (current_checkpoint_failure_log log_dir)

fun proof_trace_output log_dir stage =
  retained_or_ephemeral_output
    (HolbuildStatus.retain_debug_artifacts ())
    (stage_build_output stage)
    (current_proof_trace_log log_dir)

val large_log_warning_threshold = 65536

fun retained_log_is_large path = file_size path > Position.fromInt large_log_warning_threshold

fun retained_log_warning path =
  String.concat ["instrumented log warning: log is ", Position.toString (file_size path),
                 " bytes (>64 KiB); do not read the whole log. Use the summary above; ",
                 "only read targeted ranges if explicitly needed.\n"]

(* An action's root is emptied when it ends, and its log goes back as the
   action's log, so a path inside it means nothing to the reader. *)
fun retained_log_reference output =
  if HolbuildStatus.json_mode () orelse HolbuildActionSandbox.active () then ""
  else
    case output of
        SOME (RetainedLog path) =>
          if retained_log_is_large path then
            String.concat [retained_log_warning path, "instrumented log: ", path, "\n"]
          else
            String.concat ["instrumented log: ", path, "\n"]
      | _ => ""

fun captured_output_path_option output = Option.map captured_output_path output

fun captured_output_has_retained_log output =
  not (HolbuildStatus.json_mode ()) andalso
  (case output of SOME captured => captured_output_retained captured | NONE => false)

fun captured_output_debug_artifacts output =
  if not (HolbuildStatus.json_mode () andalso HolbuildStatus.retain_debug_artifacts ()) then
    HolbuildStatus.no_debug_artifacts
  else
    case output of
        SOME (RetainedLog path) => {log = SOME path}
      | _ => HolbuildStatus.no_debug_artifacts

fun error_with_captured_output message output =
  let val artifacts = captured_output_debug_artifacts output
  in
    if HolbuildStatus.debug_artifacts_empty artifacts then Error message
    else ErrorWithDebugArtifacts (message, artifacts)
  end

fun cleanup_json_stage stage =
  if HolbuildStatus.json_mode () then remove_tree stage else ()

fun cache_root () = HolbuildCache.cache_root ()

fun timeout_text NONE = "none"
  | timeout_text (SOME seconds) = Real.toString seconds

val parse_timeout_text = HolbuildTheoryCacheManifest.parse_timeout_text
val timeout_satisfies = HolbuildTheoryCacheManifest.timeout_satisfies

fun cache_timeout_satisfies allow_discrepancy requested built =
  allow_discrepancy orelse timeout_satisfies requested built

fun timeout_min (NONE, timeout) = timeout
  | timeout_min (timeout, NONE) = timeout
  | timeout_min (SOME a, SOME b) = SOME (Real.min(a, b))

fun timeout_equal (NONE, NONE) = true
  | timeout_equal (SOME a, SOME b) = Real.== (a, b)
  | timeout_equal _ = false

val legacy_default_proof_timeout = HolbuildTheoryCacheManifest.legacy_default_proof_timeout

datatype proof_timeout_field =
    ProofTimeoutAbsent
  | ProofTimeoutPresent of real option
  | ProofTimeoutInvalid

fun parse_proof_timeout_field lines field_name =
  case List.filter (String.isPrefix field_name) lines of
      [] => ProofTimeoutAbsent
    | [line] =>
        (case Option.mapPartial parse_timeout_text (KV.value field_name line) of
             SOME timeout => ProofTimeoutPresent timeout
           | NONE => ProofTimeoutInvalid)
    | _ => ProofTimeoutInvalid

fun proof_timeout_field_satisfies allow_discrepancy requested field =
  case field of
      ProofTimeoutAbsent =>
        cache_timeout_satisfies allow_discrepancy requested legacy_default_proof_timeout
    | ProofTimeoutPresent built =>
        cache_timeout_satisfies allow_discrepancy requested built
    | ProofTimeoutInvalid => false

fun file_hash_matches path hash =
  file_exists path andalso file_hash path = hash
  handle _ => false

fun cache_blob root path =
  let
    val hash = file_hash path
  in
    case HolbuildCache.publish_blob root {hash = hash, src = path} of
        HolbuildCacheBackend.Published => hash
      | HolbuildCacheBackend.AlreadyPresent => hash
      | HolbuildCacheBackend.Conflict detail => raise Error ("could not publish cache blob " ^ hash ^ ": " ^ detail)
      | HolbuildCacheBackend.Skipped => hash
  end

fun extra_blob_role path = "extra:" ^ HolbuildAnalysisProtocol.escape path

fun cache_manifest_text {input_key, sig_hash, sml_hash, dat_hash, trace_hash, extra_hashes,
                         parents, mldeps, proof_timeout} =
  KV.render
    (["holbuild-cache-action-v4",
      "input_key=" ^ input_key,
      "kind=theory",
      "proof-timeout=" ^ timeout_text proof_timeout,
      "load-metadata-v1"] @
     map (fn parent => "parent " ^ parent) parents @
     map (fn dep => "mldep " ^ dep) mldeps @
     ["blob sig " ^ sig_hash,
      "blob sml " ^ sml_hash,
      "blob dat " ^ dat_hash] @
     (case trace_hash of NONE => [] | SOME hash => ["blob trace " ^ hash]) @
     map (fn (path, hash) => "blob " ^ extra_blob_role path ^ " " ^ hash) extra_hashes)

val cache_manifest_lines = HolbuildTheoryCacheManifest.cache_manifest_lines
val valid_sha1_text = HolbuildTheoryCacheManifest.valid_sha1_text
val transient_stage_mldep = HolbuildTheoryCacheManifest.transient_stage_mldep
val valid_mldep_name = HolbuildTheoryCacheManifest.valid_mldep_name

fun cache_manifest_blobs_from_lines key lines =
  HolbuildTheoryCacheManifest.cache_manifest_blobs_from_lines key lines
  handle HolbuildTheoryCacheManifest.Error msg => raise Error msg

val is_run_manifest = HolbuildTheoryCacheManifest.is_run_manifest
val run_manifest_text = HolbuildTheoryCacheManifest.run_manifest_text

fun run_manifest_outputs key text =
  HolbuildTheoryCacheManifest.run_manifest_outputs key text
  handle HolbuildTheoryCacheManifest.Error msg => raise Error msg

fun transient_stage_mldep_in_manifest text =
  first_some
    (fn line =>
        case String.tokens Char.isSpace line of
            ["mldep", dep] => if transient_stage_mldep dep then SOME dep else NONE
          | _ => NONE)
    (cache_manifest_lines text)

fun drop_cache_manifest_if_unchanged root input_key old_text =
  let
    val dropped = ref false
    fun drop () =
      case HolbuildCache.get_action root input_key of
          SOME current =>
            if current = old_text then
              (HolbuildCache.remove_action root input_key; dropped := true)
            else ()
        | NONE => ()
    val _ = HolbuildCache.with_action_publish_lock_wait root input_key drop
  in
    !dropped
  end

fun transient_cache_manifest_error root input_key manifest manifest_text dep =
  let
    val dropped = drop_cache_manifest_if_unchanged root input_key manifest_text
    val action = if dropped then "; deleted cache manifest" else "; cache manifest not deleted because manifest changed"
  in
    raise Error ("cache manifest contains transient stage mldep: " ^ dep ^ action)
  end

fun cache_manifest_proof_timeout lines =
  HolbuildTheoryCacheManifest.cache_manifest_proof_timeout lines
  handle HolbuildTheoryCacheManifest.Error msg => raise Error msg

fun cache_manifest_proof_timeout_text key text =
  HolbuildTheoryCacheManifest.cache_manifest_proof_timeout_text key text
  handle HolbuildTheoryCacheManifest.Error msg => raise Error msg

(* For picking a remote replica: an entry whose timeout contract cannot be
   read is left to the checks that restore it. *)
fun manifest_timeout_satisfies allow_discrepancy requested text =
  cache_timeout_satisfies allow_discrepancy requested (cache_manifest_proof_timeout (cache_manifest_lines text))
  handle _ => true

fun cache_manifest_contract key text =
  HolbuildTheoryCacheManifest.cache_manifest_contract key text
  handle HolbuildTheoryCacheManifest.Error msg => raise Error msg

val timeout_at_least_as_strong = HolbuildTheoryCacheManifest.timeout_at_least_as_strong

(* A run's entry (kind=run) is compared by its declared outputs. *)
fun cache_manifest_outputs_equal input_key left right =
  if is_run_manifest left orelse is_run_manifest right then
    run_manifest_outputs input_key left = run_manifest_outputs input_key right
  else
    let
      val left_blobs = cache_manifest_blobs_from_lines input_key (cache_manifest_lines left)
      val right_blobs = cache_manifest_blobs_from_lines input_key (cache_manifest_lines right)
    in
      #sig_hash left_blobs = #sig_hash right_blobs andalso
      #sml_hash left_blobs = #sml_hash right_blobs andalso
      #dat_hash left_blobs = #dat_hash right_blobs andalso
      #trace_hash left_blobs = #trace_hash right_blobs andalso
      #extra_hashes left_blobs = #extra_hashes right_blobs
    end

fun cache_manifest_outputs_equal_but_dat input_key left right =
  HolbuildTheoryCacheManifest.cache_manifest_outputs_equal_but_dat input_key left right
  handle HolbuildTheoryCacheManifest.Error msg => raise Error msg

val stronger_but_for_dat = HolbuildTheoryCacheManifest.stronger_but_for_dat

fun cache_entry_usable root input_key text =
  let
    val lines = cache_manifest_lines text
    val _ = cache_manifest_proof_timeout lines
    val {sig_hash, sml_hash, dat_hash, trace_hash, extra_hashes, ...} =
      cache_manifest_blobs_from_lines input_key lines
  in
    HolbuildCache.verify_blob root sig_hash andalso
    HolbuildCache.verify_blob root sml_hash andalso
    HolbuildCache.verify_blob root dat_hash andalso
    (case trace_hash of NONE => true | SOME hash => HolbuildCache.verify_blob root hash) andalso
    List.all (fn (_, hash) => HolbuildCache.verify_blob root hash) extra_hashes
  end
  handle _ => false

fun cache_manifest_output_summary {sig_hash, sml_hash, dat_hash, trace_hash, extra_hashes,
                                   parents, mldeps} =
  String.concat
    ["sig=", sig_hash,
     " sml=", sml_hash,
     " dat=", dat_hash,
     " trace=", Option.getOpt(trace_hash, "none"),
     " extras=", Int.toString (length extra_hashes),
     String.concat (map (fn (path, hash) => " " ^ extra_blob_role path ^ "=" ^ hash) extra_hashes),
     " parents=", Int.toString (length parents),
     " mldeps=", Int.toString (length mldeps)]

fun cache_conflict_warning cache_key manifest_path subject old_manifest new_manifest =
  let
    val old_outputs =
      cache_manifest_blobs_from_lines cache_key (cache_manifest_lines old_manifest)
    val new_outputs =
      cache_manifest_blobs_from_lines cache_key (cache_manifest_lines new_manifest)
  in
    warn (String.concat
      ["cache entry already exists with different outputs for ", subject, ": ", cache_key,
       "\n  existing cache entry: ", manifest_path,
       "\n  existing outputs: ", cache_manifest_output_summary old_outputs,
       "\n  new outputs: ", cache_manifest_output_summary new_outputs])
  end
  handle _ =>
    warn ("cache entry already exists with different outputs for " ^ subject ^ ": " ^ cache_key ^
          "\n  existing cache entry: " ^ manifest_path)

(* The filesystem cache backend verifies the source blob and its materialized
   destination before reporting Hit.  Do not repeat those full-file hashes here:
   cache restoration can otherwise hash each blob four times. *)
fun copy_blob _ root hash dst =
  case HolbuildCache.fetch_blob root {hash = hash, dst = dst} of
      HolbuildCacheBackend.Hit => ()
    | HolbuildCacheBackend.Miss => raise Error ("cache blob missing: " ^ hash)
    | HolbuildCacheBackend.Corrupt detail => raise Error ("cache blob missing or corrupt: " ^ hash ^ " (" ^ detail ^ ")")

fun fs_cache_source cache : HolbuildCacheTransfer.source =
  {get_action = HolbuildFSCacheBackend.get_action cache,
   fetch_blob = HolbuildFSCacheBackend.fetch_blob cache}

(* FITS: as HolbuildFSCacheBackend.put_action_if. *)
fun fs_cache_destination_if fits cache : HolbuildCacheTransfer.destination =
  {has_blob = HolbuildFSCacheBackend.verify_blob cache,
   put_action = HolbuildFSCacheBackend.put_action_if fits cache,
   publish_blob = HolbuildFSCacheBackend.consume_verified_blob cache}

fun fs_cache_destination cache = fs_cache_destination_if (fn () => true) cache

(* The HTTP cache has no compare-and-swap operation.  Re-read after each
   authorized replacement and retry a weaker observation, but retain the
   restore-time compatibility check as the correctness boundary. *)
val remote_theory_publish_attempts = 3

(* Publishes request over the remote's entry for its key as last read, held
   in SEEN, and leaves the entry it reads last there.  A miss is followed by
   a PUT, without another read before it.  FITS_REMOTE_PARENTS says the
   request's .dat records the parents the remote cache holds, as a worker's
   does: then an entry that differs from it only in the .dat is the same
   entry, ranked by its timeout contract.  A client's may record parents it
   built itself, so its .dat is never put over another. *)
fun publish_theory_action_seen fits_remote_parents seen remote (request as {key, text}) =
  let
    val incoming = cache_manifest_contract key text
    val initial_resident = !seen
    fun read () = (seen := HolbuildRemoteCache.get_action remote key; !seen)
    fun conflict detail = HolbuildCacheBackend.Conflict ("remote theory action " ^ key ^ ": " ^ detail)
    fun compatible_contract resident_text =
      let val resident = cache_manifest_contract key resident_text
      in
        if #non_timeout_text resident = #non_timeout_text incoming orelse
           (fits_remote_parents andalso cache_manifest_outputs_equal_but_dat key text resident_text) then
          resident
        else raise Error "resident manifest differs outside proof-timeout"
      end
    fun attempt attempts resident =
      let
        fun retry detail =
          if attempts > 1 then attempt (attempts - 1) (read ())
          else conflict detail
        (* After a write, which may have gone to a later node. *)
        fun verify result =
          case HolbuildRemoteCache.required read of
              NONE => retry "action missing after publication"
            | SOME observed_text =>
                let val observed = compatible_contract observed_text
                in
                  if timeout_at_least_as_strong (#proof_timeout observed) (#proof_timeout incoming) then result
                  else retry "weaker proof-timeout observed after publication"
                end
        fun publish_missing () =
          case HolbuildRemoteCache.publish_action remote request of
              result as HolbuildCacheBackend.Published => verify result
            | result as HolbuildCacheBackend.AlreadyPresent => verify result
            | HolbuildCacheBackend.Conflict detail => retry detail
            | HolbuildCacheBackend.Skipped => HolbuildCacheBackend.Skipped
        fun replace_weaker () =
          case HolbuildRemoteCache.replace_action_unconditionally remote request of
              result as HolbuildCacheBackend.Published => verify result
            | HolbuildCacheBackend.Conflict detail => retry detail
            | result as HolbuildCacheBackend.AlreadyPresent => verify result
            | HolbuildCacheBackend.Skipped => HolbuildCacheBackend.Skipped
      in
        case resident of
            NONE => publish_missing ()
          | SOME resident_text =>
              let val resident = compatible_contract resident_text
              in
                if timeout_at_least_as_strong (#proof_timeout resident) (#proof_timeout incoming) then
                  HolbuildCacheBackend.AlreadyPresent
                else if timeout_at_least_as_strong (#proof_timeout incoming) (#proof_timeout resident) then
                  replace_weaker ()
                else
                  conflict "proof-timeout contracts are incomparable"
              end
      end
    val result = attempt remote_theory_publish_attempts initial_resident
    fun weaker resident_text =
      let val resident = compatible_contract resident_text
      in not (timeout_at_least_as_strong (#proof_timeout resident) (#proof_timeout incoming)) end
      handle Error detail => raise HolbuildRemoteCache.Error detail
           | HolbuildTheoryCacheManifest.Error detail => raise HolbuildRemoteCache.Error detail
    val _ =
      if Option.isSome initial_resident andalso Option.isSome (#proof_timeout incoming) andalso
         (case result of HolbuildCacheBackend.Published => true
                       | HolbuildCacheBackend.AlreadyPresent => true | _ => false) then
        HolbuildRemoteCache.repair_action_replicas remote
          {key = key, text = text, attempts = remote_theory_publish_attempts, should_replace = weaker}
      else ()
  in
    result
  end
  handle e as HolbuildRemoteCache.Unavailable _ => raise e
       | e => HolbuildCacheBackend.Conflict (General.exnMessage e)

(* The result, and, when RESIDENT was NONE, the remote's entry for the key as
   last read, after the PUT.  Over a resident entry, publication may end
   without reading again, and replica repair writes after its last read, so
   then the caller reads itself. *)
fun publish_theory_action fits_remote_parents remote resident request =
  let
    val seen = ref resident
    val result = publish_theory_action_seen fits_remote_parents seen remote request
  in (result, if Option.isSome resident then NONE else !seen) end

fun put_remote_theory_action remote _ (request as {key, ...}) =
  #1 (publish_theory_action false remote (HolbuildRemoteCache.get_action remote key) request)

fun remote_cache_destination remote : HolbuildCacheTransfer.destination =
  (* Publishing also records the blob size needed by action metadata.  A
     remote HEAD alone cannot replace that step. *)
  {has_blob = fn _ => false,
   put_action = put_remote_theory_action remote,
   publish_blob = HolbuildRemoteCache.publish_hashed_blob remote}

(* The blobs an entry names are read as required: the entry can reach the
   backing store before them, leaving them on the writer's node only. *)
fun remote_cache_source_with_action remote key manifest : HolbuildCacheTransfer.source =
  {get_action = fn requested => if requested = key then SOME manifest else HolbuildRemoteCache.get_action remote requested,
   fetch_blob = fn request => HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.fetch_blob remote request)}

(* The keys whose entries this process copied from the remote cache, so that
   restoring one counts as a remote hit. *)
val remote_copied_keys = ref (Redblackset.empty String.compare)
val remote_copied_mutex = Mutex.mutex ()

fun note_remote_copy key =
  (Mutex.lock remote_copied_mutex;
   remote_copied_keys := Redblackset.add (!remote_copied_keys, key);
   Mutex.unlock remote_copied_mutex)

fun copied_from_remote key =
  (Mutex.lock remote_copied_mutex;
   Redblackset.member (!remote_copied_keys, key)
   before Mutex.unlock remote_copied_mutex)

(* The keys of the actions a remote batch this process follows reported
   done: their entries must be in the remote cache, maybe on the finishing
   worker's node only, so they are read as required (HolbuildRemoteCache.
   required).  Kept here, as the threads that restore or prefetch them don't
   carry the caller's intent. *)
val expected_remote_keys = ref (Redblackset.empty String.compare)
val expected_remote_mutex = Mutex.mutex ()

fun expect_remote_entry key =
  (Mutex.lock expected_remote_mutex;
   expected_remote_keys := Redblackset.add (!expected_remote_keys, key);
   Mutex.unlock expected_remote_mutex)

fun remote_entry_expected key =
  (Mutex.lock expected_remote_mutex;
   Redblackset.member (!expected_remote_keys, key)
   before Mutex.unlock expected_remote_mutex)

(* The input keys of the check-only theories this process found to pass:
   those a remote batch it follows reported done, which left no entry to
   restore, and those a check passed here without building, which wrote
   nothing for a later export to find. *)
val checked_verdict_keys = ref (Redblackset.empty String.compare)

fun note_checked_verdict key =
  (Mutex.lock expected_remote_mutex;
   checked_verdict_keys := Redblackset.add (!checked_verdict_keys, key);
   Mutex.unlock expected_remote_mutex)

fun checked_verdict key =
  (Mutex.lock expected_remote_mutex;
   Redblackset.member (!checked_verdict_keys, key)
   before Mutex.unlock expected_remote_mutex)

fun forget_checked_verdicts () =
  (Mutex.lock expected_remote_mutex;
   checked_verdict_keys := Redblackset.empty String.compare;
   Mutex.unlock expected_remote_mutex)

(* The keys of the theories build workers are restoring or building.  A
   prefetch asks before it puts an entry into the local cache, under the
   action publication lock, the lock a restore drops an entry not fitting
   its parents under: a dropped entry put back by a prefetch still in flight
   would stand in the way of the copy the restore takes instead. *)
val demand_keys = ref (Redblackset.empty String.compare)
val demand_keys_mutex = Mutex.mutex ()

fun demand_owns key =
  (Mutex.lock demand_keys_mutex;
   Redblackset.member (!demand_keys, key)
   before Mutex.unlock demand_keys_mutex)

fun with_demand_key key f =
  let
    fun update g = (Mutex.lock demand_keys_mutex; demand_keys := g (!demand_keys); Mutex.unlock demand_keys_mutex)
    fun release () =
      update (fn keys => if Redblackset.member (keys, key) then Redblackset.delete (keys, key) else keys)
  in
    update (fn keys => Redblackset.add (keys, key));
    (f () before release ()) handle e => (release (); raise e)
  end

(* Copies the remote entry for key into the local cache, from the first node
   whose manifest passes `usable`, if FITS () when it puts the manifest (as
   HolbuildFSCacheBackend.put_action_if).  Returns false on a remote miss or
   a skipped put, and raises if the entry is unusable. *)
fun copy_remote_cache_entry_if fits usable root url key =
  let
    val remote = HolbuildRemoteCache.remote url
    val local_cache = HolbuildFSCacheBackend.filesystem root
    fun copy () =
      case HolbuildRemoteCache.get_action_using usable remote key of
          NONE => false
        | SOME manifest =>
            (HolbuildFSCacheBackend.ensure_layout local_cache;
             (* Before the copy, which a build worker may restore as soon as
                its manifest lands. *)
             note_remote_copy key;
             case #action (HolbuildCacheTransfer.copy_entry
                             {source = remote_cache_source_with_action remote key manifest,
                              destination = fs_cache_destination_if fits local_cache,
                              stage_dir = HolbuildFSCacheBackend.blobs_dir local_cache}
                             key) of
                 HolbuildCacheBackend.Skipped => false
               | _ => true)
  in
    if remote_entry_expected key then HolbuildRemoteCache.required copy else copy ()
  end

fun copy_remote_cache_entry_using usable root url key =
  copy_remote_cache_entry_if (fn () => true) usable root url key

fun copy_remote_cache_entry root url key = copy_remote_cache_entry_using (fn _ => true) root url key

fun hydrate_remote_cache_key_using usable root key =
  case HolbuildRemoteCacheConfig.url () of
      NONE => false
    | SOME url =>
        (if copy_remote_cache_entry_using usable root url key then
           (cache_trace ("remote cache hydrated: " ^ key); true)
         else
           (cache_trace ("remote cache miss: " ^ key); false))
        handle e as HolbuildRemoteCache.Unavailable _ => raise e
             | e =>
          (* A full disk is not a miss: the entry would be unusable for any
             key, and a rebuild needs the space too. *)
          if String.isSubstring "No space left on device" (General.exnMessage e) then raise e
          else
            (warn ("remote cache entry unusable for " ^ key ^ ": " ^ General.exnMessage e);
             false)

(* Copies the first replica whose manifest passes USABLE, as a restore would
   take: a weaker one copied here would stand in the restore's way.  A key a
   build worker restores (demand_keys) is left to it. *)
fun prefetch_remote_cache_key usable root url key =
  if demand_owns key orelse Option.isSome (HolbuildCache.get_action root key) then ()
  else if copy_remote_cache_entry_if (fn () => not (demand_owns key)) usable root url key then
    cache_trace ("remote cache prefetched: " ^ key)
  else ()

fun ensure_local_cache_entry_using usable root key =
  case HolbuildCache.get_action root key of
      SOME text =>
        if usable text then SOME text
        else if hydrate_remote_cache_key_using usable root key then HolbuildCache.get_action root key
        else SOME text
    | NONE => if hydrate_remote_cache_key_using usable root key then HolbuildCache.get_action root key else NONE

fun publish_remote_cache_key root key =
  case HolbuildRemoteCacheConfig.url () of
      NONE => ()
    | SOME url =>
        let
          val local_cache = HolbuildFSCacheBackend.filesystem root
          val remote = HolbuildRemoteCache.remote url
          val _ = HolbuildCacheTransfer.copy_entry
                    {source = fs_cache_source local_cache,
                     destination = remote_cache_destination remote,
                     stage_dir = HolbuildFSCacheBackend.blobs_dir local_cache}
                    key
        in
          cache_trace ("remote cache published: " ^ key)
        end
        handle e => warn ("could not publish remote cache entry " ^ key ^ ": " ^ General.exnMessage e)

fun publish_remote_cache_key_if_usable root key =
  case HolbuildCache.get_action root key of
      SOME manifest => if cache_entry_usable root key manifest then publish_remote_cache_key root key else ()
    | NONE => ()

fun cache_warning_subject logical source_file =
  String.concat [logical, " (", source_file, ")"]

(* The caller holds the action publication lock, including for a new entry. *)
fun publish_cache_manifest root cache_key subject staged_sig published_sml staged_dat staged_trace
                           staged_extras cache_parents cache_mldeps proof_timeout =
  let
    val manifest_path = HolbuildCache.action_manifest root cache_key
    val sig_hash = cache_blob root staged_sig
    val sml_hash = cache_blob root published_sml
    val dat_hash = cache_blob root staged_dat
    val trace_hash = Option.map (cache_blob root) staged_trace
    val extra_hashes = map (fn (path, staged) => (path, cache_blob root staged)) staged_extras
    fun manifest_with timeout =
      cache_manifest_text {input_key = cache_key, sig_hash = sig_hash,
                           sml_hash = sml_hash,
                           dat_hash = dat_hash,
                           trace_hash = trace_hash,
                           extra_hashes = extra_hashes,
                           parents = cache_parents,
                           mldeps = cache_mldeps,
                           proof_timeout = timeout}
    val manifest = manifest_with proof_timeout
    val existing = HolbuildCache.get_action root cache_key
    fun write_manifest text = HolbuildCache.write_action root {key = cache_key, text = text}
    fun publish_same_outputs old =
      let val old_timeout = cache_manifest_proof_timeout_text cache_key old
          val best_timeout = timeout_min (old_timeout, proof_timeout)
      in
        if timeout_equal (old_timeout, best_timeout) then HolbuildCache.touch_action root cache_key
        else write_manifest (manifest_with best_timeout)
      end
  in
    case existing of
        SOME old =>
          if old = manifest then HolbuildCache.touch_action root cache_key
          else if cache_entry_usable root cache_key old then
            if cache_manifest_outputs_equal cache_key old manifest then publish_same_outputs old
            else if stronger_but_for_dat cache_key manifest old then write_manifest manifest
            else cache_conflict_warning cache_key manifest_path subject old manifest
          else
            write_manifest manifest
      | NONE => write_manifest manifest
  end

(* False in exec-action, which publishes a build's entry to the remote cache
   itself once it has checked it. *)
val publish_builds_remotely = ref true

fun publish_theory_cache subject input_key proof_timeout staged_sig published_sml staged_dat
                         staged_trace staged_extras {parents, mldeps} =
  let
    val root = cache_root ()
    val _ = HolbuildCache.ensure_layout root
    val cache_mldeps = List.filter (not o transient_stage_mldep) mldeps
    fun publish () =
      publish_cache_manifest root input_key subject staged_sig published_sml staged_dat staged_trace
                             staged_extras parents cache_mldeps proof_timeout
    fun skip_locked_publish () = ()
  in
    (HolbuildCache.with_action_publish_lock root input_key publish skip_locked_publish;
     if !publish_builds_remotely then publish_remote_cache_key_if_usable root input_key else ())
    handle e => warn ("could not publish cache entry: " ^ General.exnMessage e)
  end

(* A generated theory's parents and ML dependencies are names; a resolver
   maps the project's to their object stems and load orders, and the rest stay
   names for HOL to find in its sigobj. *)
fun plan_load_stem plan name =
  Option.map (fn node => (load_stem node, HolbuildBuildPlan.load_order plan node))
             (HolbuildBuildPlan.node_named plan name)

fun stable_generated_mldeps mldeps =
  List.filter (not o transient_stage_mldep) mldeps

fun read_name_report kind path =
  let
    val names = String.tokens (fn c => c = #"\n") (read_text path)
    val _ =
      List.app
        (fn name => if valid_mldep_name name then ()
                    else raise Error ("invalid generated theory " ^ kind ^ ": " ^ name))
        names
  in
    unique_strings names
  end

fun read_generated_load_metadata {parents_report, mldeps_report} =
  {parents = read_name_report "parent" parents_report,
   mldeps = read_name_report "ML dependency" mldeps_report}

fun generated_theory_loads resolve {parents, mldeps} =
  let
    fun load name =
      case resolve name of
          SOME (stem, order) => (order, stem)
        | NONE => (HolbuildBuildPlan.external_load_order name, name)
    val names = map (fn parent => parent ^ "Theory") parents @ stable_generated_mldeps mldeps
  in
    map #2 (HolbuildBuildPlan.sort_by_load_order #1 (unique_by #2 (map load names)))
  end

fun write_local_theory_manifests plan node generated_metadata =
  let
    val {sig_path, sml_path, script_uo, theory_ui, theory_uo, ...} = theory_outputs node
    val theory_loads = generated_theory_loads (plan_load_stem plan) generated_metadata
    val script_loads = manifest_loads plan node
  in
    write_object_manifest theory_ui [sig_path];
    write_object_manifest theory_uo (theory_loads @ [sml_path]);
    write_object_manifest script_uo (script_loads @ [source_file node])
  end

(* Also the theory's checkpoints, unless KEEP_CHECKPOINTS (build
   --no-checkpoint-saves). *)
fun remove_failed_cache_outputs keep_checkpoints project node =
  let
    val {sig_path, sml_path, data_path, script_uo, theory_ui, theory_uo} = theory_outputs node
    val trace_path = drop_suffix ".dat" data_path ^ ".tr.gz"
    (* Invalidate HOL load manifests before removing their targets.  If another
       reader observes the artifact directory while we discard a bad cache entry,
       it should see the theory as unavailable, not a .uo that still points at a
       now-missing generated Theory.sml. *)
    val manifest_paths =
      [script_uo, hfs_remapped_path script_uo,
       theory_ui, hfs_remapped_path theory_ui,
       theory_uo, hfs_remapped_path theory_uo]
    val payload_paths =
      [data_path, hfs_remapped_path data_path,
       sig_path, hfs_remapped_path sig_path,
       sml_path, hfs_remapped_path sml_path,
       trace_path, hfs_remapped_path trace_path]
  in
    List.app remove_file (manifest_paths @ payload_paths);
    if keep_checkpoints then () else remove_checkpoint_family (checkpoint_base project node)
  end

datatype theory_cache_restore = CacheMiss | CacheRestored of real option

val cache_key_role = "source/dependency key"

(* A cache entry's manifest, checked for a restore: no transient stage mldep,
   the declared extra outputs (any, given NONE), a trace when one is required, and a timeout
   contract at least as strict as the one requested.  Raises
   `Error "cache entry not found"` on a miss. *)
fun checked_cache_entry allow_timeout_discrepancy {root, input_key, subject, expected_extra_outputs,
                                                  requested_timeout, require_trace} =
  let
    val manifest = HolbuildCache.action_manifest root input_key
    val manifest_text =
      case ensure_local_cache_entry_using
             (manifest_timeout_satisfies allow_timeout_discrepancy requested_timeout) root input_key of
          SOME text => text
        | NONE => (cache_trace ("cache miss: " ^ subject ^ " " ^ cache_key_role ^ "=" ^ input_key ^ " (no manifest)");
                   raise Error "cache entry not found")
    val _ =
      case transient_stage_mldep_in_manifest manifest_text of
          SOME dep => transient_cache_manifest_error root input_key manifest manifest_text dep
        | NONE => ()
    val manifest_lines = cache_manifest_lines manifest_text
    val blobs as {extra_hashes, trace_hash, ...} = cache_manifest_blobs_from_lines input_key manifest_lines
    val _ =
      case expected_extra_outputs of
          NONE => ()
        | SOME expected =>
            if map #1 extra_hashes = expected then ()
            else raise Error "cache manifest extra outputs do not match the action declaration"
    val _ =
      if require_trace andalso not (Option.isSome trace_hash) then
        raise Error "cache manifest missing blob role: trace"
      else ()
    val proof_timeout = cache_manifest_proof_timeout manifest_lines
    val _ =
      if cache_timeout_satisfies allow_timeout_discrepancy requested_timeout proof_timeout then ()
      else raise Error ("cache entry built with insufficient tactic-timeout contract: built " ^
                        timeout_text proof_timeout ^ ", requested " ^ timeout_text requested_timeout)
  in
    {blobs = blobs, proof_timeout = proof_timeout, manifest_text = manifest_text}
  end

(* Installs a checked cache entry's outputs at the given paths, its extra
   outputs where `extra_destination` puts each declaration, and its load
   manifests with `write_manifests`.  COPY puts a blob at a path, SML_TEXT
   gives the text of the .sml blob, which DST may hold after, OBJECT puts
   an installed file's .hol/objs copy, and REFRESH marks the entry used
   once its blobs are in place.  Returns the entry's proof timeout and the
   .sml text written. *)
fun install_cache_entry {copy, sml_text, object, refresh} input_key subject
                        {blobs = {sig_hash, sml_hash, dat_hash, trace_hash, extra_hashes, parents, mldeps},
                         proof_timeout, manifest_text = _}
                        {outputs = {sig_path, sml_path, data_path}, extra_destination, write_manifests} =
  let
    val trace_path = drop_suffix ".dat" data_path ^ ".tr.gz"
    val _ = copy dat_hash data_path
    val _ = object data_path
    val _ = copy sig_hash sig_path
    val _ = object sig_path
    val text = replace_all cache_sml_token data_path (sml_text sml_hash sml_path)
  in
    write_text sml_path text;
    object sml_path;
    (case trace_hash of
         NONE => ()
       | SOME hash =>
           (copy hash trace_path;
            object trace_path));
    List.app
      (fn (declaration, hash) =>
          let val destination = extra_destination declaration
          in ensure_parent destination; copy hash destination end)
      extra_hashes;
    write_manifests {parents = parents, mldeps = mldeps};
    refresh ();
    cache_trace ("cache hit: " ^ subject ^ " " ^ cache_key_role ^ "=" ^ input_key);
    {proof_timeout = proof_timeout, sml_text = text}
  end

fun materialize_theory_cache keep_checkpoints verify_cache allow_timeout_discrepancy project plan input_key requested_timeout require_trace node =
  let
    val root = cache_root ()
    val subject = logical_name node
    val entry =
      checked_cache_entry allow_timeout_discrepancy
        {root = root, input_key = input_key, subject = subject,
         expected_extra_outputs = SOME (source_extra_output_declarations plan node),
         requested_timeout = requested_timeout, require_trace = require_trace}
    val {sig_path, sml_path, data_path, ...} = theory_outputs node
    val extra_output_paths = source_extra_output_paths plan node
    val _ = claim_extra_outputs project node extra_output_paths
    fun write_manifests metadata =
      (record_materialized_extra_outputs project node extra_output_paths;
       write_local_theory_manifests plan node metadata)
  in
    CacheRestored
      (#proof_timeout
        (install_cache_entry
           {copy = copy_blob verify_cache root,
            sml_text = fn hash => fn dst => (copy_blob verify_cache root hash dst; read_text dst),
            object = fn path => link_or_copy_file path (hfs_remapped_path path),
            (* copy_blob doesn't refresh the blobs it copies. *)
            refresh = fn () => HolbuildCache.touch_action root input_key}
           input_key subject entry
           {outputs = {sig_path = sig_path, sml_path = sml_path, data_path = data_path},
            extra_destination = HolbuildBuildPlan.extra_output_path node,
            write_manifests = write_manifests}))
  end
  handle Error "cache entry not found" => CacheMiss
       | e => (remove_failed_cache_outputs keep_checkpoints project node;
               cache_trace ("cache miss: " ^ logical_name node ^ " " ^
                            cache_key_role ^ "=" ^ input_key ^
                            " (" ^ General.exnMessage e ^ ")");
               warn ("cache entry unusable for " ^ logical_name node ^ ": " ^ General.exnMessage e);
               CacheMiss)

fun metadata_path (project : HolbuildProject.t) node =
  let
    val source = HolbuildBuildPlan.source_of node
    val base = Path.concat(Path.concat(project_artifact_root project, ".holbuild/dep"), #package source)
  in
    Path.concat(base, #relative_path source ^ ".key")
  end

end
end

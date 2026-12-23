structure HolbuildBuildExecTheoryCache =
struct

local
  structure Manifest = HolbuildTheoryCacheManifest
  structure KV = HolbuildKVCodec
  structure Path = OS.Path
  structure Base = HolbuildBuildExecBase
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure Stats = HolbuildCacheRequestStats
in

datatype hol_context = HolState of string

fun hol_context_path (HolState path) = path

fun validate_hol_context context =
  let val path = hol_context_path context
  in
    if Storage.file_exists path then ()
    else
      raise Base.Error
        (String.concat
           ["selected HOL base-state checkpoint is missing\n",
            "checkpoint: ", path, "\n",
            "checkpoint metadata is stale or the checkpoint family was partially removed; remove .holbuild/checkpoints and retry.\n"])
  end

fun tail_text path =
  if not (Storage.file_exists path) then ""
  else
    let
      val tmp = HolbuildTempPath.temporary "log-tail"
      val quoted_path = HolbuildToolchain.quote path
      fun clip command =
        (ignore (OS.Process.system
           (command ^ " 2>/dev/null | tail -n 80 > " ^ HolbuildToolchain.quote tmp));
         Base.read_text tmp handle _ => "")
      val tail = clip ("tail -c 65536 " ^ quoted_path)
      val text =
        if Base.may_have_proof_log_metadata tail then
          let
            fun pattern regex = " -e " ^ HolbuildToolchain.quote regex
            val patterns = String.concat
              (map (fn prefix => pattern ("^" ^ prefix)) Base.proof_log_row_prefixes @
               map (fn delimiter => pattern ("^" ^ delimiter ^ "$")) Base.proof_log_delimiters)
          in clip ("grep -a -v" ^ patterns ^ " " ^ quoted_path ^ " 2>/dev/null | tail -c 65536") end
        else tail
      val _ = Base.remove_file tmp
    in
      text
    end

fun current_logs_enabled () = not (HolbuildStatus.json_mode ())

fun create_current_log_link src NONE = ()
  | create_current_log_link src (SOME dst) =
      if HolbuildActionSandbox.active () orelse not (current_logs_enabled ()) then ()
      else
        (let
           val _ = Base.ensure_parent dst
           val _ = Base.remove_file dst
           val path =
             if Path.isAbsolute src then Storage.canonical_path src
             else Path.concat(OS.FileSys.fullPath (Path.dir src), Path.file src) handle _ => src
         in
           ignore (OS.Process.system ("ln -s " ^ HolbuildToolchain.quote path ^ " " ^ HolbuildToolchain.quote dst))
         end)
        handle _ => ()

fun finalize_current_log src NONE = src
  | finalize_current_log src (SOME dst) =
      if not (current_logs_enabled ()) then src
      else (Base.copy_binary src dst; dst) handle _ => src

fun child_log_detail path =
  if Storage.file_exists path then
    let
      val location = if HolbuildStatus.json_mode () then [] else ["child log: " ^ path]
    in
      String.concatWith "\n"
        (["--- child log tail ---", tail_text path, "--- end child log tail ---"] @ location)
    end
  else if HolbuildStatus.json_mode () then
    "child log was not created"
  else
    "child log was not created: " ^ path

fun echo_child_logs () = Storage.env_bool "HOLBUILD_ECHO_CHILD_LOGS" false
val cache_trace = HolbuildStatus.cache_trace

fun hol_run_file_arg stage file =
  if Storage.canonical_path (Path.dir file) = Storage.canonical_path stage then Path.file file else file

type child_observation =
  {started : LargeInt.int option,
   launched_at : LargeInt.int option,
   outcome : {status : OS.Process.status, ended : LargeInt.int} option}

val unstarted_child : child_observation = {started = NONE, launched_at = NONE, outcome = NONE}

fun delay_child_start (observation : child_observation ref) ms =
  let val {started, launched_at, outcome} = !observation
  in observation := {started = Option.map (fn start => start + ms) started,
                     launched_at = launched_at, outcome = outcome} end

(* Elapsed child time for holdriver. A joined load-ahead child began before
   the HOL phase, so the aggregate becomes NONE. *)
val hol_children_ms : LargeInt.int option ref = ref (SOME 0)

(* These reservations and their waits feed holadmit. holload excludes the waits. *)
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

fun exit_detail_for status signal empty_log =
  case signal of
      SOME s => [hol_signal_marker ^ " " ^ signal_text s]
    | NONE =>
        case status of
            Posix.Process.W_EXITSTATUS w =>
              if empty_log () then
                [hol_silent_exit_marker ^ " (exit status " ^ Word8.fmt StringCvt.DEC w ^ ")"]
              else []
          | _ => []

fun exit_detail status log =
  exit_detail_for (Posix.Process.fromStatus status) (death_signal status) (fn () => Storage.file_size log = 0)

(* Specs carry the tool cache name. Children get its directory through HOLBUILD_TOOL_CACHE_DIR. *)
val tool_cache_name : string option ref = ref NONE

(* Specs carry scratch input content hashes for transport, but action keys
   omit them, so scratch contents must not affect build outputs.
   Children see the corresponding paths, staged on a worker, in HOLBUILD_SCRATCH_INPUT. *)
val scratch_input_files : string list ref = ref []
val scratch_input_bindings : (string * string) list ref = ref []
val scratch_input_paths : string list ref = ref []

(* What a script can read besides its action's own inputs. *)
type script_inputs = {tool_cache : {name : string, dir : string} option, scratch : string list}

val no_script_inputs : script_inputs = {tool_cache = NONE, scratch = []}

fun script_inputs () : script_inputs =
  {tool_cache = case (!tool_cache_name, !Base.tool_cache_dir) of
                    (SOME name, SOME dir) => SOME {name = name, dir = dir}
                  | _ => NONE,
   scratch = !scratch_input_paths}

val tool_cache_env = "HOLBUILD_TOOL_CACHE_DIR"
val scratch_input_env = "HOLBUILD_SCRATCH_INPUT"

fun action_tool_path root name = OS.FileSys.fullPath root ^ "/.holbuild/tool-cache/" ^ name
fun action_scratch_path root sha = OS.FileSys.fullPath root ^ "/.holbuild/scratch/" ^ sha

fun theory_input_env {tools, scratch} =
  let
    fun unset name = if isSome (OS.Process.getEnv name) then ["-u", name] else []
  in
    (if isSome tools then [] else unset tool_cache_env) @
    (if null scratch then unset scratch_input_env else []) @
    (case tools of SOME dir => [tool_cache_env ^ "=" ^ dir] | NONE => []) @
    (if null scratch then [] else [scratch_input_env ^ "=" ^ String.concatWith ":" scratch])
  end

fun source_load_context policy_target start =
  (if policy_target then "target-" else "nontarget-") ^ start

fun loads_deps_itself load_context = String.isSuffix "-cold" load_context

(* Called with each HOL child's load context as its process starts. *)
val on_child_launch = ref (fn (_ : string) => ())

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

datatype failure_barrier = PrefixFailure of string | EditFailure of string

fun run_hol_files_to_log_prepared {token, on_lease, child_time, tools, scratch, ready, missing_loads, monitor}
                                     (observation : child_observation ref)
                                     tc oom_score stage workdir prepare log_name current_log error_message =
  let
    val log = Path.concat(stage, log_name)
    val _ = Base.ensure_parent log
    val _ = create_current_log_link log current_log
    val started = Time.toMilliseconds (Time.now ())
    val _ = observation := {started = SOME started, launched_at = NONE, outcome = NONE}
    (* The child is the only one this process admits meanwhile: a load
       ahead's driver starts none while its child runs. *)
    val before_run = admission_totals ()
    val launch_context = ref ""
    (* Load-phase accounting includes launch preparation. *)
    fun on_start () =
      let val (_, wait) = admission_since before_run
      in
        observation := {started = SOME (started + wait), launched_at = SOME (Time.toMilliseconds (Time.now ())),
                        outcome = NONE};
        HolbuildHolSharedCache.note_hol_start ();
        !on_child_launch (!launch_context)
      end
    fun record_admission () =
      let val (count, ms) = admission_since before_run
      in
        hol_children_admitted := !hol_children_admitted + count;
        hol_children_admission_ms := !hol_children_admission_ms + ms
      end
    fun argv () =
      let
        val (load_context, context, files) = prepare ()
        val _ = launch_context := load_context
        val prefix_env = "HOLBUILD_EARLY_FAILURE"
        val edit_env = "HOLBUILD_EDIT_FAILURE"
        val clear_failure = List.concat (map (fn name =>
          if isSome (OS.Process.getEnv name) then ["-u", name] else []) [prefix_env, edit_env])
        val failure_env =
          case ready of NONE => []
            | SOME (PrefixFailure path) => [prefix_env ^ "=" ^ path]
            | SOME (EditFailure path) => [edit_env ^ "=" ^ path]
        val tool_env =
          clear_failure @
          theory_input_env {tools = tools, scratch = scratch} @
          (if Base.timing_source_loads ()
           then ["HOLBUILD_TIMING_SOURCE_LOADS=1", "HOLBUILD_SOURCE_LOAD_CONTEXT=" ^ load_context]
           else []) @
          (if missing_loads then [Base.report_missing_loads_env ^ "=1"] else []) @
          failure_env
      in
        (if null tool_env then [] else "env" :: tool_env) @
        HolbuildToolchain.theory_run_argv tc @
        (if String.isSuffix "-prefix" load_context
         then ["--minheap=" ^ Int.toString (Int.min (32, getOpt (#maxheap tc, 32)))]
         else []) @ ["--noconfig"] @
        ["--holstate", hol_context_path context] @ map (hol_run_file_arg workdir) files
      end
    val status =
      (case HolbuildToolchain.run_scored_in_dir_to_file_prepared token on_lease
              on_start monitor [Base.statement_error_env ^ "=1"] (SOME oom_score) workdir argv log of
           SOME status => status
         | NONE => raise PreloadUnavailable)
      before record_admission ()
      handle HolbuildToolchain.Error msg =>
        (record_admission ();
         if HolbuildActionSandbox.active () andalso not (!HolbuildActionSandbox.child_completed) then
           raise HolbuildActionSandbox.Error msg
         else raise Base.Error msg)
    val ended = Time.toMilliseconds (Time.now ())
    val {started = load_start, launched_at, ...} = !observation
    val _ = observation := {started = load_start, launched_at = launched_at,
                           outcome = SOME {status = status, ended = ended}}
    val _ = hol_children_ms := Option.map (fn ms => ms + child_time (started, ended)) (!hol_children_ms)
    val detail_log = finalize_current_log log current_log
  in
    if HolbuildToolchain.success status then
      if echo_child_logs () then HolbuildStatus.message_stdout (Base.read_text log handle _ => "") else ()
    else
      raise Base.Error (String.concatWith "\n"
        ([error_message] @ exit_detail status log @ [child_log_detail detail_log]))
  end

fun run_hol_files_to_log_with_failure ready monitor observation tc load_context oom_score stage workdir context files log_name current_log error_message =
  run_hol_files_to_log_prepared
    {token = NONE, on_lease = fn _ => (), child_time = fn (started, ended) => ended - started,
     tools = !Base.tool_cache_dir, scratch = !scratch_input_paths, ready = ready,
     missing_loads = !Base.report_missing_loads, monitor = monitor}
    observation tc oom_score stage workdir (fn () => (load_context, context, files)) log_name current_log error_message

val run_hol_files_to_log = run_hol_files_to_log_with_failure NONE NONE

fun toolchain_base_context tc = HolState (HolbuildToolchain.base_state tc)

val cutoff_version = 1

exception NonportableTheorySml of string

fun require_portable_theory_sml path text =
  let
    fun literal_end body =
      let
        val (_, rest) = Substring.splitl (fn c => c <> #"\"" andalso c <> #"\\") body
      in
        case Substring.first rest of
            SOME #"\\" => literal_end (Substring.triml 2 rest)
          | _ => rest
      end
    fun has_absolute_dat text =
      let
        val (_, quoted) = Substring.position "\"/" text
      in
        if Substring.isEmpty quoted then false
        else
          let
            val body = Substring.triml 1 quoted
            val rest = literal_end body
            val literal = Substring.slice (body, 0, SOME (Substring.size body - Substring.size rest))
          in
            (not (Substring.isEmpty rest) andalso Substring.isSuffix ".dat" literal) orelse
            has_absolute_dat (Substring.triml 1 rest)
          end
      end
  in
    if String.isSubstring "__HOLBUILD_THEORY_DAT_LOAD__" text orelse has_absolute_dat (Substring.full text)
    then raise NonportableTheorySml (path ^ ": Theory.sml names a fixed .dat path")
    else ()
  end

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

(* The markers are on the line after the first, where run_hol_files_to_log
   puts them; the child's own output comes later, after
   "--- child log tail ---". *)
fun hol_exit_line marker text =
  case String.fields (fn c => c = #"\n") text of
      _ :: second :: _ =>
        if String.isPrefix marker second then SOME second else NONE
    | _ => NONE

val hol_silent_exit_line = hol_exit_line hol_silent_exit_marker

(* Defensive recovery for already-invalid checkpoint artifacts. Holbuild should
   preserve parent/child heap families atomically; this path is not a substitute
   for that invariant. It keeps old/manual/interrupted artifacts from surfacing
   as source proof failures.  A stale/manual checkpoint can load as a valid
   PolyML heap while still missing holbuild's runtime prelude; retry that case
   from a fresh dependency context too.  Other ML static errors are not retried:
   they come from the source run after the checkpoint, and retrying from earlier
   contexts repeats them after discarding valid checkpoints. *)
fun invalid_checkpoint_retryable base_context run_context msg =
  (Option.isSome (find_substring "Couldn't load HOL base-state" msg) orelse
   Option.isSome (find_substring "selected HOL base-state checkpoint is missing" msg) orelse
   Option.isSome (find_substring "Structure (HolbuildRuntime) has not been declared" msg)) andalso
  hol_context_path run_context <> hol_context_path base_context

fun remove_loaded_checkpoint_descendants base deps_key deps_loaded
      (theorem_checkpoints : HolbuildTheoryCheckpoints.checkpoint list)
      (declaration_checkpoints : HolbuildTheoryCheckpoints.declaration_checkpoint list) loaded_path =
  if loaded_path = deps_loaded then
    Storage.remove_deps_checkpoint_family base deps_key deps_loaded
  else if List.exists (fn c => loaded_path = #failed_prefix_path c) theorem_checkpoints then
    Base.remove_checkpoint loaded_path
  else if List.exists (fn c => loaded_path = #context_path c) theorem_checkpoints orelse
          List.exists (fn c => loaded_path = #context_path c) declaration_checkpoints then
    (Storage.remove_theorem_checkpoints_for_deps base deps_key;
     Storage.remove_declaration_checkpoints_for_deps base deps_key)
  else
    Base.remove_checkpoint loaded_path

fun preserve_log src dst =
  if Storage.file_exists src then
    (Base.ensure_parent dst; Base.copy_binary src dst; SOME dst)
    handle _ => SOME src
  else NONE

fun preserve_debug_log src dst =
  if Storage.file_exists src then
    (Base.ensure_parent dst; Base.copy_binary src dst; SOME dst)
    handle _ => NONE
  else NONE

datatype captured_output = RetainedLog of string | EphemeralSpool of string

fun captured_output_path (RetainedLog path) = path
  | captured_output_path (EphemeralSpool path) = path

fun captured_output_retained (RetainedLog _) = true
  | captured_output_retained (EphemeralSpool _) = false

fun stage_build_output stage = Path.concat(stage, Base.script_build_log_file)

(* Validate the range recorded by the script's error sink. Read a bounded
   excerpt and only the suffix after the diagnostic, never the whole log. *)
fun script_error_excerpt stage =
  let
    val receipt = Path.concat (stage, Base.script_error_file)
    fun read_range first ending =
      let
        val (fd, info) = HolbuildFileUtil.open_regular_fd (stage_build_output stage)
        val total = Posix.FileSys.ST.size info
        val limit = Position.fromInt 65536
        fun read start count =
          (ignore (Posix.IO.lseek (fd, start, Posix.IO.SEEK_SET));
           Byte.bytesToString (Posix.IO.readVec (fd, Position.toInt count)))
        val lines = String.fields (fn c => c = #"\n")
        val blank = CharVector.all Char.isSpace
        fun natural value = value <> "" andalso CharVector.all Char.isDigit value
        fun timing_field field =
          case KV.pair field of SOME (name, value) => name <> "" andalso natural value | NONE => false
        fun matches key valid field =
          Option.getOpt (Option.map valid (KV.value key field), false)
        fun named_time key field = matches key natural field
        fun phase_footer fields =
          case (fields, rev fields) of
              (load_end :: _, ending :: part_end :: _ :: _) =>
                named_time "holloadend" load_end andalso
                named_time "holexitmark" ending andalso named_time "holpartend" part_end andalso
                List.all timing_field fields
            | _ => false
        fun source_totals fields =
          ListPair.allEq (fn (key, field) => named_time key field)
            (["srclib", "srclibn", "srcrt", "srcrtn", "srcthy", "srcthyn"], fields)
        fun is_label key field = matches key (fn value => value <> "") field
        fun seconds value =
          case String.fields (fn c => c = #".") value of
              [whole, fraction] => natural whole andalso size fraction = 3 andalso natural fraction
            | _ => false
        fun line_range value =
          case String.fields (fn c => c = #"-") value of
              [first, last] => natural first andalso natural last
            | _ => false
        fun stretch kind elapsed range =
          (kind = "kind=gap" orelse kind = "kind=tail") andalso
          matches "seconds" seconds elapsed andalso matches "lines" line_range range
        (* These are the timing reports written by the child's exit hooks. *)
        fun exit_report line =
          case String.tokens Char.isSpace line of
              "holbuild" :: "hol-phases" :: fields => phase_footer fields orelse source_totals fields
            | ["holbuild", "script-timing", "kind=export", elapsed] => matches "seconds" seconds elapsed
            | ["holbuild", "script-timing", kind, elapsed, range] => stretch kind elapsed range
            | ["holbuild", "script-timing", kind, elapsed, range, longest, phrase_time] =>
                stretch kind elapsed range andalso matches "longest-phrase" line_range longest andalso
                matches "phrase-seconds" seconds phrase_time
            | ["holbuild", "source-load", context, kind, name, count, total, self] =>
                is_label "ctx" context andalso is_label "kind" kind andalso is_label "name" name andalso
                named_time "n" count andalso named_time "total_us" total andalso named_time "self_us" self
            | _ => false
        fun from_header [] = []
          | from_header (text as line :: rest) =
              if String.isPrefix "Exception raised at " line then text else from_header rest
        fun excerpt () =
          if first < 0 orelse first >= ending orelse ending > total orelse total - ending > limit then NONE
          else
            let val suffix = read ending (total - ending)
            in
              if size suffix <> Position.toInt (total - ending) orelse
                 not (List.all (fn line => blank line orelse exit_report line) (lines suffix))
              then NONE
              else
                let
                  (* Read one extra byte to locate the UTF-8 clipping boundary. *)
                  val bytes = read first (Position.min (ending - first, limit + 1))
                  val preview = HolbuildDiagnosticLimits.utf8_prefix bytes (Position.toInt limit)
                in
                  case from_header (lines preview) of
                      [] => NONE
                    | text => SOME (String.concatWith "\n" (List.take (text, Int.min (12, List.length text))))
                end
            end
      in
        (excerpt () handle e => (Posix.IO.close fd; raise e)) before Posix.IO.close fd
      end
    val (input, _) = HolbuildFileUtil.open_regular receipt
    val offset_text = HolbuildFileUtil.with_input_stream input (fn input => TextIO.inputN (input, 128))
  in
    if size offset_text = 128 then NONE
    else
      case String.tokens Char.isSpace offset_text of
          [first, ending] =>
            (case (Position.fromString first, Position.fromString ending) of
                 (SOME start, SOME stop) => read_range start stop
               | _ => NONE)
        | _ => NONE
  end
  handle IO.Io _ => NONE | OS.SysErr _ => NONE | Overflow => NONE

fun available_output path = if Storage.file_exists path then SOME path else NONE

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
    (Storage.current_checkpoint_failure_log log_dir)

val large_log_warning_threshold = 65536

fun retained_log_warning path =
  String.concat ["instrumented log warning: log is ", Position.toString (Storage.file_size path),
                 " bytes (>64 KiB); do not read the whole log. Use the summary above; ",
                 "only read targeted ranges if explicitly needed.\n"]

(* An action's root is emptied when it ends, and its log goes back as the
   action's log, so a path inside it means nothing to the reader. *)
fun retained_log_reference output =
  if HolbuildStatus.json_mode () orelse HolbuildActionSandbox.active () then ""
  else
    case output of
        SOME (RetainedLog path) =>
          if Storage.file_size path > Position.fromInt large_log_warning_threshold then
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
        SOME (RetainedLog path) => {log = SOME path, scan = NONE}
      | _ => HolbuildStatus.no_debug_artifacts

fun error_with_captured_output message output =
  let val artifacts = captured_output_debug_artifacts output
  in
    if HolbuildStatus.debug_artifacts_empty artifacts then Base.Error message
    else Base.BuildFailure (HolbuildStatus.inferred_failure message artifacts)
  end

fun cache_root () = HolbuildCache.cache_root ()

fun timeout_text NONE = "none"
  | timeout_text (SOME seconds) = Real.toString seconds

val parse_timeout_text = Manifest.parse_timeout_text
val timeout_satisfies = Manifest.timeout_satisfies

fun cache_timeout_satisfies allow_discrepancy requested built =
  allow_discrepancy orelse timeout_satisfies requested built

fun timeout_min (NONE, timeout) = timeout
  | timeout_min (timeout, NONE) = timeout
  | timeout_min (SOME a, SOME b) = SOME (Real.min(a, b))

fun timeout_equal (NONE, NONE) = true
  | timeout_equal (SOME a, SOME b) = Real.== (a, b)
  | timeout_equal _ = false

(* Installed theory metadata and checkpoint sidecars without this field
   predate configurable timeouts. *)
val legacy_default_proof_timeout = SOME 2.5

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

fun store_blob root hash path =
  case HolbuildCache.publish_blob root {hash = hash, src = path} of
      HolbuildCacheBackend.Conflict detail => raise Base.Error ("could not publish cache blob " ^ hash ^ ": " ^ detail)
    | _ => ()

fun extra_blob_role path = "extra:" ^ HolbuildAnalysisProtocol.escape path

fun cache_manifest_text {input_key, sig_hash, sml_hash, dat_hash, trace_hash, extra_hashes,
                         parents, mldeps, proof_timeout} =
  KV.render
    ([Manifest.header,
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

val cache_manifest_lines = Manifest.cache_manifest_lines
val valid_sha1_text = Manifest.valid_sha1_text
fun cache_manifest_blobs_from_lines key lines =
  Manifest.cache_manifest_blobs_from_lines key lines
  handle Manifest.Error msg => raise Base.Error msg

fun run_manifest_outputs key text =
  Manifest.run_manifest_outputs key text
  handle Manifest.Error msg => raise Base.Error msg

fun transient_stage_mldep_in_manifest text =
  first_some
    (fn line =>
        case String.tokens Char.isSpace line of
            ["mldep", dep] => if Manifest.transient_stage_mldep dep then SOME dep else NONE
          | _ => NONE)
    (cache_manifest_lines text)

fun drop_cache_manifest_if_unchanged root cause input_key old_text =
  HolbuildCache.with_action_publish_lock_wait root input_key (fn () =>
    if HolbuildCache.get_action root input_key = SOME old_text then
      (HolbuildCache.remove_action root cause input_key; true)
    else false)

fun transient_cache_manifest_error root input_key manifest manifest_text dep =
  let
    val dropped = drop_cache_manifest_if_unchanged root HolbuildCacheBackend.Transient input_key manifest_text
    val action = if dropped then "; deleted cache manifest" else "; cache manifest not deleted because manifest changed"
  in
    raise Base.Error ("cache manifest contains transient stage mldep: " ^ dep ^ action)
  end

fun cache_manifest_proof_timeout lines =
  Manifest.cache_manifest_proof_timeout lines
  handle Manifest.Error msg => raise Base.Error msg

(* Try a replica with an unreadable timeout contract and let restore validate it. *)
fun manifest_timeout_satisfies allow_discrepancy requested text =
  cache_timeout_satisfies allow_discrepancy requested (cache_manifest_proof_timeout (cache_manifest_lines text))
  handle _ => true

fun current_theory_manifest key usable text =
  not (Manifest.retired_theory_manifest key text) andalso usable text

fun cache_manifest_contract key text =
  Manifest.cache_manifest_contract key text
  handle Manifest.Error msg => raise Base.Error msg

fun cache_manifest_outputs_equal input_key left right =
  if Manifest.is_run_manifest left orelse Manifest.is_run_manifest right then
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
  Manifest.cache_manifest_outputs_equal_but_dat input_key left right
  handle Manifest.Error msg => raise Base.Error msg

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
    Base.warn (String.concat
      ["cache entry already exists with different outputs for ", subject, ": ", cache_key,
       "\n  existing cache entry: ", manifest_path,
       "\n  existing outputs: ", cache_manifest_output_summary old_outputs,
       "\n  new outputs: ", cache_manifest_output_summary new_outputs])
  end
  handle _ =>
    Base.warn ("cache entry already exists with different outputs for " ^ subject ^ ": " ^ cache_key ^
          "\n  existing cache entry: " ^ manifest_path)

fun install_blob fetch hash dst =
  case fetch {hash = hash, dst = dst} of
      HolbuildCacheBackend.Hit => ()
    | HolbuildCacheBackend.Miss => raise Base.Error ("cache blob missing: " ^ hash)
    | HolbuildCacheBackend.Corrupt detail => raise Base.Error ("cache blob missing or corrupt: " ^ hash ^ " (" ^ detail ^ ")")

fun fs_cache_source cache : HolbuildCacheTransfer.source =
  {get_action = HolbuildFSCacheBackend.get_action cache,
   fetch_blob = HolbuildFSCacheBackend.fetch_blob cache}

fun fs_cache_destination_if fits cache : HolbuildCacheTransfer.destination =
  {has_blob = HolbuildFSCacheBackend.verify_blob cache,
   put_action = HolbuildFSCacheBackend.put_action_if fits cache,
   publish_blob = HolbuildFSCacheBackend.consume_verified_blob cache}

(* The HTTP cache has no compare-and-swap operation.  Re-read after each
   authorized replacement and retry a weaker observation, but retain the
   restore-time compatibility check as the correctness boundary. *)
val remote_theory_publish_attempts = 3

(* Publishes request over the remote's last known entry for its key. A
   miss is followed by a PUT, without another read before it. Returns the
   verified entry when publication read it back, including any revalidating
   read. FITS_REMOTE_PARENTS says the request's .dat records the parents
   the remote cache holds, as a worker's
   does: then an entry that differs from it only in the .dat is the same
   entry, ranked by its timeout contract.  A client's may record parents it
   built itself, so its .dat is never put over another. *)
fun publish_theory_action fits_remote_parents remote initial_resident (request as {key, text}) =
  let
    val incoming = cache_manifest_contract key text
    val verified = ref NONE
    val retired = Manifest.retired_theory_manifest key
    fun read () = HolbuildRemoteCache.get_action remote key
    fun conflict detail = HolbuildCacheBackend.Conflict ("remote theory action " ^ key ^ ": " ^ detail)
    fun repair_replicas should_replace =
      HolbuildRemoteCache.repair_action_replicas remote
        {key = key, text = text, attempts = remote_theory_publish_attempts, should_replace = should_replace}
    fun compatible resident_text non_timeout_text =
      non_timeout_text = #non_timeout_text incoming orelse
      (fits_remote_parents andalso cache_manifest_outputs_equal_but_dat key text resident_text)
    fun compatible_contract resident_text =
      let val resident = cache_manifest_contract key resident_text
      in
        if compatible resident_text (#non_timeout_text resident) then resident
        else raise Base.Error "resident manifest differs outside proof-timeout"
      end
    fun remote_sml_is_nonportable hash =
      let
        val path = HolbuildTempPath.temporary "resident-theory-sml"
        fun check () =
          case HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.fetch_blob remote {hash = hash, dst = path}) of
              HolbuildCacheBackend.Hit =>
                ((require_portable_theory_sml path (Base.read_text path); false)
                 handle NonportableTheorySml _ => true)
            | _ => false
      in
        check () before Base.remove_file path
        handle e => (Base.remove_file path; raise e)
      end
    fun attempt attempts resident =
      let
        fun retry detail =
          if attempts > 1 then attempt (attempts - 1) (read ())
          else conflict detail
        fun verify result =
          case HolbuildRemoteCache.required read of
              NONE => retry "action missing after publication"
            | SOME observed_text =>
                if retired observed_text then
                  raise HolbuildRemoteCache.Unavailable
                    ("could not replace remote cache entry " ^ key ^ ", which still uses a retired format")
                else
                  let val observed = compatible_contract observed_text
                  in
                    if Manifest.timeout_at_least_as_strong (#proof_timeout observed) (#proof_timeout incoming) then
                      (verified := SOME observed_text; result)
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
              if retired resident_text then
                (Base.warn ("replacing remote cache entry " ^ key ^ ": it uses a retired format");
                 repair_replicas retired;
                 verify HolbuildCacheBackend.Published)
              else
                let val resident = cache_manifest_contract key resident_text
                in
                  if #sml_hash resident <> #sml_hash incoming andalso remote_sml_is_nonportable (#sml_hash resident) then
                    (Base.warn ("replacing remote cache entry " ^ key ^ ": Theory.sml names a fixed .dat path");
                     HolbuildRemoteCache.revalidating (fn () =>
                       (repair_replicas (fn observed => observed = resident_text);
                        verify HolbuildCacheBackend.Published)))
                  else if not (compatible resident_text (#non_timeout_text resident)) then
                    conflict "resident manifest differs outside proof-timeout"
                  else if Manifest.timeout_at_least_as_strong (#proof_timeout resident) (#proof_timeout incoming) then
                    HolbuildCacheBackend.AlreadyPresent
                  else if Manifest.timeout_at_least_as_strong (#proof_timeout incoming) (#proof_timeout resident) then
                    replace_weaker ()
                  else
                    conflict "proof-timeout contracts are incomparable"
                end
      end
    val result = attempt remote_theory_publish_attempts initial_resident
    fun weaker resident_text =
      retired resident_text orelse
      (let val resident = compatible_contract resident_text
       in not (Manifest.timeout_at_least_as_strong (#proof_timeout resident) (#proof_timeout incoming)) end)
      handle Base.Error detail => raise HolbuildRemoteCache.Error detail
           | Manifest.Error detail => raise HolbuildRemoteCache.Error detail
    val _ =
      if Option.isSome initial_resident andalso Option.isSome (#proof_timeout incoming) andalso
         (case result of HolbuildCacheBackend.Published => true
                       | HolbuildCacheBackend.AlreadyPresent => true | _ => false) then
        repair_replicas weaker
      else ()
  in
    (result, !verified)
  end
  handle e as HolbuildRemoteCache.Unavailable _ => raise e
       | e => (HolbuildCacheBackend.Conflict (General.exnMessage e), NONE)

fun put_remote_theory_action remote _ (request as {key, ...}) =
  #1 (publish_theory_action false remote (HolbuildRemoteCache.get_action remote key) request)

fun remote_cache_destination remote : HolbuildCacheTransfer.destination =
  (* Publishing also records the blob size needed by action metadata.  A
     remote HEAD alone cannot replace that step. *)
  {has_blob = fn _ => false,
   put_action = put_remote_theory_action remote,
   publish_blob = HolbuildRemoteCache.publish_hashed_blob remote}

val remote_copied_keys = HolbuildSyncSet.create ()
val note_remote_copy = HolbuildSyncSet.add remote_copied_keys
val copied_from_remote = HolbuildSyncSet.member remote_copied_keys

(* The forced or traced theories whose restored log is the one a remote
   worker's HOL run reported with its latest done in this process. *)
val remote_run_keys = HolbuildSyncSet.create ()
val note_remote_run = HolbuildSyncSet.add remote_run_keys
val forget_remote_run = HolbuildSyncSet.remove remote_run_keys
val ran_remotely = HolbuildSyncSet.member remote_run_keys

(* The keys of the actions a remote batch this process follows reported
   done: their entries must be in the remote cache, maybe on the finishing
   worker's node only, so they are read as required (HolbuildRemoteCache.
   required).  Kept here, as the threads that restore or prefetch them don't
   carry the caller's intent. *)
val expected_remote_mutex = Mutex.mutex ()
val expected_remote_keys = HolbuildSyncSet.create_with_mutex expected_remote_mutex
val expect_remote_entry = HolbuildSyncSet.add expected_remote_keys
val remote_entry_expected = HolbuildSyncSet.member expected_remote_keys

(* Check-only passes leave no outputs for a later restore or export to find. *)
local
  val verdicts = ref (Binarymap.mkDict String.compare)
  fun with_verdicts f =
    (Mutex.lock expected_remote_mutex;
     (f () handle e => (Mutex.unlock expected_remote_mutex; raise e)) before Mutex.unlock expected_remote_mutex)
in
  fun note_checked_verdict key (outcome : HolbuildStatus.outcome) =
    with_verdicts (fn () => verdicts := Binarymap.insert (!verdicts, key, outcome))
  fun checked_verdict key = with_verdicts (fn () => Binarymap.peek (!verdicts, key))
  fun forget_checked_verdicts () = with_verdicts (fn () => verdicts := Binarymap.mkDict String.compare)
end

(* The keys of the theories build workers are restoring or building.  A
   prefetch asks before it puts an entry into the local cache, under the
   action publication lock, the lock a restore drops an entry not fitting
   its parents under: a dropped entry put back by a prefetch still in flight
   would stand in the way of the copy the restore takes instead. *)
val demand_keys = HolbuildSyncSet.create ()
val demand_owns = HolbuildSyncSet.member demand_keys
fun with_demand_key key f = HolbuildSyncSet.with_member demand_keys key f

local
(* The blobs an entry names can still be on the writer's node only. *)
fun fetch_required_blob remote request =
  HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.fetch_blob remote request)

fun copy_remote_manifest destination local_cache fetch_blob key manifest =
  (HolbuildFSCacheBackend.ensure_layout local_cache;
   note_remote_copy key;
   case #action (HolbuildCacheTransfer.copy_entry
                   {source = {get_action = fn _ => SOME manifest, fetch_blob = fetch_blob},
                    destination = destination,
                    stage_dir = HolbuildFSCacheBackend.blobs_dir local_cache} key) of
       HolbuildCacheBackend.Skipped => false
     | _ => true)

in
(* A remote miss or skipped put returns false. Errors on unusable entries propagate. *)
fun copy_remote_cache_entry_with preferred fits usable root remote key =
  let
    val local_cache = HolbuildFSCacheBackend.filesystem root
    val restorable = current_theory_manifest key usable
    fun lookup () = HolbuildRemoteCache.get_action_using restorable remote key
    fun copy_manifest manifest =
      copy_remote_manifest (fs_cache_destination_if fits local_cache) local_cache (fetch_required_blob remote) key manifest
    fun first () =
      case preferred of
          SOME manifest => if restorable manifest then preferred else lookup ()
        | NONE => lookup ()
    fun copy () =
      case first () of
          NONE => false
        | SOME manifest =>
            (copy_manifest manifest
             handle e as HolbuildCacheTransfer.Error message =>
               if HolbuildRemoteCache.reads_revalidate () orelse
                  not (String.isPrefix "source cache blob missing: " message) then raise e
               else
                 Stats.retry (fn () =>
                   case HolbuildRemoteCache.revalidating lookup of
                       SOME fresh => copy_manifest fresh
                     | NONE => raise e))
  in
    if remote_entry_expected key then HolbuildRemoteCache.required copy else copy ()
  end

fun copy_hinted_cache_entry {active, downloaded, fetch_time, lock_time, publish_time} local_cache remote {key, text} =
  let
    fun fits () = active () andalso not (HolbuildFSCacheBackend.action_present local_cache key)
    fun timed note f =
      let val timer = Timer.startRealTimer ()
          fun finish () = note (Timer.checkRealTimer timer)
      in (f () before finish ()) handle e => (finish (); raise e) end
    fun fetch (request as {dst, ...}) =
      if not (active ()) then HolbuildCacheBackend.Miss
      else
        case timed fetch_time (fn () =>
          HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.fetch_blob_while active remote request)) of
            HolbuildCacheBackend.Hit =>
              (downloaded (OS.FileSys.fileSize dst); HolbuildCacheBackend.Hit)
          | result => result
    fun put policy entry =
      let
        val timer = Timer.startRealTimer ()
        val waited = ref NONE
        fun locked_fits () = (waited := SOME (Timer.checkRealTimer timer); fits ())
        fun finish () =
          let val elapsed = Timer.checkRealTimer timer
          in
            case !waited of
                NONE => lock_time elapsed
              | SOME wait => (lock_time wait; publish_time (Time.- (elapsed, wait)))
          end
      in
        (HolbuildFSCacheBackend.put_action_if locked_fits local_cache policy entry before finish ())
        handle e => (finish (); raise e)
      end
    val destination : HolbuildCacheTransfer.destination =
      {has_blob = HolbuildFSCacheBackend.verify_blob local_cache,
       put_action = put,
       publish_blob = fn request => timed publish_time (fn () => HolbuildFSCacheBackend.consume_verified_blob local_cache request)}
  in
    fits () andalso current_theory_manifest key (fn _ => true) text andalso
    copy_remote_manifest destination local_cache fetch key text
  end
end

fun copy_remote_cache_entry_if fits usable root url key =
  copy_remote_cache_entry_with NONE fits usable root (HolbuildRemoteCache.remote url) key

fun copy_remote_cache_entry_using usable root url key =
  copy_remote_cache_entry_if (fn () => true) usable root url key

fun copy_remote_cache_entry root url key = copy_remote_cache_entry_using (fn _ => true) root url key

fun hydrate_remote_cache_key_with preferred usable root key =
  case HolbuildRemoteCacheConfig.url () of
      NONE => false
    | SOME url =>
        (let
           (* The remote that read the manifest also recorded its blob sizes. *)
           val (remote, manifest) =
             case preferred of
                 SOME (remote, text) => (remote, SOME text)
               | NONE => (HolbuildRemoteCache.remote url, NONE)
         in
           if copy_remote_cache_entry_with manifest (fn () => true) usable root remote key then
             (cache_trace ("remote cache hydrated: " ^ key); true)
           else (cache_trace ("remote cache miss: " ^ key); false)
         end)
        handle e as HolbuildRemoteCache.Unavailable _ => raise e
             | e =>
          (* A full disk is not a miss: the entry would be unusable for any
             key, and a rebuild needs the space too. *)
          if String.isSubstring "No space left on device" (General.exnMessage e) then raise e
          else
            (Base.warn ("remote cache entry unusable for " ^ key ^ ": " ^ General.exnMessage e);
             false)

(* Copies the first replica whose manifest passes USABLE, as a restore would
   take: a weaker one copied here would stand in the restore's way.  A key a
   build worker restores (demand_keys) is left to it. *)
fun prefetch_remote_cache_key usable root url key =
  if demand_owns key orelse Option.isSome (HolbuildCache.get_action root key) then ()
  else if copy_remote_cache_entry_if (fn () => not (demand_owns key)) usable root url key then
    cache_trace ("remote cache prefetched: " ^ key)
  else ()

val hydrate_remote_cache_key_using = hydrate_remote_cache_key_with NONE

fun ensure_local_cache_entry_with preferred usable root key =
  case HolbuildCache.get_action root key of
      SOME text =>
        let val retired = Manifest.retired_theory_manifest key text
        in
          if not retired andalso usable text then SOME text
          else if hydrate_remote_cache_key_with preferred usable root key then HolbuildCache.get_action root key
          else if retired then NONE else SOME text
        end
    | NONE => if hydrate_remote_cache_key_with preferred usable root key then HolbuildCache.get_action root key else NONE

val ensure_local_cache_entry_using = ensure_local_cache_entry_with NONE

fun require_portable_cache_entry root key manifest =
  let val {sml_hash, ...} = cache_manifest_blobs_from_lines key (cache_manifest_lines manifest)
      val path = HolbuildCache.blob_path root sml_hash
  in require_portable_theory_sml path (Base.read_text path) end

fun publish_remote_cache_key root key =
  case HolbuildRemoteCacheConfig.url () of
      NONE => ()
    | SOME url =>
        let val remote = HolbuildRemoteCache.remote url
        in
          if HolbuildRemoteCache.read_only remote then ()
          else
            let
              val local_cache = HolbuildFSCacheBackend.filesystem root
              val {get_action, fetch_blob} = fs_cache_source local_cache
              fun get_portable key =
                Option.map (fn text => (require_portable_cache_entry root key text; text)) (get_action key)
              val _ = HolbuildCacheTransfer.copy_entry
                        {source = {get_action = get_portable, fetch_blob = fetch_blob},
                         destination = remote_cache_destination remote,
                         stage_dir = HolbuildFSCacheBackend.blobs_dir local_cache}
                        key
            in
              cache_trace ("remote cache published: " ^ key)
            end
        end
        handle e => Base.warn ("could not publish remote cache entry " ^ key ^ ": " ^ General.exnMessage e)

fun publish_remote_cache_key_if_usable root key =
  case HolbuildCache.get_action root key of
      SOME manifest => if cache_entry_usable root key manifest then publish_remote_cache_key root key else ()
    | NONE => ()

fun cache_warning_subject logical source_file =
  String.concat [logical, " (", source_file, ")"]

fun cutoff_path root key = Path.concat (HolbuildCache.action_dir root key, "cutoff")

fun cutoff_binding manifest =
  "{" ^ HolbuildStatus.json_int_field "v" cutoff_version ^ "," ^
  HolbuildStatus.json_string_field "manifest_sha256" (HolbuildHash.string_sha256 manifest) ^ ","

fun cutoff_fields root key binding =
  let val text = Base.read_text (cutoff_path root key)
  in KV.strip_prefix (binding ()) text end
  handle IO.Io _ => NONE | OS.SysErr _ => NONE

fun write_cutoff_fields root key binding fields =
  HolbuildFileUtil.write_text_atomic (cutoff_path root key) (binding ^ fields)
  handle e => Base.warn ("could not publish cutoff sidecar: " ^ General.exnMessage e)

fun render_cutoff_fields {dat_digest, sig_sha256, sml_sha256, dat_parents} =
  let
    open HolbuildStatus
    fun parent ({thy, hash} : DatHeader.parent) =
      "{" ^ json_string_field "name" thy ^ "," ^ json_string_field "digest" hash ^ "}"
    val fields =
      [json_string_field "dat_digest" dat_digest,
       json_string_field "sig_sha256" sig_sha256,
       json_string_field "sml_sha256" sml_sha256,
       "\"dat_parents\":[" ^ String.concatWith "," (map parent dat_parents) ^ "]"]
  in
    String.concatWith "," fields ^ "}\n"
  end

fun write_cutoff_sidecar root key binding metadata =
  write_cutoff_fields root key binding (render_cutoff_fields metadata)

(* The caller holds the new action's publication lock. *)
fun alias_theory_cache root {old_key, new_key, manifest} =
  let
    val text = Base.replace_all ("\ninput_key=" ^ old_key ^ "\n") ("\ninput_key=" ^ new_key ^ "\n") manifest
    val _ = HolbuildCache.write_action root {key = new_key, text = text}
  in
    Option.app (fn fields => write_cutoff_fields root new_key (cutoff_binding text) fields)
      (cutoff_fields root old_key (fn () => cutoff_binding manifest))
  end

fun publish_cache_manifest outline root cache_key subject staged_sig {path = published_sml, text = sml_text}
                           {path = staged_dat, parents = dat_parents} staged_trace staged_extras
                           cache_parents cache_mldeps proof_timeout =
  let
    val manifest_path = HolbuildCache.action_manifest root cache_key
    val _ = require_portable_theory_sml published_sml sml_text
    fun store_hashed path hash = (store_blob root hash path; (hash, path))
    fun store path = store_hashed path (HolbuildHash.file_sha256 path)
    val sig_blob = store staged_sig
    val sml_blob = store_hashed published_sml (HolbuildHash.string_sha256 sml_text)
    val dat_blob = store staged_dat
    val trace_blob = Option.map store staged_trace
    val extra_blobs = map (fn (path, staged) => (path, store staged)) staged_extras
    val blobs = [sig_blob, sml_blob, dat_blob] @ (case trace_blob of SOME blob => [blob] | NONE => []) @ map #2 extra_blobs
    fun repair hash =
      Option.map #2 (List.find (fn (stored, _) => stored = hash) blobs)
    fun manifest_with timeout =
      cache_manifest_text {input_key = cache_key, sig_hash = #1 sig_blob,
                           sml_hash = #1 sml_blob,
                           dat_hash = #1 dat_blob,
                           trace_hash = Option.map #1 trace_blob,
                           extra_hashes = map (fn (path, (hash, _)) => (path, hash)) extra_blobs,
                           parents = cache_parents,
                           mldeps = cache_mldeps,
                           proof_timeout = timeout}
    val manifest = manifest_with proof_timeout
    val existing = if outline then NONE else HolbuildCache.get_action root cache_key
    fun sidecar binding =
      write_cutoff_sidecar root cache_key binding
        {dat_digest = Storage.written_dat_hash staged_dat sml_text,
         sig_sha256 = #1 sig_blob, sml_sha256 = #1 sml_blob, dat_parents = dat_parents}
    fun write_manifest text =
      (HolbuildCache.write_action_repair root repair {key = cache_key, text = text};
       if outline then () else sidecar (cutoff_binding text); SOME text)
    fun keep_manifest text =
      let val binding = cutoff_binding text
      in
        HolbuildCache.touch_action root cache_key;
        if Option.isSome (cutoff_fields root cache_key (fn () => binding)) then () else sidecar binding;
        SOME text
      end
    fun publish_same_outputs old =
      let
        val old_timeout =
          Manifest.cache_manifest_proof_timeout_text cache_key old
          handle Manifest.Error msg => raise Base.Error msg
        val best_timeout = timeout_min (old_timeout, proof_timeout)
      in
        if timeout_equal (old_timeout, best_timeout) then keep_manifest old
        else write_manifest (manifest_with best_timeout)
      end
  in
    case existing of
        SOME old =>
          if old = manifest then keep_manifest old
          else if cache_entry_usable root cache_key old then
            if cache_manifest_outputs_equal cache_key old manifest then publish_same_outputs old
            else if Manifest.stronger_but_for_dat cache_key manifest old then write_manifest manifest
            else
              ((require_portable_cache_entry root cache_key old;
                cache_conflict_warning cache_key manifest_path subject old manifest; NONE)
               handle NonportableTheorySml _ => write_manifest manifest)
          else
            write_manifest manifest
      | NONE => write_manifest manifest
  end

(* exec-action needs a local entry even if a sweep holds the publish lock. *)
val publish_builds_remotely = ref true

fun publish_theory_cache subject input_key proof_timeout staged_sig published_sml staged_dat
                         staged_trace staged_extras {parents, mldeps} =
  let
    val root = cache_root ()
    val _ = HolbuildCache.ensure_layout root
    val cache_mldeps = List.filter (not o Manifest.transient_stage_mldep) mldeps
    fun publish () =
      publish_cache_manifest false root input_key subject staged_sig published_sml staged_dat staged_trace
                             staged_extras parents cache_mldeps proof_timeout
  in
    (if !publish_builds_remotely then
       let val manifest = HolbuildCache.with_action_publish_lock false root input_key publish (fn () => NONE)
       in publish_remote_cache_key_if_usable root input_key; manifest end
     else HolbuildCache.with_action_publish_lock_wait root input_key publish)
    handle e => (Base.warn ("could not publish cache entry: " ^ General.exnMessage e); NONE)
  end

fun publish_outline_cache input_key subject proof_timeout {sig_path, sml_path, data_path} {parents, mldeps} =
  let
    val root = cache_root ()
    val _ = HolbuildCache.ensure_layout root
  in
    HolbuildCache.with_action_publish_lock false root input_key
      (fn () => publish_cache_manifest true root input_key subject sig_path
        {path = sml_path, text = Base.read_text sml_path} {path = data_path, parents = []}
        NONE [] parents (List.filter (not o Manifest.transient_stage_mldep) mldeps) proof_timeout)
      (fn () => NONE)
  end

(* A generated theory's parents and ML dependencies are names; a resolver
   maps the project's to their object stems and load orders, and the rest stay
   names for HOL to find in its sigobj. *)
fun plan_load_stem plan name =
  Option.map (fn node => (Base.load_stem node, HolbuildBuildPlan.load_order plan node))
             (HolbuildBuildPlan.node_named plan name)

fun read_name_report kind path =
  let
    val names = String.tokens (fn c => c = #"\n") (Base.read_text path)
    val _ =
      List.app
        (fn name => if Manifest.valid_mldep_name name then ()
                    else raise Base.Error ("invalid generated theory " ^ kind ^ ": " ^ name))
        names
  in
    Base.unique_strings names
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
    val names = map (fn parent => parent ^ "Theory") parents @ List.filter (not o Manifest.transient_stage_mldep) mldeps
  in
    map #2 (HolbuildBuildPlan.sort_by_load_order #1 (Base.unique_by #2 (map load names)))
  end

fun theory_load_manifests plan node generated_metadata =
  let
    val {sig_path, sml_path, theory_ui, theory_uo, ...} = Base.theory_outputs node
  in
    [(theory_ui, [sig_path]),
     (theory_uo, generated_theory_loads (plan_load_stem plan) generated_metadata @ [sml_path])]
  end

fun theory_script_loads plan node object =
  Base.ordered_loads plan node object (HolbuildBuildPlan.direct_project_deps plan node)

fun write_local_theory_manifests plan node generated_metadata =
  let
    val {script_uo, ...} = Base.theory_outputs node
    val script_loads =
      map Base.load_name (theory_script_loads plan node Base.load_stem)
  in
    List.app (fn (path, lines) => Base.write_object_manifest path lines)
      (theory_load_manifests plan node generated_metadata);
    Base.write_object_manifest script_uo (script_loads @ [Base.source_file node])
  end

fun remove_failed_theory_output_files {sig_path, sml_path, data_path, script_uo, theory_ui, theory_uo} =
  let
    val trace_path = Base.drop_suffix ".dat" data_path ^ ".tr.gz"
    (* Invalidate HOL load manifests before removing their targets.  If another
       reader observes the artifact directory while we discard a bad cache entry,
       it should see the theory as unavailable, not a .uo that still points at a
       now-missing generated Theory.sml. *)
    val manifest_paths =
      [script_uo, Base.hfs_remapped_path script_uo,
       theory_ui, Base.hfs_remapped_path theory_ui,
       theory_uo, Base.hfs_remapped_path theory_uo]
    val payload_paths =
      [data_path, Base.hfs_remapped_path data_path,
       sig_path, Base.hfs_remapped_path sig_path,
       sml_path, Base.hfs_remapped_path sml_path,
       trace_path, Base.hfs_remapped_path trace_path]
  in
    List.app Base.remove_file (manifest_paths @ payload_paths)
  end

fun remove_failed_cache_outputs keep_checkpoints project node =
  (remove_failed_theory_output_files (Base.theory_outputs node);
   if keep_checkpoints then () else Storage.remove_checkpoint_family (Storage.checkpoint_base project node))

datatype theory_cache_restore = CacheMiss | CacheRestored of {proof_timeout : real option, manifest_text : string}

val cache_key_role = "source/dependency key"

(* A cache entry's manifest, checked for a restore: no transient stage mldep,
   the declared extra outputs (any, given NONE), a trace when one is required, and a timeout
   contract at least as strict as the one requested.  Raises
   `Error "cache entry not found"` on a miss. *)
fun validated_cache_entry allow_timeout_discrepancy
      {input_key, expected_extra_outputs, requested_timeout, require_trace} manifest_text =
  let
    val manifest_lines = cache_manifest_lines manifest_text
    val blobs as {extra_hashes, trace_hash, ...} = cache_manifest_blobs_from_lines input_key manifest_lines
    val _ =
      case expected_extra_outputs of
          NONE => ()
        | SOME expected =>
            if map #1 extra_hashes = expected then ()
            else raise Base.Error "cache manifest extra outputs do not match the action declaration"
    val _ =
      if require_trace andalso not (Option.isSome trace_hash) then
        raise Base.Error "cache manifest missing blob role: trace"
      else ()
    val proof_timeout = cache_manifest_proof_timeout manifest_lines
    val _ =
      if cache_timeout_satisfies allow_timeout_discrepancy requested_timeout proof_timeout then ()
      else raise Base.Error ("cache entry built with insufficient tactic-timeout contract: built " ^
                        timeout_text proof_timeout ^ ", requested " ^ timeout_text requested_timeout)
  in
    {blobs = blobs, proof_timeout = proof_timeout, manifest_text = manifest_text}
  end

fun checked_cache_entry_with preferred allow_timeout_discrepancy {root, input_key, subject, expected_extra_outputs,
                                                  requested_timeout, require_trace} =
  let
    val manifest = HolbuildCache.action_manifest root input_key
    val manifest_text =
      case ensure_local_cache_entry_with preferred
             (manifest_timeout_satisfies allow_timeout_discrepancy requested_timeout) root input_key of
          SOME text => text
        | NONE => (cache_trace ("cache miss: " ^ subject ^ " " ^ cache_key_role ^ "=" ^ input_key ^ " (no manifest)");
                   raise Base.Error "cache entry not found")
    val _ =
      case transient_stage_mldep_in_manifest manifest_text of
          SOME dep => transient_cache_manifest_error root input_key manifest manifest_text dep
        | NONE => ()
  in
    validated_cache_entry allow_timeout_discrepancy
      {input_key = input_key, expected_extra_outputs = expected_extra_outputs,
       requested_timeout = requested_timeout, require_trace = require_trace} manifest_text
  end

val checked_cache_entry = checked_cache_entry_with NONE

(* The `sml_text` callback may return the blob's text without writing it
   to the destination. *)
fun install_cache_entry {theory_blob, sml_text, object, refresh} input_key subject
                        {blobs = {sig_hash, sml_hash, dat_hash, trace_hash, extra_hashes, parents, mldeps},
                         proof_timeout, manifest_text = _}
                        {outputs = {sig_path, sml_path, data_path}, install_extra, write_manifests} =
  let
    val trace_path = Base.drop_suffix ".dat" data_path ^ ".tr.gz"
    val text = sml_text sml_hash sml_path
    val _ = require_portable_theory_sml sml_path text
    val _ = theory_blob dat_hash data_path
    val _ = object data_path
    val _ = theory_blob sig_hash sig_path
    val _ = object sig_path
  in
    Stats.timed Stats.Place (fn () => Base.write_text sml_path text);
    object sml_path;
    (case trace_hash of
         NONE => ()
       | SOME hash =>
           (theory_blob hash trace_path;
            object trace_path));
    List.app install_extra extra_hashes;
    write_manifests {parents = parents, mldeps = mldeps};
    refresh ();
    cache_trace ("cache hit: " ^ subject ^ " " ^ cache_key_role ^ "=" ^ input_key);
    {proof_timeout = proof_timeout, sml_text = text}
  end

(* Restore a cache entry into a resolved action root. Install extras only
   after checking the theory header, and publish manifests last. *)
fun install_local_cache_entry root input_key subject entry
    {outputs, extra_output_path, materialize_extras, verify, write_manifests} =
  let
    val copy = install_blob (HolbuildCache.fetch_blob root)
    val staged = ref []
    fun stage (name, hash) =
      let
        val path = extra_output_path name
        val temp = Base.temp_near (Path.concat (Path.dir path, "extra-output"))
        val _ = staged := (path, hash, temp) :: !staged
      in copy hash temp end
    fun install () =
      List.app (fn (path, hash, temp) =>
        if Base.existing_extra_output_hash path = SOME hash then ()
        else Base.rename_replace {old = temp, new = path}) (rev (!staged))
    fun clean () = List.app (Base.remove_file o #3) (!staged)
    fun restore () =
      install_cache_entry
        {theory_blob = install_blob (HolbuildCache.restore_blob root),
         sml_text = fn hash => fn dst => (copy hash dst; Base.read_text dst),
         object = fn path => Base.link_or_copy_file path (Base.hfs_remapped_path path),
         refresh = fn () => HolbuildCache.touch_action root input_key}
        input_key subject entry
        {outputs = outputs, install_extra = stage,
         write_manifests = fn generated => (verify (); materialize_extras install; write_manifests generated)}
  in (restore () handle e => (clean (); raise e)) before clean () end

fun materialize_theory_cache keep_checkpoints allow_timeout_discrepancy project plan input_key requested_timeout require_trace node =
  let
    val root = cache_root ()
    val subject = Base.logical_name node
    val entry =
      checked_cache_entry allow_timeout_discrepancy
        {root = root, input_key = input_key, subject = subject,
         expected_extra_outputs = SOME (Base.source_extra_output_declarations plan node),
         requested_timeout = requested_timeout, require_trace = require_trace}
    val {sig_path, sml_path, data_path, ...} = Base.theory_outputs node
    val copy_blob = install_blob (HolbuildCache.fetch_blob root)
    val extra_output_paths = Base.source_extra_output_paths plan node
    val _ = Base.claim_extra_outputs project plan node extra_output_paths
    fun materialize_extras () =
      let
        val extras = #extra_hashes (#blobs entry)
        fun install staged () =
          List.app (fn (path, hash, source) =>
            if Base.existing_extra_output_hash path = SOME hash then ()
            else Base.rename_replace {old = source, new = path}) staged
        fun record staged = Base.materialize_extra_outputs project node extra_output_paths (install staged)
      in
        if null extras then record []
        else
          let
            val staged = map (fn (name, hash) =>
              let val path = HolbuildBuildPlan.extra_output_path node name
              in (path, hash, Base.temp_near (Path.concat (Path.dir path, "extra-output"))) end) extras
            fun clean () = List.app (Base.remove_file o #3) staged
            fun restore () =
              (List.app (fn (_, hash, source) => copy_blob hash source) staged; record staged)
          in (restore () before clean ()) handle e => (clean (); raise e) end
      end
    fun write_manifests metadata =
      (materialize_extras ();
       write_local_theory_manifests plan node metadata)
    val {proof_timeout, ...} = (install_cache_entry
           {theory_blob = install_blob (HolbuildCache.restore_blob root),
            sml_text = fn hash => fn dst => (copy_blob hash dst; Base.read_text dst),
            object = fn path => Base.link_or_copy_file path (Base.hfs_remapped_path path),
            refresh = fn () => HolbuildCache.touch_action root input_key}
           input_key subject entry
           {outputs = {sig_path = sig_path, sml_path = sml_path, data_path = data_path},
            install_extra = fn _ => (),
            write_manifests = write_manifests}
      handle e as NonportableTheorySml _ => raise e
           | e => (remove_failed_cache_outputs keep_checkpoints project node; raise e))
  in
    CacheRestored {proof_timeout = proof_timeout, manifest_text = #manifest_text entry}
  end
  handle Base.Error "cache entry not found" => CacheMiss
       | e as NonportableTheorySml _ => raise e
       | e => (cache_trace ("cache miss: " ^ Base.logical_name node ^ " " ^
                            cache_key_role ^ "=" ^ input_key ^
                            " (" ^ General.exnMessage e ^ ")");
               Base.warn ("cache entry unusable for " ^ Base.logical_name node ^ ": " ^ General.exnMessage e);
               CacheMiss)

fun metadata_path project node =
  Base.build_metadata_path project
    {package = Base.package node, source = HolbuildBuildPlan.relative_path node}

end
end

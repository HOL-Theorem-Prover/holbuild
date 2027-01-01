structure HolbuildBuildExecRemoteClient =
struct

local
  structure KV = HolbuildKVCodec
  structure FS = OS.FileSys
  structure Path = OS.Path
  structure Base = HolbuildBuildExecBase
  structure Storage = HolbuildBuildExecCheckpointStorage
  structure LocalBuild = HolbuildBuildExecLocalBuild
  structure ProofSetup = HolbuildBuildExecProofSetup
  structure Scheduling = HolbuildBuildExecScheduling
  structure TheoryActions = HolbuildBuildExecTheoryActions
  structure TheoryCache = HolbuildBuildExecTheoryCache
in

type failure_spans = {source_text : string, boundaries : HolbuildTheoryCheckpoints.boundary list,
                      terminations : HolbuildTheoryCheckpoints.termination list}

fun action_failure_spans policy (action : Base.theory_action) : failure_spans =
  let
    val source_text = Base.read_text (#source_file action)
    val {source_boundaries, termination_diagnostics} =
      LocalBuild.source_spans_for_action policy action source_text
      handle Base.Error _ => {source_boundaries = NONE, termination_diagnostics = []}
  in
    {source_text = source_text,
     boundaries = Option.getOpt (Option.map #boundaries source_boundaries, []),
     terminations = termination_diagnostics}
  end

fun remote_failure_spans options project plan keys toolchain_key node : failure_spans =
  (* Where the proof units are needs no deps key. *)
  action_failure_spans (TheoryActions.checkpoint_policy_for_node options project node)
    (TheoryActions.theory_action (Base.project_artifact_root project) plan keys toolchain_key "" node)

val remote_failure_spans_limit = 4

(* For build --remote-exec while it follows a batch of theories (their input
   keys BATCH_KEYS): works out each one's failure_spans on background
   threads, so that the diagnostic of a proof one of them fails needn't wait
   for the HOL analyser.  Returns {spans, drain, stop}: spans waits for them
   and gives a node's, if worked out; drain waits for them; stop drops those
   not started and waits for the others. *)
fun start_remote_failure_spans options tc project plan keys toolchain_key batch_keys =
  let
    val in_batch = Binaryset.addList (Binaryset.empty String.compare, batch_keys)
    val nodes =
      if length batch_keys > remote_failure_spans_limit then []
      else List.filter (fn node => Binaryset.member (in_batch, HolbuildBuildPlan.input_key_for keys node))
             (HolbuildBuildPlan.selected_nodes plan)
    val spans = ref (Binarymap.mkDict String.compare)
    val mutex = Mutex.mutex ()
    fun analyse node =
      let val result = remote_failure_spans options project plan keys toolchain_key node
      in
        Mutex.lock mutex;
        spans := Binarymap.insert (!spans, HolbuildBuildPlan.key node, result);
        Mutex.unlock mutex
      end
    val {add, drain, stop} = ProofSetup.start_background_pool remote_failure_spans_limit analyse
  in
    List.app add nodes;
    {spans = fn node => (drain (); Binarymap.peek (!spans, HolbuildBuildPlan.key node)), drain = drain, stop = stop}
  end

fun remote_proof_error policy scan_log (action : Base.theory_action) log
                       ({source_text, boundaries, terminations} : failure_spans) kind source_sha256 =
  let
    val heading =
      (if kind = "tactic-timeout" then "tactic timed out" else "proof failed") ^
      " on a remote worker while building " ^ #logical action
    val output = SOME (TheoryCache.RetainedLog log)
    fun detail proof_reported primary_log =
      heading ^ "\n" ^
      TheoryActions.failure_detail policy action source_text boundaries terminations
        output {message = "hol run failed while building theory script", primary_log = primary_log,
                proof_reported = proof_reported,
                statement_source_matches = fn () => HolbuildHash.string_sha256 source_text = source_sha256}
  in
    case scan_log of
        NONE => TheoryCache.error_with_captured_output (detail false NONE) output
      | SOME {primary_end, trailer_start} =>
          let
            val text = Base.read_text log
            val summary =
              if primary_end < 0 orelse trailer_start < primary_end orelse trailer_start >= size text then
                raise Base.Error "invalid retained scan log boundaries"
              else case HolbuildStatus.scan_log_summary (#source_file action) (String.extract (text, trailer_start, NONE)) of
                       SOME summary => summary
                     | NONE => raise Base.Error "retained scan log has no trailer at its recorded offset"
          in
            case summary of
                NONE => TheoryCache.error_with_captured_output (detail true NONE) output
              | SOME _ =>
                  let
                    val primary = Base.temp_near log
                    val _ = Base.write_text primary (String.substring (text, 0, primary_end))
                    val message = (detail true (SOME primary) handle e => (Base.remove_file primary; raise e))
                    val _ = Base.remove_file primary
                    val message = message ^ (if HolbuildStatus.json_mode () then "" else HolbuildStatus.scan_summary_text summary)
                  in
                    Base.BuildFailure (HolbuildStatus.inferred_failure message
                      {log = #log (TheoryCache.captured_output_debug_artifacts output), scan = summary, primary_failure = NONE})
                  end
          end
  end

(* Diagnose from the worker log without running HOL. Save it where a local
   build would. A missing log, or a marked target's log without its handle
   block, yields NONE. *)
fun remote_proof_failure (options : ProofSetup.build_options) tc project plan keys toolchain_key node spans {kind, log_sha256, scan_log} =
  let
    fun diagnose node =
      case Base.detail_time_phase "build.remote_failure.log" (fn () => Scheduling.fetch_remote_build_log project node log_sha256) of
          NONE => NONE
        | SOME log =>
            if Scheduling.marked_node options project node andalso not (Option.isSome (Base.probe_handle_block (Base.read_text log)))
            then NONE
            else
            SOME (remote_proof_error (TheoryActions.checkpoint_policy_for_node options project node)
                    scan_log
                    (TheoryActions.theory_action (Base.project_artifact_root project) plan keys toolchain_key "" node) log
                    (case spans of
                         SOME spans => spans
                       | NONE => remote_failure_spans options project plan keys toolchain_key node)
                    kind (HolbuildBuildPlan.source_hash plan node))
  in
    Base.detail_time_phase "build.remote_failure.report" (fn () => diagnose node handle Base.Error _ => NONE)
  end

(* ActionSpecs: a theory action serialized for a remote worker, and the batch
   of uncached actions a coordinator schedules.  Everything a spec names is
   relative to an action root or the theory's stage root, never to this
   machine.  docs/worker-formats.md describes the formats. *)

val action_spec_header = "holbuild-action-spec-v1"
val action_batch_header = "holbuild-action-batch-v1"

(* A file sent with a one-action batch, for its worker to take from the
   coordinator rather than the remote cache. *)
fun inline_batch_line (hash, bytes) = "inline " ^ hash ^ " " ^ HolbuildFileUtil.bytes_to_hex bytes

fun spec_token context text =
  if text <> "" andalso not (CharVector.exists (fn c => Char.isSpace c orelse Char.isCntrl c) text)
  then text
  else raise Base.Error ("action-spec: " ^ context ^ " can't run remotely: " ^
                    HolbuildHash.quote (HolbuildRemoteCacheConfig.node_identity text) ^
                    " is empty or contains whitespace")

fun is_theory_node node = #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript

fun escapes_root rel = Path.isAbsolute rel orelse rel = ".." orelse String.isPrefix "../" rel

fun excluded_reason plan node =
  case Base.cache_only_restriction node of
      SOME policy => SOME ("it sets " ^ policy)
    | NONE =>
      if escapes_root (HolbuildBuildPlan.relative_path node) then
        SOME "its script lies outside its package root"
      else
        case List.find (fn {path, ...} => escapes_root path) (#inputs (TheoryActions.theory_inputs plan node)) of
            SOME {path, ...} => SOME ("its extra input " ^ path ^ " lies outside its package root")
          | NONE =>
              (* A worker cannot load a theory or library by a client-side path. *)
              case List.find (CharVector.exists (fn c => c = #"/"))
                     (HolbuildBuildPlan.direct_external_theories plan node @
                      HolbuildBuildPlan.direct_external_libs plan node) of
                  SOME name => SOME ("it loads " ^ name ^ " by path")
                | NONE => NONE

(* Passes over replicas whose timeout contract is too weak, as a restore does. *)
fun remote_entry_satisfies remote (options : ProofSetup.build_options) project plan node input_key =
  let
    val requested = ProofSetup.tactic_timeout (TheoryActions.checkpoint_policy_for_node options project node)
    val usable = TheoryCache.current_theory_manifest input_key
      (TheoryCache.manifest_timeout_satisfies (#allow_cache_timeout_discrepancy options) requested)
  in
    case HolbuildRemoteCache.get_action_using usable remote input_key of
        NONE => false
      | SOME text =>
          LocalBuild.entry_satisfies options project plan node input_key
            (fn sha => HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.blob_present remote sha)) text
  end

fun remote_available remote options project plan node input_key publish =
  remote_entry_satisfies remote options project plan node input_key orelse
  publish andalso LocalBuild.local_entry_satisfies options project plan node input_key andalso
  (TheoryCache.publish_remote_cache_key (HolbuildCache.cache_root ()) input_key;
   remote_entry_satisfies remote options project plan node input_key)

fun library_source_path node =
  Base.normalize_path (String.concatWith "/"
    [".holbuild/action-src", Base.package node, HolbuildBuildPlan.relative_path node])

fun library_manifest root plan node =
  let
    val context = Base.package node ^ ":" ^ Base.logical_name node
    fun name text =
      if CharVector.exists (fn c => c = #"/") text then
        raise Base.Error ("action-spec: " ^ context ^ " can't run remotely: it loads " ^ text ^ " by path")
      else spec_token context text
    fun rooted path = spec_token context (Base.root_relative root path)
    fun load (Base.LoadObject stem) = rooted stem
      | load other = name (Base.load_name other)
    val loads =
      map load (Base.ordered_loads plan node Base.load_stem (HolbuildBuildPlan.direct_project_deps plan node)) @
      [spec_token context (library_source_path node)]
    fun line suffix loads =
      String.concatWith " "
        (["lib", context, rooted (Base.drop_suffix suffix (Base.one_with_suffix suffix (#objects (Base.source_artifacts node)))),
          suffix] @ loads)
  in
    case #kind (HolbuildBuildPlan.source_of node) of
        HolbuildSourceIndex.Sig => [line ".ui" loads]
      | HolbuildSourceIndex.Sml =>
          line ".uo" loads ::
          (if TheoryActions.has_signature_companion plan node then [] else [line ".ui" []])
      | HolbuildSourceIndex.TheoryScript => []
  end

(* Racy digests can detect disagreement without serving as cache hits.
   Seeds become evidence for this export only when their full stamp matches. *)
local
structure Stat = HolbuildStatCache
datatype export_hash = Seed of Stat.entry | Settled of Stat.entry | Racy of string
in
fun export_file_hash seed =
  let
    val hashes = ref (Redblackmap.fromList String.compare (map (fn (path, entry) => (path, Seed entry)) seed))
    val mutex = Mutex.mutex ()
    fun locked f =
      (Mutex.lock mutex;
       (f () before Mutex.unlock mutex)
       handle e => (Mutex.unlock mutex; raise e))
    fun put path entry = hashes := Redblackmap.insert (!hashes, path, entry)
    fun cached path ident =
      locked (fn () =>
        case Redblackmap.peek (!hashes, path) of
            SOME (Settled (stamp, digest)) =>
              if Stat.same_ident (ident, stamp) then SOME digest else NONE
          | SOME (Seed (entry as (stamp, digest))) =>
              if Stat.same_ident (ident, stamp) then (put path (Settled entry); SOME digest) else NONE
          | _ => NONE)
    fun agree path digest expected =
      if digest = expected then ()
      else raise Base.Error ("file content changed while exporting: " ^ path)
    fun remember path stamp digest scan_ns =
      let val entry = if Stat.racy_at scan_ns stamp then Racy digest else Settled (stamp, digest)
      in locked (fn () =>
           ((case Redblackmap.peek (!hashes, path) of
                 SOME (Settled (_, expected)) => agree path digest expected
               | SOME (Racy expected) => agree path digest expected
               | _ => ());
            put path entry))
      end
    fun same_except_ctime (left : Stat.ident, right : Stat.ident) =
      #dev left = #dev right andalso #ino left = #ino right andalso
      #size left = #size right andalso #mtime_ns left = #mtime_ns right
    fun compute path ident first retries =
      let
        val scan_ns = Time.toNanoseconds (Time.now ())
        fun check_open st =
          let val opened = Stat.ident_of_stat st
          in
            if same_except_ctime (ident, opened) then opened
            else raise Base.Error ("file changed while opening for export: " ^ path)
          end
        val (opened, digest) = HolbuildFileUtil.hash_regular_checked path check_open
              handle IO.Io {cause, ...} =>
                raise Base.Error ("cannot hash export input " ^ path ^ ": " ^ General.exnMessage cause)
        val final =
          case Stat.regular_ident path of
              SOME stamp => stamp
            | NONE => raise Base.Error ("file disappeared or stopped being regular while exporting: " ^ path)
        val _ = Option.app (agree path digest) first
      in
        if not (same_except_ctime (opened, final)) then
          raise Base.Error ("file changed while exporting: " ^ path)
        else if #ctime_ns opened = #ctime_ns final then
          (remember path final digest scan_ns; digest)
        else if retries = 0 then
          raise Base.Error ("file kept changing while exporting: " ^ path)
        else compute path final (SOME digest) (retries - 1)
      end
    fun hash path =
      case Stat.regular_ident path of
          NONE => raise Base.Error ("not a regular file: " ^ path)
        | SOME ident =>
            (case cached path ident of
                 SOME digest => digest
               | NONE => compute path ident NONE 2)
    fun recorded path =
      locked (fn () =>
        case Redblackmap.peek (!hashes, path) of SOME (Settled entry) => SOME entry | _ => NONE)
  in {hash = hash, recorded = recorded} end
end

(* build --scratch-input's hashes are kept from export to export, under
   git's index scheme (export_file_hash), so an unchanged file isn't read
   again; a missing or damaged record only means it is. *)
fun scratch_input_stats root = Base.in_root root ".holbuild/scratch-input-stats"

(* The record's entries; a damaged record's numbers can overflow its parse. *)
fun scratch_input_entries root =
  Binarymap.listItems (!(#entries (HolbuildStatCache.load {path = scratch_input_stats root})))
  handle Overflow => []

fun scratch_input_seed root =
  if null (!TheoryCache.scratch_input_files) then []
  else
    List.filter (fn (file, _) => List.exists (fn f => f = file) (!TheoryCache.scratch_input_files))
      (scratch_input_entries root)

(* Keep a few other builds' hashes so alternating inputs need no rehash. *)
val scratch_input_stats_limit = 8

fun record_scratch_input_hash root recorded =
  case List.mapPartial (fn file => Option.map (fn entry => (file, entry)) (recorded file))
         (!TheoryCache.scratch_input_files) of
      [] => ()
    | fresh =>
        let
          val others =
            List.filter (fn (file, _) => not (List.exists (fn (f, _) => f = file) fresh))
              (scratch_input_entries root)
          val kept = List.take (others, Int.min (length others, Int.max (0, scratch_input_stats_limit - length fresh)))
        in
          HolbuildStatCache.flush
            (HolbuildStatCache.new_instance true (SOME (scratch_input_stats root))
               (List.foldl (fn ((file, entry), entries) => Binarymap.insert (entries, file, entry))
                  (HolbuildStatCache.empty_entries ()) (kept @ fresh)))
        end
        handle _ => ()

fun file_line_with hash_file size_file role path from =
  String.concatWith " "
    ["file", role, path, hash_file from, Position.toString (size_file from)]

fun file_line hash_file = file_line_with hash_file FS.fileSize

fun dep_theory_line root keys token label dep =
  String.concatWith " "
    [label, token (Base.package dep ^ ":" ^ Base.logical_name dep),
     token (Base.root_relative root (Base.load_stem dep)), HolbuildBuildPlan.input_key_for keys dep]

(* A dependency's load order, which a worker sorts restored manifests by;
   "." stands for an empty package or directory. *)
fun load_order_spec_line plan token dep =
  let
    val {tier, package, dir, ...} = HolbuildBuildPlan.load_order plan dep
    fun field "" = "."
      | field text = token text
  in
    String.concatWith " "
      ["order", token (HolbuildBuildPlan.package dep ^ ":" ^ Base.logical_name dep), Int.toString tier,
       field package, field dir]
  end

fun theory_load_spec_line token (Base.LoadTheory name) = "load theory " ^ token name
  | theory_load_spec_line token (Base.LoadLibrary name) = "load library " ^ token name
  | theory_load_spec_line token (Base.LoadObject stem) = "load object " ^ token stem

fun bool_option name value = "option " ^ name ^ "=" ^ ProofSetup.bool_text value

val goal_differences_option = bool_option "goal-differences" true
fun scan_failure_options NONE = []
  | scan_failure_options (SOME seconds) = ["option scan-failures=" ^ Real.toString seconds]

fun dependency_spec_lines_with spec_file root plan keys token deps =
  let
    val theory_deps = List.filter is_theory_node deps
    val libraries = List.filter (not o is_theory_node) deps
    (* A library's key comes from its planned source hash, which the action
       text doesn't carry, so the file shipped must be the one planned. *)
    fun library_line lib =
      let val line = spec_file "library" (token (library_source_path lib)) (Base.source_file lib)
      in
        if List.nth (String.tokens Char.isSpace line, 3) = HolbuildBuildPlan.source_hash plan lib then line
        else raise Base.Error ("library changed since the build was planned: " ^ Base.source_file lib)
      end
  in
    {library_lines = map library_line libraries,
     dep_lines =
       List.concat
         (map (fn dep => [dep_theory_line root keys token "dep theory" dep, load_order_spec_line plan token dep])
              theory_deps),
     lib_lines =
       List.concat (map (library_manifest root plan) libraries) @
       map (load_order_spec_line plan token) libraries,
     library_files = map Base.source_file libraries}
  end

fun dependency_spec_lines hash_file = dependency_spec_lines_with (file_line hash_file)

type spec_parts =
  {runtime : string, toolchain_line : string, deps_key : string, target : string list,
   body : string list, options : string list, timing : string list, files : string list}

(* A theory's dependency lines, the same for each edit of it, go up once as
   a blob of their own that its spec names; a short list stays inline, as
   its blob would cost each worker a fetch more than it saves.  A test sets
   HOLBUILD_TEST_DEPS_BUNDLE_BYTES to bundle smaller lists. *)
fun deps_bundle_min_bytes () =
  case Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_TEST_DEPS_BUNDLE_BYTES") of
      SOME bytes => bytes
    | NONE => 16384

fun deps_bundle_dir root = Path.concat (root, ".holbuild/action-deps")

fun dependency_bundle lines =
  let val text = KV.render lines
  in
    if size text < deps_bundle_min_bytes () then NONE
    else SOME {hash = HolbuildHash.string_sha256 text, text = text}
  end

fun bundled_deps root lines =
  case dependency_bundle lines of
      NONE => {lines = lines, files = []}
    | SOME {hash, text} =>
      let
        val path = Path.concat (deps_bundle_dir root, hash)
      in
        Base.write_text path text;
        {lines = ["deps-bundle " ^ hash], files = [path]}
      end

fun bundle_checkout_parts (parts as {runtime, toolchain_line, deps_key, target, body, options, timing, files} : spec_parts) =
  let
    val (inputs, rest) = List.partition (String.isPrefix "file input ") body
    val (outputs, deps) = List.partition (String.isPrefix "output ") rest
  in
    case dependency_bundle deps of
        NONE => (parts, NONE)
      | SOME (blob as {hash, ...}) =>
          ({runtime = runtime, toolchain_line = toolchain_line, deps_key = deps_key, target = target,
            body = inputs @ ["deps-bundle " ^ hash] @ outputs, options = options, timing = timing, files = files},
           SOME blob)
  end

fun action_spec_parts spec_file bundle {root, plan, keys, deps_key, runtime, toolchain_line} policy
                      {theorem_checkpoints, forced, skip_checkpoints, pipeline, install_dependencies_first}
                      (action : Base.theory_action) node : spec_parts =
  let
    val context = #package action ^ ":" ^ #logical action
    val token = spec_token context
    val {sig_path, sml_path, data_path} = #outputs action
    val input_lines =
      map (fn {path, from} => spec_file "input" (token path) from) (#inputs action)
    val {library_lines, dep_lines, lib_lines, library_files} =
      dependency_spec_lines_with spec_file root plan keys token (HolbuildBuildPlan.transitive_project_deps plan node)
    val deps =
      bundle
        (library_lines @ dep_lines @ lib_lines @ map (theory_load_spec_line token) (#loads action))
  in
    {runtime = runtime, toolchain_line = toolchain_line,
     deps_key = deps_key,
     target = ["target " ^ token context, "source " ^ token (#package action) ^ " " ^ token (#relative_path action)],
     body =
       input_lines @
       #lines deps @
       ["output sig " ^ token sig_path,
        "output sml " ^ token sml_path,
        "output dat " ^ token data_path] @
       map (fn decl => "output extra " ^ token decl) (#extra_outputs action),
     options =
       [bool_option "proof-steps" (ProofSetup.proof_steps_enabled policy),
        "option tactic-timeout=" ^ TheoryCache.timeout_text (ProofSetup.tactic_timeout policy),
        bool_option "new-ir" (ProofSetup.proof_steps_enabled policy)] @
       (if TheoryCache.timeout_text (ProofSetup.heavy_tactic_timeout policy) =
           TheoryCache.timeout_text (TheoryActions.heavy_budget NONE (ProofSetup.tactic_timeout policy)) then []
        else ["option heavy-tactic-timeout=" ^ TheoryCache.timeout_text (ProofSetup.heavy_tactic_timeout policy)]) @
       (if theorem_checkpoints then [] else [bool_option "theorem-checkpoints" false]) @
       (if ProofSetup.checkpoint_target_enabled policy then [bool_option "checkpoint-target" true] else []) @
       (if skip_checkpoints then [bool_option "skip-checkpoints" true] else []) @
       (if ProofSetup.promotes_preload policy then [bool_option "promote-preload" true] else []) @
       (if ProofSetup.checks_only policy then [bool_option "check-only" true] else []) @
       (if ProofSetup.checkpoint_saves_enabled policy then [] else [bool_option "no-checkpoint-saves" true]) @
       (if ProofSetup.probe_points_enabled policy then [bool_option "probes-may-follow" true] else []) @
       (if Real.== (ProofSetup.checkpoint_seconds policy, ProofSetup.default_checkpoint_seconds) then []
        else ["option checkpoint-seconds=" ^ Real.toString (ProofSetup.checkpoint_seconds policy)]) @
       (if forced then [bool_option "force" true] else []) @
       (if ProofSetup.trace_steps policy then [bool_option "trace-steps" true] else []) @
       (if pipeline then [bool_option "pipeline" true] else []) @
       (if install_dependencies_first then [bool_option "install-dependencies-first" true] else []) @
       (case !TheoryCache.tool_cache_name of SOME name => ["option tool-cache=" ^ name] | NONE => []) @
       scan_failure_options (ProofSetup.scan_failures policy) @
       (if ProofSetup.goal_differences policy then [goal_differences_option] else []),
     timing = if Base.timing_source_loads () then [bool_option "source-load-timing" true] else [],
     files = map #from (#inputs action) @ library_files @ #files deps}
  end

type exported_spec =
  {node : HolbuildBuildPlan.node, action_parts : {head : string list, tail : string list}, spec_parts : spec_parts}

fun action_spec_assemble ({runtime, toolchain_line, deps_key, target, body, options, timing, ...} : spec_parts)
                         {input_key, action_text, source_hash, source_size, scratch_hashes} =
  KV.render
    ([action_spec_header,
      "holbuild-version=" ^ HolbuildVersion.version,
      "holbuild-runtime=" ^ runtime,
      toolchain_line,
      "input-key=" ^ input_key,
      "action-text-sha256=" ^ HolbuildToolchain.hash_text action_text,
      "deps-key=" ^ deps_key] @
     List.take (target, length target - 1) @
     [String.concatWith " " [List.last target, source_hash, Position.toString source_size]] @
     body @
     options @
     map (fn hash => "option scratch-input=" ^ hash) scratch_hashes @
     timing @
     ["action-text"]) ^ action_text

(* Omit default options to preserve specs from older clients. *)
fun action_spec_text hash_file bundle context policy flags (action : Base.theory_action) node action_text =
  let
    val parts = action_spec_parts (file_line hash_file) bundle context policy flags action node
    val source = #source_file action
  in
    {parts = parts,
     text = action_spec_assemble parts
              {input_key = #input_key action, action_text = action_text, source_hash = hash_file source,
               source_size = FS.fileSize source, scratch_hashes = map hash_file (!TheoryCache.scratch_input_files)},
     files = source :: #files parts @ !TheoryCache.scratch_input_files}
  end

(* A theory waits for the nearest uncached theories it depends on, looking
   through libraries and cached theories, which a worker restores but
   doesn't build. *)
fun uncached_parents plan uncached node =
  let
    fun walk (dep, (seen, parents)) =
      let val key = HolbuildBuildPlan.key dep
      in
        if Binaryset.member (seen, key) then (seen, parents)
        else
          let val seen = Binaryset.add (seen, key)
          in
            if is_theory_node dep andalso uncached dep then (seen, dep :: parents)
            else List.foldl walk (seen, parents) (HolbuildBuildPlan.direct_project_deps plan dep)
          end
      end
    val (_, parents) =
      List.foldl walk (Binaryset.empty String.compare, []) (HolbuildBuildPlan.direct_project_deps plan node)
  in
    rev parents
  end

(* PUT whether or not the remote cache already holds the blob: a cache
   node can answer for a blob from its own disk after its backing store has
   dropped it, and a PUT writes it to that store anew.
   A skipped PUT, a PUT that got no answer or a 429 or 5xx, and any failed
   PUT while the remote cache's breaker is tripped, is tried again each
   second, for up to spec_upload_outage, so that a short outage costs a wait
   rather than the build; each try sends nothing until the breaker admits it.
   Any other failure fails at once.  Returns whether the blob went up: false when
   stopped () held before a try, which it then doesn't make. *)
val spec_upload_outage = Time.fromSeconds 180

fun publish_spec_blob remote stopped {hash, path} =
  let
    val give_up = Time.+ (Time.now (), spec_upload_outage)
    fun fail message = raise Base.Error ("could not upload " ^ path ^ ": " ^ message)
    fun retry message =
      if Time.>= (Time.now (), give_up) then fail message
      else (OS.Process.sleep (Time.fromSeconds 1); publish ())
    and publish () =
      not (stopped ()) andalso
      (case HolbuildRemoteCache.publish_hashed_blob remote {hash = hash, src = path} of
           HolbuildCacheBackend.Published => true
         | HolbuildCacheBackend.AlreadyPresent => true
         | HolbuildCacheBackend.Conflict message =>
             if HolbuildRemoteCache.tripped () orelse
                HolbuildRemoteCache.transient_put_failure message
             then retry message
             else fail message
         | HolbuildCacheBackend.Skipped => retry "skipped")
  in
    publish ()
  end

(* The remote ledger: what earlier exports found the remote cache at a URL
   to hold, one "theory <input key>" or "blob <sha256>" per line, so that the
   next export doesn't ask again.  Its entries are content-addressed, so it
   lives in the cache root and every project and worktree using that root
   shares it.  The remote cache can lose either; a worker that finds one
   missing fails its batch, and the build then forgets the ledger
   (forget_remote_ledger) and resubmits.  Builds change it under its lock,
   rewriting it whole. When one kind exceeds its cap, only entries of
   that kind used or learned by this build survive.

   A remote cache may drop what it holds after a while, however often it is
   read (one over S3 expires each object a fixed time after it was written).
   So the ledger's first line, "#started <seconds>", says when its oldest
   entry was learned, and a ledger started remote_ledger_lifetime_seconds ago
   or more, or without that line, counts as empty.  Its blobs are learned
   only from PUTs, which write them anew; a theory it lists that the remote
   cache dropped since costs a resubmission, as above. *)
fun remote_ledger_path remote =
  Path.concat(Path.concat(HolbuildCache.cache_root (), "remote-ledger"),
              HolbuildHash.string_sha256 (HolbuildRemoteCache.base_url remote))

val max_remote_ledger_entries = 100000

val remote_ledger_lifetime_seconds : LargeInt.int = 12 * 60 * 60

val remote_ledger_started = "#started "

fun live_remote_ledger now text =
  let
    val first = Substring.string (Substring.takel (fn c => c <> #"\n") (Substring.full text))
    val started =
      if String.isPrefix remote_ledger_started first
      then LargeInt.fromString (String.extract (first, size remote_ledger_started, NONE))
      else NONE
  in
    case started of
        SOME t => if t <= now andalso now - t < remote_ledger_lifetime_seconds then (t, text) else (now, "")
      | NONE => (now, "")
  end

fun read_live_remote_ledger path =
  live_remote_ledger (Time.toSeconds (Time.now ())) (Base.read_text path handle IO.Io _ => "")

fun read_remote_ledger path =
  let val (started, text) = read_live_remote_ledger path
  in
    (started,
     Binaryset.addList (Binaryset.empty String.compare,
                        List.filter (not o String.isPrefix remote_ledger_started)
                          (String.tokens (fn c => c = #"\n") text)))
  end

(* Whether ITEM is a whole line of TEXT, by binary search: the ledger is
   written sorted by String.compare.  Only an exact whole line matches, so a
   ledger out of order can only hide entries, which costs a check or an
   upload, never claim one. *)
fun sorted_lines_member text item =
  let
    val n = size text
    fun line_start i = if i > 0 andalso String.sub (text, i - 1) <> #"\n" then line_start (i - 1) else i
    fun line_end i = if i < n andalso String.sub (text, i) <> #"\n" then line_end (i + 1) else i
    (* LO and HI are line starts, or HI is the end of TEXT. *)
    fun search lo hi =
      if lo >= hi then false
      else
        let
          val start = line_start ((lo + hi) div 2)
          val stop = line_end start
        in
          case String.compare (item, String.substring (text, start, stop - start)) of
              EQUAL => true
            | LESS => search lo start
            | GREATER => search (stop + 1) hi
        end
  in
    search 0 n
  end

fun with_remote_ledger_lock path f =
  let val lock = Base.detail_time_phase "action_spec.ledger.lock" (fn () =>
                   HolbuildFileLock.acquire_exclusive_path_wait {path = path ^ ".lock"})
  in (f () before HolbuildFileLock.release lock) handle e => (HolbuildFileLock.release lock; raise e) end

(* Filter the locked union so that a used entry forgotten by another build
   stays forgotten. *)
fun record_remote_ledger_entries path {learned, used} =
  with_remote_ledger_lock path (fn () =>
    let
      val (started, existing) = Base.detail_time_phase "action_spec.ledger.parse" (fn () => read_remote_ledger path)
      val merged = Binaryset.addList (existing, Binaryset.listItems learned)
      val lines = Binaryset.listItems merged
      val entries =
        if Binaryset.numItems merged <= max_remote_ledger_entries then lines
        else
          let
            val (blobs, theories) =
              List.foldl (fn (line, (blobs, theories)) =>
                if String.isPrefix "blob " line then (blobs + 1, theories)
                else if String.isPrefix "theory " line then (blobs, theories + 1)
                else (blobs, theories)) (0, 0) lines
            fun over_cap line =
              (blobs > max_remote_ledger_entries andalso String.isPrefix "blob " line) orelse
              (theories > max_remote_ledger_entries andalso String.isPrefix "theory " line)
          in
            List.filter (fn line => not (over_cap line) orelse
              Binaryset.member (used, line) orelse Binaryset.member (learned, line)) lines
          end
    in
      Base.detail_time_phase "action_spec.ledger.write" (fn () =>
        Base.write_text path (String.concat (map (fn line => line ^ "\n")
                                          ((remote_ledger_started ^ LargeInt.toString started) ::
                                           entries))))
    end)
  handle e => Base.warn ("could not record the remote ledger " ^ path ^ ": " ^ General.exnMessage e)

fun forget_remote_ledger () =
  case HolbuildRemoteCacheConfig.url () of
      NONE => ()
    | SOME url =>
        let val path = remote_ledger_path (HolbuildRemoteCache.remote url)
        in
          with_remote_ledger_lock path (fn () => Base.remove_file path)
          handle e => Base.warn ("could not forget the remote ledger " ^ path ^ ": " ^ General.exnMessage e)
        end

fun theory_keys_depending_on (options : ProofSetup.build_options) tc project plan keys toolchain_key {missing, misfits} =
  let
    val key_of = HolbuildBuildPlan.input_key_for keys
    fun among list node = List.exists (fn key => key_of node = key) list
    fun depends node =
      among missing node orelse among misfits node orelse
      List.exists (among misfits) (HolbuildBuildPlan.transitive_project_deps plan node)
  in
    map key_of (List.filter (fn node => is_theory_node node andalso depends node) (HolbuildBuildPlan.selected_nodes plan))
  end

(* Confirm a mismatch at the origin before discarding a local entry. *)
fun drop_local_copy_if_stale remote key =
  let val cache = HolbuildCache.cache_root ()
  in
    case HolbuildCache.get_action cache key of
        NONE => false
      | SOME mine =>
          let
            fun differs () =
              case HolbuildRemoteCache.get_action remote key of
                  NONE => false
                | SOME theirs => not (TheoryCache.cache_manifest_outputs_equal key mine theirs handle _ => false)
          in
            differs () andalso
            (HolbuildRemoteCache.reads_revalidate () orelse
             HolbuildCacheRequestStats.retry (fn () => HolbuildRemoteCache.revalidating differs)) andalso
            TheoryCache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.Mismatch key mine
          end
  end

fun drop_local_cache_entries keys =
  let val root = HolbuildCache.cache_root ()
  in
    List.app (fn key => HolbuildCache.with_action_publish_lock_wait root key
                          (fn () => HolbuildCache.remove_action root HolbuildCacheBackend.Drop key))
             keys
  end

fun git_toolchain_line (tc : HolbuildToolchain.t) project =
  case HolbuildProject.resolved_hol_dependency_with {kernel_variant = #kernel_variant tc} project of
      SOME (HolbuildProject.Dependency {source = HolbuildProject.GitSource {git, rev}, ...}) =>
        SOME ("toolchain git=" ^ spec_token "the HOL dependency" git ^ " rev=" ^ spec_token "the HOL dependency" rev ^
              " kernel=" ^ HolbuildToolchain.kernel_variant_name (#kernel_variant tc))
    | _ => NONE

fun spec_toolchain_line tc project =
  case git_toolchain_line tc project of
      SOME line => line
    | NONE => raise Base.Error "action-spec: the project has no git dependencies.hol"

fun failing_on_pool remote jobs doing items_name pred items =
  let
    datatype check = Pass | Fail | CheckFailed of exn
    val checks = map (fn item => (item, ref Fail)) items
    val total = length items
    val completed = ref 0
    val next_report = ref (Time.now ())
    val progress_mutex = Mutex.mutex ()
    fun report () =
      let val now = Time.now ()
      in
        if not (HolbuildStatus.quiet_mode ()) andalso
           (!completed = total orelse Time.>= (now, !next_report)) then
          (HolbuildStatus.message_stderr
             (doing ^ ": " ^ Int.toString (!completed) ^ "/" ^
              Int.toString total ^ " " ^ items_name ^ "\n");
           next_report := Time.+ (now, Time.fromSeconds 5))
        else ()
      end
    fun check (item, result) =
      (* Each check owns the mutable blob metadata, as restore prefetch does. *)
      (result := ((if pred (HolbuildRemoteCache.remote (HolbuildRemoteCache.base_url remote)) item
                   then Pass else Fail) handle e => CheckFailed e);
       Mutex.lock progress_mutex;
       ((completed := !completed + 1; report ()) before Mutex.unlock progress_mutex)
       handle e => (Mutex.unlock progress_mutex; raise e))
  in
    if null items then []
    else
      let
        val _ = report ()
        val {add, drain, stop} = ProofSetup.start_background_pool (Scheduling.prefetch_limit jobs) check
        val _ = (List.app add checks; drain ()) handle e => (stop (); raise e)
      in
        List.mapPartial (fn (item, result) =>
          case !result of Pass => NONE | Fail => SOME item | CheckFailed e => raise e) checks
      end
  end

(* Uploads FILES to the remote cache's CAS, those it lacks, on the prefetch
   pool.  Specs share their sources, so each file goes up once.  After the
   first failure the uploads not yet started are skipped, and those waiting
   out the remote cache's breaker stop, for the caller to fall back at once.  A file whose (path, sha256) known holds is taken as
   present; learn is told the (path, sha256) of each one uploaded or found
   present. *)
fun upload_spec_files hash_file remote jobs {known, learn, stopped} files =
  let
    val upload_failed = ref false
    val failure_mutex = Mutex.mutex ()
    fun with_failure_lock f =
      (Mutex.lock failure_mutex; f () before Mutex.unlock failure_mutex)
      handle e => (Mutex.unlock failure_mutex; raise e)
    fun failed () = stopped () orelse with_failure_lock (fn () => !upload_failed)
    fun uploaded remote path =
      failed () orelse
      (let val hash = hash_file path
       in
         if known (path, hash) then ()
         else if publish_spec_blob remote failed {hash = hash, path = path} then learn (path, hash)
         else ()
       end;
       true)
      handle e => (with_failure_lock (fn () => upload_failed := true); raise e)
    val files = Base.unique_strings files
  in
    if null files then ()
    else HolbuildToolchain.time_phase "action_spec.upload" (fn () =>
           ignore (failing_on_pool remote jobs "uploading to remote cache" "files" uploaded files))
  end

fun action_upload_ledger remote enabled =
  let
    val path = if enabled then SOME (remote_ledger_path remote) else NONE
    val text =
      case path of
          NONE => ""
        | SOME path => Base.detail_time_phase "action_spec.ledger.read" (fn () => #2 (read_live_remote_ledger path))
    val used = ref (Binaryset.empty String.compare)
    val learned = ref (Binaryset.empty String.compare)
    val mutex = Mutex.mutex ()
    fun add entries item =
      (Mutex.lock mutex;
       (entries := Binaryset.add (!entries, item); Mutex.unlock mutex)
       handle e => (Mutex.unlock mutex; raise e))
    fun known item = sorted_lines_member text item andalso (add used item; true)
    fun learn item = if enabled then add learned item else ()
    (* A missing spec is rejected without input-missing recovery. *)
    fun upload hash_file jobs {is_spec, stopped} files =
      upload_spec_files hash_file remote jobs
        {known = fn (path, hash) => not (is_spec path) andalso known ("blob " ^ hash),
         learn = fn (path, hash) => if is_spec path then () else learn ("blob " ^ hash),
         stopped = stopped} files
    fun record () =
      if Binaryset.isEmpty (!learned) then ()
      else Option.app (fn path => record_remote_ledger_entries path {learned = !learned, used = !used}) path
  in
    {known_theory = fn key => known ("theory " ^ key),
     learn_theory = fn key => learn ("theory " ^ key), upload = upload, record = record}
  end

(* Writes the ActionSpec of every theory in the plan the remote cache can't
   satisfy, or whose input key is in forced, uploads them and their sources
   with upload, removes the spec files unless keep_specs, and returns the
   batch.
   With local_resumable, a theory built here for its current input key, and
   not forced, stays out unchecked, unless a theory in the batch depends on
   it and it can't be published from the local cache.
   A theory whose input key is in skip, or that depends on one, stays out.
   A theory built here whose key is in publish joins the batch unless it is
   or can be published to the remote cache, as one a theory in the batch
   depends on does.
   With defer, so do the theories early cutoff may reuse once their
   dependencies are built, and those that depend on them; deferred holds
   their keys, for settle_deferred.  Deferring only schedules: whether a
   theory's outputs are reused is decided by early cutoff alone.
   With named_targets, the build named its targets, the theories an edit
   checks; without, every root-package theory is one, and, as under
   --all-checkpoints, a target the build didn't name has a worker install its
   dependencies before HOL starts, which a fresh preload, the usual start of
   such a theory, needs. *)

fun installs_dependencies_first plan =
  List.map HolbuildProject.package_name
    (List.filter HolbuildProject.package_install_dependencies_first
       (HolbuildBuildPlan.analysis_packages (HolbuildBuildPlan.analysis_state plan)))

fun action_spec_flags (options : ProofSetup.build_options) project plan named_targets
                      pipelining install_first policy node =
  {theorem_checkpoints = true,
   forced = TheoryActions.force_node options project node, skip_checkpoints = #skip_checkpoints options,
   pipeline = pipelining andalso LocalBuild.pipelinable options project plan node,
   install_dependencies_first =
     List.exists (fn name => name = Base.package node) install_first orelse
     (ProofSetup.checkpoint_target_enabled policy andalso
      not (named_targets andalso TheoryActions.force_target_node (#checkpoint_targets options) node))}

(* Keep dependency lines inline here. Recording a verdict must not publish
   a spec or leave a temporary dependency bundle in the checkout. *)
fun checkout_action (plan_record : HolbuildPlanRecord.t) options tc project plan keys toolchain_key named_targets node : exported_spec =
  let
    val root = Base.project_artifact_root project
    val action_toolchain_key = #action_toolchain_key plan_record
    val context = {root = root, plan = plan, keys = keys,
                   deps_key = ProofSetup.dependency_input_context_key action_toolchain_key plan keys node,
                   runtime = ProofSetup.runtime_identity (), toolchain_line = spec_toolchain_line tc project}
    val action = TheoryActions.theory_action root plan keys toolchain_key "" node
    val config = TheoryActions.build_config_lines_for_node options project
    val {parts, text} = HolbuildBuildPlan.action_parts_with plan config action_toolchain_key keys node
    val _ = if HolbuildToolchain.hash_text text = #input_key action then ()
            else raise HolbuildPlanRecord.Unrecordable "the action inputs changed after planning"
    val files = Redblackmap.fromList String.compare (map (fn file => (#path file, file)) (#files plan_record))
    val inputs = Redblackmap.fromList String.compare (HolbuildBuildPlan.input_hashes plan)
    fun spec_file role path from =
      case Redblackmap.peek (files, from) of
          SOME {hash, stamp = {size, ...}, ...} =>
            if role <> "input" orelse Redblackmap.peek (inputs, from) = SOME hash then
              file_line_with (fn _ => hash) (fn _ => Position.fromInt size) role path from
            else raise HolbuildPlanRecord.Unrecordable ("input changed after planning: " ^ from)
        | NONE => raise HolbuildPlanRecord.Unrecordable ("no planned file stamp for " ^ from)
    val policy = TheoryActions.checkpoint_policy_for_node options project node
    val flags = action_spec_flags options project plan named_targets (LocalBuild.pipeline_switched_on ())
                  (installs_dependencies_first plan) policy node
    val spec_parts = action_spec_parts spec_file (fn lines => {lines = lines, files = []})
                       context policy flags action node
  in
    {node = node, action_parts = parts, spec_parts = spec_parts}
  end
fun local_replay_key {action, attempt} =
  HolbuildHash.string_sha256 (KV.render ["holbuild-local-replay-v1", action, attempt])

type replay_parent_file = {path : string, sha256 : string}

fun local_replay_spec identity =
  let
    fun parent line =
      case String.tokens Char.isSpace line of
          ["parent", path, sha256] => SOME {path = path, sha256 = sha256}
        | _ => NONE
    fun read manifest =
      let val lines = KV.lines manifest
      in Option.map (fn spec => {spec = spec, parents = List.mapPartial parent lines}) (KV.find "spec" lines) end
  in
    Option.mapPartial read (HolbuildCache.get_action (HolbuildCache.cache_root ()) (local_replay_key identity))
  end

fun local_replay_parent root staging put node =
  let
    val {sig_path, sml_path, data_path, theory_ui, theory_uo, ...} = Base.theory_outputs node
    fun relative path = spec_token (Base.logical_name node) (Base.root_relative root path)
    fun payload path : replay_parent_file = {path = relative path, sha256 = put path}
    fun manifest source : replay_parent_file =
      let
        val path = relative source
        val staged = Path.concat (staging, path)
        fun relocate line = if Path.isAbsolute line then Base.root_relative root line else line
        val _ = Base.write_manifest staged (map relocate (KV.lines (Base.read_text source)))
      in {path = path, sha256 = put staged} end
  in
    map payload [sig_path, sml_path, data_path] @ map manifest [theory_ui, theory_uo]
  end

fun prepare_local_replay record (options : ProofSetup.build_options) tc project plan keys toolchain_key =
  if #restore_only options orelse not (#probes_may_follow options andalso #use_cache options)
  then fn _ => NONE
  else
    let
      val root = Base.project_artifact_root project
      val cache = HolbuildCache.cache_root ()
      val action_toolchain_key = HolbuildToolchain.action_toolchain_key tc (fn _ => toolchain_key)
      val runtime = ProofSetup.runtime_identity ()
      val config = TheoryActions.build_config_lines_for_node options project
      val installs_first = installs_dependencies_first plan
      val {hash, ...} = export_file_hash (scratch_input_seed root)
      fun publish node policy =
        let
          val attempt = HolbuildTempPath.new_token ()
          val deps = ProofSetup.dependency_context_key project toolchain_key plan keys node
          val action = TheoryActions.theory_action root plan keys toolchain_key deps node
          val key = #input_key action
          val toolchain_line = getOpt (git_toolchain_line tc project,
            "toolchain git=local rev=local kernel=" ^ HolbuildToolchain.kernel_variant_name (#kernel_variant tc))
          val context = {root = root, plan = plan, keys = keys, deps_key = deps,
                         runtime = runtime, toolchain_line = toolchain_line}
          val {text = action_text, ...} = HolbuildBuildPlan.action_parts_with plan config action_toolchain_key keys node
          val flags = action_spec_flags options project plan false false installs_first policy node
          val staging = HolbuildTempPath.temporary "local-replay"
          val spec_file = Path.concat (staging, "spec")
          fun put path =
            let val sha = hash path
            in
              case HolbuildCache.publish_blob cache {hash = sha, src = path} of
                  HolbuildCacheBackend.Published => sha
                | HolbuildCacheBackend.AlreadyPresent => sha
                | HolbuildCacheBackend.Conflict msg => raise Base.Error ("could not store replay input: " ^ msg)
                | HolbuildCacheBackend.Skipped => raise Base.Error "could not store replay input"
            end
          fun save () =
            let
              val {text, files, ...} =
                action_spec_text hash (bundled_deps staging) context policy flags action node action_text
              val _ = Base.write_text spec_file text
              val spec = put spec_file
              val parents = List.concat (map (local_replay_parent root staging put)
                (List.filter is_theory_node (HolbuildBuildPlan.transitive_project_deps plan node)))
              val blobs = Base.unique_strings (spec :: map put files @ map #sha256 parents)
              val rows = map (fn {path, sha256} => "parent " ^ path ^ " " ^ sha256) parents
            in
              HolbuildCache.write_action cache
                {key = local_replay_key {action = key, attempt = attempt},
                 text = KV.render (["holbuild-local-replay-v1", "spec=" ^ spec] @ rows @
                                    map (fn sha => "blob input " ^ sha) blobs)};
              record {action = key, attempt = attempt, theory = #package action ^ ":" ^ #logical action,
                      file = hash (#source_file action), deps = deps};
              SOME attempt
            end
        in
          ((save () before Base.remove_tree staging)
           handle e => (Base.remove_tree staging; raise e))
        end
      fun prepare node =
        if is_theory_node node andalso TheoryActions.probe_target options node then
          let
            val policy = TheoryActions.checkpoint_policy_for_node options project node
            fun unavailable msg = (Base.warn ("cannot record local replay for " ^ Base.logical_name node ^ ": " ^ msg); NONE)
          in
            if not (ProofSetup.probe_points_enabled policy andalso HolbuildBuildPlan.inputs_stand plan node) then NONE
            else publish node policy
                 handle Base.Error msg => unavailable msg
                      | e as IO.Io _ => unavailable (General.exnMessage e)
                      | e as OS.SysErr _ => unavailable (General.exnMessage e)
          end
        else NONE
    in prepare end

fun export_action_specs (options : ProofSetup.build_options) tc project plan keys toolchain_key jobs
      {upload, keep_specs, local_resumable, forced, submit, skip, defer, publish, ledger, named_targets} =
  let
    val root = Base.project_artifact_root project
    val {hash = hash_file, recorded} = export_file_hash (scratch_input_seed root)
    val _ = if upload then HolbuildOffline.require_online "upload action specs" else ()
    val install_first = installs_dependencies_first plan
    val remote =
      case HolbuildRemoteCacheConfig.url () of
          SOME url => HolbuildRemoteCache.remote url
        | NONE => raise Base.Error "action-spec needs a remote cache: pass --remote-cache URL"
    val _ =
      if #trknl options then
        raise Base.Error "action-spec: tracing-kernel actions key on the exact HOL executable and stay local"
      else if not (#use_cache options) then
        raise Base.Error "action-spec: a remote action's result is its cache entry, so --no-cache can't apply"
      else ()
    val config_lines = TheoryActions.build_config_lines_for_node options project
    val action_toolchain_key = HolbuildToolchain.action_toolchain_key tc (fn _ => toolchain_key)
    val theories = List.filter is_theory_node (HolbuildBuildPlan.selected_nodes plan)
    val actions =
      Base.detail_time_phase "action_spec.export.actions" (fn () =>
        map (fn node => (node, {input_key = HolbuildBuildPlan.input_key_for keys node})) theories)
    val _ =
      List.app
        (fn (node, _) =>
            case excluded_reason plan node of
                SOME reason =>
                  raise Base.Error ("action-spec: " ^ Base.package node ^ ":" ^ Base.logical_name node ^
                               " can't run remotely: " ^ reason)
              | NONE => ())
        actions
    val failing = failing_on_pool remote jobs
    val dat_hash_cache = Storage.new_file_hash_cache ()
    (* Materialized theories and valid local cache entries need no worker.
       Dependencies of exported actions still go through the publication
       pass below: a worker cannot restore from the client's local cache. *)
    fun is_forced (node, action) =
      TheoryActions.force_node options project node orelse
      ProofSetup.trace_steps (TheoryActions.checkpoint_policy_for_node options project node) orelse
      List.exists (fn key => key = #input_key action) forced
    (* SUBMIT's theories go to the batch, unforced, even when cached. *)
    fun must_run (node, action) =
      is_forced (node, action) orelse List.exists (fn key => key = #input_key action) submit
    (* A check-only theory's verdict comes from its outputs, a pass this
       build has, or a worker: its parents may not be installed here yet,
       so a cache entry can't be checked against them (check_only_verdict). *)
    fun check_only (node, _) = TheoryActions.check_only_node options node
    fun local_blobs (node, action) =
      if not local_resumable orelse must_run (node, action) then NONE
      else if check_only (node, action) andalso Option.isSome (TheoryCache.checked_verdict (#input_key action)) then SOME []
      else if
        (case Storage.current_metadata (TheoryCache.metadata_path project node) of
             SOME text =>
               TheoryActions.metadata_input_key_matches (#input_key action) text andalso
               TheoryActions.metadata_timeout_satisfies (#allow_cache_timeout_discrepancy options)
                 (TheoryActions.checkpoint_policy_for_node options project node) node text andalso
               TheoryActions.installed_output_matches dat_hash_cache node text
           | NONE => false)
      then SOME []
      else if check_only (node, action) then NONE
      else
        case HolbuildCache.get_action (HolbuildCache.cache_root ()) (#input_key action) of
            NONE => NONE
          | SOME text =>
              if LocalBuild.entry_satisfies options project plan node (#input_key action) (fn _ => true) text
              then SOME (HolbuildCacheTransfer.unique_blobs text)
              else NONE
    val (here_actions, other_actions) =
      Base.detail_time_phase "action_spec.export.built_here" (fn () =>
        let
          (* Parallel reads overlap page-cache misses for theory metadata. *)
          val blobs_of = Array.array (length actions, NONE)
          val _ =
            Base.detail_time_phase "action_spec.export.built_here.keys" (fn () =>
              ProofSetup.parallel_all Scheduling.remote_probe_width (fn (i, action) => Array.update (blobs_of, i, local_blobs action))
                (ListPair.zip (List.tabulate (length actions, fn i => i), actions)))
          val prepared = ListPair.zip (actions, Array.foldr op:: [] blobs_of)
          val blobs = Base.unique_strings (List.concat (List.mapPartial #2 prepared))
          val verified =
            Base.detail_time_phase "action_spec.export.built_here.verified_blobs" (fn () =>
              Binaryset.addList (Binaryset.empty String.compare, HolbuildCache.verified_blobs (HolbuildCache.cache_root ()) blobs))
          fun built_here (_, NONE) = false
            | built_here (_, SOME hashes) = List.all (fn hash => Binaryset.member (verified, hash)) hashes
          val (here, other) = List.partition built_here prepared
        in (map #1 here, map #1 other) end)
    fun key_set list = Binaryset.addList (Binaryset.empty String.compare, list)
    fun meets set (node, _) =
      Binaryset.numItems set > 0 andalso
      List.exists (fn node => Binaryset.member (set, HolbuildBuildPlan.input_key_for keys node))
        (node :: HolbuildBuildPlan.transitive_project_deps plan node)
    fun input_keys actions = key_set (map (#input_key o #2) actions)
    fun uncached_in actions =
      let val keys = key_set (map (fn (node, _) => HolbuildBuildPlan.key node) actions)
      in fn node => Binaryset.member (keys, HolbuildBuildPlan.key node)
      end
    val unskipped = List.filter (not o meets (key_set skip)) other_actions
    fun remote_check actions =
      Base.detail_time_phase "action_spec.export.remote_check" (fn () =>
        failing "checking remote cache" "theories" (fn remote => fn (node, action) =>
                    not (must_run (node, action)) andalso not (check_only (node, action)) andalso
                    remote_entry_satisfies remote options project plan node (#input_key action))
                actions)
    (* Early cutoff aliases the entry of the theory's last build, so one
       without a usable entry gains nothing from waiting. *)
    fun cutoff_candidate (node, _) =
      case LocalBuild.early_cutoff_own_metadata dat_hash_cache (#allow_cache_timeout_discrepancy options)
             (TheoryActions.checkpoint_policy_for_node options project node) project plan
             (HolbuildBuildPlan.input_key_for keys node) toolchain_key node of
          SOME text =>
            let val lines = KV.lines text
            in
              Option.isSome (KV.find "deps_output_key" lines) andalso
              (case KV.find "input_key" lines of
                   SOME old_key => LocalBuild.local_entry_satisfies options project plan node old_key
                 | NONE => false)
            end
        | NONE => false
    (* Settling runs without force, so a forced theory must not wait for it. *)
    val candidates =
      if defer andalso not (List.exists must_run actions) then List.filter cutoff_candidate unskipped
      else []
    (* The theories that may be deferred are checked last: one that depends
       on a theory the remote cache lacks waits for that theory's batch
       whatever the cache holds, so it isn't checked.  During the batch the
       prefetch fetches what the cache does hold. *)
    val uncached_actions =
      let
        val (cone, outside) = List.partition (meets (input_keys candidates)) unskipped
        val missing = remote_check outside
        val (waiting, rest) = List.partition (meets (input_keys missing)) cone
        val uncached = uncached_in (missing @ waiting @ remote_check rest)
      in
        List.filter (uncached o #1) unskipped
      end
    val candidates = List.filter (uncached_in uncached_actions o #1) candidates
    val (deferred, uncached_actions) = List.partition (meets (input_keys candidates)) uncached_actions
    (* The workers restore from the remote cache what the batch's theories
       depend on, so each one built here goes there from the local cache
       unless it is there already; one that can't joins the batch.  The
       batch then holds every theory its theories depend on that the remote
       cache lacks, as before.  The remote cache is asked afresh about
       the theories in PUBLISH, which nothing has published yet. *)
    val held = key_set publish
    val batch_deps =
      List.foldl (fn ((node, _), set) =>
                     Binaryset.addList (set, map HolbuildBuildPlan.key (HolbuildBuildPlan.transitive_project_deps plan node)))
                 held uncached_actions
    (* A check-only theory a batch never loads, and one held back needs only
       its verdict, no entry. *)
    val deps_actions = List.filter (fn (node, _) => Binaryset.member (batch_deps, HolbuildBuildPlan.key node) andalso
                                                    not (TheoryActions.check_only_node options node)) here_actions
    val {known_theory, learn_theory, upload = upload_files_with_ledger, record} =
      action_upload_ledger remote (ledger andalso not (null uncached_actions andalso null deps_actions))
    fun known_dep (node, action) =
      not (Binaryset.member (held, HolbuildBuildPlan.key node)) andalso known_theory (#input_key action)
    fun available remote (node, action) =
      remote_available remote options project plan node (#input_key action) upload andalso
      (learn_theory (#input_key action); true)
    (* If the ledger knows every dependency, no pool thread starts. *)
    val unavailable =
      Base.detail_time_phase "action_spec.export.publish_deps" (fn () =>
        failing "checking remote cache" "theories" available (List.filter (not o known_dep) deps_actions))
    val uncached_actions =
      if null unavailable then uncached_actions
      else
        let val included = uncached_in (uncached_actions @ unavailable)
        in List.filter (fn (node, _) => included node) actions
        end
    (* A spec ships its theory's inputs, and its worker loads the libraries
       below; the theories below come from the cache or are in the batch. *)
    val (theories, libraries) = List.partition is_theory_node (HolbuildBuildPlan.replaced_inputs plan)
    fun node_keys nodes = key_set (map (HolbuildBuildPlan.input_key_for keys) nodes)
    val (theories, libraries) = (node_keys theories, node_keys libraries)
    fun takes_replaced (action as (_, {input_key})) =
      Binaryset.member (theories, input_key) orelse meets libraries action
    val _ =
      case List.find takes_replaced uncached_actions of
          SOME (node, _) =>
            raise Base.Error ("extra input files changed since the build was planned: " ^ Base.logical_name node)
        | NONE => ()
    val uncached = uncached_in uncached_actions
    val toolchain_line = spec_toolchain_line tc project
    val spec_dir = Path.concat(root, ".holbuild/action-specs")
    val runtime = ProofSetup.runtime_identity ()
    (* Not pipeline_enabled: --remote-only builds nothing locally (restore_only)
       but has the workers build, and pipelinable checks the rest per theory. *)
    val pipelining = LocalBuild.pipeline_switched_on ()
    (* Retain spec parts only for a lone action that can seed a re-submit record. *)
    val lone = case uncached_actions of [_] => true | _ => false
    fun export (node, _) =
      let
        (* action_spec_text writes its own deps key. Computing the unused
           action-record key here for every theory would walk the plan quadratically. *)
        val action = TheoryActions.theory_action root plan keys toolchain_key "" node
        val {parts = action_parts, text = action_text} =
          HolbuildBuildPlan.action_parts_with plan config_lines action_toolchain_key keys node
        val _ =
          if HolbuildToolchain.hash_text action_text = #input_key action then ()
          else raise Base.Error ("internal error: action text of " ^ Base.logical_name node ^ " does not hash to its input key")
        val policy = TheoryActions.checkpoint_policy_for_node options project node
        val context = {root = root, plan = plan, keys = keys,
                       deps_key = ProofSetup.dependency_input_context_key action_toolchain_key plan keys node,
                       runtime = runtime, toolchain_line = toolchain_line}
        val flags = action_spec_flags options project plan named_targets pipelining install_first policy node
        val {parts = spec_parts, text, files} =
          action_spec_text hash_file (bundled_deps root) context policy
            flags action node action_text
        val spec_sha256 = HolbuildHash.string_sha256 text
        val path = Path.concat(spec_dir, spec_sha256)
        val _ = (Base.ensure_dir spec_dir; Base.write_text path text)
      in
        {files = files @ [path], spec = path, lines = String.concatWith " "
          ["action", #input_key action, HolbuildRemoteCache.remote_action_key (#input_key action),
           spec_sha256, Base.package node ^ ":" ^ Base.logical_name node] ::
        map (fn parent => "edge " ^ #input_key action ^ " " ^ HolbuildBuildPlan.input_key_for keys parent)
            (uncached_parents plan uncached node),
         forced_spec = #forced flags orelse ProofSetup.trace_steps policy,
         exported =
           if lone then
             SOME ({node = node, action_parts = action_parts, spec_parts = spec_parts} : exported_spec)
           else NONE}
      end
    (* Each spec's files join the upload's, first appearance first, as the
       spec is written, so that no spec's list outlives it. *)
    fun add_spec (action, {seen, files, lines, specs, exported = _, has_forced_specs}) =
      let
        val {files = spec_files, spec, lines = spec_lines, exported, forced_spec} = export action
        fun add_file (file, (seen, files)) =
          if Binaryset.member (seen, file) then (seen, files) else (Binaryset.add (seen, file), file :: files)
        val (seen, files) = List.foldl add_file (seen, files) spec_files
      in
        {seen = seen, files = files, lines = List.revAppend (spec_lines, lines), specs = spec :: specs,
         exported = exported, has_forced_specs = has_forced_specs orelse forced_spec}
      end
    val {files = upload_files, lines = action_lines, specs, exported, has_forced_specs, ...} =
      Base.detail_time_phase "action_spec.export.specs" (fn () =>
        List.foldl add_spec
          {seen = Binaryset.empty String.compare, files = [], lines = [], specs = [], exported = NONE,
           has_forced_specs = false}
          uncached_actions)
    val (upload_files, action_lines, specs) = (rev upload_files, rev action_lines, rev specs)
    (* Once uploaded, workers read a spec from the remote cache alone, so
       without keep_specs nothing reads the local copy again. *)
    fun remove_specs () =
      if keep_specs then ()
      else List.app Base.remove_file (specs @ List.filter (String.isPrefix (deps_bundle_dir root ^ "/")) upload_files)
    val _ =
      (if upload then
         upload_files_with_ledger hash_file jobs
           {is_spec = String.isPrefix (spec_dir ^ "/"), stopped = fn () => false} upload_files
       else ())
      handle e => (remove_specs (); raise e)
    val _ = remove_specs ()
    val _ = record_scratch_input_hash root recorded
  in
    {batch = KV.render (action_batch_header :: action_lines),
     has_forced_specs = has_forced_specs, deferred = map (HolbuildBuildPlan.key o #1) deferred, record = record,
     exported = exported,
     prefetch = List.mapPartial (fn (node, action) =>
                                   if Base.cache_enabled node andalso not (TheoryActions.force_node options project node) andalso
                                      not (TheoryActions.check_only_node options node)
                                   then SOME (#input_key action) else NONE)
                                other_actions}
  end

val run_spec_header = "holbuild-run-spec-v1"
val run_streams_header = "holbuild-run-streams-v1"

datatype stream_status = Exited of int | TimedOut | QueuedTimeout
type run_paths = {root : string, holdir : string}
type stream_result = {status : stream_status, paths : run_paths option}

fun stream_status_text (Exited n) = "exit " ^ Int.toString n
  | stream_status_text TimedOut = "timeout"
  | stream_status_text QueuedTimeout = "queued-timeout"

fun stream_manifest run_key ({status, paths} : stream_result) stdout stderr =
  KV.render ([run_streams_header, "run-key=" ^ run_key, "status=" ^ stream_status_text status,
              "stdout=" ^ stdout, "stderr=" ^ stderr] @
             (case paths of SOME {root, holdir} => ["root=" ^ root, "holdir=" ^ holdir] | NONE => []))

fun parse_stream_manifest run_key text =
  case KV.lines text of
      header :: fields =>
        if header = run_streams_header andalso KV.find "run-key" fields = SOME run_key then
          (case (KV.find "status" fields, KV.find "stdout" fields, KV.find "stderr" fields) of
               (SOME status, SOME stdout, SOME stderr) =>
                 if HolbuildHash.valid_sha256 stdout andalso HolbuildHash.valid_sha256 stderr then
                   let val parsed = case String.tokens Char.isSpace status of
                       ["exit", code] =>
                           if size code > 3 then NONE else
                           (case Int.fromString code of
                                SOME n =>
                                  if n >= 0 andalso n <= 255 andalso code = Int.toString n
                                  then SOME (Exited n) else NONE
                              | NONE => NONE)
                       | ["timeout"] => SOME TimedOut
                       | _ => NONE
                       val paths = case (KV.find "root" fields, KV.find "holdir" fields) of
                           (SOME root, SOME holdir) => SOME {root = root, holdir = holdir}
                         | _ => NONE
                   in Option.map (fn status =>
                        {result = {status = status, paths = paths}, stdout = stdout, stderr = stderr}) parsed
                   end
                 else NONE
             | _ => NONE)
        else NONE
    | [] => NONE

datatype run_context =
    HolContext of string  (* a theory of the toolchain's sigobj, as XTheory *)
  | ProjectContext of {package : string option, logical : string}

datatype run_load =
    ToolchainLoad of string  (* a library of the toolchain's sigobj *)
  | PlannedLoad of {package : string option, logical : string}

datatype check_start = BaseStart | DepsStart of {theory : string, load_target : bool}

type fingerprint_check =
  {targets : {package : string option, logical : string} list, start : check_start}

type run_selection = {contexts : run_context list, loads : run_load list, stages : run_context list}

type run_request =
  {selection : run_selection, script : string, supports : string list,
   outputs : string list, timeout : int option, closure : bool, streams : bool,
   inputs : HolbuildRunInputs.t list, toolchain_exact : string option, check : fingerprint_check option}

datatype resolved_context = ToolchainContext of string | PlannedContext of HolbuildBuildPlan.node

type run = {name : string, context : string, run_key : string}

fun token command what text =
  if text <> "" andalso not (CharVector.exists (fn c => Char.isSpace c orelse Char.isCntrl c) text)
  then text
  else raise Base.Error (command ^ ": " ^ what ^ " " ^ HolbuildHash.quote text ^ " is empty or contains whitespace")

val run_token = token "run-action"

fun theory_logical_name name = size name > size "Theory" andalso Base.has_suffix "Theory" name

fun sigobj_has holdir name = FS.access (Path.concat (Path.concat (holdir, "sigobj"), name ^ ".uo"), [])

fun toolchain_theories holdir =
  let
    val dir = FS.openDir (Path.concat (holdir, "sigobj"))
    fun loop acc =
      case FS.readDir dir of
          NONE => acc
        | SOME file =>
            loop (if Base.has_suffix ".uo" file andalso theory_logical_name (Base.drop_suffix ".uo" file)
                  then Base.drop_suffix ".uo" file :: acc else acc)
  in
    Storage.sort_strings (loop [] before FS.closeDir dir)
  end

fun qualified_name_for command text =
  let
    fun invalid () = raise Base.Error (command ^ ": expected NAME or PACKAGE:NAME, got " ^ HolbuildHash.quote text)
  in
    case String.fields (fn c => c = #":") text of
        [logical] => {package = NONE, logical = token command "name" logical}
      | [package, logical] =>
          if package <> "" andalso logical <> "" then
            {package = SOME (token command "package" package), logical = token command "name" logical}
          else invalid ()
      | _ => invalid ()
  end

val qualified_name = qualified_name_for "run-action"

fun output_name text =
  if text = "KEY" orelse text = "CONTEXT" orelse text = "LOG" then
    raise Base.Error ("run-action: KEY, CONTEXT and LOG are not output names: a fetched run's directory holds them")
  else if text <> "" andalso String.sub (text, 0) <> #"." andalso
     CharVector.all (fn c => Char.isAlphaNum c orelse c = #"." orelse c = #"_" orelse c = #"-") text
  then text
  else raise Base.Error ("run-action: output name " ^ HolbuildHash.quote text ^
                    " must be letters, digits, '.', '_' and '-', not starting with '.'")

fun run_selection command holdir theories {contexts, loads, stages} : run_selection =
  let
    val qualified_name = qualified_name_for command
    fun context target =
      if target = "hol:*" then map HolContext (theories ())
      else
        case qualified_name target of
            name as {package = SOME "hol", logical} =>
              let val theory = if theory_logical_name logical then logical else logical ^ "Theory"
              in if sigobj_has holdir theory then [HolContext theory] else [ProjectContext name] end
          | name => [ProjectContext name]
    fun stage text =
      let
        val {package, logical} = qualified_name text
        val logical = if theory_logical_name logical then logical else logical ^ "Theory"
      in
        if (package = NONE orelse package = SOME "hol") andalso sigobj_has holdir logical
        then HolContext logical
        else ProjectContext {package = package, logical = logical}
      end
    fun load text =
      case qualified_name text of
          name as {package = NONE, logical} =>
            if sigobj_has holdir logical then ToolchainLoad logical else PlannedLoad name
        | name => PlannedLoad name
    val contexts = List.concat (map context contexts)
  in
    if not (null stages) andalso contexts <> [HolContext "boolTheory"] then
      raise Base.Error (command ^ ": --stage requires the single context hol:bool")
    else
      {contexts = contexts, loads = map load loads, stages = map stage stages}
  end

fun run_request holdir {targets, script, supports, loads, outputs, timeout, closure, streams, stages, inputs, toolchain_exact} : run_request =
  let
    val outputs = map output_name outputs
    val selection = run_selection "run-action" holdir (fn () => toolchain_theories holdir)
                      {contexts = targets, loads = loads, stages = stages}
  in
    if null targets then raise Base.Error "run-action: name at least one TARGET"
    else if streams andalso not (null outputs) then raise Base.Error "run-action: --streams declares no outputs"
    else if not streams andalso null outputs then raise Base.Error "run-action: declare at least one --output"
    else if length (Base.unique_strings outputs) <> length outputs then raise Base.Error "run-action: an --output is declared twice"
    else
      {selection = selection, script = script, supports = supports, outputs = Storage.sort_strings outputs,
       timeout = timeout, closure = closure, streams = streams, inputs = inputs, toolchain_exact = toolchain_exact, check = NONE}
  end

fun fingerprint_request {script, supports, loads, targets, start, streams} : run_request =
  {selection = {contexts = [HolContext "boolTheory"], loads = map (PlannedLoad o qualified_name) loads, stages = []},
   script = script, supports = supports, outputs = if streams then [] else ["fingerprints", "report"],
   timeout = NONE, closure = false, streams = streams, inputs = [], toolchain_exact = NONE,
   check = SOME {targets = map qualified_name targets, start = start}}

fun run_stage_targets ({stages, ...} : run_selection) =
  let
    val projects = List.mapPartial (fn HolContext _ => NONE | ProjectContext name => SOME name) stages
    fun select (index : HolbuildSourceIndex.t) =
      List.mapPartial (fn {package, logical} =>
        if List.exists (fn source => HolbuildNames.is_theory_source source andalso
             #logical_name source = logical andalso
             (case package of NONE => true | SOME name => #package source = name)) index
        then SOME logical else NONE) projects
  in
    if null projects then NONE else SOME select
  end

fun run_planning_targets ({contexts, loads, ...} : run_selection) =
  Base.unique_strings
    (List.mapPartial (fn ProjectContext {logical, ...} => SOME logical | HolContext _ => NONE) contexts @
     List.mapPartial (fn PlannedLoad {logical, ...} => SOME logical | ToolchainLoad _ => NONE) loads)

fun qualified_text {package, logical} =
  case package of SOME p => p ^ ":" ^ logical | NONE => logical

fun optional_run_node command plan want {package = wanted_package, logical} =
  let
    fun matches node =
      Base.logical_name node = logical andalso want node andalso
      (case wanted_package of SOME p => Base.package node = p | NONE => true)
  in
    case List.filter matches (HolbuildBuildPlan.selected_nodes plan) of
        [node] => SOME node
      | [] => NONE
      | _ => raise Base.Error (command ^ ": several packages have " ^ logical ^ "; name it as PACKAGE:" ^ logical)
  end

fun planned_node command plan kind want name =
  case optional_run_node command plan want name of
      SOME node => node
    | NONE => raise Base.Error (command ^ ": " ^ qualified_text name ^ " is not a " ^ kind ^ " of the project")

fun context_node command plan = planned_node command plan "theory" is_theory_node

fun load_node command plan allow_theories =
  let
    fun object_node node =
      case #kind (HolbuildBuildPlan.source_of node) of
          HolbuildSourceIndex.Sml => true
        | HolbuildSourceIndex.TheoryScript => allow_theories
        | HolbuildSourceIndex.Sig => false
  in planned_node command plan "loadable object" object_node end

fun validate_run_selection plan ({contexts, loads, ...} : run_selection) =
  (List.app (fn ToolchainLoad _ => ()
              | PlannedLoad name => ignore (load_node "plan" plan false name)) loads;
   List.app (fn HolContext _ => ()
              | ProjectContext name => ignore (context_node "plan" plan name)) contexts)

(* PATH as an absolute path, named as given: symbolic links are kept, since
   a script opens its files by these names. *)
fun given_file what path =
  let val full = Base.normalize_path (Path.mkAbsolute {path = path, relativeTo = FS.getDir ()})
  in
    if (not (FS.isDir full) handle OS.SysErr _ => false) then full
    else raise Base.Error ("run-action: no " ^ what ^ " " ^ path)
  end

fun run_files script supports =
  let
    val script = given_file "script" script
    val dir = Path.dir script
    fun support path =
      let val rel = Path.mkRelative {path = given_file "support file" path, relativeTo = dir}
      in
        if escapes_root rel then
          raise Base.Error ("run-action: support file " ^ path ^ " is not under the script's directory " ^ dir)
        else {rel = run_token "support file" rel, path = Path.concat (dir, rel)}
      end
    val supports = map support supports
    val rels = map #rel supports
    val _ = if length (Base.unique_strings rels) = length rels then ()
            else raise Base.Error "run-action: a --support file is given twice"
  in
    {script = script,
     supports = List.concat (map (fn rel => List.filter (fn s => #rel s = rel) supports) (Storage.sort_strings rels))}
  end

fun unique_nodes nodes = Base.unique_by HolbuildBuildPlan.key nodes

fun run_entry get_action run_key outputs =
  case get_action run_key of
      NONE => NONE
    | SOME text =>
        let val found = TheoryCache.run_manifest_outputs run_key text
        in
          if HolbuildTheoryCacheManifest.run_outputs_named outputs found then SOME (text, found) else NONE
        end
        handle Base.Error _ => NONE

fun use_remote_run_entry remote key outputs use_entry =
  let
    fun read revalidated =
      Option.map (use_entry revalidated) (HolbuildRemoteCache.get_run_entry remote key (SOME outputs))
    fun retry () = HolbuildRemoteCache.revalidating (fn () =>
      HolbuildRemoteCache.required (fn () =>
        HolbuildRemoteCache.find_run_entry remote key (SOME outputs) (use_entry true)))
  in
    case read false of
        SOME (SOME found) => SOME found
      | SOME NONE => retry ()
      | NONE => if HolbuildRemoteCache.reads_required () then retry () else NONE
  end

fun run_already_done remote run_key outputs =
  let
    fun read () = HolbuildRemoteCache.get_current_run_entry remote run_key (SOME outputs)
    fun served (entry : HolbuildRemoteCache.run_entry) =
      HolbuildRemoteCache.run_blobs_served remote (Base.unique_strings (map #2 (#outputs entry)))
  in
    case read () of
        NONE => false
      | SOME entry =>
          served entry orelse HolbuildRemoteCache.revalidating (fn () =>
            HolbuildRemoteCache.required (fn () =>
              case read () of NONE => false | SOME current => served current))
  end

fun run_node_name node = Base.package node ^ ":" ^ Base.logical_name node

(* Resolve contexts and hash their inputs once, independently of the cache
   transport that will supply the staged artifacts. *)
fun prepare_runs tc project planned missing_theories probe
                 ({selection = {contexts, loads, stages}, script, supports, outputs, timeout, closure, streams, inputs, toolchain_exact, check} : run_request) =
  let
    val _ =
      if HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc) then
        raise Base.Error "run-action: tracing-kernel actions key on the exact HOL executable and stay local"
      else ()
    val hash_file = #hash (export_file_hash [])
    val root = Base.project_artifact_root project
    val action_toolchain_key = HolbuildToolchain.action_toolchain_key tc HolbuildToolchain.toolchain_key
    val toolchain_line = spec_toolchain_line tc project
    val runtime = ProofSetup.runtime_identity ()
    val {script, supports} = run_files script supports
    val script_sha256 = hash_file script
    val planned =
      Option.map (fn {options, plan, toolchain_key} =>
                     {options = options, plan = plan, toolchain_key = toolchain_key,
                      keys = HolbuildBuildPlan.input_keys (TheoryActions.build_config_lines_for_node options project)
                               action_toolchain_key plan})
                 planned
    fun the_plan () =
      case planned of
          SOME p => p
        | NONE => raise Base.Error "internal error: run-action has project targets but no plan"
    fun key_of node = HolbuildBuildPlan.input_key_for (#keys (the_plan ())) node
    fun bind node = run_node_name node ^ "@" ^ key_of node
    fun cone node = HolbuildBuildPlan.transitive_project_deps (#plan (the_plan ())) node @ [node]
    val loads =
      map (fn ToolchainLoad name => (NONE, run_token "library" name)
            | PlannedLoad name =>
                (SOME (load_node "run-action" (#plan (the_plan ())) (Option.isSome check) name), #logical name))
          loads
    (* Libraries of the hol package come with the toolchain, so the
       toolchain key fixes them, as it does sigobj's. *)
    fun load_key_line (NONE, name) = "load=" ^ name
      | load_key_line (SOME node, _) =
          if Base.package node = "hol" andalso not (is_theory_node node)
          then "load=" ^ Base.logical_name node
          else "load=" ^ bind node
    fun run_load_line (NONE, name) = "run-load HOLLIB:" ^ name
      | run_load_line (SOME node, _) = "run-load " ^ run_node_name node
    val targets =
      case check of
          NONE => []
        | SOME {targets, ...} =>
            map (context_node "run-action" (#plan (the_plan ()))) targets
    val (startup, startup_nodes) =
      case check of
          NONE => ([], [])
        | SOME {start = BaseStart, ...} => (["start=base"], [])
        | SOME {start = DepsStart {theory, load_target}, ...} =>
            let
              val plan = #plan (the_plan ())
              val node = context_node "run-action" plan (qualified_name theory)
              fun load_line (Base.LoadObject stem) = "start-load=object@" ^ stem
                | load_line load = "start-load=hol@" ^ Base.load_name load
            in
              (["start=" ^ (if load_target then "deps-target@" else "deps@") ^ bind node] @
               map load_line (Base.preload_loads root plan node), [node])
            end
    fun stage_node (HolContext theory) = ("HOL:" ^ theory, SOME (ToolchainContext theory))
      | stage_node (ProjectContext name) =
          (qualified_text name, Option.map PlannedContext (Option.mapPartial
            (fn {plan, ...} => optional_run_node "run-action" plan is_theory_node name) planned))
    val stages = map stage_node stages
    fun unavailable nodes = missing_theories planned key_of nodes
    val stage_theories = unique_nodes (List.concat (List.mapPartial
      (fn (_, SOME (PlannedContext node)) => SOME (List.filter is_theory_node (cone node)) | _ => NONE) stages))
    val missing_stages =
      Binaryset.addList (Binaryset.empty String.compare,
        map HolbuildBuildPlan.key (unavailable stage_theories))
    fun resolve_stage (requested, context) =
      case context of
          SOME (PlannedContext node) =>
            if List.exists (fn dep => Binaryset.member (missing_stages, HolbuildBuildPlan.key dep)) (cone node)
            then (run_node_name node, NONE)
            else (bind node, context)
        | _ => (requested, context)
    val stages = Base.unique_by #1 (map resolve_stage stages)
    val _ = List.app (fn (name, NONE) =>
                         HolbuildStatus.message_stderr ("holbuild: run-action: omitting staged theory " ^ name ^
                           " (its closure is not available in either cache)\n")
                      | _ => ()) stages
    fun load_closure () =
      let
        val required = List.mapPartial #1 loads @ targets @ startup_nodes
        val staged = List.mapPartial
          (fn (_, SOME (PlannedContext node)) => SOME node | _ => NONE) stages
      in
        unique_nodes (List.concat (map cone (required @ staged)))
      end
    fun package_input_dir pkg = Path.concat (".holbuild/action-src", pkg)
    fun planned_inputs node inputs =
      let
        val plan = #plan (the_plan ())
        val expected = List.concat
          (map (fn decl => map #2 (#files (HolbuildBuildPlan.planned_input_expansion plan node decl)))
               (HolbuildBuildPlan.extra_input_decls plan node))
        fun ordered paths = Storage.sort_strings (Base.unique_strings paths)
        val _ =
          if ordered expected = ordered (map #from inputs) then ()
          else raise Base.Error ("extra input files changed since the build was planned: " ^ run_node_name node)
        val hashes = HolbuildBuildPlan.input_hashes plan
        fun entry {path, from} =
          let
            val _ = if escapes_root path then raise Base.Error ("extra input lies outside its package root: " ^ from)
                    else ()
            val hash =
              case List.find (fn (path, _) => path = from) hashes of
                  SOME (_, hash) => hash
                | NONE => raise Base.Error ("extra input was not hashed by the plan: " ^ from)
          in {path = Base.normalize_path (Path.concat (package_input_dir (Base.package node), path)),
              from = from, hash = hash} end
      in map entry inputs end
    val (check_inputs, check_workspace) =
      if isSome check andalso not (null loads) then
        let
          val cwd = Path.mkRelative {path = FS.getDir (), relativeTo = FS.realPath (#root project)}
          val cwd = if escapes_root cwd then "." else cwd
          val cwd = Base.normalize_path
            (Path.concat (package_input_dir (HolbuildProject.root_package_name project), cwd))
          val plan = #plan (the_plan ())
          val inputs = List.concat (map (fn node =>
            planned_inputs node (#inputs (TheoryActions.theory_inputs plan node)))
            (List.filter (fn node => not (null (HolbuildBuildPlan.extra_input_decls plan node))) (load_closure ())))
        in
          (inputs, ("check-cwd=" ^ cwd) :: Storage.sort_strings (Base.unique_strings
            (map (fn {path, hash, ...} => "check-input=" ^ path ^ "@" ^ hash) inputs)))
        end
      else ([], [])
    val run_text_tail =
      ["script=" ^ script_sha256] @
      map (fn {rel, path} => "support=" ^ rel ^ "@" ^ hash_file path) supports @
      map (fn input => "run-input=" ^ HolbuildRunInputs.text input) inputs @
      map load_key_line loads @
      map (fn name => "output=" ^ name) outputs @
      map (fn (name, staged) => (if Option.isSome staged then "stage=" else "stage-omitted=") ^ name) stages @
      map (fn node => "target=" ^ bind node) targets @ startup @ check_workspace @
      (case check of NONE => [] | SOME _ => ["run-runtime=" ^ HolbuildToolchain.run_runtime_hash ()]) @
      (if streams then ["streams=true"] else []) @
      (case probe of NONE => [] | SOME identity => ["probe-point=" ^ identity])
    val named =
      map (fn HolContext theory => ToolchainContext theory
            | ProjectContext wanted =>
                PlannedContext (context_node "run-action" (#plan (the_plan ())) wanted))
          contexts
    val expanded =
      if closure then
        named @
        List.concat (map (fn PlannedContext node =>
                               map PlannedContext (List.filter is_theory_node
                                              (HolbuildBuildPlan.transitive_project_deps (#plan (the_plan ())) node))
                           | ToolchainContext _ => [])
                         named)
      else named
    fun context_name (ToolchainContext theory) = "HOL:" ^ theory
      | context_name (PlannedContext node) = Base.package node ^ ":" ^ Base.logical_name node
    val expanded = Base.unique_by context_name expanded
    val closure_cache = ref NONE
    fun prepared_loads () =
      case !closure_cache of
          SOME nodes => nodes
        | NONE => let val nodes = load_closure () in closure_cache := SOME nodes; nodes end
    fun run context =
      let
        val name = context_name context
        val key_line = "context=" ^ name ^
          (case context of ToolchainContext _ => ""
             | PlannedContext node => "@" ^ HolbuildBuildPlan.input_key_for (#keys (the_plan ())) node)
        val input_layout =
          case context of
              PlannedContext node =>
                if Option.isSome (HolbuildBuildPlan.extra_inputs_key (#plan (the_plan ())) node)
                then ["context-input-layout=package-v1"] else []
            | ToolchainContext _ => []
        val exact_line = case toolchain_exact of SOME key => ["toolchain-exact=" ^ key] | NONE => []
        val run_text =
          KV.render
            (["holbuild-run-v1", "toolchain=" ^ action_toolchain_key] @ exact_line @
             [key_line] @ input_layout @ run_text_tail)
        val run_key = HolbuildToolchain.hash_text run_text
        fun prepare load_closure =
          let
            val (context_line, {library_lines, dep_lines, lib_lines, library_files}, load_lines,
                 theories, inputs) =
              case context of
                  ToolchainContext theory =>
                    let
                      val name = "HOL:" ^ theory
                      val extras = load_closure
                    in
                      case planned of
                          SOME {plan, keys, ...} =>
                            ("context " ^ name,
                             dependency_spec_lines hash_file root plan keys (spec_token name) extras, [],
                             List.filter is_theory_node extras, check_inputs)
                        | NONE =>
                            ("context " ^ name,
                             {library_lines = [], dep_lines = [], lib_lines = [], library_files = []}, [], [], [])
                    end
                | PlannedContext node =>
                    let
                      val {plan, keys, toolchain_key, ...} = the_plan ()
                      val name = Base.package node ^ ":" ^ Base.logical_name node
                      val token = spec_token name
                      (* A run spec uses the action's staging and loads, so it needs no deps key. *)
                      val action = TheoryActions.theory_action root plan keys toolchain_key "" node
                      val _ =
                        case excluded_reason plan node of
                            SOME reason => raise Base.Error ("run-action: " ^ name ^ " can't run remotely: " ^ reason)
                          | NONE => ()
                      val deps = HolbuildBuildPlan.transitive_project_deps plan node
                      val closure = node :: deps
                      val in_closure = Binaryset.addList (Binaryset.empty String.compare, map HolbuildBuildPlan.key closure)
                      val extras = List.filter (fn n => not (Binaryset.member (in_closure, HolbuildBuildPlan.key n))) load_closure
                      val context_lines = dependency_spec_lines hash_file root plan keys token deps
                      val extra_lines = dependency_spec_lines hash_file root plan keys token extras
                    in
                      (dep_theory_line root keys token "context" node,
                       {library_lines = #library_lines context_lines @ #library_lines extra_lines,
                        dep_lines = #dep_lines context_lines @ #dep_lines extra_lines @
                                    [load_order_spec_line plan token node],
                        lib_lines = #lib_lines context_lines @ #lib_lines extra_lines,
                        library_files = #library_files context_lines @ #library_files extra_lines},
                       map (theory_load_spec_line token) (#loads action),
                       node :: List.filter is_theory_node (deps @ extras),
                       planned_inputs node (#inputs action))
                    end
            fun spec () =
              let
                val token = spec_token name
                (* The context's key names each script's planned hash, so the
                   file shipped must be the one planned. *)
                fun script_line node =
                  let val line = file_line hash_file "context-script" (token (library_source_path node)) (Base.source_file node)
                  in
                    if List.nth (String.tokens Char.isSpace line, 3) =
                       HolbuildBuildPlan.source_hash (#plan (the_plan ())) node
                    then line
                    else raise Base.Error ("theory script changed since the build was planned: " ^ Base.source_file node)
                  end
                fun input_line {path, from, hash} =
                  let
                    val expected = hash
                    val line = file_line hash_file "input" (token path) from
                  in
                    if List.nth (String.tokens Char.isSpace line, 3) = expected then line
                    else raise Base.Error ("extra input changed since the build was planned: " ^ from)
                  end
                val input_lines = Base.unique_strings (map input_line inputs)
                val input_paths = map (fn line => List.nth (String.tokens Char.isSpace line, 2)) input_lines
                val _ = if length (Base.unique_strings input_paths) = length input_paths then ()
                        else raise Base.Error ("run-action: conflicting extra inputs for " ^ name)
                val lines =
                  [run_spec_header,
                   "holbuild-version=" ^ HolbuildVersion.version,
                   "holbuild-runtime=" ^ runtime,
                   toolchain_line,
                   "run-key=" ^ run_key,
                   context_line] @
                  library_lines @ dep_lines @ lib_lines @ load_lines @ map script_line theories @ input_lines @
                  ["script " ^ script_sha256 ^ " " ^ Position.toString (FS.fileSize script)] @
                  map (fn {rel, path} => file_line hash_file "support" rel path) supports @
                  map run_load_line loads @
                  map (fn output => "output " ^ output) outputs @
                  (if streams then ["option streams=true"] else []) @
                  (case timeout of SOME seconds => ["option timeout=" ^ Int.toString seconds] | NONE => []) @
                  ["run-text"]
                val text = KV.render lines ^ run_text
              in
                {text = text,
                 files = script :: map #path supports @ map Base.source_file theories @ library_files @ map #from inputs}
              end
          in {theories = theories, spec = spec} end
      in
        {run = {name = name, context = String.extract (key_line, size "context=", NONE), run_key = run_key},
         prepare = fn () => prepare (prepared_loads ())}
      end
    val runs = map run expanded
    val present_stage_keys =
      Binaryset.addList (Binaryset.empty String.compare, map HolbuildBuildPlan.key (List.filter
        (fn node => not (Binaryset.member (missing_stages, HolbuildBuildPlan.key node))) stage_theories))
    fun unstaged nodes =
      List.filter (fn node => not (Binaryset.member (present_stage_keys, HolbuildBuildPlan.key node))) nodes
  in
    {runs = runs, unstaged = unstaged, hash_file = hash_file, planned = planned, key_of = key_of}
  end

fun plan_runs tc project planned jobs {keep_specs} request =
  let
    val remote =
      case HolbuildRemoteCacheConfig.url () of
          SOME url => HolbuildRemoteCache.remote url
        | NONE => raise Base.Error "run-action needs a remote cache: pass --remote-cache URL"
    val spec_dir = Path.concat (Base.project_artifact_root project, ".holbuild/run-specs")
    fun missing lookup planned key_of nodes =
      case planned of
          NONE => []
        | SOME {options, plan, ...} =>
            let
              val missing =
                failing_on_pool remote jobs "checking remote cache" "theories"
                  (fn remote => fn node =>
                    lookup (fn () => remote_available remote options project plan node (key_of node) true))
                  nodes
            in
              case List.find (fn node => LocalBuild.local_entry_satisfies options project plan node (key_of node)) missing of
                  NONE => missing
                | SOME node => raise Base.Error ("could not publish " ^ run_node_name node ^ " to the remote cache")
            end
    val {runs, unstaged, hash_file, planned, key_of} =
      prepare_runs tc project planned (missing HolbuildRemoteCache.required) NONE request
    fun unavailable nodes = missing (fn find => find ()) planned key_of nodes
    fun export wanted =
      let
        val wanted_keys = Binaryset.addList (Binaryset.empty String.compare, map #run_key wanted)
        val chosen = List.filter (fn {run = {run_key, ...}, ...} => Binaryset.member (wanted_keys, run_key)) runs
        val runs = map (fn {run, prepare} =>
                          let val {theories, spec} = prepare ()
                          in {run = run, theories = theories, spec = spec} end) chosen
        val theories = unique_nodes (List.concat (map #theories runs))
        (* A theory the remote cache still lacks though the local cache
           holds it failed to publish, which a later try may not. *)
        val unavailable = unavailable (unstaged theories)
        val unavailable_keys = Binaryset.addList (Binaryset.empty String.compare, map HolbuildBuildPlan.key unavailable)
        fun is_unavailable node = Binaryset.member (unavailable_keys, HolbuildBuildPlan.key node)
        fun refuse (run : run) node =
          let val needed = Base.package node ^ ":" ^ Base.logical_name node
          in
            HolbuildStatus.message_stderr
              ("holbuild: run-action: " ^
               (if needed = #name run then #name run else #name run ^ " needs " ^ needed ^ ", which") ^
               " is not in the local or remote cache for its current inputs; build it first\n")
          end
        val (refused, ready) =
          List.partition (fn {theories, ...} => List.exists is_unavailable theories) runs
        val _ =
          List.app (fn {run, theories, ...} => refuse run (valOf (List.find is_unavailable theories))) refused
        fun write {run, spec, ...} =
          let
            val {text, files} = spec ()
            val spec_sha256 = HolbuildHash.string_sha256 text
            val path = Path.concat (spec_dir, spec_sha256)
            val _ = (Base.ensure_dir spec_dir; Base.write_text path text)
          in (run, {spec_sha256 = spec_sha256, files = files @ [path]}) end
        val written = map write ready
        fun remove_specs () =
          if keep_specs then ()
          else List.app (fn (_, {spec_sha256, ...}) => Base.remove_file (Path.concat (spec_dir, spec_sha256))) written
        val _ = upload_spec_files hash_file remote jobs {known = fn _ => false, learn = fn _ => (), stopped = fn () => false}
                    (List.concat (map (#files o #2) written))
                handle e => (remove_specs (); raise e)
        val _ = remove_specs ()
      in
        {exported = map (fn (run, {spec_sha256, ...}) => (run, spec_sha256)) written,
         refused = map #run refused}
      end
  in
    {remote = remote, runs = map #run runs, export = export}
  end

fun export_run_specs tc project planned jobs request =
  let
    val {runs, export, ...} = plan_runs tc project planned jobs {keep_specs = true} request
    val {exported, refused} = export runs
  in
    {lines = map (fn ({name, run_key, ...} : run, spec_sha256) => String.concatWith " " [name, run_key, spec_sha256])
                 exported,
     refused = not (null refused)}
  end

fun run_output_dir dir name =
  case String.fields (fn c => c = #":") name of
      [package, theory] => Path.concat (Path.concat (dir, package), theory)
    | _ => raise Base.Error ("internal error: run context " ^ name)

fun with_run_output_lock check final =
  HolbuildFileLock.with_exclusive_path_wait_checked check {path = final ^ ".lock"}

type staged_run_outputs = {install : unit -> unit, discard : unit -> unit}

local
  val stage_lock = Mutex.mutex ()
  val stage_paths = ref (SOME (Binaryset.empty String.compare))

  fun with_stage_lock f =
    (Mutex.lock stage_lock;
     (f () before Mutex.unlock stage_lock) handle e => (Mutex.unlock stage_lock; raise e))

  fun while_staging f =
    with_stage_lock (fn () =>
      case !stage_paths of SOME paths => f paths | NONE => raise Thread.Interrupt)

  fun forget paths path =
    stage_paths := SOME (Binaryset.delete (paths, path) handle Binaryset.NotFound => paths)
in
fun discard_staged_run_outputs () =
  let
    val paths = with_stage_lock (fn () =>
      let val paths = !stage_paths in stage_paths := NONE; paths end)
    (* Detach the directory before deleting it. Transfers can still write
       through open descriptors, but they can no longer open new files here. *)
    fun discard path =
      let
        val detached = path ^ ".discard"
      in
        Base.remove_tree ((FS.rename {old = path, new = detached}; detached) handle OS.SysErr _ => path)
      end
  in
    Option.app (Binaryset.app discard) paths
  end

fun stage_run_outputs lock dir ({name, context, run_key} : run) fetch =
  let
    val final = run_output_dir dir name
    val tmp = HolbuildTempPath.near final ".fetch"
    fun cleanup () = with_stage_lock (fn () =>
      Option.app (fn paths => (Base.remove_tree tmp; forget paths tmp)) (!stage_paths))
    fun prepare () = while_staging (fn paths =>
      (stage_paths := SOME (Binaryset.add (paths, tmp));
       Base.ensure_dir tmp;
       if HolbuildFileUtil.is_dir tmp then () else raise Base.Error ("run-action: could not create " ^ tmp)))
    fun install () = lock final (fn () => while_staging (fn paths =>
      (Base.remove_tree final; FS.rename {old = tmp, new = final}; forget paths tmp)))
      handle e => (cleanup (); raise e)
    fun ready () = while_staging (fn _ =>
      (Base.write_text (Path.concat (tmp, "KEY")) (run_key ^ "\n");
       Base.write_text (Path.concat (tmp, "CONTEXT")) (context ^ "\n")))
  in
    (prepare ();
     case fetch tmp of
         NONE => (cleanup (); NONE)
       | SOME result => (ready (); SOME (result, {install = install, discard = cleanup})))
    handle e => (cleanup (); raise e)
  end
end

fun with_run_outputs lock dir run fetch =
  Option.map (fn (result, {install, ...}) => (install (); result)) (stage_run_outputs lock dir run fetch)

val lock_fetched_run = with_run_output_lock (fn () => ())

fun fetch_run_outputs dir run fetch = with_run_outputs lock_fetched_run dir run fetch

fun prefetch_run remote dir outputs (run : run) =
  let
    fun stage revalidated ({outputs, blobs, ...} : HolbuildRemoteCache.run_entry) =
      let
        val sizes = Redblackmap.fromList String.compare (map (fn {sha256, size} => (sha256, size)) blobs)
        fun fetch tmp (output, hash) =
          case HolbuildRemoteCache.fetch_run_output remote
                 {hash = hash, dst = Path.concat (tmp, output), size = Redblackmap.peek (sizes, hash)} of
              HolbuildCacheBackend.Hit => true
            | HolbuildCacheBackend.Miss => false
            | HolbuildCacheBackend.Corrupt detail => raise HolbuildRemoteCache.Unavailable detail
      in
        Option.map #2 (stage_run_outputs lock_fetched_run dir run (fn tmp =>
          if HolbuildRemoteCache.required (fn () => List.all (fetch tmp) outputs)
          then SOME () else NONE))
      end handle e as HolbuildRemoteCache.Unavailable _ => if revalidated then raise e else NONE
  in
    use_remote_run_entry remote (#run_key run) outputs stage
  end

fun fetch_run remote dir outputs run =
  case prefetch_run remote dir outputs run of
      SOME {install, ...} => (install (); true)
    | NONE => false

fun fetch_run_streams remote dir (run : run) {log, accepts, queued} =
  fetch_run_outputs dir run (fn tmp =>
    let
      val out = Path.concat (tmp, "STDOUT")
      val err = Path.concat (tmp, "STDERR")
      fun save (result : stream_result) =
        (HolbuildFileUtil.write_text_atomic (Path.concat (tmp, "STATUS")) (stream_status_text (#status result) ^ "\n"); SOME result)
      fun fetch dst hash =
        HolbuildRemoteCache.required (fn () =>
          HolbuildRemoteCache.fetch_unlisted_blob remote {hash = hash, dst = dst}) = HolbuildCacheBackend.Hit
    in
      if queued then (HolbuildFileUtil.write_text_atomic out ""; HolbuildFileUtil.write_text_atomic err "";
                      save {status = QueuedTimeout, paths = NONE})
      else
        case log of
            NONE => NONE
          | SOME hash =>
              let val manifest = Path.concat (tmp, "LOG")
              in
                if not (fetch manifest hash) then NONE
                else
                  let val text = Base.read_text manifest
                      val _ = Base.remove_file manifest
                  in
                    case parse_stream_manifest (#run_key run) text of
                        SOME {result, stdout, stderr} =>
                          if accepts (#status result) andalso fetch out stdout andalso fetch err stderr
                          then save result else NONE
                      | NONE => NONE
                  end
              end
    end)

(* A diagnostic fetch failure must not hide the known run failure. *)
fun fetch_failed_run remote dir (run : run) log_sha256 =
  ignore (fetch_run_outputs dir run (fn tmp =>
    let
      val log = Path.concat (tmp, "LOG")
      val _ =
        case log_sha256 of
            NONE => ()
          | SOME hash =>
              if (HolbuildRemoteCache.required (fn () =>
                    HolbuildRemoteCache.fetch_unlisted_blob remote {hash = hash, dst = log}) =
                  HolbuildCacheBackend.Hit
                  handle HolbuildRemoteCache.Unavailable _ => false) then ()
              else (Base.remove_tree log; Base.warn ("could not fetch the log of failed run " ^ #name run))
    in SOME () end))

val action_result_header = "holbuild-action-result-v1"

end
end

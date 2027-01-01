structure HolbuildBuildExecWorkerInputs =
struct
local
  structure Base = HolbuildBuildExecBase
structure Stats = HolbuildCacheRequestStats
  structure Checkpoints = HolbuildBuildExecCheckpointStorage
  structure Cache = HolbuildBuildExecTheoryCache
  structure Manifest = HolbuildTheoryCacheManifest
  structure ProofSetup = HolbuildBuildExecProofSetup
  structure Actions = HolbuildBuildExecTheoryActions
  structure Scheduling = HolbuildBuildExecScheduling
  structure Remote = HolbuildBuildExecRemoteClient
  structure KV = HolbuildKVCodec
in
datatype action_failure =
    ProofFailure
  | TacticTimeoutFailure
  | MemoryFailure
  | InputMissing of string list  (* "theory <input_key>" or "blob <sha256>", each missing; one at least *)
  | PublishFailure
  | ToolchainFailure
  | DiskFailure
  | SpecRejected
  | InternalFailure
  | UnavailableFailure  (* the remote cache didn't answer; not the action's fault *)
  | ScriptFailure  (* a run's script failed or left a declared output unwritten *)
  | TimeoutFailure  (* a run outlasted its option timeout *)
  | AheadAbandoned  (* a load ahead of late parents stopped; built plain later *)

exception ActionFailed of action_failure * string

fun failure_name ProofFailure = "proof"
  | failure_name TacticTimeoutFailure = "tactic-timeout"
  | failure_name MemoryFailure = "memory"
  | failure_name (InputMissing _) = "input-missing"
  | failure_name PublishFailure = "publish"
  | failure_name ToolchainFailure = "toolchain"
  | failure_name DiskFailure = "disk"
  | failure_name SpecRejected = "spec-rejected"
  | failure_name InternalFailure = "internal"
  | failure_name UnavailableFailure = "unavailable"
  | failure_name ScriptFailure = "script"
  | failure_name TimeoutFailure = "timeout"
  | failure_name AheadAbandoned = "ahead-abandoned"

(* 1 is final, 2 retries on more memory, 3 retries or resubmits, 4 rejects. *)
fun failure_exit_code ProofFailure = 1
  | failure_exit_code TacticTimeoutFailure = 1
  | failure_exit_code ScriptFailure = 1
  | failure_exit_code TimeoutFailure = 1
  | failure_exit_code MemoryFailure = 2
  | failure_exit_code SpecRejected = 4
  | failure_exit_code _ = 3

fun reject_spec msg = raise ActionFailed (SpecRejected, msg)

type spec_file = {path : string, sha256 : string, size : string}

type action_spec =
  {version : string, runtime : string,
   toolchain : {git : string, rev : string, kernel : string},
   input_key : string, action_text_sha256 : string, deps_key : string,
   package : string, logical : string,
   source : spec_file,
   inputs : spec_file list, libraries : spec_file list,
   deps : {target : string, stem : string, key : string} list,
   deps_bundle : string option,
   libs : {target : string, stem : string, suffix : string, loads : string list} list,
   orders : {target : string, order : HolbuildBuildPlan.load_order} list,
   loads : Base.theory_load list,
   outputs : {sig_path : string, sml_path : string, data_path : string},
   extra_outputs : string list,
   proof_steps : bool, tactic_timeout : real option,
   heavy_tactic_timeout : real option option, scan_failures : real option,
   theorem_checkpoints : bool, checkpoint_target : bool, skip_checkpoints : bool, promote_preload : bool,
   check_only : bool, no_checkpoint_saves : bool, probe_points : bool, goal_differences : bool,
   checkpoint_seconds : real, force : bool, trace_steps : bool,
   pipeline : bool, tool_cache : string option, scratch_inputs : string list, source_load_timing : bool,
   install_dependencies_first : bool, action_text : string}

fun split_spec_text section text =
  let val marker = "\n" ^ section ^ "\n"
      val (head, rest) = Substring.position marker (Substring.full text)
  in
    if Substring.size rest = 0 then reject_spec ("spec has no " ^ section ^ " section")
    else (Substring.string head, Substring.string (Substring.triml (size marker) rest))
  end

fun target_name text =
  case String.fields (fn c => c = #":") text of
      [package, logical] =>
        if package <> "" andalso logical <> "" then (package, logical)
        else reject_spec ("malformed target " ^ text)
    | _ => reject_spec ("malformed target " ^ text)

fun spec_key_value text =
  case KV.split_field text of
      SOME field => field
    | NONE => reject_spec ("malformed spec line: " ^ text)

fun spec_toolchain [git, rev, kernel] =
      (case (KV.value "git" git, KV.value "rev" rev, KV.value "kernel" kernel) of
           (SOME g, SOME r, SOME k) => {git = g, rev = r, kernel = k}
         | _ => reject_spec "malformed toolchain line")
  | spec_toolchain _ = reject_spec "malformed toolchain line"

fun spec_load_order text (tier, package, dir) =
  let fun field "." = "" | field value = value
  in
    case Int.fromString tier of
        SOME n =>
          if n >= 0 andalso Int.toString n = tier then
            {target = text, order = {tier = n, package = field package, dir = field dir,
                                     file = #2 (target_name text)}}
          else reject_spec ("malformed load order tier: " ^ tier)
      | NONE => reject_spec ("malformed load order tier: " ^ tier)
  end

fun spec_bool name text =
  case text of "true" => true | "false" => false
     | _ => reject_spec ("option " ^ name ^ " is not a boolean: " ^ text)

fun spec_lines section format label text =
  let
    val (head, body) = split_spec_text section text
  in
    case KV.lines head of
        first :: lines =>
          if first = format then (lines, body)
          else reject_spec ("not " ^ label ^ ": " ^ HolbuildHash.quote first)
      | [] => reject_spec "empty spec"
  end

fun inline_cone_key text =
  let
    val (lines, _) = spec_lines "action-text" Remote.action_spec_header "an ActionSpec" text
    fun dependency line =
      List.exists (fn prefix => String.isPrefix prefix line) ["file library ", "dep theory ", "lib ", "order ", "load "]
  in HolbuildHash.string_sha256 (KV.render (List.filter dependency lines)) end

fun sha256_text text =
  size text = 64 andalso CharVector.all (fn c => Char.isDigit c orelse (c >= #"a" andalso c <= #"f")) text

(* BUNDLE gives the text of the dependency blob a deps-bundle line names. *)
fun parse_action_spec bundle text : action_spec =
  let
    val (lines, action_text) = spec_lines "action-text" Remote.action_spec_header "an ActionSpec" text
    val values = ref ([] : (string * string) list)
    val toolchain = ref NONE
    val target = ref NONE
    val source = ref NONE
    val inputs = ref []
    val libraries = ref []
    val deps = ref []
    val libs = ref []
    val orders = ref []
    val loads = ref []
    val outputs = ref ([] : (string * string) list)
    val extra_outputs = ref []
    val bundles = ref []
    val inline_deps = ref false
    fun push r x = r := x :: !r
    val key_value = spec_key_value
    fun tokens text = String.tokens (fn c => c = #" ") text
    fun dep_line text =
      case tokens text of
          ["file", "library", path, sha256, size] => (push libraries {path = path, sha256 = sha256, size = size}; true)
        | ["dep", "theory", t, stem, key] => (push deps {target = t, stem = stem, key = key}; true)
        | "lib" :: t :: stem :: suffix :: lib_loads =>
            (push libs {target = t, stem = stem, suffix = suffix, loads = lib_loads}; true)
        | ["order", t, tier, package, dir] => (push orders (spec_load_order t (tier, package, dir)); true)
        | ["load", "theory", name] => (push loads (Base.LoadTheory name); true)
        | ["load", "library", name] => (push loads (Base.LoadLibrary name); true)
        | ["load", "object", stem] => (push loads (Base.LoadObject stem); true)
        | _ => false
    fun bundled text = if dep_line text then () else reject_spec ("not a dependency line in deps-bundle: " ^ text)
    fun line text =
      if dep_line text then inline_deps := true else
      case tokens text of
          "toolchain" :: fields => toolchain := SOME (spec_toolchain fields)
        | ["target", t] => target := SOME t
        | ["source", package, path, sha256, size] =>
            source := SOME (package, {path = path, sha256 = sha256, size = size})
        | ["file", "input", path, sha256, size] => push inputs {path = path, sha256 = sha256, size = size}
        | ["deps-bundle", hash] =>
            if sha256_text hash then (push bundles hash; List.app bundled (KV.lines (bundle hash)))
            else reject_spec "deps-bundle is not a SHA-256"
        | ["output", "extra", decl] => push extra_outputs decl
        | ["output", role, path] => push outputs (role, path)
        | ["option", option] =>
            let val (key, value) = key_value ("option " ^ option)
            in
              if key = "option cached-proofs" then
                reject_spec "cached-proofs was removed; proofs must run through the kernel"
              else push values (key, value)
            end
        | [single] => push values (key_value single)
        | _ => reject_spec ("unknown spec line: " ^ text)
    val _ = List.app line lines
    fun find_value key =
      Option.map #2 (List.find (fn (k, _) => k = key) (!values))
    fun value key =
      case find_value key of
          SOME v => v
        | NONE => reject_spec ("spec has no " ^ key)
    fun find_option name = find_value ("option " ^ name)
    fun required_bool name = spec_bool name (value ("option " ^ name))
    fun optional_bool name default =
      case find_option name of
          SOME v => spec_bool name v
        | NONE => default
    fun output role =
      case List.find (fn (r, _) => r = role) (!outputs) of
          SOME (_, path) => path
        | NONE => reject_spec ("spec has no output " ^ role)
    val (package, logical) =
      target_name (case !target of SOME t => t | NONE => reject_spec "spec has no target")
    val (source_package, source_file) =
      case !source of SOME s => s | NONE => reject_spec "spec has no source"
    val _ = if source_package = package then ()
            else reject_spec "the source's package is not the target's"
    fun parse_timeout name text =
      case Cache.parse_timeout_text text of
          SOME timeout => timeout
        | NONE => reject_spec ("malformed option " ^ name)
    val tactic_timeout = parse_timeout "tactic-timeout" (value "option tactic-timeout")
    (* A spec without the line, as default builds and older clients write,
       means the default heavy budget (heavy_budget). *)
    val heavy_tactic_timeout =
      Option.map (parse_timeout "heavy-tactic-timeout") (find_option "heavy-tactic-timeout")
    val _ = required_bool "new-ir"
  in
    {version = value "holbuild-version", runtime = value "holbuild-runtime",
     toolchain = (case !toolchain of SOME t => t | NONE => reject_spec "spec has no toolchain"),
     input_key = value "input-key", action_text_sha256 = value "action-text-sha256",
     deps_key = value "deps-key", package = package, logical = logical,
     source = source_file, inputs = rev (!inputs), libraries = rev (!libraries),
     deps = rev (!deps),
     (* Only a bundle naming the whole dependency list identifies the cone. *)
     deps_bundle = (case (!bundles, !inline_deps) of ([hash], false) => SOME hash | _ => NONE),
     libs = rev (!libs), orders = rev (!orders), loads = rev (!loads),
     outputs = {sig_path = output "sig", sml_path = output "sml", data_path = output "dat"},
     extra_outputs = rev (!extra_outputs),
     proof_steps = required_bool "proof-steps",
     tactic_timeout = tactic_timeout,
     heavy_tactic_timeout = heavy_tactic_timeout,
     scan_failures = Option.map (fn text =>
       case HolbuildTheoryCacheManifest.parse_nonnegative_finite_real_text text of
           SOME seconds => seconds
         | NONE => reject_spec "malformed option scan-failures") (find_option "scan-failures"),
     theorem_checkpoints = optional_bool "theorem-checkpoints" true,
     checkpoint_target = optional_bool "checkpoint-target" false,
     skip_checkpoints = optional_bool "skip-checkpoints" false,
     promote_preload = optional_bool "promote-preload" false,
     check_only = optional_bool "check-only" false,
     no_checkpoint_saves = optional_bool "no-checkpoint-saves" false,
     probe_points = optional_bool "probes-may-follow" false,
     goal_differences = optional_bool "goal-differences" false,
     checkpoint_seconds =
       (case find_option "checkpoint-seconds" of
            SOME v =>
              (case HolbuildTheoryCacheManifest.parse_nonnegative_finite_real_text v of
                   SOME seconds => seconds
                 | NONE => reject_spec ("malformed option checkpoint-seconds: " ^ v))
          | NONE => ProofSetup.default_checkpoint_seconds),
     force = optional_bool "force" false,
     trace_steps = optional_bool "trace-steps" false,
     pipeline = optional_bool "pipeline" false,
     tool_cache =
       (case find_option "tool-cache" of
            SOME name =>
              if Cache.plain_file_name name then SOME name
              else reject_spec ("malformed option tool-cache: " ^ HolbuildHash.quote name)
          | NONE => NONE),
     (* In the order the client gave them: values holds the lines reversed. *)
     scratch_inputs = rev (List.mapPartial (fn (k, v) => if k = "option scratch-input" then SOME v else NONE) (!values)),
     source_load_timing = optional_bool "source-load-timing" false,
     install_dependencies_first = optional_bool "install-dependencies-first" false,
     action_text = action_text}
  end

fun text_values text prefix =
  List.mapPartial (KV.strip_prefix prefix) (KV.lines text)

fun action_text_values (spec : action_spec) prefix = text_values (#action_text spec) prefix

fun action_text_value spec key =
  case action_text_values spec (key ^ "=") of
      [value] => value
    | _ => reject_spec ("the action text has no single " ^ key ^ " line")

(* Step 1: the spec is for this holbuild, intact, and of an action a worker
   may run. *)
fun escapes path =
  OS.Path.isAbsolute path orelse List.exists (fn c => c = "..") (String.fields (fn c => c = #"/") path)

fun verify_action_spec_for fleet (spec : action_spec) =
  let
    val text_hash = HolbuildToolchain.hash_text (#action_text spec)
    fun check ok msg = if ok then () else reject_spec msg
    (* The extra inputs are the files the action text names with their
       hashes: a manifest input by its path in the package, a script's by its
       path from the script's directory. *)
    val script_dir = OS.Path.dir (#path (#source spec))
    fun named prefix base =
      map (fn value =>
             case rev (String.fields (fn c => c = #"@") value) of
                 hash :: (rel as _ :: _) =>
                   let val rel = String.concatWith "@" (rev rel)
                   in (Base.normalize_path (if base = "" then rel else OS.Path.concat(base, rel)), hash) end
               | _ => reject_spec ("malformed action text line " ^ prefix ^ value))
          (action_text_values spec prefix)
    val text_inputs = named "extra_dep=" "" @ named "source_extra_dep=" script_dir
    val spec_inputs = map (fn {path, sha256, ...} => (Base.normalize_path path, sha256)) (#inputs spec)
    fun contains xs x = List.exists (fn y => y = x) xs
    fun same_files (xs, ys) = List.all (contains ys) xs andalso List.all (contains xs) ys
    (* A direct project dependency is a theory with this key or a library;
       a HOL dependency has no key. *)
    fun direct_dep_ok dep_line =
      case String.fields (fn c => c = #"@") dep_line of
          [target, key] =>
            (case List.find (fn {target = t, ...} => t = target) (#deps spec) of
                 SOME {key = spec_key, ...} => spec_key = key
               | NONE => List.exists (fn {target = t, ...} => t = target) (#libs spec))
        | _ => true
  in
    check (#version spec = HolbuildVersion.version)
      ("spec is for holbuild " ^ #version spec ^ ", this is " ^ HolbuildVersion.version);
    check (#runtime spec = ProofSetup.runtime_identity ()) "spec is for different holbuild runtime sources";
    check (#kernel (#toolchain spec) = "stdknl") "spec is for a tracing kernel";
    check (not (#trace_steps spec) orelse #proof_steps spec) "trace-steps requires proof-steps";
    check (not (isSome (#scan_failures spec)) orelse #proof_steps spec) "scan-failures requires proof-steps";
    check (not (#goal_differences spec) orelse #proof_steps spec) "goal-differences requires proof-steps";
    check (not (#probe_points spec) orelse (#proof_steps spec andalso not (#no_checkpoint_saves spec)))
      "probes-may-follow requires proof-steps and checkpoint saves";
    check (sha256_text (#deps_key spec)) "deps-key is not a SHA-256";
    check (List.all (sha256_text o #key) (#deps spec)) "a dependency's key is not a SHA-256";
    (* File hashes name blobs in the cache, so they must not be paths. *)
    check (List.all (sha256_text o #sha256) (#source spec :: #inputs spec @ #libraries spec))
      "a file's SHA-256 is malformed";
    check (List.all sha256_text (#scratch_inputs spec))
      "the scratch input's SHA-256 is malformed";
    check (text_hash = #input_key spec) "the action text does not hash to input-key";
    check (#action_text_sha256 spec = text_hash) "action-text-sha256 does not match the action text";
    check (action_text_value spec "package" = #package spec) "the action text names another package";
    check (action_text_value spec "logical" = #logical spec) "the action text names another theory";
    check (action_text_value spec "source" = #path (#source spec)) "the action text names another source";
    check (action_text_value spec "source-sha256" = #sha256 (#source spec))
      "the source's SHA-256 does not match the action text";
    (if fleet then
       (check (action_text_value spec "cache" = "true") "the action sets cache = false";
        check (action_text_value spec "always_reexecute" = "false") "the action sets always_reexecute")
     else ());
    check (List.all direct_dep_ok (action_text_values spec "dep="))
      "a dependency's key does not match the action text";
    check (same_files (text_inputs, spec_inputs)) "the extra inputs do not match the action text";
    check (same_files (action_text_values spec "source_extra_output=", #extra_outputs spec))
      "the extra outputs do not match the action text";
    check (List.all (fn {suffix, ...} => suffix = ".ui" orelse suffix = ".uo") (#libs spec))
      "a library manifest is neither .ui nor .uo";
    List.app (fn path => check (not (escapes path)) ("path " ^ path ^ " leaves the action root"))
      (#package spec :: #logical spec :: map (#1 o target_name o #target) (#deps spec) @
       map (#1 o target_name o #target) (#libs spec) @
       #path (#source spec) :: #extra_outputs spec @ map #path (#inputs spec @ #libraries spec) @
       map #stem (#deps spec) @ map #stem (#libs spec) @
       List.filter (CharVector.exists (fn c => c = #"/")) (List.concat (map #loads (#libs spec))) @
       [#sig_path (#outputs spec), #sml_path (#outputs spec), #data_path (#outputs spec)]);
    (* The worker keeps what a spec writes between actions, by path: each
       lies where clients put it, under one spelling, outside the rest of
       .holbuild, which is the worker's. *)
    let
      fun under dirs path =
        path = Base.normalize_path path andalso List.exists (fn dir => String.isPrefix (".holbuild/" ^ dir ^ "/") path) dirs
      val {sig_path, sml_path, data_path} = #outputs spec
      val stem = Base.drop_suffix ".dat" data_path
    in
      check (List.all (under ["action-src"] o #path) (#libraries spec))
        "a library file is not a canonical action-src path";
      check (List.all (under ["obj", "packages"]) (data_path :: map #stem (#deps spec) @ map #stem (#libs spec)))
        "an object is not a canonical path under .holbuild/obj or .holbuild/packages";
      check (String.isSuffix ".dat" data_path andalso sig_path = stem ^ ".sig" andalso sml_path = stem ^ ".sml")
        "the outputs are not one theory's"
    end
  end

val verify_action_spec = verify_action_spec_for true

(* The shared heap key omits these files, which a dependency load can capture. *)
fun can_share_checked_preload (spec : action_spec) =
  null (#inputs spec) andalso null (#scratch_inputs spec) andalso
  not (isSome (#tool_cache spec)) andalso null (#extra_outputs spec)

(* The extra-inputs key the build plan records for checkpoint keys, from the
   extra-input lines of the action text, which name the same bytes. *)
fun spec_inputs_key (spec : action_spec) =
  let
    val lines =
      List.filter
        (fn line => List.exists (fn prefix => String.isPrefix prefix line)
                      ["extra_dep_decl=", "extra_dep=", "source_extra_dep_decl=", "source_extra_dep="])
        (KV.lines (#action_text spec))
  in
    case lines of
        [] => NONE
      | _ => SOME (HolbuildToolchain.hash_text
                     (KV.render ("holbuild-extra-inputs-v1" :: lines)))
  end

fun action_source_path package path =
  Base.normalize_path (String.concatWith "/" [".holbuild/action-src", package, path])

(* What a worker restores for a spec: library sources and load manifests,
   and the theories it needs from the cache. *)
type spec_deps =
  {libraries : spec_file list,
   deps : {target : string, stem : string, key : string} list,
   libs : {target : string, stem : string, suffix : string, loads : string list} list,
   orders : {target : string, order : HolbuildBuildPlan.load_order} list}

fun theory_spec_deps (spec : action_spec) : spec_deps =
  {libraries = #libraries spec, deps = #deps spec, libs = #libs spec, orders = #orders spec}

(* The stem and load order of a theory or library the spec names, the first
   stem given for a name winning.  Built once per spec: a hydrate resolves
   every dependency's parents in it. *)
fun spec_resolver (spec : spec_deps) =
  let
    fun lookup pairs =
      List.foldl (fn ((name, value), dict) => Actions.insert_first_string_dict (dict, name, value))
        (Binarymap.mkDict String.compare) pairs
    val stems =
      lookup (map (fn {target, stem, ...} => (#2 (target_name target), stem)) (#deps spec) @
              map (fn {target, stem, ...} => (#2 (target_name target), stem)) (#libs spec))
    val orders = lookup (map (fn {target, order} => (#2 (target_name target), order)) (#orders spec))
    fun order name =
      case Binarymap.peek (orders, name) of
          SOME order => order
        | NONE => reject_spec ("spec has no load order for " ^ name)
  in
    fn name => Option.map (fn stem => (stem, order name)) (Binarymap.peek (stems, name))
  end

(* The spec's theory action, its checkpoints keyed on DEPS_KEY, preloading
   LOADS. *)
fun spec_theory_action root (spec : action_spec) {deps_key, loads} : Base.theory_action =
  let
    val package = #package spec
    val path = #path (#source spec)
    val script_dir = case OS.Path.dir path of "" => "" | dir => Base.normalize_path dir
  in
    {input_key = #input_key spec,
     deps_key = deps_key,
     inputs_key = spec_inputs_key spec,
     package = package,
     logical = #logical spec,
     relative_path = path,
     source_file = Base.in_root root (action_source_path package path),
     source_name =
       (case action_text_values spec "source-name=" of
            [] => HolbuildBuildPlan.default_source_name package path
          | [name] => name
          | _ => reject_spec "the action text has more than one source-name line"),
     script_dir = script_dir,
     inputs = map (fn {path, ...} => {path = path, from = Base.in_root root (action_source_path package path)}) (#inputs spec),
     loads = loads,
     outputs = #outputs spec,
     extra_outputs = #extra_outputs spec}
  end

fun spec_policy (spec : action_spec) =
  let val timeout = Actions.effective_tactic_timeout (#proof_steps spec) (#tactic_timeout spec)
  in
  ProofSetup.CheckpointPolicy {scan_failures = #scan_failures spec, checkpoint = not (#skip_checkpoints spec),
                    theorem_checkpoints = not (#skip_checkpoints spec) andalso #theorem_checkpoints spec,
                    checkpoint_saves = not (#no_checkpoint_saves spec),
                    checkpoint_target = #checkpoint_target spec andalso not (#check_only spec),
                    checkpoint_seconds = #checkpoint_seconds spec,
                    proof_steps = #proof_steps spec,
                    tactic_timeout = timeout,
                    heavy_tactic_timeout = Actions.heavy_budget (#heavy_tactic_timeout spec) timeout,
                    trace_steps = #trace_steps spec,
                    repl_on_failure = false,
                    trknl = false,
                    promote_preload = #promote_preload spec,
                    check_only = #check_only spec,
                    probe_points = #probe_points spec,
                    goal_differences = #goal_differences spec}
  end

fun spec_action_here (spec : action_spec) source_file : Base.theory_action =
  let
    val {input_key, deps_key, inputs_key, package, logical, relative_path, source_name, script_dir, inputs,
         loads, outputs, extra_outputs, ...} = spec_theory_action "" spec {deps_key = "", loads = []}
  in
    {input_key = input_key, deps_key = deps_key, inputs_key = inputs_key, package = package, logical = logical,
     relative_path = relative_path, source_file = source_file, source_name = source_name, script_dir = script_dir,
     inputs = inputs, loads = loads, outputs = outputs, extra_outputs = extra_outputs}
  end

fun spec_failure_spans spec source_file = Remote.action_failure_spans (spec_policy spec) (spec_action_here spec source_file)

(* As remote_proof_failure, from the theory's action SPEC alone, with no
   plan, for its script at SOURCE_FILE here and its SPANS. *)
fun spec_proof_failure project (spec : action_spec) source_file spans {kind, log_sha256, scan_log} =
  let
    val log_dir = Checkpoints.current_log_dir (Base.project_artifact_root project) (#package spec) (#logical spec)
    fun diagnose () =
      case Base.detail_time_phase "build.remote_failure.log" (fn () => Scheduling.fetch_remote_build_log_in log_dir log_sha256) of
          NONE => NONE
        | SOME log =>
            SOME (Remote.remote_proof_error (spec_policy spec) scan_log
                    (spec_action_here spec source_file) log
                    (spans ()) kind (#sha256 (#source spec)))
  in
    Base.detail_time_phase "build.remote_failure.report" (fn () => diagnose () handle Base.Error _ => NONE)
  end

val no_space = HolbuildCacheTransfer.no_space
(* A failed child's log is no evidence of a full disk either way: it is on
   that filesystem, and a handled checkpoint write failure warns into it. *)
val out_of_space = HolbuildCacheTransfer.out_of_space

(* Whether a worker's disk counts as full: below the floor, or unable to
   take a small write.  The write alone can miss a full disk that another
   process has just freed a little of. *)
fun disk_full dir = HolbuildCacheTransfer.below_disk_floor dir orelse out_of_space dir

(* A full disk is a disk failure, whichever step hit it.  A failed download
   need not say so (curl reports only a failed write, or leaves a short
   file), so the cache root is probed too. *)
fun classify_failure failure msg =
  (if String.isSubstring no_space msg orelse disk_full (Cache.cache_root ()) then DiskFailure
   else failure, msg)

fun action_failed failure msg = ActionFailed (classify_failure failure msg)

(* A worker keeps the spec's sources and libraries in its local blob store,
   so it fetches each once rather than once per action.  One no cache entry
   names is evicted on its own when least recently used
   (local_cache_families).  The spec names each blob, so its read is
   required (HolbuildRemoteCache.required). *)
local
fun stage_spec_blob local_fetch keep remote (request as {hash, dst}) =
  let
    val cache = Cache.cache_root ()
    fun missing () = raise ActionFailed (InputMissing ["blob " ^ hash], "blob " ^ hash ^ " is not in the cache")
    fun fetch_remote remote =
      case HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.fetch_unlisted_blob remote {hash = hash, dst = dst}) of
          HolbuildCacheBackend.Hit =>
            (case keep cache {hash = hash, src = dst} of
                 HolbuildCacheBackend.Conflict msg => Base.warn ("could not keep blob " ^ hash ^ ": " ^ msg)
               | _ => ())
        | HolbuildCacheBackend.Miss => missing ()
        | HolbuildCacheBackend.Corrupt msg => raise action_failed InternalFailure ("cannot fetch blob " ^ hash ^ ": " ^ msg)
  in
    case local_fetch cache request of
        HolbuildCacheBackend.Hit => HolbuildCache.touch (HolbuildCache.blob_path cache hash)
      | _ => (case remote of SOME cache => fetch_remote cache | NONE => missing ())
  end

fun keep_verified_call_blob cache {hash, src} =
  let
    val tmp = HolbuildTempPath.near (HolbuildCache.blob_path cache hash) ".tmp"
    fun copy () =
      Stats.timed Stats.Hash (fn () =>
        HolbuildFileUtil.checked_regular_sha256 (fn () => ()) {source = src, copy_to = SOME tmp}) = hash
    fun keep () =
      (Base.ensure_parent tmp;
       if copy () then
         HolbuildFSCacheBackend.consume_verified_blob (HolbuildCache.filesystem_cache cache) {hash = hash, src = tmp}
       else HolbuildCacheBackend.Conflict ("copied blob SHA256 mismatch: " ^ hash))
    fun remove () = Base.remove_file tmp
  in
    (keep () before remove ()) handle e => (remove (); raise e)
  end
  handle e as OS.SysErr _ => HolbuildCacheBackend.Conflict (General.exnMessage e)
       | e as IO.Io _ => HolbuildCacheBackend.Conflict (General.exnMessage e)

in

fun fetch_spec_blob_from remote (request as {dst, ...}) =
  (Base.ensure_parent dst;
   stage_spec_blob HolbuildCache.fetch_blob HolbuildCache.publish_blob remote request)

fun copy_call_blob remote request =
  stage_spec_blob HolbuildCache.fetch_blob keep_verified_call_blob (SOME remote) request

end

(* The text of blob HASH, as fetch_spec_blob would leave it at DST: read
   once from the local cache when it holds it intact, without writing DST. *)
fun fetch_spec_text_using fetch {hash, dst} =
  let
    val blob = HolbuildCache.blob_path (Cache.cache_root ()) hash
    fun fetched () = (fetch {hash = hash, dst = dst}; Base.read_text dst)
  in
    case SOME (Base.read_text blob) handle IO.Io _ => NONE of
        SOME text =>
          if Stats.timed Stats.Hash (fn () => HolbuildHash.string_sha256 text) = hash
          then (Stats.local_hits Stats.Blob 1; HolbuildCache.touch blob; text)
          else fetched ()
      | NONE => fetched ()
  end

fun fetch_spec_text_from remote = fetch_spec_text_using (fetch_spec_blob_from remote)

fun fetch_spec_blob remote = fetch_spec_blob_from (SOME remote)

fun stage_run_inputs check remote fetch inputs =
  let
    fun group ((HolbuildRunInputs.Blob hash, dst), (blobs, groups)) =
          ({hash = hash, dst = dst} :: blobs, groups)
      | group ((HolbuildRunInputs.Output {key, name}, dst), (blobs, groups)) =
          let val members = Option.getOpt (Binarymap.peek (groups, key), [])
          in (blobs, Binarymap.insert (groups, key, (name, dst) :: members)) end
    val (blobs, groups) = List.foldr group ([], Binarymap.mkDict String.compare) inputs
    fun producer (key, members) =
      let
        fun stage outputs =
          let
            fun place (name, dst) =
              case List.find (fn (output, _) => output = name) outputs of
                  SOME (_, hash) =>
                    (fetch {hash = hash, dst = dst}
                     handle ActionFailed (InternalFailure, msg) => raise HolbuildRemoteCache.Unavailable msg)
                | NONE => raise HolbuildRunInputs.Error ("no cached producer output " ^ key ^ ":" ^ name)
          in List.app place members end
        (* A call can stage an output as a hard link into the cache. *)
        fun unlink (_, dst) =
          OS.FileSys.remove dst handle e as OS.SysErr (_, code) =>
            if code = SOME Posix.Error.noent then () else raise e
        fun try_outputs outputs =
          (stage outputs; SOME ())
          handle ActionFailed (InputMissing _, _) => (List.app unlink members; NONE)
      in
        stage (HolbuildRunInputs.resolve_outputs check remote key)
        handle e as ActionFailed (InputMissing _, _) =>
          (List.app unlink members;
           case HolbuildRunInputs.find_outputs check remote key try_outputs of
               SOME () => ()
             | NONE => raise e)
      end
  in
    Scheduling.transfer_all (fn stage => stage ())
      (map (fn blob => fn () => fetch blob) blobs @ map (fn group => fn () => producer group) (Binarymap.listItems groups))
  end
fun fetch_spec_text remote = fetch_spec_text_from (SOME remote)

(* Restores a theory the action depends on, or the action's own entry, into
   the directory FILES, writing its load manifests with the spec's stems in
   the action root NAMED, where its files are loaded from.  Returns the
   local cache manifest it restored, what its .uo was generated from, its
   .sig blob's hash and the .sml text written. *)
fun resolve_under root resolver name = Option.map (fn (stem, order) => (Base.in_root root stem, order)) (resolver name)

fun theory_uo resolve path metadata = Cache.generated_theory_loads resolve metadata @ [path ^ ".sml"]

fun theory_interfaces root resolver stem metadata =
  let val path = Base.in_root root stem
  in {ui = [path ^ ".sig"], uo = theory_uo (resolve_under root resolver) path metadata} end

fun with_portable_entry cache key restore =
  let
    fun check manifest f =
      f () handle e as Cache.NonportableTheorySml _ =>
        (ignore (Cache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.Rejected key manifest);
         raise e)
    fun missing msg = ActionFailed (InputMissing ["theory " ^ key], msg)
  in
    restore false check
    handle Cache.NonportableTheorySml msg =>
      if HolbuildRemoteCache.reads_revalidate () then raise missing msg
      else Stats.retry (fn () => HolbuildRemoteCache.revalidating (fn () => restore true check))
           handle Cache.NonportableTheorySml msg => raise missing msg
  end

exception NeedsRemote

fun restore_spec_theory_from local_only preferred remote {files, named} resolver
                              {key, subject, stem, extra_outputs, requested_timeout} =
  let
    val cache = Cache.cache_root ()
    val stem_path = Base.in_root files stem
    val outputs = {sig_path = stem_path ^ ".sig", sml_path = stem_path ^ ".sml", data_path = stem_path ^ ".dat"}
    fun extra_dst decl =
      if escapes decl then raise Base.Error ("cache entry " ^ key ^ " has an extra output outside the action root: " ^ decl)
      else Base.in_root files (Base.normalize_path (String.concatWith "/" [".holbuild/action-extra", key, decl]))
    fun install entry check fetch_blob fetch_text =
      let
        val manifest_text = #manifest_text entry
        val written = ref {parents = [] : string list, mldeps = [] : string list}
        fun write_manifests metadata =
          let val {ui, uo} = theory_interfaces named resolver stem metadata
          in
            written := metadata;
            Stats.timed Stats.Place (fn () =>
              (Base.write_root_object_manifest (stem_path ^ ".ui") ui;
               Base.write_root_object_manifest (stem_path ^ ".uo") uo))
          end
        val {sml_text, ...} =
          check manifest_text (fn () =>
            Cache.install_cache_entry
            {theory_blob = fn hash => fn dst => fetch_blob {hash = hash, dst = dst},
             sml_text = fn hash => fn dst => fetch_text {hash = hash, dst = dst},
             object = fn path => Stats.timed Stats.Place (fn () => Base.place_root_object path),
             (* The fetches refreshed every blob the entry names. *)
             refresh = fn () => HolbuildCache.touch (HolbuildCache.action_manifest cache key)}
            key subject entry
            {outputs = outputs,
             (* Apart from the sources, so a restored output never replaces an
                input the action fetched by its hash; the build reads none. *)
             install_extra = fn (decl, hash) => fetch_blob {hash = hash, dst = extra_dst decl},
             write_manifests = write_manifests}
            handle e as ActionFailed (InputMissing _, _) =>
              (ignore (Cache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.BlobMissing key manifest_text);
               raise e))
        val {sig_hash, sml_hash, ...} = #blobs entry
      in
        {manifest_text = manifest_text, metadata = !written,
         sig_hash = sig_hash, sml_hash = sml_hash, sml_text = sml_text}
      end
    fun restore revalidate check =
      let
        val hint = if revalidate then NONE else Option.mapPartial (fn cache => Option.map (fn text => (cache, text)) preferred) remote
        val entry =
          Cache.checked_cache_entry_with hint false
            {root = cache, input_key = key, subject = subject,
             expected_extra_outputs = extra_outputs,
             requested_timeout = requested_timeout, require_trace = false}
      in install entry check (fetch_spec_blob_from remote) (fetch_spec_text_from remote) end
    fun restore_local () =
      let
        fun defer _ = raise NeedsRemote
        val text =
          case HolbuildCache.get_action cache key of
              SOME text => if Manifest.retired_theory_manifest key text then raise NeedsRemote else text
            | NONE => raise NeedsRemote
        val entry = Cache.validated_cache_entry false
          {input_key = key, expected_extra_outputs = extra_outputs,
           requested_timeout = requested_timeout, require_trace = false} text
          handle Base.Error _ => raise NeedsRemote
        val {dat_hash, sig_hash, sml_hash, trace_hash, extra_hashes, ...} = #blobs entry
        val sml_text = fetch_spec_text_using defer {hash = sml_hash, dst = #sml_path outputs}
        val blobs = [{hash = dat_hash, dst = #data_path outputs}, {hash = sig_hash, dst = #sig_path outputs}] @
          (case trace_hash of NONE => [] | SOME hash => [{hash = hash, dst = stem_path ^ ".tr.gz"}]) @
          (map (fn (decl, hash) => {hash = hash, dst = extra_dst decl}) extra_hashes
           handle Base.Error _ => raise NeedsRemote)
        fun check _ f = f () handle Cache.NonportableTheorySml _ => raise NeedsRemote
        fun install_staged place =
          install entry check
            (fn request => (place request; HolbuildCache.touch (HolbuildCache.blob_path cache (#hash request))))
            (fn _ => sml_text)
      in
        case HolbuildFSCacheBackend.with_staged_blobs (HolbuildFSCacheBackend.filesystem cache) blobs install_staged of
            SOME result => result
          | NONE => raise NeedsRemote
      end
  in
    if local_only then restore_local () else with_portable_entry cache key restore
  end

fun restore_spec_theory_using preferred remote = restore_spec_theory_from false preferred (SOME remote)

val restore_spec_theory_in = restore_spec_theory_using NONE

fun restore_spec_theory remote root = restore_spec_theory_in remote {files = root, named = root}

fun records_parent recorded ({target, ...} : {target : string, stem : string, key : string}) =
  Option.isSome (Binarymap.peek (recorded, Actions.theory_name_from_logical (#2 (target_name target))))

(* A worker's local copy of an entry goes out of date when the remote's entry
   for its key changes.  This drops the local copies of the spec's
   dependencies selected by wanted whose outputs differ from the remote's,
   so that the next restore takes the remote's; true when it dropped one.
   When revalidating against the origin, the predicate identifies keys
   already read remotely during this hydrate. *)
fun drop_stale_dep_copies revalidate remote (spec : spec_deps) wanted =
  let
    val checks = map (fn dep => (dep, ref false)) (List.filter wanted (#deps spec))
    fun read key f =
      case revalidate of
          NONE => f ()
        | SOME fetched =>
            HolbuildRemoteCache.revalidating (fn () => if fetched key then Stats.retry f else f ())
  in
    ProofSetup.parallel_all Scheduling.remote_probe_width
      (fn ({key, ...}, dropped) =>
          dropped := HolbuildRemoteCache.required (fn () =>
            read key (fn () => Remote.drop_local_copy_if_stale remote key)))
      checks;
    List.exists (fn (_, dropped) => !dropped) checks
  end

fun dat_records_parent path = records_parent (Actions.read_dat_parent_hashes path)

fun deps_by_parent_name (spec : spec_deps) =
  List.foldl
    (fn (dep as {target, ...}, dict) =>
        let val name = Actions.theory_name_from_logical (#2 (target_name target))
        in Binarymap.insert (dict, name, dep :: getOpt (Binarymap.peek (dict, name), [])) end)
    (Binarymap.mkDict String.compare) (#deps spec)

(* Each restored theory's .dat records the hashes of its parents' .dat
   files, RECORDED; every parent the spec places must match, as DAT_HASH
   gives a stem's .dat hash. *)
fun parent_hashes_match by_name dat_hash recorded =
  List.all (fn (name, hash) =>
               List.all (fn {stem, ...} => dat_hash stem = SOME hash) (getOpt (Binarymap.peek (by_name, name), [])))
           recorded

(* KNOWN gives the hash of a .dat the root lacks, by its path. *)
fun spec_parent_hashes_match known root (spec : spec_deps) data_path =
  let val dat_hashes = Checkpoints.new_file_hash_cache ()
  in
    parent_hashes_match (deps_by_parent_name spec)
      (fn stem =>
          let val path = Base.in_root root (stem ^ ".dat")
          in case known path of SOME hash => SOME hash | NONE => Checkpoints.cached_file_hash dat_hashes path end)
      (Binarymap.listItems (Actions.read_dat_parent_hashes data_path))
  end

local
    fun read_blob remote hash read =
      let
        val path = HolbuildTempPath.temporary "checked-parent"
        val request = {hash = hash, dst = path}
        fun fetch () =
          case HolbuildCache.fetch_blob (Cache.cache_root ()) request of
              HolbuildCacheBackend.Hit => SOME (read path)
            | _ =>
                case HolbuildRemoteCache.fetch_blob remote request of
                    HolbuildCacheBackend.Hit => SOME (read path)
                  | _ => NONE
      in
        (fetch () before Base.remove_file path)
        handle e => (Base.remove_file path; raise e)
      end
    fun parent_hash remote key text =
      let
        val {sml_hash, dat_hash, ...} = Cache.cache_manifest_blobs_from_lines key (Cache.cache_manifest_lines text)
      in
        case read_blob remote sml_hash Checkpoints.read_theory_sml_hash_literal of
            SOME (SOME hash) => SOME hash
          | SOME NONE => read_blob remote dat_hash Checkpoints.hol_file_sha1
          | NONE => NONE
      end
in
  fun revalidated_parent remote key =
    HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.revalidating (fn () =>
      case HolbuildRemoteCache.probe_action remote key of
          HolbuildRemoteCache.ActionFound text =>
            (HolbuildRemoteCache.ActionFound (parent_hash remote key text, text)
             handle Base.Error _ => HolbuildRemoteCache.ActionCorrupt)
        | HolbuildRemoteCache.ActionMissing => HolbuildRemoteCache.ActionMissing
        | HolbuildRemoteCache.ActionCorrupt => HolbuildRemoteCache.ActionCorrupt
        | HolbuildRemoteCache.ActionUnreadable => HolbuildRemoteCache.ActionUnreadable))

  fun remote_parent_hashes_match remote (spec : spec_deps) recorded =
    let
      val by_name = deps_by_parent_name spec
      fun required (name, hash) =
        map (fn {key, ...} => (key, hash, ref false)) (getOpt (Binarymap.peek (by_name, name), []))
      val checks = List.concat (map required recorded)
      fun check (key, hash, matched) =
        matched := (case revalidated_parent remote key of
                        HolbuildRemoteCache.ActionFound (current, _) => current = SOME hash
                      | _ => false)
    in
      ProofSetup.parallel_all Scheduling.remote_probe_width check checks;
      List.all (fn (_, _, matched) => !matched) checks
    end
end

(* The time each step of a hydrate took, summed over repeats; exec-action
   reports them beside its hydrate phase. *)
val hydrate_steps = ref ([] : (string * LargeInt.int) list)

fun hydrate_step name f =
  let
    val t0 = Time.now ()
    fun record () =
      let
        val ms = Time.toMilliseconds (Time.-(Time.now (), t0))
        val earlier = case List.find (fn (n, _) => n = name) (!hydrate_steps) of SOME (_, e) => e | NONE => 0
      in
        hydrate_steps := (name, earlier + ms) :: List.filter (fn (n, _) => n <> name) (!hydrate_steps)
      end
  in
    (f () before record ()) handle e => (record (); raise e)
  end

(* Adds N to the count NAME among the hydrate's steps. *)
fun hydrate_count name n =
  let val earlier = case List.find (fn (m, _) => m = name) (!hydrate_steps) of SOME (_, e) => e | NONE => 0
  in hydrate_steps := (name, earlier + LargeInt.fromInt n) :: List.filter (fn (m, _) => m <> name) (!hydrate_steps) end

structure Resident = HolbuildActionResident

val theory_suffixes = [".sig", ".sml", ".dat", ".tr.gz", ".ui", ".uo"]

datatype hint_reason = LocalMiss | LocalRetired | LocalRejected
type manifest_hints = (string, {text : string, reason : hint_reason}) Binarymap.dict
(* The records of the dependencies a light hydrate left out, and the remote
   manifests it read for them: read on first use after a LightKnown hydrate. *)
type light_hydration = {records : unit -> Resident.t, hints : unit -> manifest_hints}
(* LightKnown: a light hydrate whose caller already knows the cone's cutoff,
   and starts the given work once the spec's own files are in place. *)
datatype hydration = Light | LightKnown of unit -> unit | Install of manifest_hints | Full

fun resident_manifests root (spec : spec_deps) (lookups : (string -> Resident.theory option) list) =
  let
    val resolve = resolve_under root (spec_resolver spec)
    val stems = Binaryset.addList (Binaryset.empty String.compare, map (Base.in_root root o #stem) (#deps spec))
    fun lines path suffix render =
      let val stem = Base.drop_suffix suffix path
          fun lookup [] = NONE
            | lookup (find :: rest) =
                case find stem of SOME record => SOME (render stem record) | NONE => lookup rest
      in
        if Binaryset.member (stems, stem) then lookup lookups else NONE
      end
  in
    fn path =>
      if Base.has_suffix ".ui" path then lines path ".ui" (fn stem => fn _ => [stem ^ ".sig"])
      else if Base.has_suffix ".uo" path then
        lines path ".uo" (fn stem => fn {parents, mldeps, ...} => theory_uo resolve stem {parents = parents, mldeps = mldeps})
      else NONE
  end

(* The files an entry of the action root's records stands for, its extra
   outputs aside. *)
fun resident_files (path, entry) =
  let
    fun objects path = [path, Base.hfs_remapped_path path]
  in
    case entry of
        Resident.File _ => [path]
      | Resident.Manifest _ => objects path
      | _ => List.concat (map (fn suffix => objects (path ^ suffix)) theory_suffixes)
  end

fun remove_residents root entries =
  let
    val files = map resident_files entries
    fun add_dir dir seen =
      if not (String.isPrefix (root ^ "/") dir) orelse Binaryset.member (seen, dir) then seen
      else add_dir (OS.Path.dir dir) (Binaryset.add (seen, dir))
    fun add_parent (path, seen) = add_dir (OS.Path.dir path) seen
    val dirs = List.foldl (fn (paths, seen) => List.foldl add_parent seen paths)
                          (Binaryset.empty String.compare) files
    fun extra_key (_, Resident.Theory {key, ...}) = SOME key
      | extra_key (_, Resident.Scratch key) = SOME key
      | extra_key _ = NONE
    val keys = Binaryset.addList (Binaryset.empty String.compare, List.mapPartial extra_key entries)
    fun remove_empty dir = OS.FileSys.rmDir dir handle OS.SysErr _ => ()
    fun remove_extra key = Base.remove_tree (Base.in_root root (OS.Path.concat (".holbuild/action-extra", key)))
  in
    Scheduling.transfer_all (List.app Base.remove_file) files;
    (* Once unlinks finish, reverse path order puts descendants before parents. *)
    List.app remove_empty (rev (Binaryset.listItems dirs));
    List.app remove_extra (Binaryset.listItems keys)
  end

(* Step 3: the caller's files, given as {hash, dst}, the spec's libraries
   and library manifests from the spec, dependency theories from the cache;
   the transfers run in parallel.  A worker's local copy of an entry goes
   out of date when the remote's entry for its key changes; the remote's
   replaces it for the dependencies selected by direct, which a build
   records as parents even when their copies fit the rest, and for all of
   them when one doesn't fit the others.

   RESIDENT records what ROOT holds already (DESIGN.md, "Persistent action
   root on workers"): an item installed from what the spec names is kept,
   and an item the spec doesn't name is removed, so the root ends as an
   empty one would; with LIGHT, that waits for the full install, but for
   what stands in the way of a path the spec writes.  SCRATCH names the
   stems, with their keys, the action writes besides its dependencies; they
   are emptied for it.

   With LIGHT, for an action that reads no dependency file when it resumes
   from a heap that loaded them: the dependencies not kept are removed and
   not installed, kept ones are not checked against the remote, and their
   records, as an install would write
   them, are returned with their load manifests' lines, for the early
   cutoff and the parent checks; or, when one's .dat hash isn't known
   without its .dat, all are installed and NONE returned, as it is without
   LIGHT. *)
fun hydrate_spec_deps_from trace cache_stats fetch_blob remote root resident scratch files (spec : spec_deps) direct mode =
  let
    val light_remote_miss_width = 16
    val install_remote_miss_width = 16
    val count_step = hydrate_step
    fun trace_step name f = if trace then HolbuildStatus.edit_check_timed name f else f ()
    fun hydrate_step name f = trace_step name (fn () => count_step name f)
    val light = case mode of Light => true | LightKnown _ => true | _ => false
    val cache = Cache.cache_root ()
    fun library {path, sha256, ...} = {hash = sha256, dst = Base.in_root root path}
    (* A path listed twice gets its last hash, as fetching in order would
       leave it; fetch_unlisted_blob writes dst in place. *)
    fun last_per_dst items =
      #2 (List.foldr (fn (item as {dst, ...} : {hash : string, dst : string}, (seen, kept)) =>
                         if Binaryset.member (seen, dst) then (seen, kept)
                         else (Binaryset.add (seen, dst), item :: kept))
                     (Binaryset.empty String.compare, []) items)
    val files = hydrate_step "hydclaim" (fn () => last_per_dst (files @ map library (#libraries spec)))
    (* Whether the files an entry stands for are all there.  The records
       alone can't tell: a file they keep may have gone since. *)
    fun present paths =
      case List.find (not o Checkpoints.path_exists) paths of
          NONE => true
        | SOME path => (Base.warn ("the action root lost " ^ path ^ ", which its records keep; restoring it"); false)
    fun objects path = [path, Base.hfs_remapped_path path]
    fun fetch_file (file as {hash, dst}) =
      if Resident.find resident dst = SOME (Resident.File hash) andalso present [dst] then Resident.want resident dst
      else (fetch_blob file; Resident.put resident dst (Resident.File hash))
    fun lib_load load = if CharVector.exists (fn c => c = #"/") load then Base.in_root root load else load
    fun write_lib {stem, suffix, loads, ...} =
      let
        val path = Base.in_root root (stem ^ suffix)
        val lines = map lib_load loads
        val sha = HolbuildHash.string_sha256 (Base.manifest_text lines)
      in
        if Resident.find resident path = SOME (Resident.Manifest sha) andalso present (objects path)
        then Resident.want resident path
        else (Base.ensure_parent path; Base.write_root_object_manifest path lines; Resident.put resident path (Resident.Manifest sha))
      end
    val resolver = spec_resolver spec
    val uo_lines = theory_uo resolver
    val manifest_hash = HolbuildHash.string_sha256 o Base.manifest_text
    (* The hashes of the cache manifests the kept dependencies came from, by
       the manifests' stat: holbuild's stat cache never returns a source's
       hash from its stat, as a same-size write in one timestamp tick can
       keep it; git's index scheme makes it safe for these files, which only
       exec-action writes in its own cache: a stat is kept only when taken
       before the read, equal after it, and older than the scan by more than
       a second, so any later replacement shows in the stat. *)
    val scan_ns = Time.toNanoseconds (Time.now ())
    val new_stats = ref ([] : (string * string) list)
    val stats_lock = Mutex.mutex ()
    datatype rehash_reason = MissingStamp | InvalidStamp | RecentManifest
    datatype manifest_check = Unchecked | StampHit | Rehashed of rehash_reason
    datatype stamp_read = Stamp of string | Rehash of rehash_reason
    fun read_stamp path prefix =
      let
        val hash_start = size prefix
        val record_size = hash_start + 65
        val (input, _) = HolbuildFileUtil.open_regular path
        val text = HolbuildFileUtil.with_input_stream input
          (fn input => TextIO.inputN (input, record_size + 1))
      in
        if size text = record_size andalso String.isPrefix prefix text andalso String.isSuffix "\n" text then
          let val hash = String.substring (text, hash_start, 64)
          in if HolbuildHash.valid_sha256 hash then Stamp hash else Rehash InvalidStamp end
        else Rehash InvalidStamp
      end
      handle IO.Io {cause = OS.SysErr (_, SOME error), ...} =>
               Rehash (if error = Posix.Error.noent then MissingStamp else InvalidStamp)
           | IO.Io _ => Rehash InvalidStamp
           | OS.SysErr _ => Rehash InvalidStamp
    fun save_stamp (path, text) =
      HolbuildFileUtil.write_text_atomic_using OS.FileSys.rename path text
      handle IO.Io _ => () | OS.SysErr _ => ()
    fun source_sha key checked =
      let val path = HolbuildCache.action_manifest cache key
      in
        case HolbuildStatCache.stat_ident path of
            NONE => NONE
          | SOME ident =>
              let
                val stamp = path ^ ".stat-v1"
                val prefix = HolbuildStatCache.ident_text ident ^ "\t"
                val settled = not (HolbuildStatCache.racy_at scan_ns ident)
                fun hash_manifest text =
                  let val hash = HolbuildHash.string_sha256 text
                  in
                    Option.app
                      (fn after =>
                          if HolbuildStatCache.same_ident (ident, after) then
                            let val record = prefix ^ hash ^ "\n"
                            in
                              Mutex.lock stats_lock;
                              new_stats := (stamp, record) :: !new_stats;
                              Mutex.unlock stats_lock
                            end
                          else ())
                      (if settled then HolbuildStatCache.stat_ident path else NONE);
                    hash
                  end
              in
                case if settled then read_stamp stamp prefix else Rehash RecentManifest of
                    Stamp hash => (checked := StampHit; SOME hash)
                  | Rehash reason =>
                      Option.map (fn text =>
                        let val hash = hash_manifest text
                        in checked := Rehashed reason; hash end)
                        (HolbuildCache.get_action cache key)
              end
      end
    (* A dependency installed from the local cache's current entry for its
       key, with the .uo this spec would write, stays. *)
    fun kept checked (stem, path, key, source, parents, mldeps, uo) =
      source_sha key checked = SOME source andalso
      uo = manifest_hash (uo_lines stem {parents = parents, mldeps = mldeps}) andalso
      let val remapped = Base.hfs_remapped_path path
      in present (List.concat (map (fn suffix => [path ^ suffix, remapped ^ suffix]) [".sig", ".sml", ".dat", ".ui", ".uo"]))
      end
    fun remove_old paths =
      remove_residents root (List.mapPartial
        (fn path => Option.map (fn entry => (path, entry)) (Resident.find resident path)) paths)
    fun install hint local_only {target, stem, key} =
      let
        val path = Base.in_root root stem
        val _ = Base.ensure_parent path
        val {manifest_text = source_text, metadata = metadata as {parents, mldeps}, sig_hash, sml_hash, sml_text} =
          restore_spec_theory_from local_only (hint key) remote {files = root, named = root} resolver
            {key = key, subject = target, stem = stem, extra_outputs = NONE, requested_timeout = NONE}
        val hashes =
          [sig_hash, sml_hash, manifest_hash [stem ^ ".sig"], manifest_hash (uo_lines stem metadata)]
        val dat_parents = Binarymap.listItems (Actions.read_dat_parent_hashes (path ^ ".dat"))
          handle Actions.DatParentHeaderError msg =>
            (ignore (Cache.drop_cache_manifest_if_unchanged (Cache.cache_root ()) HolbuildCacheBackend.BadParent key source_text);
             raise ActionFailed (InputMissing ["theory " ^ key], "dependency " ^ target ^ ": " ^ msg))
      in
        Resident.put resident path
          (Resident.Theory {target = target, key = key, source = HolbuildHash.string_sha256 source_text,
                            parents = parents, mldeps = mldeps, dat_hash = Checkpoints.written_dat_hash (path ^ ".dat") sml_text,
                            dat_parents = dat_parents, hashes = hashes})
      end
    fun restorable f (dep as {target, key, ...}) =
      HolbuildRemoteCache.required (fn () => f dep)
      handle e as HolbuildRemoteCache.Unavailable _ => raise e
           | e as ActionFailed (DiskFailure, _) => raise e
           | e as ActionFailed (InternalFailure, _) => raise e
           | e => raise action_failed (InputMissing ["theory " ^ key])
                          ("dependency " ^ target ^ " (" ^ key ^ ") is not restorable from the cache: " ^
                           General.exnMessage e)
    (* Every dependency is tried, so a failure names each one missing, not
       just the first: the batch is then resubmitted once for all of them. *)
    fun restorable_all run deps =
      let
        val missing = Array.array (length deps, NONE)
        fun restore f (i, dep) =
          restorable f dep handle ActionFailed (InputMissing items, msg) => Array.update (missing, i, SOME (items, msg))
      in
        run restore (ListPair.zip (List.tabulate (length deps, fn i => i), deps));
        case List.mapPartial (fn x => x) (Array.foldr op:: [] missing) of
            [] => ()
          | found as (_, msg) :: rest =>
              raise ActionFailed (InputMissing (List.concat (map #1 found)),
                                  if null rest then msg else msg ^ " (and " ^ Int.toString (length rest) ^ " more)")
      end
    fun restore_local_then_remote width work restore indexed =
      let
        val pending = Array.array (length indexed, NONE)
        fun read_local (item as (i, _)) =
          restore (fn dep => work true dep handle NeedsRemote => Array.update (pending, i, SOME item)) item
        val _ = Scheduling.transfer_all read_local indexed
        val misses = Array.foldr (fn (SOME item, rest) => item :: rest | (NONE, rest) => rest) [] pending
        (* Required reads on a ring can fork their own replica probes. *)
        val wide = not (null misses) andalso HolbuildRemoteCacheConfig.uses_libcurl () andalso
          (case remote of SOME cache => HolbuildRemoteCache.fixed_single_node cache | NONE => false)
        val transfer = if wide then ProofSetup.parallel_all width else Scheduling.transfer_all
      in transfer (restore (work false)) misses end
    fun stale_deps () =
      hydrate_step "hydcheck" (fn () =>
        let
          val find = Resident.snapshot resident
          fun candidate {target, stem, key} =
            let val path = Base.in_root root stem
            in
              case find path of
                  SOME {target = t, key = k, source, parents, mldeps, hashes = [_, _, _, uo], ...} =>
                    if t = target andalso k = key then SOME (stem, path, key, source, parents, mldeps, uo) else NONE
                | _ => NONE
            end
          val checks = map (fn dep => (dep, candidate dep, ref false, ref Unchecked)) (#deps spec)
          fun collect ((dep, _, keep, checked), (stale, hits, missing, invalid, recent)) =
            let val stale = if !keep then stale else dep :: stale
            in
              case !checked of
                  Unchecked => (stale, hits, missing, invalid, recent)
                | StampHit => (stale, hits + 1, missing, invalid, recent)
                | Rehashed MissingStamp => (stale, hits, missing + 1, invalid, recent)
                | Rehashed InvalidStamp => (stale, hits, missing, invalid + 1, recent)
                | Rehashed RecentManifest => (stale, hits, missing, invalid, recent + 1)
            end
        in
          if List.exists (Option.isSome o #2) checks then
            let
              fun check (dep, candidate, keep, checked) =
                case candidate of
                    SOME input => keep := restorable (fn _ => kept checked input) dep
                  | NONE => ()
              val _ = Scheduling.transfer_all check checks
              val (stale, hits, missing, invalid, recent) = List.foldr collect ([], 0, 0, 0, 0) checks
            in
              hydrate_count "hydstatn" hits;
              hydrate_count "hydrehashmissing" missing;
              hydrate_count "hydrehashinvalid" invalid;
              hydrate_count "hydrehashrecent" recent;
              stale
            end
          else #deps spec
        end)
    (* Remove old copies before parallel installs. Removing one may prune an empty parent directory. *)
    fun restore_deps_now hint =
      let val stale = stale_deps ()
      in
        hydrate_count "hydinstn" (length stale);
        hydrate_step "hydinst" (fn () =>
          (remove_old (map (Base.in_root root o #stem) stale);
           restorable_all (restore_local_then_remote install_remote_miss_width (install hint)) stale))
      end
    (* The dependencies whose .dat doesn't fit their parents', from the records. *)
    fun misfits () =
      hydrate_step "hydmisfit" (fn () =>
        let
          val by_name = deps_by_parent_name spec
          val find = Resident.snapshot resident
          fun dat_hash stem = Option.map #dat_hash (find (Base.in_root root stem))
        in
          List.filter
            (fn {stem, ...} =>
                not (parent_hashes_match by_name dat_hash
                       (case find (Base.in_root root stem) of
                            SOME {dat_parents, ...} => dat_parents
                          | NONE => raise Base.Error ("no record of dependency " ^ stem))))
            (#deps spec)
        end)
    fun new_manifest_reads () = Option.map (fn _ => HolbuildSyncSet.create ()) cache_stats
    fun track_reads reads phase f =
      Stats.phase_recording_manifest_reads (Option.map HolbuildSyncSet.add reads) cache_stats phase f
    (* Kept local copies are trusted by their records here: the install
       (install_light) checks them against the remote's entries, and its
       records against these. *)
    fun light_deps_now eager =
      let
        val stale = stale_deps ()
        val records = Resident.empty ()
        val unknown = ref false
        val hints = ref (Binarymap.mkDict String.compare)
        val hints_lock = Mutex.mutex ()
        fun remember key text reason =
          (Mutex.lock hints_lock;
           hints := Binarymap.insert (!hints, key, {text = text, reason = reason});
           Mutex.unlock hints_lock)
        fun record local_only {target, stem, key} = with_portable_entry cache key
          (let val origin = ref NONE
           in fn _ => fn check =>
          let
            val path = Base.in_root root stem
            fun require_remote () = if local_only then raise NeedsRemote else ()
            (* The remote's manifest is read, not copied with its blobs, as
               checked_cache_entry would copy them. *)
            fun read_remote reason =
              (require_remote ();
               case HolbuildRemoteCache.required
                     (fn () => Option.mapPartial (fn cache => HolbuildRemoteCache.get_action_using
                         (not o Manifest.retired_theory_manifest key) cache key) remote) of
                  SOME text => (origin := SOME reason; (text, SOME reason))
                | NONE => raise Base.Error ("cache entry " ^ key ^ " not found"))
            val (source_text, remote_reason) =
              case HolbuildCache.get_action cache key of
                  SOME text =>
                    if Manifest.retired_theory_manifest key text then
                      (require_remote ();
                       ignore (Cache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.Retired key text);
                       read_remote LocalRetired)
                    else (text, NONE)
                | NONE => read_remote (getOpt (!origin, LocalMiss))
            (* As checked_cache_entry does, a manifest with a transient stage
               mldep is dropped, so a retry finds the remote's entry. *)
            val _ =
              case Cache.transient_stage_mldep_in_manifest source_text of
                  SOME dep => Cache.transient_cache_manifest_error cache key (HolbuildCache.action_manifest cache key)
                                source_text dep
                | NONE => ()
            val {sig_hash, sml_hash, parents, mldeps, ...} =
              Stats.timed Stats.Decode (fn () => Cache.cache_manifest_blobs_from_lines key (Cache.cache_manifest_lines source_text))
            val fetched = Base.in_root root (".holbuild/light-" ^ sml_hash)
            fun fetch_sml request = (require_remote (); fetch_spec_blob_from remote request)
            (* A local manifest whose blob is gone is dropped, as the full
               restore drops it, so a retry finds the remote's entry. *)
            val sml_text =
              fetch_spec_text_using fetch_sml {hash = sml_hash, dst = fetched} before Base.remove_file fetched
              handle e as ActionFailed (InputMissing _, _) =>
                (ignore (Cache.drop_cache_manifest_if_unchanged cache HolbuildCacheBackend.BlobMissing key source_text); raise e)
            fun portable () =
              Stats.timed Stats.Decode (fn () => Cache.require_portable_theory_sml (path ^ ".sml") sml_text)
              handle e as Cache.NonportableTheorySml _ => (require_remote (); raise e)
            val _ = check source_text portable
              handle e as Cache.NonportableTheorySml _ =>
                (if isSome (!origin) then () else origin := SOME LocalRejected; raise e)
            val ui = [stem ^ ".sig"]
            val uo = uo_lines stem {parents = parents, mldeps = mldeps}
          in
            case Stats.timed Stats.Decode (fn () => Checkpoints.theory_sml_hash_literal sml_text) of
                NONE => unknown := true
              | SOME dat_hash =>
                  let val (source, ui_hash, uo_hash) = Stats.timed Stats.Hash (fn () =>
                        (HolbuildHash.string_sha256 source_text, manifest_hash ui, manifest_hash uo))
                  in
                    Resident.put records path
                      (Resident.Theory {target = target, key = key, source = source,
                                        parents = parents, mldeps = mldeps, dat_hash = dat_hash, dat_parents = [],
                                        hashes = [sig_hash, sml_hash, ui_hash, uo_hash]});
                    Option.app (remember key source_text) remote_reason
                  end
          end end)
        fun walk_records () = restorable_all (restore_local_then_remote light_remote_miss_width record) stale
      in
        hydrate_count "hydlightn" (length stale);
        hydrate_step "hydforget" (fn () =>
          let val paths = map (Base.in_root root o #stem) stale
          in remove_old paths; List.app (Resident.forget resident) paths end);
        if eager then
          (hydrate_step "hydlight" walk_records;
           if !unknown then (NONE, !hints)
           else (SOME {records = fn () => records, hints = fn () => !hints} : light_hydration option, !hints))
        else
          let val walked = ref false
              val first_walk = ref trace
              fun read_records () =
                Stats.phase cache_stats Stats.Walk walk_records
              fun walk () =
                (if !walked then () else
                   (if !first_walk then
                      (first_walk := false; HolbuildStatus.edit_check_timed "hydrecordwalk" read_records)
                    else read_records ();
                    walked := true);
                 records)
          in (SOME {records = walk, hints = fn () => !hints}, !hints) end
      end
    (* A light hydrate leaves what earlier actions installed in place: the
       resumed HOL reads none of it, and install_light prunes. *)
    fun prune () =
      let
        val pruned = ref 0
      in
        hydrate_step "hydprune" (fn () =>
          (Resident.prune resident (fn entries => (remove_residents root entries; pruned := length entries));
           (* Extra outputs lie under their theory's key, so a directory there
              for no recorded key (an early cutoff restores the action's own
              under its earlier key) is nobody's. *)
           let
             val extras = Base.in_root root ".holbuild/action-extra"
             val keys = Resident.keys resident
           in
             List.app (fn key => if List.exists (fn k => k = key) keys then () else Base.remove_tree (OS.Path.concat (extras, key)))
                      (HolbuildBuildPlan.list_dir extras handle HolbuildBuildPlan.Error _ => [])
           end));
        hydrate_count "hydprunen" (!pruned)
      end
    fun write_files () =
      hydrate_step "hydfiles" (fn () =>
        (trace_step "hydblobs" (fn () => Scheduling.transfer_all fetch_file files);
         trace_step "hydlibmanifests" (fn () => List.app write_lib (#libs spec))))
    (* Every path an item writes: two items sharing one would let a kept
       item stand for files another replaced or removed. *)
    fun claim (path, seen) =
      if Binaryset.member (seen, path) then reject_spec ("two items of the spec write " ^ path)
      else Binaryset.add (seen, path)
    fun claim_stem (stem, seen) =
      List.foldl (fn (path, stems) =>
                    if Binaryset.member (stems, path) then reject_spec ("two items of the spec write " ^ path ^ ".sig")
                    else Binaryset.add (stems, path))
                 seen (objects (Base.in_root root stem))
    val written =
      map #dst files @
      List.concat (map (fn {stem, suffix, ...} => objects (Base.in_root root (stem ^ suffix))) (#libs spec))
    val theory_stems = hydrate_step "hydclaim" (fn () =>
      List.foldl claim_stem (Binaryset.empty String.compare) (map #stem (#deps spec) @ map #1 scratch))
    fun claim_file (path, seen) =
      case List.find (fn suffix => Base.has_suffix suffix path) theory_suffixes of
          SOME suffix =>
            if Binaryset.member (theory_stems, Base.drop_suffix suffix path)
            then reject_spec ("two items of the spec write " ^ path) else claim (path, seen)
        | NONE => claim (path, seen)
    val _ = hydrate_step "hydclaim" (fn () =>
      List.foldl claim_file (Binaryset.empty String.compare) written)
    (* A light hydrate keeps what it doesn't want, but not where it would
       stand in the way of a file it writes before HOL: at it, at a
       directory above it, or under it.  Dependencies are written only by
       the full install, which prunes first. *)
    fun clear_conflicts () =
      let
        fun dirs path =
          let val dir = OS.Path.dir path
          in if dir = root orelse not (String.isPrefix (root ^ "/") dir) then [] else dir :: dirs dir end
        val claimed = Binaryset.addList (Binaryset.empty String.compare, written)
        val above = Binaryset.addList (Binaryset.empty String.compare, List.concat (map dirs written))
        fun conflicts path =
          Binaryset.member (claimed, path) orelse Binaryset.member (above, path) orelse
          List.exists (fn dir => Binaryset.member (claimed, dir)) (dirs path)
      in
        Resident.prune_where resident (List.exists conflicts o resident_files) (remove_residents root)
      end
    fun install_deps reads hints =
      let
        fun fetched key =
          case reads of SOME seen => HolbuildSyncSet.member seen key | NONE => false
        fun restore phase hint =
          phase Stats.Install (fn () => hydrate_step "hyddeps" (fn () => restore_deps_now hint))
        fun refresh revalidate wanted =
          case remote of
              NONE => false
            | SOME cache =>
                let fun phase kind f =
                      if isSome revalidate then Stats.phase cache_stats kind f else track_reads reads kind f
                in
                  phase Stats.Install (fn () =>
                    hydrate_step "hydstale" (fn () => drop_stale_dep_copies revalidate cache spec wanted)) andalso
                  (restore phase (fn _ => NONE); true)
                end
      in
        (* Pruning may remove an earlier entry that shared a path just written. *)
        if light then (prune (); write_files ()) else ();
        restore (track_reads reads) (fn key => Option.map #text (Binarymap.peek (hints, key)));
        ignore (refresh NONE (direct ()));
        case misfits () of
            [] => ()
          | first =>
              (* The files change only if the refresh drops a copy. Ask the
                 cache to revalidate a copy its origin may have replaced. *)
              case (if refresh (SOME fetched) (fn _ => true) then misfits () else first) of
                  [] => ()
                | found as {target, ...} :: rest =>
                    raise ActionFailed (InputMissing (map (fn {key, ...} => "theory " ^ key) found),
                                        "dependency " ^ target ^ " does not match its parents in the cache" ^
                                        (if null rest then "" else " (and " ^ Int.toString (length rest) ^ " more)"))
      end
  in
    hydrate_step "hydsetup" (fn () =>
      (Resident.discard resident;
       Resident.start resident;
       Resident.want_all resident
         (map #dst files @ map (fn {stem, suffix, ...} => Base.in_root root (stem ^ suffix)) (#libs spec) @
          map (Base.in_root root o #stem) (#deps spec));
       let
         val paths = map (fn (stem, key) => (Base.in_root root stem, key)) scratch
         fun old (path, key) = (path, getOpt (Resident.find resident path, Resident.Scratch key))
       in
         remove_residents root (map old paths);
         List.app (fn (path, key) => Resident.put resident path (Resident.Scratch key)) paths
       end));
    if light then hydrate_step "hydconflict" clear_conflicts else prune ();
    write_files ();
    let
      val light_records =
        case mode of
            LightKnown files_written =>
              (files_written (); #1 (hydrate_step "hyddeps" (fn () => light_deps_now false)))
          | Light =>
              let
                val reads = new_manifest_reads ()
                val (records, hints) =
                  track_reads reads Stats.Walk (fn () => hydrate_step "hyddeps" (fn () => light_deps_now true))
              in
                if isSome records then () else install_deps reads hints;
                records
              end
          | Install hints => (install_deps (new_manifest_reads ()) hints; NONE)
          | Full => (install_deps (new_manifest_reads ()) (Binarymap.mkDict String.compare); NONE)
    in
    hydrate_step "hydsave" (fn () => Resident.save resident);
    (* A stale or missing record only means a manifest is hashed again. *)
    if null (!new_stats) then ()
    else hydrate_step "hydstatsave" (fn () => Scheduling.transfer_all save_stamp (!new_stats));
    light_records
    end
  end

fun hydrate_spec_deps stats remote = hydrate_spec_deps_from false stats (fetch_spec_blob remote) (SOME remote)

fun hydrate_local_run fetch_blob root resident files spec =
  ignore (hydrate_spec_deps_from false NONE fetch_blob NONE root resident [] files spec (fn () => fn _ => false) Full)

(* The stems of the project objects the build loads: the ones its preload
   names and, through the libraries among them (a library with a signature
   has a manifest for each), the ones those load. *)
fun spec_loaded_stems (spec : action_spec) =
  let
    val libs =
      List.foldr (fn ({stem, loads, ...}, dict) =>
                    Binarymap.insert (dict, stem,
                      List.filter (CharVector.exists (fn c => c = #"/")) loads @
                      getOpt (Binarymap.peek (dict, stem), [])))
                 (Binarymap.mkDict String.compare) (#libs spec)
    fun visit (stem, seen) =
      if Binaryset.member (seen, stem) then seen
      else List.foldl visit (Binaryset.add (seen, stem)) (getOpt (Binarymap.peek (libs, stem), []))
  in
    List.foldl visit (Binaryset.empty String.compare)
      (List.mapPartial (fn Base.LoadObject stem => SOME stem | _ => NONE) (#loads spec))
  end

fun spec_direct_dep spec =
  let val loaded = spec_loaded_stems spec
  in fn {stem, target = _, key = _} => Binaryset.member (loaded, stem) end

(* The stem of the action's own outputs, with its key, for hydrate_spec_deps. *)
fun own_scratch (spec : action_spec) = (Base.drop_suffix ".dat" (#data_path (#outputs spec)), #input_key spec)

fun hydrate_action_root_with stats (remote, edited_source) root resident (spec : action_spec) deps mode =
  let
    val package = #package spec
    fun file {path, sha256, ...} = {hash = sha256, dst = Base.in_root root (action_source_path package path)}
    val source = file (#source spec)
    fun fetch (request as {hash, dst}) =
      case edited_source of
          SOME (sha, text) =>
            if hash = sha andalso request = source
            then HolbuildStatus.edit_check_timed "hydsource" (fn () => Base.write_text dst text)
            else fetch_spec_blob_from remote request
        | NONE => fetch_spec_blob_from remote request
  in
    hydrate_spec_deps_from (isSome edited_source) stats fetch remote root resident [own_scratch spec]
      (source :: map file (#inputs spec)) deps
      (fn () => spec_direct_dep spec) mode
  end

fun hydrate_action_root stats remote edited_source root resident spec =
  hydrate_action_root_with stats (SOME remote, edited_source) root resident spec (theory_spec_deps spec)

fun hydrate_local_replay root resident (spec : action_spec) parents =
  let
    val deps = {libraries = #libraries spec, deps = [], libs = #libs spec, orders = #orders spec}
    fun restore {path, sha256} =
      let
        val dst = Base.in_root root path
        val _ = fetch_spec_blob_from NONE {hash = sha256, dst = dst}
        fun relocate line = if CharVector.exists (fn c => c = #"/") line then Base.in_root root line else line
      in
        if HolbuildToolchain.loadable_object_file dst then
          Base.write_root_object_manifest dst (map relocate (KV.lines (Base.read_text dst)))
        else Base.place_root_object dst
      end
  in
    ignore (hydrate_action_root_with NONE (NONE, NONE) root resident spec deps Full);
    List.app restore parents
  end

(* Whether the remote holds an entry for the action that its restore would
   take: one meeting its timeout contract.  A weaker one, which a build
   with other proof options left, is replaced by building. *)
fun action_built remote (spec : action_spec) =
  let val key = #input_key spec
      val usable = Cache.current_theory_manifest key (Cache.manifest_timeout_satisfies false (#tactic_timeout spec))
  in Option.isSome (HolbuildRemoteCache.get_action_using usable remote key) end

(* Step 4: the action's own entry restores with full validation, the
   remote's when the local copy doesn't fit the restored parents and differs
   from it. *)
fun action_already_done known remote root (spec : action_spec) =
  let
    val {sig_path, sml_path, data_path} = #outputs spec
    val stem = Base.drop_suffix ".dat" data_path
    fun restored () =
      let
        val deps = theory_spec_deps spec
        val () = ignore (restore_spec_theory remote root (spec_resolver deps)
          {key = #input_key spec, subject = #package spec ^ ":" ^ #logical spec, stem = stem,
           extra_outputs = SOME (#extra_outputs spec), requested_timeout = #tactic_timeout spec})
      in
        SOME (spec_parent_hashes_match known root deps (Base.in_root root data_path))
      end
      handle e as HolbuildRemoteCache.Unavailable _ => raise e
           | Actions.DatParentHeaderError msg => (Cache.cache_trace ("cache miss: " ^ #logical spec ^ " (" ^ msg ^ ")"); NONE)
           | _ => NONE
    (* The remote cache may hold a copy its origin has since replaced, which
       the local one matches: on a parent misfit, ask it to check. *)
    fun drop_stale misfit =
      (if misfit then HolbuildRemoteCache.revalidating (fn () => Remote.drop_local_copy_if_stale remote (#input_key spec))
       else Remote.drop_local_copy_if_stale remote (#input_key spec))
      handle e as HolbuildRemoteCache.Unavailable _ => raise e
           | _ => false
  in
    case restored () of
        SOME true => true
      | first => drop_stale (first = SOME false) andalso restored () = SOME true
  end

(* The remote's .dat for the action, given by its manifest, fetched into the
   action root; NONE when the remote doesn't serve it. *)
fun fetch_resident_dat remote root (spec : action_spec) resident =
  let
    val {dat_hash, ...} = Cache.cache_manifest_blobs_from_lines (#input_key spec) (Cache.cache_manifest_lines resident)
    val path = Base.in_root root ".holbuild/resident.dat"
  in
    Base.ensure_parent path;
    case HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.fetch_blob remote {hash = dat_hash, dst = path}) of
        HolbuildCacheBackend.Hit => SOME path
      | _ => NONE
  end

(* Whether the remote's entry for the action, given by its manifest, records
   parents other than the remote's own, as restored in the action root: no
   build that restores them can use it.  Each parent it records must have
   been restored from an entry with the remote's outputs, since one from the
   worker's local cache may be out of date. *)
fun resident_misfits_parents remote root (spec : action_spec) resident =
  let
    fun as_remote key =
      (* The worker restored the parent, so its entry exists, maybe on another
         node only. *)
      case (HolbuildCache.get_action (Cache.cache_root ()) key,
            HolbuildRemoteCache.required (fn () =>
              HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.get_action remote key))) of
          (SOME mine, SOME theirs) => Cache.cache_manifest_outputs_equal key mine theirs
        | _ => false
  in
    case fetch_resident_dat remote root spec resident of
        SOME path =>
          let val recorded = dat_records_parent path
          in
            not (spec_parent_hashes_match (fn _ => NONE) root (theory_spec_deps spec) path) andalso
            List.all (fn dep => not (recorded dep) orelse as_remote (#key dep)) (#deps spec)
          end
      | NONE => false
  end
  handle e as HolbuildRemoteCache.Unavailable _ => raise e
       | e as Actions.DatParentHeaderError _ => raise e
       | _ => false

(* Whether the remote's entry for the action differs from the worker's, MINE,
   only in a .dat that records the restored parents.  The two .dat files then
   differ only in what the digest in the .sml leaves out, such as the
   dependency records of two builds whose proofs took different paths, and
   either serves the action's dependents. *)
fun resident_differs_only_in_dat remote root (spec : action_spec) mine resident =
  Cache.cache_manifest_outputs_equal_but_dat (#input_key spec) mine resident andalso
  (case fetch_resident_dat remote root spec resident of
       SOME path => spec_parent_hashes_match (fn _ => NONE) root (theory_spec_deps spec) path
     | NONE => false)
  handle e as HolbuildRemoteCache.Unavailable _ => raise e
       | Actions.DatParentHeaderError msg =>
           raise HolbuildRemoteCache.Unavailable
             ("could not verify remote cache entry " ^ #input_key spec ^ ": " ^ msg)
       | _ => false

fun local_entry_manifest key =
  case HolbuildCache.get_action (Cache.cache_root ()) key of
      SOME text => text
    | NONE => raise ActionFailed (PublishFailure, "the build published no local cache entry")

fun upload_entry_blobs remote already_served manifest =
  let
    val local_cache = HolbuildFSCacheBackend.filesystem (Cache.cache_root ())
    val source = Cache.fs_cache_source local_cache
    val destination = Cache.remote_cache_destination remote
    val stage_dir = HolbuildFSCacheBackend.blobs_dir local_cache
    val uploaded = ref false
    fun upload hash =
      if already_served hash then ()
      else
        let val (count, _) = HolbuildCacheTransfer.copy_blob source destination stage_dir hash (0, 0)
        in if count > 0 then uploaded := true else () end
  in
    Base.ensure_dir stage_dir;
    (Scheduling.transfer_all upload (HolbuildCacheTransfer.unique_blobs manifest);
     !uploaded)
    handle e as HolbuildRemoteCache.Unavailable _ => raise e
         | e => raise action_failed PublishFailure ("could not publish the entry: " ^ General.exnMessage e)
  end

fun publish_action_entry {rebuilt} remote root (spec : action_spec) =
  let
    val key = #input_key spec
    val manifest = local_entry_manifest key
    val resident = HolbuildRemoteCache.get_action remote key
    fun matches text = Cache.cache_manifest_outputs_equal key text manifest handle _ => false
    (* Publish rebuilt blobs even if the cache still serves the same outputs
       from disk: the shared backing store may have lost them. *)
    val reuse_outputs = not rebuilt andalso Option.getOpt (Option.map matches resident, false)
    val uploaded =
      upload_entry_blobs remote
        (fn hash => reuse_outputs andalso HolbuildRemoteCache.has_blob remote hash andalso
                    HolbuildRemoteCache.blob_confirmed_by_get remote hash) manifest
    (* Another worker may publish while the CAS transfers are in flight. *)
    val resident =
      if uploaded orelse resident <> SOME manifest then HolbuildRemoteCache.get_action remote key
      else resident
    fun read_back () = HolbuildRemoteCache.required (fn () => HolbuildRemoteCache.get_action remote key)
    fun publish resident =
      case #2 (Cache.publish_theory_action true remote resident {key = key, text = manifest}) of
          NONE => read_back ()
        | observed => observed
    fun repair_and_read should_replace =
      (HolbuildRemoteCache.repair_action_replicas remote
         {key = key, text = manifest, attempts = Cache.remote_theory_publish_attempts,
          should_replace = should_replace};
       read_back ())
    fun repair_rejected resident msg =
      let
        val _ = Base.warn ("replacing remote cache entry " ^ key ^ ": " ^ msg)
        fun checked observed =
          if observed = SOME resident then
            raise HolbuildRemoteCache.Unavailable
              ("could not replace remote cache entry " ^ key ^ ": " ^ msg)
          else observed
      in
        HolbuildRemoteCache.revalidating (fn () =>
          checked (publish (checked (repair_and_read (fn text => text = resident)))))
      end
    fun publish_resident resident =
      if Manifest.retired_theory_manifest key resident orelse matches resident then publish (SOME resident)
      else if HolbuildRemoteCache.action_lost_blob remote resident then
        let
          fun lost_blob text =
            HolbuildRemoteCache.action_lost_blob remote text handle HolbuildRemoteCache.Unavailable _ => false
          val _ = Base.warn ("replacing remote cache entry " ^ key ^ ": the cache no longer holds all of its blobs")
        in
          case repair_and_read lost_blob of
              observed as SOME text =>
                if HolbuildRemoteCache.action_lost_blob remote text then
                  raise HolbuildRemoteCache.Unavailable
                    ("could not replace remote cache entry " ^ key ^ ", whose blobs the cache lost")
                else publish observed
            | NONE => publish NONE
        end
      else
        ((if resident_misfits_parents remote root spec resident then
            repair_rejected resident "its recorded parents differ from the cache's"
          else publish (SOME resident))
         handle Actions.DatParentHeaderError msg => repair_rejected resident msg)
    val observed = case resident of SOME text => publish_resident text | NONE => publish NONE
  in
    (manifest, observed)
  end

(* Step 6: publish the entry, then check that the remote holds an entry for
   the action with this build's outputs and a timeout contract at least as
   strict as the spec's. *)
fun check_remote_publication mode remote root (spec : action_spec) =
  let
    val key = #input_key spec
    val (mine, remote_manifest) = publish_action_entry mode remote root spec
    fun fail msg = raise ActionFailed (PublishFailure, msg)
    fun verify revalidate observed =
      case observed of
          NONE => fail "the remote cache holds no entry for the action after publishing"
        | SOME theirs =>
            if not (Cache.cache_manifest_outputs_equal key mine theirs) andalso
               not (resident_differs_only_in_dat remote root spec mine theirs) then
              if revalidate then
                verify false (HolbuildRemoteCache.required (fn () =>
                  HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.get_action remote key)))
              else
                (* The retry then restores the remote's entry, not this one. *)
                (ignore (Cache.drop_cache_manifest_if_unchanged (Cache.cache_root ()) HolbuildCacheBackend.Mismatch key mine);
                 fail ("the remote cache holds different outputs for the action" ^
                       "\n  existing outputs: " ^
                       Cache.cache_manifest_output_summary (Cache.cache_manifest_blobs_from_lines key (Cache.cache_manifest_lines theirs)) ^
                       "\n  new outputs: " ^
                       Cache.cache_manifest_output_summary (Cache.cache_manifest_blobs_from_lines key (Cache.cache_manifest_lines mine)) ^
                       "\nThe same inputs must produce identical outputs, including declared extra outputs; " ^
                       "put timings in the build log instead."))
            else if not (Cache.timeout_satisfies (#tactic_timeout spec)
                           (Cache.cache_manifest_proof_timeout (Cache.cache_manifest_lines theirs))) then
              fail "the remote cache's entry has a weaker timeout contract than requested"
            else ()
  in
    verify true remote_manifest
  end

end
end

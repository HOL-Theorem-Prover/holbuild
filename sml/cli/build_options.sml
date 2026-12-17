structure HolbuildCliBuildOptions : sig
  datatype reachability = DenyUnreachable | IgnoreUnreachable | WarnUnreachable
  type action_operands = HolbuildBuildExecTheoryCache.action_inputs * (string * string) list
  type flags =
    {dry_run : bool, watch : bool, force : HolbuildBuildExecProofSetup.force_level,
     use_cache : bool, skip_checkpoints : bool, no_checkpoint_saves : bool, checkpoint_seconds : real,
     fail_fast : bool, all_checkpoints : bool, proof_steps : bool, proof_scope : HolbuildTacticTimeoutPolicy.proof_scope,
     tactic_timeout : real option, tactic_timeout_set : bool, heavy_tactic_timeout : real option option,
     trace_steps : bool, repl_on_failure : bool, retain_debug_artifacts : bool,
     reachability : reachability, library_warnings : bool, emit_output_hashes : bool,
     allow_cache_timeout_discrepancy : bool, promote_preload : bool, check_only : bool,
     probes_may_follow : bool, operands : action_operands}
  val check_before_toolchain : string list -> unit
  val default_batch_deadline : unit -> IntInf.int option
  val execution_defaults :
    {node_tactic_timeouts : HolbuildTacticTimeoutPolicy.timeouts, proof_steps : bool, trknl : bool} ->
      HolbuildBuildExecProofSetup.build_options
  val prebuild_request : {for_check : bool} -> string list -> flags * string list
  val split_action_operands : string list -> action_operands * string list
  val split_batch_deadline : string list -> IntInf.int option * string list
  val split_build_flags : action_operands -> string list -> flags * string list
  val split_build_priority : string list -> int option * string list
  val split_flags : string list -> flags * string list
  val split_action_spec_flags : string list -> flags * string list
  val split_probe : string list -> bool option * string list
  val split_remote_exec_flags :
     string list ->
       {attach: string option, detach: bool, remote_only: bool, url: string option} * string list
  val split_remote_prebuild_flags :
     string -> string list -> {remote_only: bool, url: string option} * string list
  val split_speculative_loading : string list -> int option * string list
end =
struct
local
  structure Options = HolbuildCliOptions
  structure ProofSetup = HolbuildBuildExecProofSetup
  structure TheoryCache = HolbuildBuildExecTheoryCache
  exception Error = Options.Error

  fun nonnegative_real label text =
    case HolbuildTheoryCacheManifest.parse_nonnegative_finite_real_text text of
        SOME n => n
      | NONE => raise Error (label ^ " must be a non-negative number, got " ^ HolbuildHash.quote text)

  fun tactic_timeout_value flag text =
    let val seconds = nonnegative_real flag text
    in if seconds <= 0.0 then NONE else SOME seconds end

  fun proof_scope_value text =
    case text of
        "root" => HolbuildTacticTimeoutPolicy.ProofRoot
      | "all" => HolbuildTacticTimeoutPolicy.ProofAll
      | _ => raise Error ("--proof-scope must be root or all, got " ^ HolbuildHash.quote text)

  fun force_level_value text =
    case text of
        "none" => ProofSetup.ForceNone
      | "theory" => ProofSetup.ForceTargets
      | "target" => ProofSetup.ForceTargets
      | "project" => ProofSetup.ForceProject
      | "full" => ProofSetup.ForceAll
      | "all" => ProofSetup.ForceAll
      | _ => raise Error "--force must be one of: theory, project, full"

  val removed_goalfrag = "--goalfrag has been removed; proof steps are enabled by default"
  val removed_goalfrag_plan = "--goalfrag-plan has been removed; use execution-plan THEORY:THEOREM"
in

fun check_before_toolchain args =
  let
    fun removed arg =
      arg = "--goalfrag" orelse arg = "--goalfrag-plan" orelse String.isPrefix "--goalfrag-plan=" arg
    fun traced arg = arg = "--trace-steps" orelse arg = "--goalfrag-trace"
  in
    case List.find removed args of
        SOME "--goalfrag" => raise Error removed_goalfrag
      | SOME _ => raise Error removed_goalfrag_plan
      | NONE =>
          if HolbuildStatus.json_mode () andalso List.exists traced args then
            raise Error "--json does not support --trace-steps until structured proof-step trace events exist"
          else ()
  end

datatype reachability = IgnoreUnreachable | WarnUnreachable | DenyUnreachable
type action_operands = HolbuildBuildExecTheoryCache.action_inputs * (string * string) list
type flags =
  {dry_run : bool, watch : bool, force : HolbuildBuildExecProofSetup.force_level,
   use_cache : bool, skip_checkpoints : bool, no_checkpoint_saves : bool, checkpoint_seconds : real,
   fail_fast : bool, all_checkpoints : bool, proof_steps : bool, proof_scope : HolbuildTacticTimeoutPolicy.proof_scope,
   tactic_timeout : real option, tactic_timeout_set : bool, heavy_tactic_timeout : real option option,
   trace_steps : bool, repl_on_failure : bool, retain_debug_artifacts : bool,
   reachability : reachability, library_warnings : bool, emit_output_hashes : bool,
   allow_cache_timeout_discrepancy : bool, promote_preload : bool, check_only : bool,
   probes_may_follow : bool, operands : action_operands}


fun parse_flags build (operands : action_operands) args =
  let
    val emit_output_hashes = ref false
    val allow_cache_timeout_discrepancy = ref false
    val all_checkpoints = ref false
    val fail_fast = ref false
    val check_only = ref false
    val no_checkpoint_saves = ref false
    val probes_may_follow = ref false
    val args = Options.split_switches
      [("--emit-output-hashes", emit_output_hashes),
       ("--allow-cache-timeout-discrepancy", allow_cache_timeout_discrepancy),
       ("--all-checkpoints", all_checkpoints), ("--fail-fast", fail_fast),
       ("--check-only", check_only), ("--no-checkpoint-saves", no_checkpoint_saves),
       ("--probes-may-follow", probes_may_follow)] args
    (* Early switches are removed even where a later scan would read a value. *)
    val (checkpoint_seconds, args) =
      Options.split_value "--checkpoint-seconds" "--checkpoint-seconds requires SECONDS"
        (nonnegative_real "--checkpoint-seconds") ProofSetup.default_checkpoint_seconds args
    val (heavy_tactic_timeout, args) =
      Options.split_value "--heavy-tactic-timeout" "--heavy-tactic-timeout requires SECONDS"
        (SOME o tactic_timeout_value "--heavy-tactic-timeout") NONE args

    val dry_run = ref false
    val watch = ref false
    val force = ref ProofSetup.ForceNone
    val use_cache = ref true
    val skip_checkpoints = ref false
    val proof_steps = ref true
    val proof_scope = ref HolbuildTacticTimeoutPolicy.ProofRoot
    val tactic_timeout = ref NONE
    val tactic_timeout_set = ref false
    val trace_steps = ref false
    val repl_on_failure = ref false
    val retain_debug_artifacts = ref false
    val reachability = ref IgnoreUnreachable
    val library_warnings = ref false
    fun set_reachability mode = (reachability := mode; Options.Consume ())
    fun build_option name set =
      if build then set () else raise Error (name ^ " is a build option")
    fun set_force level = (force := level; Options.Consume ())
    fun skip_proof_steps () = (proof_steps := false; Options.Consume ())
    fun parse () (name, value, arg) =
      case (name, value) of
          ("--dry-run", NONE) => Options.set_flag dry_run
        | ("--watch", NONE) => Options.set_flag watch
        | ("--force", NONE) => set_force ProofSetup.ForceAll
        | ("--force", SOME level) => set_force (force_level_value level)
        | ("--force-theory", NONE) => set_force ProofSetup.ForceTargets
        | ("--force-project", NONE) => set_force ProofSetup.ForceProject
        | ("--force-full", NONE) => set_force ProofSetup.ForceAll
        | ("--no-cache", NONE) => (use_cache := false; Options.Consume ())
        | ("--skip-checkpoints", NONE) => Options.set_flag skip_checkpoints
        | ("--skip-proof-steps", NONE) => skip_proof_steps ()
        | ("--skip-goalfrag", NONE) =>
            (HolbuildBuildExecBase.warn "--skip-goalfrag is deprecated; use --skip-proof-steps"; skip_proof_steps ())
        | ("--goalfrag", NONE) =>
            raise Error removed_goalfrag
        | ("--goalfrag-plan", _) =>
            raise Error removed_goalfrag_plan
        | ("--trace-steps", NONE) => Options.set_flag trace_steps
        | ("--trace-steps", SOME _) => raise Error "--trace-steps does not take an argument"
        | ("--goalfrag-trace", NONE) =>
            (HolbuildBuildExecBase.warn "--goalfrag-trace is deprecated; use --trace-steps"; Options.set_flag trace_steps)
        | ("--goalfrag-trace", SOME _) =>
            raise Error "--goalfrag-trace has been replaced by --trace-steps and does not take an argument"
        | ("--repl-on-failure", NONE) => Options.set_flag repl_on_failure
        | ("--retain-debug-artifacts", NONE) => Options.set_flag retain_debug_artifacts
        | ("--warn-unreachable", NONE) =>
            if !reachability = DenyUnreachable then Options.Consume ()
            else set_reachability WarnUnreachable
        | ("--deny-unreachable", NONE) =>
            build_option name (fn () => set_reachability DenyUnreachable)
        | ("--library-warnings", NONE) =>
            build_option name (fn () => Options.set_flag library_warnings)
        | ("--trknl", NONE) => Options.Consume ()
        | ("--proof-scope", _) =>
            Options.ReadValue ("--proof-scope requires root or all", fn scope => proof_scope := proof_scope_value scope)
        | ("--tactic-timeout", _) =>
            Options.ReadValue ("--tactic-timeout requires SECONDS", fn seconds =>
              (tactic_timeout := tactic_timeout_value "--tactic-timeout" seconds; tactic_timeout_set := true))
        | _ =>
            if String.isPrefix "--" arg then raise Error ("unknown build option: " ^ arg)
            else Options.Keep ()
    val ((), targets) = Options.split_options parse () args
  in
    ({dry_run = !dry_run, watch = !watch, force = !force, use_cache = !use_cache,
      skip_checkpoints = !skip_checkpoints,
      no_checkpoint_saves = !no_checkpoint_saves, checkpoint_seconds = checkpoint_seconds,
      fail_fast = !fail_fast, all_checkpoints = !all_checkpoints,
      proof_steps = !proof_steps, proof_scope = !proof_scope,
      tactic_timeout = !tactic_timeout, tactic_timeout_set = !tactic_timeout_set,
      heavy_tactic_timeout = heavy_tactic_timeout, trace_steps = !trace_steps,
      repl_on_failure = !repl_on_failure, retain_debug_artifacts = !retain_debug_artifacts,
      reachability = !reachability, library_warnings = !library_warnings, emit_output_hashes = !emit_output_hashes,
      allow_cache_timeout_discrepancy = !allow_cache_timeout_discrepancy,
      promote_preload = false, check_only = !check_only,
      probes_may_follow = !probes_may_follow, operands = operands}, targets)
  end

val no_operands : action_operands = (TheoryCache.no_action_inputs, [])
val split_flags = parse_flags false no_operands
val split_build_flags = parse_flags true

(* All prebuilds reuse entries without proof steps. Check moves large preloads out of
   the counted heap without keeping the checkpoints that session and heap commands use. *)
fun prebuild_request {for_check} targets =
  ({dry_run = false, watch = false, force = ProofSetup.ForceNone,
    use_cache = true,
    skip_checkpoints = for_check, no_checkpoint_saves = false, checkpoint_seconds = ProofSetup.default_checkpoint_seconds,
    fail_fast = false, all_checkpoints = false, proof_steps = false,
    proof_scope = HolbuildTacticTimeoutPolicy.ProofRoot,
    tactic_timeout = NONE, tactic_timeout_set = false, heavy_tactic_timeout = NONE,
    trace_steps = false, repl_on_failure = false, retain_debug_artifacts = false,
    reachability = IgnoreUnreachable, library_warnings = false, emit_output_hashes = false,
    allow_cache_timeout_discrepancy = false, promote_preload = for_check, check_only = false,
    probes_may_follow = false, operands = no_operands},
   targets)

fun execution_defaults {proof_steps, node_tactic_timeouts, trknl} =
  {use_cache = true, force = ProofSetup.ForceNone,
   force_targets = [], checkpoint_targets = [], check_only_targets = [],
   skip_checkpoints = false, no_checkpoint_saves = false, checkpoint_seconds = ProofSetup.default_checkpoint_seconds,
   proof_steps = proof_steps, proof_scope = HolbuildTacticTimeoutPolicy.ProofRoot,
   node_tactic_timeouts = node_tactic_timeouts, heavy_tactic_timeout = NONE,
   trace_steps = false, repl_on_failure = false, emit_output_hashes = false,
   allow_cache_timeout_discrepancy = false, trknl = trknl,
   restore_only = false, fail_fast = false, all_checkpoints = false, promote_preload = false,
   probes_may_follow = false, inputs = TheoryCache.no_action_inputs}

fun split_action_operands args =
  let
    fun scan flag missing action =
      Options.split_options (fn state => fn (name, value, _) =>
        if name = flag andalso not (isSome value) then Options.ReadValue (missing, action state)
        else Options.Keep state)
    fun tool_cache _ name =
      if TheoryCache.plain_file_name name then
        let val dir = OS.Path.concat (HolbuildCache.cache_root (), "tool-cache/" ^ name)
        in
          HolbuildFileUtil.ensure_dir dir;
          SOME {name = name, dir = OS.FileSys.fullPath dir}
        end
      else raise Error ("--tool-cache NAME takes letters, digits, '.', '_' and '-', not " ^
                        HolbuildHash.quote name)
    fun scratch_input (has_input, delimited, bindings) file =
      let val path = OS.FileSys.fullPath file
                     handle OS.SysErr _ => raise Error ("--scratch-input: no file " ^ HolbuildHash.quote file)
      in
        (* A FIFO or device would read differently for the hash, the
           upload and each child. *)
        if not (Posix.FileSys.ST.isReg (Posix.FileSys.stat path)) then
          raise Error ("--scratch-input takes a regular file, not " ^ HolbuildHash.quote file)
        else
          let
            val delimited =
              if Option.isSome delimited then delimited
              else if CharVector.exists (fn c => c = #":") path then SOME path else NONE
            val _ = case delimited of
                SOME file =>
                  if has_input then
                    raise Error ("--scratch-input given more than once takes no path with \":\": " ^
                                 HolbuildHash.quote file)
                  else ()
              | NONE => ()
          in
            (true, delimited, (file, path) :: bindings)
          end
      end
    val (tool_cache, args) = scan "--tool-cache" "--tool-cache requires NAME" tool_cache NONE args
    val ((_, _, bindings), args) =
      scan "--scratch-input" "--scratch-input requires FILE" scratch_input (false, NONE, []) args
  in
    (({tool_cache = tool_cache, scratch = rev (map #2 bindings)}, bindings), args)
  end

fun split_action_spec_flags args =
  let val (operands, rest) = split_action_operands args
  in parse_flags false operands rest end

fun split_remote_exec_flags args =
  let
    fun parse (state as (url, remote_only, detach, attach)) (name, value, _) =
      case (name, value) of
          ("--remote-exec", NONE) =>
            Options.read_operand "--remote-exec requires URL" (fn text => (SOME text, remote_only, detach, attach))
        | ("--remote-only", NONE) => Options.Consume (url, true, detach, attach)
        | ("--detach", NONE) => Options.Consume (url, remote_only, true, attach)
        | ("--attach", NONE) =>
            Options.read_operand "--attach requires BATCH-ID" (fn text => (url, remote_only, detach, SOME text))
        | _ => Options.Keep state
    val ((url, remote_only, detach, attach), rest) =
      Options.split_options parse (NONE, false, false, NONE) args
  in
    ({url = url, remote_only = remote_only, detach = detach, attach = attach}, rest)
  end

fun split_remote_prebuild_flags command args =
  let
    val ({url, remote_only, detach, attach}, rest) = split_remote_exec_flags args
    val _ =
      if detach orelse Option.isSome attach then
        raise Error (command ^ " does not support --detach or --attach")
      else if not (Option.isSome url) andalso remote_only then
        raise Error "--remote-only needs --remote-exec URL"
      else ()
  in
    ({url = url, remote_only = remote_only}, rest)
  end

fun split_build_priority args =
  let
    fun out_of_range () = raise Error "--priority must be between 0 and 2147483647"
    fun parse value =
      if size value > 0 andalso CharVector.all Char.isDigit value then
        (case Int.fromString value of
             SOME n => if n <= 2147483647 then n else out_of_range ()
           | NONE => out_of_range ())
      else raise Error ("invalid --priority: " ^ value ^ "; expected an integer between 0 and 2147483647")
  in
    Options.split_value "--priority" "--priority requires an integer between 0 and 2147483647" (SOME o parse) NONE args
  end

val batch_deadline_env = "HOLBUILD_BATCH_DEADLINE_SECONDS"

fun batch_deadline_seconds label value =
  let
    fun invalid () = raise Error (label ^ " must be a positive integer number of seconds")
    val valid = size value > 0 andalso CharVector.all Char.isDigit value
  in
    case if valid then IntInf.fromString value else NONE of
        SOME n => if n > 0 then n else invalid ()
      | NONE => invalid ()
  end

fun default_batch_deadline () =
  Option.map (batch_deadline_seconds batch_deadline_env) (OS.Process.getEnv batch_deadline_env)

fun split_batch_deadline args =
  Options.split_value "--batch-deadline" "--batch-deadline requires seconds"
    (SOME o batch_deadline_seconds "--batch-deadline") NONE args

fun split_speculative_loading args =
  let
    fun invalid value =
      raise Error ("invalid --speculative-loading: " ^ value ^ "; expected an integer between 1 and 64")
    fun parse value =
      case if size value <= 2 andalso CharVector.all Char.isDigit value then Int.fromString value else NONE of
          SOME n => if n >= 1 andalso n <= 64 then n else invalid value
        | NONE => invalid value
    fun option _ ("--speculative-loading", NONE, _) = Options.Consume (SOME 16)
      | option _ ("--speculative-loading", SOME value, _) = Options.Consume (SOME (parse value))
      | option cap _ = Options.Keep cap
  in
    Options.split_options option NONE args
  end

fun split_probe args =
  let
    fun mark value probe =
      if probe = SOME (not value) then raise Error "--probe and --no-probe exclude each other"
      else Options.Consume (SOME value, false)
    fun option (probe, true) _ = Options.Keep (probe, false)
      | option (probe, false) ("--scratch-input", NONE, _) = Options.Keep (probe, true)
      | option (probe, false) ("--tool-cache", NONE, _) = Options.Keep (probe, true)
      | option (probe, false) ("--probe", NONE, _) = mark true probe
      | option (probe, false) ("--no-probe", NONE, _) = mark false probe
      | option state _ = Options.Keep state
    val ((probe, _), rest) = Options.split_options option (NONE, false) args
  in
    (probe, rest)
  end
end
end

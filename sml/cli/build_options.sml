structure HolbuildCliBuildOptions =
struct
local
  structure Options = HolbuildCliOptions
  structure Base = HolbuildBuildExecBase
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

type flags =
  {dry_run : bool, watch : bool, force : ProofSetup.force_level, use_cache : bool,
   skip_checkpoints : bool, no_checkpoint_saves : bool, checkpoint_seconds : real,
   fail_fast : bool, all_checkpoints : bool, proof_steps : bool,
   proof_scope : HolbuildTacticTimeoutPolicy.proof_scope,
   tactic_timeout : real option, tactic_timeout_set : bool, heavy_tactic_timeout : real option option,
   scan_failures : real option, trace_steps : bool, repl_on_failure : bool,
   retain_debug_artifacts : bool, reachability : reachability, library_warnings : bool,
   emit_output_hashes : bool, allow_cache_timeout_discrepancy : bool, strict_target_cache_timeouts : bool, promote_preload : bool,
   check_only : bool, goal_differences : bool, probes_may_follow : bool}

fun parse_flags build args : flags * string list =
  let
    val emit_output_hashes = ref false
    val allow_cache_timeout_discrepancy = ref false
    val strict_target_cache_timeouts = ref false
    val all_checkpoints = ref false
    val fail_fast = ref false
    val check_only = ref false
    val no_checkpoint_saves = ref false
    val goal_differences = ref false
    val probes_may_follow = ref false
    val args = Options.split_switches
      [("--emit-output-hashes", emit_output_hashes),
       ("--allow-cache-timeout-discrepancy", allow_cache_timeout_discrepancy),
       ("--all-checkpoints", all_checkpoints), ("--fail-fast", fail_fast),
       ("--check-only", check_only), ("--no-checkpoint-saves", no_checkpoint_saves),
       ("--probes-may-follow", probes_may_follow), ("--goal-differences", goal_differences)] args
    (* Early switches are removed even where a later scan would read a value. *)
    val (checkpoint_seconds, args) =
      Options.split_value "--checkpoint-seconds" "--checkpoint-seconds requires SECONDS"
        (nonnegative_real "--checkpoint-seconds") ProofSetup.default_checkpoint_seconds args
    val (heavy_tactic_timeout, args) =
      Options.split_value "--heavy-tactic-timeout" "--heavy-tactic-timeout requires SECONDS"
        (SOME o tactic_timeout_value "--heavy-tactic-timeout") NONE args

    val (scan_failures, args) =
      Options.split_value "--scan-failures" "--scan-failures requires SECONDS"
        (SOME o nonnegative_real "--scan-failures") NONE args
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
        | ("--strict-target-cache-timeouts", NONE) =>
            build_option name (fn () => Options.set_flag strict_target_cache_timeouts)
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
    val _ =
      if !goal_differences andalso not (!proof_steps) then
        raise Error "--goal-differences requires proof steps and conflicts with --skip-proof-steps"
      else ()
  in
    ({dry_run = !dry_run, watch = !watch, force = !force, use_cache = !use_cache,
      skip_checkpoints = !skip_checkpoints,
      no_checkpoint_saves = !no_checkpoint_saves, checkpoint_seconds = checkpoint_seconds,
      fail_fast = !fail_fast, all_checkpoints = !all_checkpoints,
      proof_steps = !proof_steps, proof_scope = !proof_scope,
      tactic_timeout = !tactic_timeout, tactic_timeout_set = !tactic_timeout_set,
      heavy_tactic_timeout = heavy_tactic_timeout, scan_failures = scan_failures, trace_steps = !trace_steps,
      repl_on_failure = !repl_on_failure, retain_debug_artifacts = !retain_debug_artifacts,
      reachability = !reachability, library_warnings = !library_warnings, emit_output_hashes = !emit_output_hashes,
      allow_cache_timeout_discrepancy = !allow_cache_timeout_discrepancy,
      strict_target_cache_timeouts = !strict_target_cache_timeouts,
      promote_preload = false, check_only = !check_only,
      goal_differences = !goal_differences, probes_may_follow = !probes_may_follow}, targets)
  end

val split_flags = parse_flags false
val split_build_flags = parse_flags true

(* All prebuilds reuse entries without proof steps. Check moves large preloads out of
   the counted heap without keeping the checkpoints that session and heap commands use. *)
fun prebuild_request {for_check} targets : flags * string list =
  ({dry_run = false, watch = false, force = ProofSetup.ForceNone,
    use_cache = true,
    skip_checkpoints = for_check, no_checkpoint_saves = false, checkpoint_seconds = ProofSetup.default_checkpoint_seconds,
    fail_fast = false, all_checkpoints = false, proof_steps = false,
    proof_scope = HolbuildTacticTimeoutPolicy.ProofRoot,
    tactic_timeout = NONE, tactic_timeout_set = false, heavy_tactic_timeout = NONE, scan_failures = NONE,
    trace_steps = false, repl_on_failure = false, retain_debug_artifacts = false,
    reachability = IgnoreUnreachable, library_warnings = false, emit_output_hashes = false,
    allow_cache_timeout_discrepancy = false, strict_target_cache_timeouts = false,
    promote_preload = for_check, check_only = false,
    goal_differences = false, probes_may_follow = false},
   targets)

fun execution_defaults {proof_steps, node_tactic_timeouts, trknl} =
  {use_cache = true, force = ProofSetup.ForceNone,
   force_targets = [], checkpoint_targets = [], check_only_targets = [],
   skip_checkpoints = false, no_checkpoint_saves = false, checkpoint_seconds = ProofSetup.default_checkpoint_seconds,
   proof_steps = proof_steps, proof_scope = HolbuildTacticTimeoutPolicy.ProofRoot,
   node_tactic_timeouts = node_tactic_timeouts, heavy_tactic_timeout = NONE, scan_failures = NONE,
   trace_steps = false, repl_on_failure = false, emit_output_hashes = false,
   allow_cache_timeout_discrepancy = false, strict_cache_timeout_targets = NONE, trknl = trknl,
   restore_only = false, fail_fast = false, all_checkpoints = false, promote_preload = false,
   goal_differences = false, probes_may_follow = false}

local
  (* A tracing kernel needs proof steps only where a flag asks for what they do. *)
  fun effective_proof_flags trknl
      ({skip_checkpoints, proof_steps, trace_steps, tactic_timeout_set, heavy_tactic_timeout,
        repl_on_failure, goal_differences, proof_scope, ...} : flags) =
    let
      val debug_proof_steps =
        trace_steps orelse tactic_timeout_set orelse Option.isSome heavy_tactic_timeout orelse
        repl_on_failure orelse goal_differences orelse proof_scope = HolbuildTacticTimeoutPolicy.ProofAll
    in
      if trknl then (skip_checkpoints orelse not repl_on_failure, proof_steps andalso debug_proof_steps)
      else (skip_checkpoints, proof_steps)
    end
in

fun validate {json, trknl, tool_cache}
    (flags as {dry_run, trace_steps, repl_on_failure, no_checkpoint_saves, scan_failures,
               tactic_timeout_set, heavy_tactic_timeout, proof_scope, probes_may_follow,
               check_only, emit_output_hashes, force, use_cache, ...} : flags) : unit =
  let
    val (skip_checkpoints, proof_steps) = effective_proof_flags trknl flags
    val proof_all = proof_scope = HolbuildTacticTimeoutPolicy.ProofAll
    val checks =
      [(json andalso dry_run,
        "--json does not support build --dry-run yet"),
       (json andalso trace_steps,
        "--json does not support --trace-steps until structured proof-step trace events exist"),
       (dry_run andalso trace_steps,
        "--trace-steps requires build execution; remove --dry-run"),
       (dry_run andalso repl_on_failure,
        "--repl-on-failure requires build execution"),
       (json andalso repl_on_failure,
        "--json does not support --repl-on-failure"),
       (skip_checkpoints andalso repl_on_failure,
        "--repl-on-failure requires checkpoints; remove --skip-checkpoints"),
       (no_checkpoint_saves andalso repl_on_failure,
        "--repl-on-failure starts from the checkpoints a failure saves; remove --no-checkpoint-saves"),
       (isSome scan_failures andalso (not proof_steps orelse repl_on_failure orelse trknl),
        "--scan-failures requires standard-kernel proof steps without --repl-on-failure"),
       (isSome scan_failures andalso tool_cache,
        "--scan-failures cannot be combined with --tool-cache: a scan cannot write to a persistent tool cache"),
       (not proof_steps andalso tactic_timeout_set,
        "--tactic-timeout requires proof steps; remove --skip-proof-steps"),
       (not proof_steps andalso Option.isSome heavy_tactic_timeout,
        "--heavy-tactic-timeout requires proof steps; remove --skip-proof-steps"),
       (not proof_steps andalso proof_all,
        "--proof-scope=all requires proof steps; remove --skip-proof-steps"),
       (not proof_steps andalso trace_steps,
        "--trace-steps requires proof steps; remove --skip-proof-steps"),
       (not proof_steps andalso repl_on_failure,
        "--repl-on-failure requires proof steps; remove --skip-proof-steps"),
       (probes_may_follow andalso trknl,
        "--probes-may-follow needs the standard kernel, not the tracing one"),
       (probes_may_follow andalso not proof_steps,
        "--probes-may-follow requires proof steps; remove --skip-proof-steps"),
       (probes_may_follow andalso no_checkpoint_saves,
        "--probes-may-follow saves the states it reports; remove --no-checkpoint-saves"),
       (check_only andalso emit_output_hashes,
        "--check-only writes no outputs to hash; remove --emit-output-hashes"),
       (check_only andalso trknl,
        "--check-only writes no proof traces; remove --trknl"),
       (check_only andalso repl_on_failure,
        "--check-only saves no checkpoints for a REPL to start from; remove --repl-on-failure")]
    val _ =
      case List.find #1 checks of
          SOME (_, message) => raise Error message
        | NONE => ()
  in
    if proof_all andalso (force <> ProofSetup.ForceAll orelse use_cache) then
      Base.warn "proof-scope=all only checks actions that execute; up-to-date and cache-restored actions are not checked; use --force=full --no-cache for a full audit"
    else ()
  end

type plan_options =
  {skip_checkpoints : bool, proof_steps : bool,
   options : {force_targets : string list, checkpoint_targets : string list,
              check_only_targets : string list, strict_cache_timeout_targets : string Binaryset.set option,
              node_tactic_timeouts : HolbuildTacticTimeoutPolicy.timeouts}
              -> HolbuildBuildExecProofSetup.build_options}

fun plan_options {trknl, restore_only}
    (flags as {force, use_cache, no_checkpoint_saves, checkpoint_seconds, fail_fast, all_checkpoints,
               proof_scope, heavy_tactic_timeout, scan_failures, trace_steps, repl_on_failure, emit_output_hashes,
               allow_cache_timeout_discrepancy, promote_preload, goal_differences, probes_may_follow, ...} : flags) : plan_options =
  let
    val (skip_checkpoints, proof_steps) = effective_proof_flags trknl flags
    fun options {force_targets, checkpoint_targets, check_only_targets, strict_cache_timeout_targets,
                 node_tactic_timeouts} : ProofSetup.build_options =
      {use_cache = use_cache, force = force, force_targets = force_targets, checkpoint_targets = checkpoint_targets,
       check_only_targets = check_only_targets, fail_fast = fail_fast, all_checkpoints = all_checkpoints,
       goal_differences = goal_differences, probes_may_follow = probes_may_follow, skip_checkpoints = skip_checkpoints,
       no_checkpoint_saves = no_checkpoint_saves, checkpoint_seconds = checkpoint_seconds, proof_steps = proof_steps,
       proof_scope = proof_scope, heavy_tactic_timeout = heavy_tactic_timeout, scan_failures = scan_failures,
       node_tactic_timeouts = node_tactic_timeouts, trace_steps = trace_steps, repl_on_failure = repl_on_failure,
       emit_output_hashes = emit_output_hashes, allow_cache_timeout_discrepancy = allow_cache_timeout_discrepancy,
       strict_cache_timeout_targets = strict_cache_timeout_targets,
       trknl = trknl, restore_only = restore_only, promote_preload = promote_preload}
  in {skip_checkpoints = skip_checkpoints, proof_steps = proof_steps, options = options} end

end

fun split_action_operands args =
  let
    fun scan flag missing action = #2 o Options.split_options
      (fn () => fn (name, value, _) =>
        if name = flag andalso not (isSome value) then Options.ReadValue (missing, action)
        else Options.Keep ()) ()
    fun tool_cache name =
      if TheoryCache.plain_file_name name then
        let val dir = OS.Path.concat (HolbuildCache.cache_root (), "tool-cache/" ^ name)
        in
          HolbuildFileUtil.ensure_dir dir;
          TheoryCache.tool_cache_name := SOME name;
          Base.tool_cache_dir := SOME (OS.FileSys.fullPath dir)
        end
      else raise Error ("--tool-cache NAME takes letters, digits, '.', '_' and '-', not " ^
                        HolbuildHash.quote name)
    fun scratch_input file =
      let val path = OS.FileSys.fullPath file
                     handle OS.SysErr _ => raise Error ("--scratch-input: no file " ^ HolbuildHash.quote file)
      in
        (* A FIFO or device would read differently for the hash, the
           upload and each child. *)
        if not (Posix.FileSys.ST.isReg (Posix.FileSys.stat path)) then
          raise Error ("--scratch-input takes a regular file, not " ^ HolbuildHash.quote file)
        else
          let val files = !TheoryCache.scratch_input_files @ [path]
          in
            (* Children get the paths joined by ":". *)
            case List.find (fn file => CharVector.exists (fn c => c = #":") file) files of
                SOME file =>
                  if null (tl files) then ()
                  else raise Error ("--scratch-input given more than once takes no path with \":\": " ^
                                    HolbuildHash.quote file)
              | NONE => ();
            TheoryCache.scratch_input_files := files;
            TheoryCache.scratch_input_bindings := (file, path) :: !TheoryCache.scratch_input_bindings;
            TheoryCache.scratch_input_paths := files
          end
      end
  in
    scan "--scratch-input" "--scratch-input requires FILE" scratch_input
      (scan "--tool-cache" "--tool-cache requires NAME" tool_cache args)
  end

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

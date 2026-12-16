structure HolbuildCliRunAction =
struct

local
  structure Options = HolbuildCliOptions
  structure Client = HolbuildBuildExecRemoteClient
  exception Error = Options.Error
  val refused_runs = Error "run-action: some targets aren't built; see above"
  val run_action_usage =
    "usage: holbuild run-action --remote-exec URL [--remote-only] --outputs-dir D [--profile P]\n\
    \       --script S [--support F]... [--load L]... [--stage T]... (--output N... | --streams) [--option timeout=SECONDS]\n\
    \       [--closure] TARGET...\n\
    \   or: holbuild run-action --fetch-only --outputs-dir D --script S ... TARGET...\n\
    \   or: holbuild run-action --export-only --script S ... TARGET..."

  fun split_build_flags args =
    let
      val parsed as ({dry_run, watch, trace_steps, repl_on_failure, use_cache, check_only,
                     tactic_timeout_set, heavy_tactic_timeout, proof_scope, cheat_failures, ...}, _) =
        HolbuildCliBuildOptions.split_flags args
    in
      if dry_run orelse watch orelse trace_steps orelse repl_on_failure orelse check_only then
        raise Error "run-action does not run builds: remove --dry-run, --watch, --trace-steps, --repl-on-failure and --check-only"
      else if not use_cache then
        raise Error "run-action: a run's context comes from the cache, so --no-cache can't apply"
      else if tactic_timeout_set orelse Option.isSome heavy_tactic_timeout orelse
              proof_scope = HolbuildTacticTimeoutPolicy.ProofAll then
        raise Error "run-action does not check proof steps: remove --tactic-timeout, --heavy-tactic-timeout and --proof-scope=all"
      else if cheat_failures then
        raise Error "run-action does not support --cheat-failures"
      else parsed
    end

in

type remote_request =
  {request : Client.run_request, url : string option, fetch_only : bool,
   outputs_dir : string, profile : string option, held : string list, priority : int}

datatype mode = Export of Client.run_request | Remote of remote_request

datatype run_outcome = Outputs | Streams of Client.stream_result | WorkerFailed of string | NoResult

fun parse (tc : HolbuildToolchain.t) args =
  let
    val export_only = ref false
    val fetch_only = ref false
    val closure = ref false
    val remote_only = ref false
    val url = ref NONE
    val outputs_dir = ref NONE
    val profile = ref NONE
    val script = ref NONE
    val supports = ref []
    val loads = ref []
    val stages = ref []
    val outputs = ref []
    val streams = ref false
    val timeout = ref NONE
    val held = ref NONE
    fun push r x = r := x :: !r
    fun once flag r value =
      if isSome (!r) then raise Error ("run-action takes one " ^ flag) else r := SOME value
    fun timeout_option text =
      let
        val value = if String.isPrefix "timeout=" text then String.extract (text, size "timeout=", NONE) else ""
        val seconds = Option.getOpt (Int.fromString value, 0)
      in
        if seconds > 0 andalso Int.toString seconds = value then seconds
        else raise Error ("run-action: expected --option timeout=SECONDS, a positive integer, got " ^ text)
      end
    (* A profile goes into the batch's URL as it is. *)
    fun profile_name text =
      if text <> "" andalso
         CharVector.all (fn c => Char.isAlphaNum c orelse c = #"." orelse c = #"_" orelse c = #"-") text
      then text
      else raise Error ("run-action: --profile takes letters, digits, '.', '_' and '-', got " ^
                        HolbuildHash.quote text)
    fun parse () (flag, value, _) =
      let fun read action = Options.read_operand ("run-action: " ^ flag ^ " requires a value") action
      in
        case (flag, value) of
            ("--export-only", NONE) => Options.set_flag export_only
          | ("--fetch-only", NONE) => Options.set_flag fetch_only
          | ("--closure", NONE) => Options.set_flag closure
          | ("--remote-only", NONE) => Options.set_flag remote_only
          | ("--script", NONE) => read (once flag script)
          | ("--support", NONE) => read (push supports)
          | ("--load", NONE) => read (push loads)
          | ("--stage", NONE) => read (push stages)
          | ("--output", NONE) => read (push outputs)
          | ("--streams", NONE) => Options.set_flag streams
          | ("--option", NONE) => read (fn value => timeout := SOME (timeout_option value))
          | ("--remote-exec", NONE) => read (once flag url)
          | ("--outputs-dir", NONE) => read (once flag outputs_dir)
          | ("--held", NONE) => read (once flag held)
          | ("--profile", NONE) => read (fn value => once flag profile (profile_name value))
          | _ => Options.Keep ()
      end
    val (priority, args) = HolbuildCliBuildOptions.split_build_priority args
    val ((), rest) = Options.split_options parse () args

    val (flags, targets) = split_build_flags ("--skip-proof-steps" :: rest)
    fun usage message = raise Error (message ^ "\n" ^ run_action_usage)
    val _ =
      if !export_only andalso
              (!fetch_only orelse !remote_only orelse Option.isSome (!url) orelse
               Option.isSome (!outputs_dir) orelse Option.isSome (!profile) orelse Option.isSome (!held)) then
        raise Error "run-action --export-only takes none of --fetch-only, --remote-exec, --remote-only, --outputs-dir, --profile and --held"
      else if !streams andalso (!fetch_only orelse Option.isSome (!held)) then
        usage "run-action --streams takes neither --fetch-only nor --held"
      else if not (!export_only orelse !fetch_only orelse Option.isSome (!url)) then
        if !remote_only then
          (HolbuildHolSharedCache.local_build_needed := true;
           raise Error "run-action --remote-only: no coordinator to run on; pass --remote-exec URL")
        else
          usage "run-action runs scripts only on remote workers: pass --remote-exec URL"
      else if not (!export_only) andalso not (Option.isSome (!outputs_dir)) then
        usage "run-action needs --outputs-dir"
      else ()
    val script =
      case !script of
          SOME path => path
        | NONE => usage "run-action needs --script"
    val request =
      Client.run_request (#holdir tc)
        {targets = targets, script = script, supports = rev (!supports), loads = rev (!loads),
         outputs = rev (!outputs), timeout = !timeout, closure = !closure, streams = !streams,
         stages = rev (!stages)}
    val mode =
      if !export_only then Export request
      else
        Remote {request = request, url = !url, fetch_only = !fetch_only,
                   outputs_dir = OS.Path.mkAbsolute {path = valOf (!outputs_dir), relativeTo = OS.FileSys.getDir ()},
                   profile = !profile, priority = Option.getOpt (priority, 0),
                   held = case !held of
                              NONE => []
                            | SOME path =>
                                String.tokens Char.isSpace (HolbuildFileUtil.read_text path)
                                handle IO.Io _ => raise Error ("run-action: could not read --held " ^ path)}
  in
    (mode, (flags, Client.run_planning_targets request))
  end

fun export tc project jobs planned_runs request () =
  let
    val {lines, refused} =
      HolbuildToolchain.time_phase "run_action.export"
        (fn () => Client.export_run_specs tc project (planned_runs ()) jobs request)
  in
    List.app (fn line => print (line ^ "\n")) lines;
    if refused then raise refused_runs else ()
  end

fun execute report (tc : HolbuildToolchain.t) project jobs planned_runs with_project_lock
    ({request, url, fetch_only, outputs_dir, profile, held, priority} : remote_request) =
  let
    val {outputs, streams, stages, ...} = request
    fun run_keys runs = Binaryset.addList (Binaryset.empty String.compare,
                                           map (fn ({run_key, ...} : Client.run) => run_key) runs)
    fun has keys ({run_key, ...} : Client.run) = Binaryset.member (keys, run_key)
    val held_keys = Binaryset.addList (Binaryset.empty String.compare, held)
    val stopped : (string * bool) option ref = ref NONE
    val batch_deadline = ref false
    fun with_coordinator [] empty _ = empty
      | with_coordinator pending _ run =
          case url of
              SOME url => run url pending
            | NONE => raise Error "internal error: run-action has runs to submit but no coordinator"
    val (remote, runs, uncached, {exported, refused}) =
      with_project_lock
        (fn () =>
          let
            val {remote, runs, export} =
              HolbuildToolchain.time_phase "run_action.plan"
                (fn () => Client.plan_runs tc project (planned_runs ()) jobs {keep_specs = false} request)
            val uncached =
              if fetch_only then []
              else if streams then runs
              else
                Client.failing_on_pool remote jobs "checking remote cache" "runs"
                  (fn remote => fn ({run_key, ...} : Client.run) =>
                      Client.run_already_done remote run_key outputs)
                  (List.filter (not o has held_keys) runs)
            val empty = {exported = [], refused = []}
            val exported =
              with_coordinator uncached empty (fn _ => fn pending =>
                HolbuildToolchain.time_phase "run_action.export" (fn () => export pending)
                handle HolbuildBuildExecBase.Error reason =>
                  (stopped := SOME (reason, true); empty))
          in (remote, runs, uncached, exported) end)
    val uncached_keys = run_keys uncached
    val refused_keys = run_keys refused
    val states = ref (Redblackmap.mkDict String.compare)
    fun submit_and_follow url exported =
      let
        val batch =
          String.concatWith "\n"
            (Client.action_batch_header ::
             map (fn ({name, run_key, ...} : Client.run, spec_sha256) =>
                     String.concatWith " "
                       ["action", run_key, HolbuildRemoteCache.remote_action_key run_key, spec_sha256, name])
                 exported) ^ "\n"
        val query = ["class=run"] @ (case profile of SOME p => ["profile=" ^ p] | NONE => []) @
                    (if priority = 0 then [] else ["priority=" ^ Int.toString priority])
        fun on_change (key, state, failure, log, _) = states := Redblackmap.insert (!states, key, (state, failure, log))
      in
        (* A run never runs here, so an unreachable coordinator is waited for. *)
        case HolbuildRemoteExec.submit_with_query true url query (#maxheap tc) NONE NONE batch of
            HolbuildRemoteExec.Refused {reason, ...} => stopped := SOME (reason, true)
          | HolbuildRemoteExec.Ok batch_id =>
              HolbuildRemoteExec.while_followed url batch_id (fn () =>
              let
                val _ = if report then HolbuildStatus.message_stderr ("holbuild: remote batch " ^ batch_id ^ "\n") else ()
                val batch = "batch " ^ batch_id
                val (outcome, _) = HolbuildRemoteExec.follow_reporting report url batch_id on_change
              in
                case outcome of
                    HolbuildRemoteExec.Done => ()
                  | HolbuildRemoteExec.Failed (reason, _) =>
                      (batch_deadline := String.isPrefix "failed: deadline:" reason;
                       stopped := SOME (batch ^ " " ^ reason, true))
                  | HolbuildRemoteExec.Cancelled _ => stopped := SOME (batch ^ " cancelled", false)
                  | HolbuildRemoteExec.Unfollowable reason =>
                      stopped := SOME (batch ^ " " ^ reason ^
                                       (if HolbuildRemoteExec.cancel url batch_id then ", cancelled the batch"
                                        else ""),
                                       true)
                  | HolbuildRemoteExec.Unreachable reason =>
                      stopped := SOME (reason ^ "; " ^ batch ^ " is left running", true)
              end)
      end
    val _ =
      if streams then List.app (fn ({name, ...} : Client.run) =>
        HolbuildBuildExecBase.remove_tree (Client.run_output_dir outputs_dir name)) runs else ()
    val _ = with_coordinator exported () submit_and_follow
    fun queued failure = !batch_deadline andalso failure <> SOME "deadline"
    fun ended_as ({run_key, ...} : Client.run) =
      case Redblackmap.peek (!states, run_key) of
          SOME ("done", _, _) => "done"
        | SOME ("failed", failure, _) => "failed " ^ Option.getOpt (failure, "unknown")
        | SOME ("cancelled", failure, _) =>
            if streams andalso queued failure then "failed queued-timeout" else "missing"
        | _ => "missing"
    fun status run =
      if has held_keys run then "held"
      else if fetch_only orelse not (has uncached_keys run) then "cached"
      else if has refused_keys run then "missing"
      else ended_as run
    val ended = map (fn run => (run, status run)) runs
    fun streams_result remote run log accepts queued =
      case Client.fetch_run_streams remote outputs_dir run {log = log, accepts = accepts, queued = queued} of
          SOME status => SOME (Streams status)
        | NONE => NONE
    fun fetch remote (run, status) =
      let
        fun outputs_result get = if get remote outputs_dir outputs run then SOME Outputs else NONE
        fun has_exit success (Client.Exited n) = (n = 0) = success
          | has_exit _ _ = false
        fun worker_failed failure log =
          (if report then Client.fetch_failed_run remote outputs_dir run log else ();
           SOME (WorkerFailed (Option.getOpt (failure, "unknown"))))
      in
        if status = "missing" orelse status = "held" then SOME NoResult
        else
          case Redblackmap.peek (!states, #run_key run) of
              SOME ("failed", failure as SOME "script", log) =>
                if streams then streams_result remote run log (has_exit false) false
                else worker_failed failure log
            | SOME ("failed", failure as SOME "timeout", log) =>
                if streams then streams_result remote run log (fn result => result = Client.TimedOut) false
                else worker_failed failure log
            | SOME ("failed", failure, log) => worker_failed failure log
            | SOME ("cancelled", _, _) => streams_result remote run NONE (fn _ => false) true
            | SOME ("done", _, log) =>
                if streams then streams_result remote run log (has_exit true) false
                else HolbuildRemoteCache.required (fn () => outputs_result Client.fetch_run)
            | _ => outputs_result Client.fetch_run
      end
    val fetches = map (fn run => (run, ref NONE, ref NONE)) ended
    val missing =
      Client.failing_on_pool remote jobs "fetching from remote cache" "runs"
        (fn remote => fn (run, result, error) =>
          (result := fetch remote run; Option.isSome (!result))
          handle HolbuildRemoteCache.Unavailable _ => false
               | e => (error := SOME e; false))
        fetches
    val fetch_error = HolbuildStatus.first_some (! o #3) fetches
    val _ =
      if null missing orelse fetch_only then ()
      else stopped := SOME ("could not fetch the results of " ^ Int.toString (length missing) ^
                            " runs from the remote cache", true)
    fun result (((run : Client.run), status), result, _) =
      (if report then print (String.concatWith " "
         [#name run, #run_key run, if Option.isSome (!result) then status else "missing"] ^ "\n") else ();
       (run, Option.getOpt (!result, NoResult)))
    val runs = map result fetches
    val _ = case fetch_error of SOME e => raise e | NONE => ()
    val _ =
      if (streams orelse not (null stages)) andalso
         List.exists (fn (_, WorkerFailed "input-missing") => true | _ => false) runs
      then stopped := SOME ("a run's required inputs are missing from the remote cache", true)
      else ()
  in
    {runs = runs, stopped = !stopped, refused = not (null refused)}
  end
  handle HolbuildRemoteCache.Unavailable reason =>
    (HolbuildHolSharedCache.local_build_needed := true;
     raise Error ("remote cache: " ^ reason))

fun require_finished {runs, stopped, refused} =
  case stopped of
      NONE => if refused then raise refused_runs else ()
    | SOME (reason, retryable) =>
        (if retryable then HolbuildHolSharedCache.local_build_needed := true else ();
         raise Error ("remote execution: " ^ reason))

fun remote tc project jobs planned_runs with_project_lock args =
  require_finished (execute true tc project jobs planned_runs with_project_lock args)

end
end

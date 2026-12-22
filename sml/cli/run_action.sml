structure HolbuildCliRunAction =
struct

local
  structure Options = HolbuildCliOptions
  structure Client = HolbuildBuildExecRemoteClient
  exception Error = Options.Error
  val refused_runs = Error "run-action: some targets aren't built; see above"
  val run_action_usage =
    "usage: holbuild run-action [--remote-exec URL [--remote-only] [--prefer-host HOST]] --outputs-dir D [--profile P]\n\
    \       --script S [--support F]... [--load L]... [--stage T]... [--input SHA256|RUN_KEY:OUTPUT]... (--output N... | --streams) [--option timeout=SECONDS]\n\
    \       [--toolchain-exact SHA256] [--closure] TARGET...\n\
    \   or: holbuild run-action --fetch-only --outputs-dir D --script S ... TARGET...\n\
    \   or: holbuild run-action --export-only --script S ... TARGET..."

  fun split_build_flags args =
    let
      val parsed as ({dry_run, watch, trace_steps, repl_on_failure, use_cache, check_only,
                     tactic_timeout_set, heavy_tactic_timeout, proof_scope, ...}, _) =
        HolbuildCliBuildOptions.split_flags args
    in
      if dry_run orelse watch orelse trace_steps orelse repl_on_failure orelse check_only then
        raise Error "run-action does not run builds: remove --dry-run, --watch, --trace-steps, --repl-on-failure and --check-only"
      else if not use_cache then
        raise Error "run-action: a run's context comes from the cache, so --no-cache can't apply"
      else if tactic_timeout_set orelse Option.isSome heavy_tactic_timeout orelse
              proof_scope = HolbuildTacticTimeoutPolicy.ProofAll then
        raise Error "run-action does not check proof steps: remove --tactic-timeout, --heavy-tactic-timeout and --proof-scope=all"
      else parsed
    end

in

type remote_request =
  {request : Client.run_request, url : string option, fetch_only : bool,
   outputs_dir : string, profile : string option, held : string list, priority : int, preferred_host : string option}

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
    val inputs = ref []
    val preferred_host = ref NONE
    val toolchain_exact = ref NONE
    fun push r x = r := x :: !r
    fun once flag r value =
      if isSome (!r) then raise Error ("run-action takes one " ^ flag) else r := SOME value
    fun set_toolchain_exact text =
      if HolbuildHash.valid_sha256 text andalso String.map Char.toLower text = text
      then once "--toolchain-exact" toolchain_exact text
      else raise Error "run-action: --toolchain-exact requires a lowercase SHA-256"
    fun timeout_option text =
      let
        val value = if String.isPrefix "timeout=" text then String.extract (text, size "timeout=", NONE) else ""
        val seconds = Option.getOpt (Int.fromString value, 0)
      in
        if seconds > 0 andalso Int.toString seconds = value then seconds
        else raise Error ("run-action: expected --option timeout=SECONDS, a positive integer, got " ^ text)
      end
    (* These names go into the batch's URL as they are. *)
    fun query_name flag text =
      if text <> "" andalso
         CharVector.all (fn c => Char.isAlphaNum c orelse c = #"." orelse c = #"_" orelse c = #"-") text
      then text
      else raise Error ("run-action: " ^ flag ^ " takes letters, digits, '.', '_' and '-', got " ^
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
          | ("--input", NONE) => read (fn text => push inputs (HolbuildRunInputs.parse text))
          | ("--prefer-host", NONE) => read (once flag preferred_host o query_name flag)
          | ("--toolchain-exact", NONE) => read set_toolchain_exact
          | ("--toolchain-exact", SOME key) => (set_toolchain_exact key; Options.Consume ())
          | ("--output", NONE) => read (push outputs)
          | ("--streams", NONE) => Options.set_flag streams
          | ("--option", NONE) => read (fn value => timeout := SOME (timeout_option value))
          | ("--remote-exec", NONE) => read (once flag url)
          | ("--outputs-dir", NONE) => read (once flag outputs_dir)
          | ("--held", NONE) => read (once flag held)
          | ("--profile", NONE) => read (once flag profile o query_name flag)
          | _ => Options.Keep ()
      end
    val (priority, args) = HolbuildCliBuildOptions.split_build_priority args
    val ((), rest) = Options.split_options parse () args

    val (flags, targets) = split_build_flags ("--skip-proof-steps" :: rest)
    fun usage message = raise Error (message ^ "\n" ^ run_action_usage)
    val _ =
      if !export_only andalso
              (!fetch_only orelse !remote_only orelse Option.isSome (!url) orelse
               Option.isSome (!outputs_dir) orelse Option.isSome (!profile) orelse Option.isSome (!held) orelse isSome (!preferred_host)) then
        raise Error "run-action --export-only takes none of --fetch-only, --remote-exec, --remote-only, --outputs-dir, --profile, --held and --prefer-host"
      else if !streams andalso (!fetch_only orelse Option.isSome (!held)) then
        usage "run-action --streams takes neither --fetch-only nor --held"
      else if !remote_only andalso not (!fetch_only orelse isSome (!url)) then
        (HolbuildHolSharedCache.local_build_needed := true;
         raise Error "run-action --remote-only: no coordinator to run on; pass --remote-exec URL")
      else if isSome (!preferred_host) andalso not (isSome (!url)) then
        usage "run-action --prefer-host needs --remote-exec"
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
         stages = rev (!stages), inputs = rev (!inputs), toolchain_exact = !toolchain_exact}
    val mode =
      if !export_only then Export request
      else
        Remote {request = request, url = !url, fetch_only = !fetch_only,
                   outputs_dir = OS.Path.mkAbsolute {path = valOf (!outputs_dir), relativeTo = OS.FileSys.getDir ()},
                   profile = !profile, preferred_host = !preferred_host, priority = Option.getOpt (priority, 0),
                   held = case !held of
                              NONE => []
                            | SOME path =>
                                String.tokens Char.isSpace (HolbuildFileUtil.read_text path)
                                handle IO.Io _ => raise Error ("run-action: could not read --held " ^ path)}
  in
    (mode, (flags, Client.run_planning_targets (#selection request)))
  end
  handle HolbuildRunInputs.Error msg => raise Error msg

fun export tc project jobs planned_runs request () =
  let
    val {lines, refused} =
      HolbuildToolchain.time_phase "run_action.export"
        (fn () => Client.export_run_specs tc project (planned_runs ()) jobs request)
  in
    List.app (fn line => print (line ^ "\n")) lines;
    if refused then raise refused_runs else ()
  end

datatype preflight = Prefetched of Client.staged_run_outputs | PrefetchError of exn

fun with_prefetched_runs execute =
  let
    val pending = ref []
    fun discard attempt =
      case !attempt of SOME (Prefetched {discard, ...}) => discard () | _ => ()
    fun cleanup () = List.app discard (!pending)
  in
    (execute pending before cleanup ()) handle e => (cleanup (); raise e)
  end

fun execute report (tc : HolbuildToolchain.t) project jobs planned_runs with_project_lock
    ({request, url, fetch_only, outputs_dir, profile, held, priority, preferred_host} : remote_request) =
  with_prefetched_runs (fn pending =>
  let
    val {outputs, streams, inputs, selection = {stages, ...}, ...} = request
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
    val (remote, runs, uncached, {exported, refused}, preflight_results) =
      with_project_lock
        (fn () =>
          let
            val {remote, runs, export} =
              HolbuildToolchain.time_phase "run_action.plan"
                (fn () => Client.plan_runs tc project (planned_runs ()) jobs {keep_specs = false} request)
            val probes =
              if fetch_only orelse streams then []
              else map (fn run => (run, ref NONE)) (List.filter (not o has held_keys) runs)
            val _ = pending := map #2 probes
            fun prefetch remote (run, result) =
              (case Client.prefetch_run remote outputs_dir outputs run of
                   NONE => false
                 | SOME staged => (result := SOME (Prefetched staged); true))
              handle e as HolbuildRemoteCache.Unavailable _ => raise e
                   | e => (result := SOME (PrefetchError e); true)
            val uncached =
              if streams andalso not fetch_only then runs
              else map #1 (Client.failing_on_pool remote jobs "checking remote cache" "runs" prefetch probes)
            val results =
              List.foldl (fn ((run : Client.run, result), results) =>
                case !result of
                    NONE => results
                  | SOME result => Binarymap.insert (results, #run_key run, result))
                (Binarymap.mkDict String.compare) probes
            val empty = {exported = [], refused = []}
            val exported =
              with_coordinator uncached empty (fn _ => fn pending =>
                HolbuildToolchain.time_phase "run_action.export" (fn () => export pending)
                handle HolbuildBuildExecBase.Error reason =>
                  (stopped := SOME (reason, true); empty))
          in (remote, runs, uncached, exported, results) end)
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
                 exported @
             List.mapPartial (fn HolbuildRunInputs.Output {key, name} => SOME ("run-input " ^ key ^ " " ^ name)
                               | HolbuildRunInputs.Blob _ => NONE) inputs) ^ "\n"
        val query = ["class=run"] @ (case profile of SOME p => ["profile=" ^ p] | NONE => []) @
                    (if priority = 0 then [] else ["priority=" ^ Int.toString priority]) @
                    (if streams then [] else ["join=true"]) @
                    (case preferred_host of SOME host => ["preferred_host=" ^ host] | NONE => [])
        fun on_change ({key, state, failure, log, ...} : HolbuildRemoteExec.action_change) =
          states := Redblackmap.insert (!states, key, (state, failure, log))
      in
        (* A run never runs here, so an unreachable coordinator is waited for. *)
        case HolbuildRemoteExec.submit_with_query true url query (#maxheap tc) NONE NONE batch of
            HolbuildRemoteExec.Refused {reason, ...} => stopped := SOME (reason, true)
          | HolbuildRemoteExec.Ok batch_id =>
              HolbuildRemoteExec.while_followed url batch_id (fn () =>
              let
                val _ = if report then HolbuildStatus.message_stderr ("holbuild: remote batch " ^ batch_id ^ "\n") else ()
                val batch = "batch " ^ batch_id
                val (outcome, _) = HolbuildRemoteExec.follow report NONE (fn _ => true) url batch_id on_change
              in
                case outcome of
                    HolbuildRemoteExec.Done => ()
                  | HolbuildRemoteExec.Failed (reason, _) =>
                      (batch_deadline := String.isPrefix "failed: deadline:" reason;
                       stopped := SOME (batch ^ " " ^ reason, true))
                  | HolbuildRemoteExec.Cancelled _ => stopped := SOME (batch ^ " cancelled", false)
                  | HolbuildRemoteExec.Unfollowable (reason, _) =>
                      stopped := SOME (batch ^ " " ^ reason ^
                                       (if HolbuildRemoteExec.cancel url batch_id then ", cancelled the batch"
                                        else ""),
                                       true)
                  | HolbuildRemoteExec.Unreachable (reason, _) =>
                      stopped := SOME (reason ^ "; " ^ batch ^ " is left running", true)
              end)
      end
    fun clear_streams ({name, ...} : Client.run) =
      let val path = Client.run_output_dir outputs_dir name
      in Client.with_run_output_lock (fn () => ()) path (fn () => HolbuildBuildExecBase.remove_tree path) end
    val _ = if streams then List.app clear_streams runs else ()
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
            | _ =>
                if fetch_only then outputs_result Client.fetch_run
                else
                  case Binarymap.peek (preflight_results, #run_key run) of
                      SOME (Prefetched {install, ...}) => (install (); SOME Outputs)
                    | SOME (PrefetchError e) => raise e
                    | NONE => NONE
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
  end)
  handle HolbuildRemoteCache.Unavailable reason =>
    (HolbuildHolSharedCache.local_build_needed := true;
     raise Error ("remote cache: " ^ reason))

fun require_finished {runs, stopped, refused} =
  case stopped of
      NONE => if refused then raise refused_runs else ()
    | SOME (reason, retryable) =>
        (if retryable then HolbuildHolSharedCache.local_build_needed := true else ();
         raise Error ("remote execution: " ^ reason))

fun run_local tc project planned_runs with_project_lock
    ({request, outputs_dir, held, fetch_only, ...} : remote_request) =
  let
    val {runs, hash_file} = with_project_lock
      (fn () => HolbuildLocalRun.prepare tc project (planned_runs ()) NONE request)
    fun run token {run, prepare : unit -> {spec : unit -> {text : string, files : string list},
                                         theories : HolbuildBuildPlan.node list}} =
      let
        val (status, failed) = HolbuildLocalRun.run
          (fn () => HolbuildProcessGroup.require_uncancelled token) (SOME token) (fn launch => launch [])
          tc request {dir = outputs_dir, held = held, fetch_only = fetch_only, write_fetched = true,
                      expect_hit = false, report_log = true}
          hash_file run (fn () => #spec (prepare ()) ())
        val detail = case failed of NONE => [] | SOME failure => [HolbuildBuildExecWorkerInputs.failure_name failure]
      in print (String.concatWith " " ([#name run, #run_key run, status] @ detail) ^ "\n") end
  in
    HolbuildProcessGroup.with_cancellation_token (fn token => List.app (run token) runs)
  end
  handle HolbuildBuildExecWorkerInputs.ActionFailed (_, msg) => raise Error ("run-action: " ^ msg)

fun uses_coordinator_or_remote_cache (args : remote_request) =
  isSome (#url args) orelse (#fetch_only args andalso isSome (HolbuildRemoteCacheConfig.url ()))

fun remote tc project jobs planned_runs with_project_lock args =
  require_finished (execute true tc project jobs planned_runs with_project_lock args)

end
end

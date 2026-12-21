structure HolbuildRemoteBuildFollow =
struct

structure Base = HolbuildBuildExecBase
structure Scheduling = HolbuildBuildExecScheduling
structure TheoryCache = HolbuildBuildExecTheoryCache

type observed_action =
  {theory : string, state : string, log : string option, failure : string option,
   stopped_log : string option, cache_journal : string option}

fun worker_failure_logs (seen : (string, observed_action) Redblackmap.dict) =
  List.mapPartial (fn (key, {theory, state = "failed", failure = SOME kind, log = SOME sha, ...}) =>
    if not (HolbuildRemoteExec.keeps_execution_log (SOME kind)) orelse HolbuildRemoteExec.lease_expired kind
    then SOME {input_key = key, theory = theory, kind = kind, log_sha256 = SOME sha, scan_log = NONE}
    else NONE
    | _ => NONE) (Redblackmap.listItems seen)

fun progress_message {built, total} =
  if total = 0 then "the coordinator reported no theories"
  else "remote workers finished " ^ Int.toString built ^ " of " ^ Int.toString total ^ " theories"

fun batch_running (HolbuildRemoteExec.Unfollowable _, _) = true
  | batch_running (HolbuildRemoteExec.Unreachable _, _) = true
  | batch_running _ = false

fun collect url batch_id {on_done, note_failure, on_failure, has_carried_log, scan_sources} =
  let
    val logs = ref (Redblackmap.mkDict String.compare)
    val names = ref (Redblackmap.mkDict String.compare)
    val seen = ref (Redblackmap.mkDict String.compare : (string, observed_action) Redblackmap.dict)
    val misfit = ref false
    fun on_change ({key, theory, state, failure, log, detail, rebuilt, previous_execution_log, cache_journal,
                    scan_log, warn_missing_log} :
                   HolbuildRemoteExec.action_change) =
      let
        fun remember hash =
          (names := Redblackmap.insert (!names, key, theory);
           logs := Redblackmap.insert (!logs, key, hash))
        fun has_retained_log () =
          case Redblackmap.peek (!logs, key) of
              SOME hash => Option.isSome hash
            | NONE => has_carried_log key
        fun remember_previous () =
          (if previous_execution_log = SOME NONE andalso has_retained_log ()
           then (warn_missing_log (); Scheduling.finish_pending_remote_log key) else ();
           Option.app remember previous_execution_log)
        (* Compare late results to the last hash seen before cancellation. *)
        val seen_log =
          if state = "cancelled" then Option.mapPartial #log (Redblackmap.peek (!seen, key))
          else log
      in
        seen := Redblackmap.insert (!seen, key,
          {theory = theory, state = state, log = seen_log, failure = failure, cache_journal = cache_journal,
           stopped_log = if state = "cancelled" then HolbuildRemoteExec.cancelled_log failure log else NONE});
        (case state of
             "done" => (if rebuilt = SOME 1 andalso log = NONE then Scheduling.finish_pending_remote_log key else ();
                        on_done (key, HolbuildStatus.Built);
                        if Option.isSome log orelse rebuilt = SOME 1 then remember log
                        else remember_previous ())
           | "cached" => (on_done (key, HolbuildStatus.Restored); remember_previous ())
           | "failed" => (note_failure ();
                          if not (HolbuildRemoteExec.keeps_execution_log failure) then
                            (logs := #1 (Redblackmap.remove (!logs, key)) handle Redblackmap.NotFound => ())
                          else if failure = NONE andalso previous_execution_log = NONE andalso
                                  rebuilt <> SOME 0 andalso Option.isSome log
                          then remember log
                          else remember_previous ())
           | _ => remember_previous ());
        Option.app (fn text =>
          if Option.isSome (HolbuildStatus.find_substring "does not match its parents" text)
          then misfit := true else ()) detail;
        case (state, failure, log) of
            ("failed", SOME kind, SOME sha) => on_failure (key, kind, sha, scan_log)
          | _ => ()
      end
    val result = HolbuildToolchain.time_phase "remote_exec.follow"
      (fn () => HolbuildRemoteExec.follow true scan_sources Scheduling.accept_remote_completion url batch_id on_change)
  in
    {result = result, logs = Redblackmap.listItems (!logs), names = !names, seen = !seen, misfit = !misfit}
  end

fun note_done build_options node_with_input_key add (key, outcome) =
  if (case node_with_input_key key of
          SOME node => HolbuildBuildExecTheoryActions.check_only_node build_options node
        | NONE => false)
  then TheoryCache.note_checked_verdict key outcome
  else (TheoryCache.expect_remote_entry key; add key)

fun is_proof_failure kind = kind = "proof" orelse kind = "tactic-timeout"

fun for_plan {url, tc, project, plan, keys, toolchain_key, jobs, build_options, node_with_input_key,
              prefetch_keys, deferred, record_pending, remote_only, record_proof_verdict, build_theory_locally} =
  let
    fun diagnose_proof node spans kind sha scan_log =
      HolbuildBuildExecRemoteClient.remote_proof_failure build_options tc project plan keys toolchain_key node
        spans {kind = kind, log_sha256 = sha, scan_log = scan_log}
    fun worker_failure name kind = name ^ " failed on a remote worker: " ^ kind
    fun eviction_failure name artifacts : HolbuildStatus.failure =
      {message = name ^ " is no longer in the remote cache after it built", artifacts = artifacts,
       confirmed = SOME {kind = "internal", source_file = NONE}}
    val missing_log = "could not fetch the failed theory's build log"
    fun warn_log detail = Base.warn ("remote execution: " ^ missing_log ^ detail)
    fun proof_failed reason failures separate spans early restore_finished_logs later =
      let
        val _ = HolbuildStatus.message_stderr ("holbuild: remote execution: " ^ reason ^ "\n")
        val log_error = (restore_finished_logs (); NONE)
          handle e as Scheduling.RequiredMarkedLog _ => SOME e
        val needs_local = ref false
        fun diagnose (failure as {input_key, kind, log_sha256, scan_log, ...} : HolbuildRemoteExec.action_failure) =
          case node_with_input_key input_key of
              NONE => (NONE, input_key, Base.Error ("failed remote action " ^ input_key ^ ": " ^ kind), false)
            | SOME node =>
                let
                  val name = HolbuildBuildPlan.logical_name node
                  val is_proof = is_proof_failure kind
                  val separated = separate failure
                  val fetch_log =
                    if separated then Scheduling.fetch_remote_batch_log project
                    else Scheduling.fetch_remote_build_log project node
                  val previous = if is_proof then Option.mapPartial (fn sha => early (input_key, sha)) log_sha256 else NONE
                  val error =
                    if kind = HolbuildRemoteExec.cache_evicted then
                      let
                        val output = Option.mapPartial (fn sha => HolbuildToolchain.time_phase "remote_exec.report"
                          (fn () => Option.map TheoryCache.RetainedLog (fetch_log sha))) log_sha256
                          handle HolbuildRemoteCache.Unavailable _ => NONE
                      in
                        SOME (Base.BuildFailure (eviction_failure name (TheoryCache.captured_output_debug_artifacts output)))
                      end
                    else case previous of
                        SOME _ => previous
                      | NONE =>
                          Option.mapPartial (fn sha => HolbuildToolchain.time_phase "remote_exec.report" (fn () =>
                            if is_proof then diagnose_proof node (spans node) kind sha scan_log
                            else Option.map (fn path =>
                              let
                                val message = worker_failure name kind
                                val output = SOME (TheoryCache.RetainedLog path)
                              in
                                if separated then Base.BuildFailure
                                  {message = message ^ "\n" ^ TheoryCache.child_log_detail path,
                                   artifacts = TheoryCache.captured_output_debug_artifacts output,
                                   confirmed = SOME {kind = kind, source_file = NONE}}
                                else TheoryCache.error_with_captured_output message output
                              end)
                                   (fetch_log sha))) log_sha256
                    handle e as HolbuildRemoteCache.Unavailable reason =>
                      if Option.isSome log_error then (warn_log (": " ^ name ^ ": " ^ reason); NONE) else raise e
                  fun without_log () =
                    let val e = Base.Error (missing_log ^ ": " ^ name ^ " (" ^ kind ^ ")")
                    in
                      if Option.isSome log_error then e
                      else if remote_only then (needs_local := true; e)
                      else if is_proof then
                        (warn_log ("; building " ^ name ^ " locally");
                         (HolbuildStatus.reporting_finished_only (fn () => build_theory_locally name);
                          record_proof_verdict input_key;
                          Base.Error (name ^ " failed remotely: " ^ kind))
                         handle Thread.Interrupt => raise Thread.Interrupt | e => e)
                      else e
                    end
                in
                  (SOME (Base.status_identity node), name,
                   case error of
                       SOME e => (if is_proof then record_proof_verdict input_key else (); e)
                     | NONE => without_log (),
                   Option.isSome previous andalso not (HolbuildStatus.json_mode ()))
                end
        val diagnosed = map diagnose failures
        val later_errors =
          case log_error of
              NONE => later ()
            | SOME e => [("remote build logs", e)]
        fun report (SOME identity, _, e, _) =
              HolbuildStatus.report_remote_failure identity (Scheduling.build_failure e)
          | report (NONE, _, _, _) = ()
        fun final_error (_, name, e, printed) =
          (name, if printed then Base.Error (HolbuildStatus.failure_brief (Scheduling.build_error_message e))
                 else e)
        val errors = map final_error diagnosed @ later_errors
        fun unwrap (name, Scheduling.RequiredMarkedLog e) = (name, e)
          | unwrap error = error
      in
        List.app report diagnosed;
        if List.exists (Scheduling.is_required_marked_log_error o #2) errors then
          (Scheduling.raise_build_failures (map unwrap errors)
           handle e => raise Scheduling.RequiredMarkedLog e)
        else
          (HolbuildHolSharedCache.local_build_needed := (!needs_local orelse !HolbuildHolSharedCache.local_build_needed);
           Scheduling.raise_build_failures errors)
      end

    fun report_failed_log separate (failure as {input_key, theory, log_sha256, ...} : HolbuildRemoteExec.action_failure) =
      Option.app (fn sha => HolbuildToolchain.time_phase "remote_exec.report" (fn () =>
        let fun warn reason = warn_log (": " ^ input_key ^ ": " ^ reason)
        in
          (case if separate failure then NONE else node_with_input_key input_key of
               NONE => Scheduling.report_batch_log project theory sha
             | SOME node =>
                 case Scheduling.fetch_remote_build_log project node sha of
                     NONE => warn_log (": " ^ HolbuildBuildPlan.logical_name node)
                   | SOME path => HolbuildStatus.message_stderr (TheoryCache.child_log_detail path ^ "\n"))
          handle HolbuildRemoteCache.Unavailable reason => warn reason
               | Base.Error reason => warn reason
               | OS.SysErr (reason, _) => warn reason
               | e as IO.Io _ => warn (General.exnMessage e)
        end)) log_sha256

    fun report_failed_theory ({input_key, kind, ...} : HolbuildRemoteExec.action_failure) =
      Option.app (fn node =>
        let
          val name = HolbuildBuildPlan.logical_name node
          val artifacts = HolbuildStatus.no_debug_artifacts
        in HolbuildStatus.report_remote_failure (Base.status_identity node)
             (if kind = HolbuildRemoteExec.cache_evicted then eviction_failure name artifacts
              else HolbuildStatus.inferred_failure (worker_failure name kind) artifacts)
        end) (node_with_input_key input_key)

    fun follow_live has_carried_log batch_keys batch_id =
      HolbuildRemoteExec.while_followed url batch_id (fn () =>
      let
        val outside_batch =
          if null batch_keys then []
          else
            let val in_batch = Redblackset.addList (Redblackset.empty String.compare, batch_keys)
            in List.filter (fn key => not (Redblackset.member (in_batch, key))) (!prefetch_keys) end
        val {add, drain, stop} =
          Scheduling.start_remote_exec_prefetch build_options project node_with_input_key jobs
            outside_batch
        val settled =
          (if null batch_keys then NONE else SOME (Scheduling.start_settled_check
             (Scheduling.remote_restore_options true build_options) tc project plan
             keys toolchain_key jobs batch_keys (!deferred)))
          handle e => (stop (); raise e)
        val failure_spans =
          HolbuildBuildExecRemoteClient.start_remote_failure_spans build_options tc project plan keys toolchain_key batch_keys
          handle e => (stop (); Option.app (fn {settled, ...} => ignore (settled ())) settled; raise e)
        val early_diagnoses = ref (Redblackmap.mkDict String.compare)
        val early_mutex = Mutex.mutex ()
        fun diagnose_early (key, kind, sha, scan_log) =
          case node_with_input_key key of
              NONE => ()
            | SOME node =>
                case diagnose_proof node (#spans failure_spans node) kind sha scan_log of
                    NONE => ()
                  | SOME e =>
                      let val failure = Scheduling.build_failure e
                          val msg = #message failure
                      in
                        Mutex.lock early_mutex;
                        early_diagnoses := Redblackmap.insert (!early_diagnoses, key, (sha, e));
                        Mutex.unlock early_mutex;
                        !HolbuildStatus.command_failure
                          (HolbuildBuildPlan.logical_name node,
                           failure);
                        if HolbuildStatus.json_mode () then ()
                        else HolbuildStatus.message_stderr ("holbuild: " ^ msg ^ "\n")
                      end
        val early_pool = HolbuildBuildExecProofSetup.start_background_pool 2 diagnose_early
        val early_queued = ref (Redblackset.empty String.compare)
        fun early (key, sha) =
          case Redblackmap.peek (!early_diagnoses, key) of
              SOME (diagnosed_sha, e) => if diagnosed_sha = sha then SOME e else NONE
            | NONE => NONE
        val following = ref true
        (* The heap may not grow again during follow, so reclaim the
           planning and export garbage once the background reads finish. *)
        val _ = Thread.fork (fn () =>
          (drain (); Option.app (fn {drain, ...} => drain ()) settled; #drain failure_spans ();
           if !following then PolyML.fullGC () else ()), [])
        fun stop_all () =
          (following := false; stop (); Option.map (fn {settled, ...} => settled ()) settled)
        (* These writes can overlap the background reads. *)
        fun stop_on_error e = (ignore (stop_all ()); #stop early_pool (); #stop failure_spans (); raise e)
        val _ = record_pending () handle e => stop_on_error e
        val follow_start = Time.now ()
        val failure_seen = ref false
        fun note_first_failure () =
          if !failure_seen then ()
          else
            (failure_seen := true;
             HolbuildToolchain.append_timing
               (HolbuildToolchain.phase_line_milliseconds
                  {name = "remote_exec.first_failure", status = "ok",
                   ms = Time.toMilliseconds (Time.- (Time.now (), follow_start)), fields = []}))
        fun queue_failure (key, kind, sha, scan_log) =
          if is_proof_failure kind andalso not (!Base.show_probe_handles) andalso
             not (Redblackset.member (!early_queued, key))
          then (early_queued := Redblackset.add (!early_queued, key); #add early_pool (key, kind, sha, scan_log))
          else ()
      in
        let
          val {result, logs, names, seen, misfit} =
            collect url batch_id
              {on_done = note_done build_options node_with_input_key add, note_failure = note_first_failure,
               on_failure = queue_failure, has_carried_log = has_carried_log,
               scan_sources = if isSome (#scan_failures build_options) then SOME (Option.map Base.source_file o node_with_input_key) else NONE}
          val settled = HolbuildToolchain.time_phase "remote_exec.settled" stop_all
        in
          HolbuildToolchain.time_phase "remote_exec.report" (#drain early_pool);
          (result, logs, names, seen, misfit, settled, failure_spans, early)
        end
        handle e => stop_on_error e
      end)
  in
    {follow_live = follow_live, proof_failed = proof_failed,
     report_failed_log = report_failed_log, report_failed_theory = report_failed_theory}
  end
end

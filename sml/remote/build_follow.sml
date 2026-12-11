structure HolbuildRemoteBuildFollow =
struct

structure Base = HolbuildBuildExecBase
structure Scheduling = HolbuildBuildExecScheduling
structure TheoryCache = HolbuildBuildExecTheoryCache
fun progress_message {built, total} =
  if total = 0 then "the coordinator reported no theories"
  else "remote workers finished " ^ Int.toString built ^ " of " ^ Int.toString total ^ " theories"

fun batch_running (HolbuildRemoteExec.Unfollowable _, _) = true
  | batch_running (HolbuildRemoteExec.Unreachable _, _) = true
  | batch_running _ = false

fun is_proof_failure kind = kind = "proof" orelse kind = "tactic-timeout"

(* The follow of a batch: its result, the logs of its done actions, the
   input key and log of every action it saw (SEEN), whether an action did not
   fit its parents, and the keys of the actions that failed a proof. *)
fun collect url batch_id {on_done, note_failure, on_failure} =
  let
    val logs = ref []
    val proofs = ref []
    (* Cancellation can omit the log from an earlier attempt. *)
    val seen = ref []
    val misfit = ref false
    fun on_change (key, state, failure, log, detail) =
      (if state = "cancelled" then ()
       else
         (logs := List.filter (fn (k, _) => k <> key) (!logs);
          proofs := List.filter (fn k => k <> key) (!proofs);
          (case (state, failure) of
               ("failed", SOME kind) => if is_proof_failure kind then proofs := key :: !proofs else ()
             | ("failed", NONE) => ()
             | _ => proofs := key :: !proofs);
          seen := (key, log) :: List.filter (fn (k, _) => k <> key) (!seen));
       if state = "done" then (on_done key; logs := (key, log) :: !logs)
       else if state = "failed" then note_failure () else ();
       Option.app (fn text =>
         if Option.isSome (HolbuildStatus.find_substring "does not match its parents" text)
         then misfit := true else ()) detail;
       case (state, failure, log) of
           ("failed", SOME kind, SOME sha) => on_failure (key, kind, sha)
         | _ => ())
    val result = HolbuildToolchain.time_phase "remote_exec.follow" (fn () => HolbuildRemoteExec.follow url batch_id on_change)
  in
    {result = result, logs = rev (!logs), seen = !seen, misfit = !misfit, proofs = !proofs}
  end

fun note_done build_options node_with_input_key add key =
  if (case node_with_input_key key of
          SOME node => HolbuildBuildExecTheoryActions.check_only_node build_options node
        | NONE => false)
  then TheoryCache.note_checked_verdict key
  else (TheoryCache.expect_remote_entry key; add key)

(* The input key and log of each of FAILURES, and whether the build requires
   the log: a proof failure's, one of PROOFS included (the keys of actions
   that failed a proof before a cancellation relabelled them), is built
   locally when the cache lacks it, and the log of an action the batch
   deadline stopped is none a build requires. *)
fun failure_logs proofs (failures : HolbuildRemoteExec.action_failure list) =
  map (fn {input_key, log_sha256, kind, ...} =>
         (input_key, log_sha256,
          not (is_proof_failure kind orelse kind = "deadline" orelse List.exists (fn k => k = input_key) proofs)))
      failures

(* The logs of actions a cancel stopped, the carried logs of earlier attempts
   among them: no log the build requires. *)
fun stopped_logs (stopped : HolbuildRemoteExec.action_failure list) =
  map (fn {input_key, log_sha256, ...} => (input_key, log_sha256, false)) stopped

(* Fetches the log of every failed marked target among LOGS, whatever fails
   meanwhile, so that its block is held before anything is diagnosed or built
   locally. *)
fun fetch_failure_logs_of build_options project node_with_input_key logs =
  Scheduling.settle_all
    (fn (input_key, log_sha256, strict) =>
        case (node_with_input_key input_key, log_sha256) of
            (SOME node, SOME sha) => Scheduling.fetch_marked_failure_log strict build_options project node sha
          | _ => ())
    logs

(* RESTORE_FINISHED and the failure LOGS, whatever fails meanwhile: the failure
   logs a build requires, then the finished ones, then the failure logs it does
   not, so that an outage met on a log nothing requires can't put the transport
   in cooldown before a required one is tried.  The first error, in that
   order. *)
fun settle_logs_around restore_finished build_options project node_with_input_key logs =
  let
    val (required, optional) = List.partition (fn (_, _, strict) => strict) logs
    fun settle work = (work (); NONE) handle Thread.Interrupt => raise Thread.Interrupt | e => SOME e
    fun fetch logs = settle (fn () => fetch_failure_logs_of build_options project node_with_input_key logs)
    val first = fetch required
    val finished = settle restore_finished
    val last = fetch optional
  in
    case first of SOME _ => first | NONE => (case finished of SOME _ => finished | NONE => last)
  end

fun for_plan {url, tc, project, plan, keys, toolchain_key, jobs, build_options, node_with_input_key,
              prefetch_keys, deferred, record_pending, remote_only, record_proof_verdict, build_theory_locally} =
  let
    fun diagnose_proof node spans kind sha =
      HolbuildBuildExecRemoteClient.remote_proof_failure build_options tc project plan keys toolchain_key node
        spans {kind = kind, log_sha256 = sha}
    fun worker_failure name kind = name ^ " failed on a remote worker: " ^ kind
    val missing_log = "could not fetch the failed theory's build log"
    fun warn_log detail = Base.warn ("remote execution: " ^ missing_log ^ detail)
    fun proof_failed reason failures spans early restore_finished_logs restore later =
      let
        val _ = HolbuildStatus.message_stderr ("holbuild: remote execution: " ^ reason ^ "\n")
        val needs_local = ref false
        fun fetch_diagnosis ({input_key, kind, log_sha256, ...} : HolbuildRemoteExec.action_failure) =
          Option.map (fn node =>
            let
              val name = HolbuildBuildPlan.logical_name node
              val is_proof = is_proof_failure kind
              val previous = if is_proof then Option.mapPartial (fn sha => early (input_key, sha)) log_sha256 else NONE
              val error =
                case previous of
                    SOME _ => previous
                  | NONE =>
                      Option.mapPartial (fn sha => HolbuildToolchain.time_phase "remote_exec.report" (fn () =>
                        if is_proof then diagnose_proof node (spans node) kind sha
                        else Option.map (fn path => TheoryCache.error_with_captured_output
                                   (worker_failure name kind) (SOME (TheoryCache.RetainedLog path)))
                               (Scheduling.fetch_remote_build_log build_options project node sha))) log_sha256
            in (node, name, is_proof, previous, error) end)
            (node_with_input_key input_key)
        fun diagnose ({input_key, kind, ...} : HolbuildRemoteExec.action_failure) fetched =
          case fetched of
              NONE => (NONE, input_key, Base.Error ("failed remote action " ^ input_key ^ ": " ^ kind), false)
            | SOME (node, name, is_proof, previous, error) =>
                let
                  fun without_log () =
                    let val e = Base.Error (missing_log ^ ": " ^ name ^ " (" ^ kind ^ ")")
                    in
                      if remote_only then (needs_local := true; e)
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
        val settled =
          settle_logs_around restore_finished_logs build_options project node_with_input_key (failure_logs [] failures)
        val _ = Scheduling.require_probe_blocks ()
        val _ = case settled of SOME e => raise e | NONE => ()
        val fetch_error = ref NONE
        fun fetch failure =
          fetch_diagnosis failure
          handle Thread.Interrupt => raise Thread.Interrupt
               | e => (if Option.isSome (!fetch_error) then () else fetch_error := SOME e; NONE)
        val fetched = map fetch failures
        val _ = case !fetch_error of SOME e => raise e | NONE => ()
        val _ = restore ()
        val diagnosed = ListPair.map (fn (failure, fetched) => diagnose failure fetched) (failures, fetched)
        val later_errors = later ()
        fun report (SOME identity, _, e, _) =
              HolbuildStatus.report_remote_failure identity (Scheduling.build_error_message e)
                (Scheduling.build_error_debug_artifacts e)
          | report (NONE, _, _, _) = ()
        fun final_error (_, name, e, printed) =
          (name, if printed then Base.Error (HolbuildStatus.failure_brief (Scheduling.build_error_message e))
                 else e)
      in
        List.app report diagnosed;
        HolbuildHolSharedCache.local_build_needed := (!needs_local orelse !HolbuildHolSharedCache.local_build_needed);
        Scheduling.raise_build_failures (map final_error diagnosed @ later_errors)
      end

    fun report_failed_log ({input_key, theory, log_sha256, ...} : HolbuildRemoteExec.action_failure) =
      Option.app (fn sha => HolbuildToolchain.time_phase "remote_exec.report" (fn () =>
        let fun warn reason = warn_log (": " ^ input_key ^ ": " ^ reason)
        in
          (case node_with_input_key input_key of
               NONE => Scheduling.report_batch_log project theory sha
             | SOME node =>
                 case Scheduling.fetch_remote_build_log build_options project node sha of
                     NONE => warn_log (": " ^ HolbuildBuildPlan.logical_name node)
                   | SOME path => HolbuildStatus.message_stderr (TheoryCache.child_log_detail path ^ "\n"))
          handle HolbuildRemoteCache.Unavailable reason => warn reason
               | Base.Error reason => warn reason
               | OS.SysErr (reason, _) => warn reason
               | e as IO.Io _ => warn (General.exnMessage e)
        end)) log_sha256

    fun report_failed_theory ({input_key, kind, ...} : HolbuildRemoteExec.action_failure) =
      Option.app (fn node =>
        let val name = HolbuildBuildPlan.logical_name node
        in HolbuildStatus.report_remote_failure (Base.status_identity node)
             (worker_failure name kind) HolbuildStatus.no_debug_artifacts
        end) (node_with_input_key input_key)

    fun follow_live batch_keys batch_id =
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
        fun diagnose_early (key, kind, sha) =
          case node_with_input_key key of
              NONE => ()
            | SOME node =>
                case diagnose_proof node (#spans failure_spans node) kind sha of
                    NONE => ()
                  | SOME e =>
                      let val msg = Scheduling.build_error_message e
                      in
                        Mutex.lock early_mutex;
                        early_diagnoses := Redblackmap.insert (!early_diagnoses, key, (sha, e));
                        Mutex.unlock early_mutex;
                        !HolbuildStatus.command_failure (HolbuildBuildPlan.logical_name node, msg);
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
        fun queue_failure (key, kind, sha) =
          if is_proof_failure kind andalso not (#probes_may_follow build_options) andalso
             not (Redblackset.member (!early_queued, key))
          then (early_queued := Redblackset.add (!early_queued, key); #add early_pool (key, kind, sha))
          else ()
      in
        let
          val {result, logs, seen, misfit, proofs} =
            collect url batch_id
              {on_done = note_done build_options node_with_input_key add, note_failure = note_first_failure,
               on_failure = queue_failure}
          val settled = HolbuildToolchain.time_phase "remote_exec.settled" stop_all
        in
          HolbuildToolchain.time_phase "remote_exec.report" (#drain early_pool);
          (result, logs, seen, misfit, proofs, settled, failure_spans, early)
        end
        handle e => stop_on_error e
      end)
  in
    {follow_live = follow_live, proof_failed = proof_failed,
     report_failed_log = report_failed_log, report_failed_theory = report_failed_theory}
  end
end

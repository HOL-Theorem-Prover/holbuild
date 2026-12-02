structure HolbuildRemoteBuildFollow =
struct
fun progress_message {built, total} =
  if total = 0 then "the coordinator reported no theories"
  else "remote workers finished " ^ Int.toString built ^ " of " ^ Int.toString total ^ " theories"

fun batch_running (HolbuildRemoteExec.Unfollowable _, _) = true
  | batch_running (HolbuildRemoteExec.Unreachable _, _) = true
  | batch_running _ = false

fun collect url batch_id {on_done, note_failure, on_failure} =
  let
    val logs = ref []
    (* Cancellation can omit the log from an earlier attempt. *)
    val seen = ref []
    val misfit = ref false
    fun on_change (key, state, failure, log, detail) =
      (HolbuildResubmit.observe_action (key, state);
       logs := List.filter (fn (k, _) => k <> key) (!logs);
       if state = "cancelled" then ()
       else seen := (key, log) :: List.filter (fn (k, _) => k <> key) (!seen);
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
    {result = result, logs = rev (!logs), seen = !seen, misfit = !misfit}
  end

fun note_done build_options node_with_input_key add key =
  if (case node_with_input_key key of
          SOME node => HolbuildBuildExec.check_only_node build_options node
        | NONE => false)
  then HolbuildBuildExec.note_checked_verdict key
  else (HolbuildBuildExec.expect_remote_entry key; add key)

fun is_proof_failure kind = kind = "proof" orelse kind = "tactic-timeout"

fun live {url, tc, project, plan, keys, toolchain_key, jobs, build_options, node_with_input_key,
          prefetch_keys, deferred, record_pending} batch_keys batch_id =
  HolbuildRemoteExec.while_followed url batch_id (fn () =>
  let
    val outside_batch =
      if null batch_keys then []
      else
        let val in_batch = Redblackset.addList (Redblackset.empty String.compare, batch_keys)
        in List.filter (fn key => not (Redblackset.member (in_batch, key))) (!prefetch_keys) end
    val {add, drain, stop} =
      HolbuildBuildExec.start_remote_exec_prefetch build_options project node_with_input_key jobs
        outside_batch
    val settled =
      (if null batch_keys then NONE else SOME (HolbuildBuildExec.start_settled_check
         (HolbuildBuildExec.remote_restore_options true build_options) tc project plan
         keys toolchain_key jobs batch_keys (!deferred)))
      handle e => (stop (); raise e)
    val failure_spans =
      HolbuildBuildExec.start_remote_failure_spans build_options tc project plan keys toolchain_key batch_keys
      handle e => (stop (); Option.app (fn {settled, ...} => ignore (settled ())) settled; raise e)
    val early_diagnoses = ref (Redblackmap.mkDict String.compare)
    val early_mutex = Mutex.mutex ()
    fun diagnose_early (key, kind, sha) =
      case node_with_input_key key of
          NONE => ()
        | SOME node =>
            case HolbuildBuildExec.remote_proof_failure build_options tc project plan keys toolchain_key node
                   (#spans failure_spans node) {kind = kind, log_sha256 = sha} of
                NONE => ()
              | SOME e =>
                  let val msg = HolbuildBuildExec.build_error_message e
                  in
                    Mutex.lock early_mutex;
                    early_diagnoses := Redblackmap.insert (!early_diagnoses, key, (sha, e));
                    Mutex.unlock early_mutex;
                    !HolbuildStatus.command_failure (HolbuildBuildPlan.logical_name node, msg);
                    if HolbuildStatus.json_mode () then ()
                    else HolbuildStatus.message_stderr ("holbuild: " ^ msg ^ "\n")
                  end
    val early_pool = HolbuildBuildExec.start_background_pool 2 diagnose_early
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
      if is_proof_failure kind andalso
         not (Redblackset.member (!early_queued, key))
      then (early_queued := Redblackset.add (!early_queued, key); #add early_pool (key, kind, sha))
      else ()
  in
    let
      val {result, logs, seen, misfit} =
        collect url batch_id
          {on_done = note_done build_options node_with_input_key add, note_failure = note_first_failure,
           on_failure = queue_failure}
      val settled = HolbuildToolchain.time_phase "remote_exec.settled" stop_all
    in
      #drain early_pool ();
      (result, logs, seen, misfit, settled, failure_spans, early)
    end
    handle e => stop_on_error e
  end)
end

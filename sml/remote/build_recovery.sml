structure HolbuildRemoteBuildRecovery =
struct

structure RemoteClient = HolbuildBuildExecRemoteClient

datatype missing_input = Theory of string | Blob
datatype retained_log = Execution of string option | Late of string | FailedWithoutLog

fun log_hash (Execution hash) = hash
  | log_hash (Late hash) = SOME hash
  | log_hash FailedWithoutLog = NONE

fun log_hashes logs = map (fn (key, log) => (key, log_hash log)) logs

fun executions logs = List.filter (fn (_, Execution _) => true | _ => false) logs

fun executed_log logs =
  let val keys = Redblackset.addList (Redblackset.empty String.compare, map #1 (executions logs))
  in fn key => Redblackset.member (keys, key) end

fun for_plan {url, build_options, tc, project, plan, keys, toolchain_key} =
  let
    val attempts = ref ([] : missing_input list list)
    val misfits = ref []
    val resubmitted_logs = ref []
    val resubmitted_from =
      ref (NONE : (string * (string, HolbuildRemoteBuildFollow.observed_action) Redblackmap.dict) option)
    (* (input_key, log) of each action whose latest state in a batch was done
       with its own log; a later batch's other state revokes it. *)
    val runs = ref ([] : (string * string) list)
    val echoed_logs = ref (Redblackmap.mkDict String.compare)
    fun echo_once (key, sha) =
      Redblackmap.peek (!echoed_logs, key) <> SOME sha andalso
      (echoed_logs := Redblackmap.insert (!echoed_logs, key, sha); true)
    (* An expired dependency cone can take one retry per layer. *)
    fun can_retry () = length (!attempts) < 32
    fun force missing =
      RemoteClient.theory_keys_depending_on build_options tc project plan keys toolchain_key
        {missing = List.mapPartial (fn Theory key => SOME key | Blob => NONE) missing, misfits = !misfits}
    fun note_decline () = HolbuildResubmit.note_decline "the batch came back for missing inputs"
    fun novel [] = NONE
      | novel missing =
          let val tried = List.concat (!attempts)
          in if List.exists (fn item => not (List.exists (fn old => old = item) tried)) missing
             then SOME (missing @ tried) else NONE end
    fun remember_retry logs forced =
      (RemoteClient.forget_remote_ledger ();
       RemoteClient.drop_local_cache_entries forced;
       resubmitted_logs := logs)

    fun carry_to_deferred logs = resubmitted_logs := executions logs

    fun has_carried_log key =
      List.exists (fn (carried_key, log) => carried_key = key andalso Option.isSome (log_hash log)) (!resubmitted_logs)

    fun carried_logs () =
      case !resubmitted_from of
          NONE => !resubmitted_logs
        | SOME (batch_id, seen) =>
            let
              val carried = !resubmitted_logs
              val executed = executed_log carried
              val _ = resubmitted_from := NONE
              fun late (key, sha) =
                if executed key orelse
                   (case Redblackmap.peek (seen, key) of
                        NONE => false
                      | SOME {log, cache_journal, ...} => log = SOME sha orelse cache_journal = SOME sha)
                then NONE else SOME (key, Late sha)
              val observed = List.mapPartial (fn (key, {stopped_log, ...}) =>
                Option.map (fn sha => (key, sha)) stopped_log) (Redblackmap.listItems seen)
            in carried @ List.mapPartial late (observed @ HolbuildRemoteExec.late_logs url batch_id) end
    fun note_runs batch_logs (seen : (string, HolbuildRemoteBuildFollow.observed_action) Redblackmap.dict) =
      let
        fun keep_run (key, _) =
          if Redblackmap.inDomain (seen, key) then
            (HolbuildBuildExecTheoryCache.forget_remote_run key; false)
          else true
      in
        runs := List.filter keep_run (!runs) @
                List.mapPartial (fn (key, log) =>
                  case Redblackmap.peek (seen, key) of
                      SOME {state = "done", log = observed, ...} =>
                        if observed = log then Option.map (fn sha => (key, sha)) log else NONE
                    | _ => NONE) batch_logs
      end
    fun note_failed_runs node_with_input_key =
      List.app (fn (key, _) => Option.app (fn node =>
        if HolbuildBuildExecScheduling.requires_remote_log build_options project node
             (HolbuildBuildExecScheduling.marked_node build_options project node)
        then HolbuildBuildExecTheoryCache.note_remote_run key else ()) (node_with_input_key key)) (!runs)
    fun latest_logs logs =
      Redblackmap.listItems (List.foldl (fn ((key, log), table) => Redblackmap.insert (table, key, log))
        (Redblackmap.mkDict String.compare) logs)
    fun collect_logs batch_logs seen =
      let
        val _ = note_runs batch_logs seen
        fun retain (entry as (key, _)) =
          case Redblackmap.peek (seen, key) of
              SOME {state = "failed", failure, log, ...} =>
                if HolbuildRemoteExec.keeps_execution_log failure then SOME entry
                else if Option.isSome log then NONE
                else SOME (key, FailedWithoutLog)
            | _ => SOME entry
        val earlier = List.mapPartial retain (carried_logs ())
      in
        latest_logs (earlier @ map (fn (key, hash) => (key, Execution hash)) batch_logs)
        before resubmitted_logs := []
      end
    fun restore_logs logs =
      HolbuildBuildExecScheduling.restore_remote_build_logs build_options tc project plan keys toolchain_key
        (log_hashes logs) (!runs) (executed_log logs) echo_once

    fun restore_carried () =
      let val logs = carried_logs ()
      in logs before (if null logs then () else
           (restore_logs logs; resubmitted_logs := []))
      end
    fun restore_pending_logs {require_marked} =
      case carried_logs () before resubmitted_logs := [] of
          [] => ()
        | logs =>
            let
              val latest = latest_logs logs
              val is_execution = executed_log latest
            in
              HolbuildBuildExecScheduling.restore_finished_build_logs
                {require_marked = fn key => require_marked andalso is_execution key}
                build_options project plan keys (log_hashes latest)
            end

    fun retry_batch proof_failure reason {misfit, fast, batch_id, seen, logs} =
      if proof_failure orelse not (can_retry ()) then NONE
      else
        let
          val missing = HolbuildRemoteExec.resubmit_theory_keys reason
          val blob = HolbuildRemoteExec.resubmit_missing_blob reason
          val items = map Theory missing @ (if blob then [Blob] else [])
        in
          Option.mapPartial (fn all_missing =>
            let
              val _ = if misfit then misfits := missing @ !misfits else ()
              val _ = note_decline ()
              (* The fast batch sent no dependencies. The full export republishes its expired inputs. *)
              val forced = if fast then [] else force all_missing
            in
              if not fast andalso null forced andalso not blob then NONE
              else
                (HolbuildHolSharedCache.local_build_needed := false;
                 HolbuildStatus.message_stderr ("holbuild: remote execution: " ^ reason ^ "; resubmitting" ^
                   (if null forced then "" else " with " ^ Int.toString (length forced) ^ " theories rebuilt or rechecked") ^ "\n");
                 remember_retry logs forced;
                 resubmitted_from := SOME (batch_id, seen);
                 if fast then () else attempts := items :: !attempts;
                 SOME forced)
            end) (novel items)
        end

    fun retry_restore submitted_keys recorded logs =
      if List.exists (fn (key, _) => List.exists (fn k => k = key) submitted_keys) recorded then NONE
      else
        let val items = map (Theory o #1) recorded
        in
          Option.map (fn all_missing =>
            let
              val _ = misfits := List.mapPartial (fn (key, misfit) => if misfit then SOME key else NONE) recorded @ !misfits
              val forced = force all_missing
            in
              note_decline ();
              HolbuildStatus.message_stderr
                ("holbuild: remote execution: " ^ Int.toString (length recorded) ^
                 " theories the remote cache seemed to hold did not restore; resubmitting with " ^
                 Int.toString (length forced) ^ " theories rebuilt or rechecked\n");
              HolbuildHolSharedCache.local_build_needed := false;
              remember_retry logs forced;
              attempts := items :: !attempts;
              forced
            end) (novel items)
        end
  in
    {collect_logs = collect_logs, has_carried_log = has_carried_log,
     restore_logs = restore_logs, restore_carried = restore_carried, restore_pending_logs = restore_pending_logs,
     note_failed_runs = note_failed_runs,
     carry_to_deferred = carry_to_deferred,
     can_retry = can_retry, retry_batch = retry_batch, retry_restore = retry_restore}
  end

end

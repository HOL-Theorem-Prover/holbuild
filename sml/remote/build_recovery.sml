structure HolbuildRemoteBuildRecovery =
struct

structure RemoteClient = HolbuildBuildExecRemoteClient

datatype missing_input = Theory of string | Blob

fun for_plan {url, build_options, tc, project, plan, keys, toolchain_key} =
  let
    val attempts = ref ([] : missing_input list list)
    val misfits = ref []
    val resubmitted_logs = ref []
    val resubmitted_from = ref NONE
    (* (input_key, log) of each action whose latest state in a batch was done
       with its own log; a later batch's other state revokes it. *)
    val runs = ref ([] : (string * string) list)
    (* (input_key, log) of each action a batch reported a log of, kept when a
       later batch serves it from a cache, which a carried log of a cancelled
       attempt is not: a marked passing one holds a probe-points block. *)
    val reported = ref ([] : (string * string) list)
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

    fun carried_logs () =
      case !resubmitted_from of
          NONE => !resubmitted_logs
        | SOME (batch_id, seen) =>
            let val held = !resubmitted_logs
            in
              resubmitted_from := NONE;
              held @
              List.mapPartial (fn (key, sha) =>
                if List.exists (fn entry => entry = (key, SOME sha)) seen
                   orelse List.exists (fn (k, log) => k = key andalso Option.isSome log) held
                then NONE else SOME (key, SOME sha))
                (HolbuildRemoteExec.late_logs url batch_id)
            end
    fun note_runs batch_logs seen =
      let
        val seen_keys = Redblackset.addList (Redblackset.empty String.compare, map (fn (key, _) => key) seen)
      in
        runs := List.filter (fn (key, _) => not (Redblackset.member (seen_keys, key))) (!runs) @
                List.mapPartial (fn (key, log) => Option.map (fn sha => (key, sha)) log) batch_logs
      end
    fun collect_logs batch_logs seen failed =
      let
        val _ = note_runs batch_logs seen
        val own = List.mapPartial (fn (key, log) => Option.map (fn sha => (key, sha)) log) batch_logs
        val _ = reported := List.filter (fn (key, _) => not (List.exists (fn (k, _) => k = key) own)) (!reported) @ own
        fun put ((key, log), table) =
          if Option.isSome log orelse not (Redblackmap.inDomain (table, key))
          then Redblackmap.insert (table, key, log) else table
        val earlier = List.filter (fn (key, _) => not (List.exists (fn k => k = key) failed)) (carried_logs ())
      in
        Redblackmap.listItems (List.foldl put (Redblackmap.mkDict String.compare) (earlier @ batch_logs))
        before resubmitted_logs := []
      end
    fun restore_carried () =
      let val logs = carried_logs ()
      in logs before (if null logs then () else
           ((HolbuildBuildExecScheduling.restore_remote_build_logs build_options tc project plan keys toolchain_key logs (!runs) (!reported)
             handle HolbuildBuildExecBase.MarkedLog reason => raise HolbuildBuildExecBase.Error reason);
            resubmitted_logs := []))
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
    {collect_logs = collect_logs, restore_carried = restore_carried, runs = fn () => !runs, reported = fn () => !reported,
     can_retry = can_retry, retry_batch = retry_batch, retry_restore = retry_restore}
  end

end

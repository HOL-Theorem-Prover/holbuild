structure HolbuildRemoteBuild =
struct

structure Base = HolbuildBuildExecBase
structure LocalBuild = HolbuildBuildExecLocalBuild
structure Scheduling = HolbuildBuildExecScheduling
structure TheoryActions = HolbuildBuildExecTheoryActions
structure WorkerInputs = HolbuildBuildExecWorkerInputs

exception Error of string

type request =
  {url : string, remote_only : bool, detach : bool, attach : string option, priority : int,
   speculative_loading : int option, probe : bool option, resubmit_args : string list}

type planned =
  {index : HolbuildSourceIndex.t, targets : string list, entry_plan : HolbuildBuildPlan.t option,
   plan : HolbuildBuildPlan.t, toolchain_key : string,
   components : HolbuildComponentProvider.project_components option}

(* A scratch copy can name the original checkout for host affinity and re-submit.
   Resolve the override with symlinks, as a build run there would. *)
fun checkout_root (project : HolbuildProject.t) =
  case Option.getOpt (OS.Process.getEnv "HOLBUILD_CHECKOUT_ROOT", "") of
      "" => #root project
    | root => OS.FileSys.fullPath root handle OS.SysErr _ => root

fun with_progress reason progress = reason ^ "; " ^ HolbuildRemoteBuildFollow.progress_message progress
fun batch_reason batch_id reason progress = with_progress ("batch " ^ batch_id ^ " " ^ reason) progress

fun still_running _ NONE = true
  | still_running result (SOME followed) = HolbuildRemoteBuildFollow.batch_running (result followed)

fun plan_remote_resubmit {url, tc : HolbuildToolchain.t, project, jobs,
                          plan_build_with, planning_ahead, plan_dropped} fast_batch =
  let
    val settled_ahead = ref NONE
    val ahead_mutex = Mutex.mutex ()
    fun with_ahead f = (Mutex.lock ahead_mutex; (f () before Mutex.unlock ahead_mutex)
                        handle e => (Mutex.unlock ahead_mutex; raise e))
    fun wait_for_plan_gate () = HolbuildHolSharedCache.wait_test_gate "HOLBUILD_TEST_RESUBMIT_PLAN_GATE"
    fun plan_ahead input_key () =
      let
        val _ = wait_for_plan_gate ()
        val planned as ({plan, toolchain_key, ...} : planned, build_options, keys) =
          (planning_ahead := true; plan_build_with true before planning_ahead := false)
          handle e => (planning_ahead := false; raise e)
        fun settle () =
          case HolbuildBuildPlan.root_nodes plan of
              [root] =>
                let val keys = keys ()
                in
                  if null (HolbuildBuildPlan.generated_source_owners plan) andalso
                     HolbuildBuildPlan.input_key_for keys root = input_key
                  then settled_ahead :=
                         SOME (Scheduling.start_settled_check
                                 (Scheduling.remote_restore_options true build_options) tc project plan
                                 keys toolchain_key jobs [input_key] [])
                  else ()
                end
            | _ => ()
      in
        with_ahead (fn () => if !plan_dropped then () else settle ());
        planned
      end
    fun drop_ahead stop =
      (with_ahead (fn () =>
         (plan_dropped := true;
          Option.app (fn {settled, ...} => ignore (settled ())) (!settled_ahead);
          settled_ahead := NONE));
       stop ())

    fun follow_fast_batch batch_id (ready : HolbuildResubmit.ready) =
      let
        (* Only the options and outputs are read here, none of the dependencies. *)
        val spec = WorkerInputs.parse_action_spec (fn _ => "") (#text ready)
        val _ = HolbuildDependencies.configure_analyser_for_holdir (#holdir tc)
        val spans = TheoryActions.start_in_background
                      (fn () => WorkerInputs.spec_failure_spans spec (#script ready))
        val planning = TheoryActions.start_in_background (plan_ahead (#input_key ready))
        val done = ref []
        val {result, logs, seen, misfit, proofs} =
          HolbuildRemoteExec.while_followed url batch_id (fn () =>
            HolbuildRemoteBuildFollow.collect url batch_id
              {on_done = fn key => done := key :: !done, note_failure = ignore, on_failure = ignore})
          handle e => (#stop spans (); drop_ahead (#stop planning); raise e)
        val collected = {result = result, logs = logs, seen = seen, misfit = misfit, proofs = proofs, done = !done}
        (* Matching recorded inputs let a terminal proof failure report before planning. *)
        val _ =
          case result of
              (HolbuildRemoteExec.Failed (reason, [{input_key, kind, log_sha256 = SOME sha, ...}]),
               progress as {built = 0, ...}) =>
                (* A source the cone check rehashed may differ from
                   what .holbuild/command-sources holds, as when it went
                   back to the record's content after another build saw
                   it changed: only a plan says what changed then. *)
                if !Base.show_probe_handles orelse input_key <> #input_key ready orelse
                   not (HolbuildRemoteBuildFollow.is_proof_failure kind) orelse
                   not (#stamps_held ready) orelse
                   (HolbuildHash.file_sha256 (#script ready) handle _ => "") <> #hash ready
                then ()
                else
                  let
                    val error =
                      HolbuildToolchain.time_phase "remote_exec.report" (fn () =>
                        WorkerInputs.spec_proof_failure project spec (#script ready) (fn () => #1 (#wait spans ()))
                          {kind = kind, log_sha256 = sha})
                      handle Thread.Interrupt => raise Thread.Interrupt | _ => NONE
                    val package = #package spec
                    val path = #path (#source spec)
                    val name = #logical spec
                    (* As HolbuildBuildPlan keys the theory's node. *)
                    val key = package ^ "\000" ^ path ^ "\000" ^ name
                  in
                    case error of
                        NONE => ()
                      | SOME error =>
                          if HolbuildCommandSummary.observe_resubmit_plan project
                               {root_key = key, package = package, path = path, name = name, hash = #hash ready,
                                selected = #selected (#plan_size ready), universe = #universe (#plan_size ready)}
                          then
                            (drop_ahead (#stop planning);
                             #record_verdict ready ();
                             HolbuildStatus.message_stderr
                               ("holbuild: remote execution: " ^ batch_reason batch_id reason progress ^ "\n");
                             HolbuildStatus.report_remote_failure
                               {key = key, label = name, source_path = #script ready}
                               (Scheduling.build_error_message error)
                               (Scheduling.build_error_debug_artifacts error);
                             Scheduling.raise_build_failures [(name, error)])
                          else ()
                  end
            | _ => ()
      in
        #stop spans ();
        (* An interrupt must still cancel a batch whose follow did not see it end. *)
        if HolbuildRemoteBuildFollow.batch_running result then HolbuildRemoteExec.register url batch_id else ();
        (collected, planning)
      end

    val fast_followed =
      case (fast_batch, HolbuildResubmit.ready ()) of
          (SOME batch_id, SOME ready) => SOME (follow_fast_batch batch_id ready)
        | _ => NONE

    (* Keep registration until the cancel answers. *)
    fun cancel_fast batch_id =
      if still_running (#result o #1) fast_followed
      then (ignore (HolbuildRemoteExec.cancel url batch_id); HolbuildRemoteExec.unregister ())
      else ()
    fun decline reason no_batch =
      case fast_batch of
          SOME batch_id => (HolbuildResubmit.note_decline reason; cancel_fast batch_id)
        | NONE => no_batch ()
    fun reject_plan reason = (decline reason HolbuildResubmit.stop; NONE)
    fun confirm (planned as ({plan, ...} : planned, _, keys)) =
      (planned,
       case HolbuildBuildPlan.root_nodes plan of
           [root] =>
             if not (null (HolbuildBuildPlan.generated_source_owners plan)) then
               reject_plan "the plan has theories that write SML sources"
             else
               Option.mapPartial (fn batch_id =>
                 if HolbuildResubmit.confirm_plan (HolbuildBuildPlan.input_key_for (keys ()) root)
                 then SOME batch_id
                 else (cancel_fast batch_id; NONE)) fast_batch
         | _ => reject_plan "the plan has more than one root")
    val (initial, confirmed) =
      (case fast_followed of
           SOME (_, planning) => confirm (#1 (#wait planning ()))
         | NONE => (wait_for_plan_gate (); confirm (plan_build_with true)))
      handle Thread.Interrupt => raise Thread.Interrupt
           | e => (decline "planning failed" (fn () => ()); raise e)
    val started = with_ahead (fn () => !settled_ahead before settled_ahead := NONE)
  in
    case (confirmed, fast_followed) of
        (SOME _, SOME (collected, _)) =>
          (initial, confirmed, SOME collected, started)
      | _ =>
          (Option.app (fn {settled, ...} => ignore (settled ())) started;
           (initial, confirmed, NONE, NONE))
  end

fun after_remote_build cleanup f = (f () handle e => (cleanup (); raise e)) before cleanup ()

fun action_toolchain_key tc key = HolbuildToolchain.action_toolchain_key tc (fn _ => key)

fun build_input_keys tc project options plan key =
  HolbuildBuildPlan.input_keys (TheoryActions.build_config_lines_for_node options project)
    (action_toolchain_key tc key) plan

fun build {tc, project, resolution, jobs, targets, fail_fast, check_only, skip_checkpoints, prepared_or_watch,
           planning_ahead, plan_dropped, pending_plan_write, last_plan_record, last_checkout, write_pending_plan,
           plan_build_with, plan_after_source_owners, build_theory_locally, execute_build}
          ({url, remote_only, detach, attach, priority, speculative_loading, probe, resubmit_args} : request) =
  let
    val _ =
      if Option.isSome (HolbuildRemoteCacheConfig.url ()) then ()
      else raise Error "--remote-exec needs a remote cache: pass --remote-cache URL"
    (* Submit a recorded one-theory action before planning so the batch
       can run while the plan confirms its inputs. *)
    val _ =
      if Option.isSome attach orelse detach orelse prepared_or_watch orelse
         length targets <> 1 orelse HolbuildPlanRecord.mode () = HolbuildPlanRecord.Off
      then ()
      else
        HolbuildResubmit.start (fn () =>
          {project = project, tc = tc, argv = resubmit_args,
           plan_identity = fn () =>
             let val graph = HolbuildProjectGraph.resolve {project = project, resolution = resolution}
             in
               {graph = graph, fingerprint = HolbuildPlanRecord.fingerprint
                 {project = project, graph = graph, holdir = #holdir tc,
                  kernel_variant = #kernel_variant tc, targets = targets}}
             end})
    fun submit_batch later_wave batch =
      let
        val submit_start = Time.now ()
        fun submit_line status =
          HolbuildToolchain.phase_line
            {name = "remote_exec.submit", status = status, start = submit_start, finish = Time.now ()}
        val response =
          HolbuildRemoteExec.submit_with_query (remote_only orelse detach) url
            ((if fail_fast then ["fail_fast=true"] else []) @
             (if priority = 0 then [] else ["priority=" ^ Int.toString priority]) @
             (case speculative_loading of
                  SOME n => ["speculative_loading=" ^ Int.toString n]
                | NONE => []))
            (#maxheap tc) (SOME (HolbuildRemoteExec.checkout_id (checkout_root project)))
            (SOME (Option.getOpt (probe, not (skip_checkpoints orelse detach orelse later_wave)))) batch
          handle e => (HolbuildToolchain.append_timing (submit_line "fail"); raise e)
      in
        (response, submit_line (case response of HolbuildRemoteExec.Refused _ => "refused" | _ => "ok"))
      end
    val presubmitted =
      HolbuildResubmit.send
        {spec_dir = OS.Path.concat (HolbuildProject.artifact_root project, ".holbuild/action-specs"), jobs = jobs}
        (fn batch =>
           let val (response, timing) = submit_batch false batch
           in
             (* An accepted batch stays registered even if its announcement fails. *)
             (case response of
                  HolbuildRemoteExec.Ok batch_id =>
                    (HolbuildRemoteExec.register url batch_id;
                     HolbuildToolchain.append_timing timing;
                     (HolbuildStatus.message_stderr ("holbuild: remote batch " ^ batch_id ^ "\n")
                      handle Thread.Interrupt => raise Thread.Interrupt | _ => ()))
                | HolbuildRemoteExec.Refused _ => HolbuildToolchain.append_timing timing);
             response
           end)
    val (initial as ({plan, toolchain_key, ...}, _, _),
         fast_batch, fast_followed, fast_settled) =
      plan_remote_resubmit {url = url, tc = tc, project = project, jobs = jobs,
                            plan_build_with = plan_build_with, planning_ahead = planning_ahead,
                            plan_dropped = plan_dropped} presubmitted
    fun write_resubmit_record plan plan_record exported =
      HolbuildResubmit.write project resubmit_args plan_record NONE
        {selected = length (HolbuildBuildPlan.selected_nodes plan), universe = length (HolbuildBuildPlan.universe_nodes plan)}
        {runtime = HolbuildBuildExecProofSetup.runtime_identity (), action_toolchain_key = action_toolchain_key tc toolchain_key}
        exported
      handle Thread.Interrupt => raise Thread.Interrupt
           | e => if HolbuildStatus.verbose_mode ()
                  then HolbuildStatus.message_stderr ("holbuild: re-submit record not written: " ^ General.exnMessage e ^ "\n")
                  else ()
    val first_export = ref true
    fun remote_build_plan (build_options, plan, keys, toolchain_key) {rebuilt, attach, fast, record_verdict} =
      let
        val later_wave = rebuilt orelse Option.isSome attach
        val marked = #probes_may_follow build_options andalso not detach andalso not (Option.isSome attach)
        val record_checkout = marked andalso record_verdict
        val root = case HolbuildBuildPlan.root_nodes plan of [node] => SOME node | _ => NONE
        fun write_checkout () =
          if record_checkout then HolbuildResubmit.write_checkout project tc resubmit_args targets (!last_plan_record) (!last_checkout)
                           build_options plan keys toolchain_key
          else ()
        fun record_proof_verdict input_key =
          case root of
              SOME node =>
                if record_checkout andalso HolbuildBuildPlan.input_key_for keys node = input_key
                then write_checkout () else ()
            | NONE => ()
        (* The theories the last export deferred: they wait for their
           dependencies' batch, then for early cutoff to settle them. *)
        val deferred = ref []
        (* The theories an earlier pass deferred: whatever settled them,
           a later batch makes sure the remote cache has them. *)
        val held_back = ref []
        (* Records in the ledger what the last export learned, and writes
           the plan record: submit runs it once the batch is submitted,
           or found empty. *)
        val pending_record = ref (fn () => ())
        (* Writes the re-submit record: run once the batch's theories
           restored, whatever it said of them, and not when the restore
           failed, so that a later check's fast path, which restores
           nothing after a failed proof, finds the ancestors this one
           restored. *)
        val pending_resubmit_record = ref (fn () => ())
        fun run_pending pending = (!pending ()) before pending := ignore
        val prefetch_keys = ref []
        val node_with_input_key = Scheduling.node_with_input_key plan keys
        fun record_pending () =
          HolbuildToolchain.time_phase "remote_exec.record_pending" (fn () => (run_pending pending_record; write_pending_plan ()))
        (* Whether a batch of this build finished: --force and --trace-steps
           are then fulfilled, so later exports rebuild only what they force. *)
        val batch_done = ref false
        fun export defer skip forced =
          let
            val options =
              if !batch_done then Scheduling.remote_restore_options (#restore_only build_options) build_options
              else build_options
            val {batch, deferred = held, record, prefetch, exported} =
              HolbuildToolchain.time_phase "action_spec.export"
                (fn () => HolbuildBuildExecRemoteClient.export_action_specs options tc project plan keys toolchain_key jobs
                            {upload = true, keep_specs = false, local_resumable = not detach, forced = forced, skip = skip,
                             defer = defer, publish = !held_back, ledger = true,
                             named_targets = not (null targets)})
            val _ =
              case HolbuildBuildPlan.root_nodes plan of
                  [root] =>
                    if not marked andalso !first_export andalso HolbuildResubmit.active () then
                      (first_export := false;
                       case (!last_plan_record, exported) of
                           (SOME plan_record, SOME (spec as {node, ...})) =>
                             if HolbuildBuildPlan.key node = HolbuildBuildPlan.key root
                             then pending_resubmit_record := (fn () => write_resubmit_record plan plan_record spec)
                             else ()
                         | _ => ())
                    else ()
                | _ => ()
          in
            deferred := held;
            pending_record := record;
            prefetch_keys := prefetch;
            batch
          end
        fun batch_keys batch =
          List.mapPartial (fn line => case String.tokens Char.isSpace line of
                                          "action" :: key :: _ => SOME key
                                        | _ => NONE)
                          (String.tokens (fn c => c = #"\n") batch)
        fun build_checked settled failed options =
          Scheduling.build_checked settled failed options tc project plan keys toolchain_key jobs
        fun restore_options only = Scheduling.remote_restore_options only build_options
        fun observe_local_verdict run =
          if record_checkout then HolbuildResubmit.on_local_failure plan write_checkout run else run ()
        fun build_locally () =
          observe_local_verdict (fn () =>
            HolbuildToolchain.time_phase "build.execute" (fn () => build_checked NONE [] build_options))
        (* Under --remote-only the build options only restore (restore_only);
           a detached build has nothing to fall back to. *)
        fun fall_back reason =
          (Scheduling.require_probe_blocks ();
           if detach orelse remote_only then
            (if detach then () else HolbuildHolSharedCache.local_build_needed := true;
             raise Error ("remote execution: " ^ reason))
          else (Base.warn ("remote execution: " ^ reason ^ "; building locally"); build_locally ()))
        fun abandon batch_id reason =
          fall_back (if HolbuildRemoteExec.cancel url batch_id then reason ^ ", cancelled the batch" else reason)
        val {follow_live, proof_failed, report_failed_log, report_failed_theory} =
          HolbuildRemoteBuildFollow.for_plan
            {url = url, tc = tc, project = project, plan = plan, keys = keys, toolchain_key = toolchain_key,
             jobs = jobs, build_options = build_options, node_with_input_key = node_with_input_key,
             prefetch_keys = prefetch_keys, deferred = deferred, record_pending = record_pending,
             remote_only = remote_only, record_proof_verdict = record_proof_verdict,
             build_theory_locally = fn name =>
               observe_local_verdict (fn () => build_theory_locally build_options toolchain_key name)}
        (* A failed batch owns its failures. Restore and report only what is in cache. *)
        fun restore_after_failures settled failed =
          ((HolbuildToolchain.time_phase "build.execute" (fn () =>
              HolbuildStatus.reporting_finished_only (fn () =>
                build_checked settled failed (restore_options true)));
            run_pending pending_resubmit_record)
           handle Base.Error _ => ()
                | Base.ErrorWithDebugArtifacts _ => ();
           HolbuildHolSharedCache.local_build_needed := false)
        val {collect_logs, restore_carried, runs, reported, can_retry, retry_batch, retry_restore} =
          HolbuildRemoteBuildRecovery.for_plan
            {url = url, build_options = build_options, tc = tc, project = project,
             plan = plan, keys = keys, toolchain_key = toolchain_key}
        fun fetch_finished_logs marked_only logs failed =
          HolbuildToolchain.time_phase "remote_exec.logs" (fn () =>
            Scheduling.restore_finished_build_logs build_options tc project plan keys toolchain_key logs (reported ()) failed marked_only)
        (* Fetches the marked logs, passing and FAILURES', whatever fails meanwhile,
           and checks every block before a fetch error is raised. *)
        fun fetch_marked_logs marked_only logs failed failures =
          HolbuildRemoteBuildFollow.settle_logs_around (fn () => fetch_finished_logs marked_only logs failed)
            build_options project node_with_input_key failures
        fun settle_logs marked_only logs failed failures =
          let val first = fetch_marked_logs marked_only logs failed failures
          in
            Scheduling.require_probe_blocks ();
            case first of SOME e => raise e | NONE => ()
          end
        (* The same, then the logs of REPORTED printed, also when it fails: the
           logs a build requires are fetched before an optional one is tried. *)
        fun settle_reporting reported marked_only logs failed failures =
          let fun report () = List.app report_failed_log reported
          in
            (settle_logs marked_only logs failed failures
             handle Thread.Interrupt => raise Thread.Interrupt | e => (report (); raise e));
            report ()
          end
        (* The logs of the actions a batch reported that its done ones lack: the failed. *)
        fun unfetched seen proof_keys logs =
          map (fn (key, sha) => (key, sha, not (List.exists (fn k => k = key) proof_keys)))
            (List.filter (fn entry => not (List.exists (fn l => l = entry) logs)) seen)
        (* After a lost stream, an action a cancellation stopped keeps the log
           its update carries, an optional one, over the log it failed with. *)
        fun lost_stream_logs seen proof_keys logs batch_id =
          let
            val stopped = List.filter (fn (key, _) => not (List.exists (fn (k, _) => k = key) logs))
                                      (HolbuildRemoteExec.late_logs url batch_id)
          in
            List.filter (fn (key, _, _) => not (List.exists (fn (k, _) => k = key) stopped)) (unfetched seen proof_keys logs) @
            map (fn (key, sha) => (key, SOME sha, false)) stopped
          end
        val submitted_keys = ref ([] : string list)
        fun finish fast skip in_batch batch_id =
          let
            val ((outcome, progress), batch_logs, seen_logs, misfit, proof_keys, settled, failure_spans, early) =
              case if fast then fast_followed else NONE of
                  NONE => follow_live in_batch batch_id
                | SOME {result, logs, seen, misfit, proofs, done} =>
                    (record_pending ();
                     List.app (HolbuildRemoteBuildFollow.note_done build_options node_with_input_key ignore) done;
                     (result, logs, seen, misfit, proofs,
                      Option.map (fn {settled, ...} => HolbuildToolchain.time_phase "remote_exec.settled" settled) fast_settled,
                      {spans = fn _ => NONE, drain = fn () => (), stop = fn () => ()}, fn _ => NONE))
            val failed =
              case outcome of
                  HolbuildRemoteExec.Failed (_, failures) => map #input_key failures
                | _ => []
            val logs = collect_logs batch_logs seen_logs failed
            (* Whatever follows (a restore, a resubmission, a local build)
               doesn't overlap the span analysis; its results stay readable. *)
            val _ = #stop failure_spans ()
            fun batch_status reason = batch_reason batch_id reason progress
          in
          case outcome of
              HolbuildRemoteExec.Done =>
                let
                  val _ = batch_done := true
                  val log_error =
                    (HolbuildToolchain.time_phase "remote_exec.logs" (fn () =>
                       Scheduling.restore_remote_build_logs build_options tc project plan keys toolchain_key logs (runs ()) (reported ()));
                     NONE)
                    handle Base.MarkedLog reason => SOME (true, reason)
                         | Base.Error reason => SOME (false, reason)
                         | HolbuildRemoteCache.Unavailable reason => SOME (false, reason)
                         | Thread.Interrupt => raise Thread.Interrupt
                         | e => SOME (false, General.exnMessage e)
                in
                  case log_error of
                      SOME (marked, reason) =>
                        if marked
                        then (settle_logs true logs [] []; raise Base.Error reason)
                        else fall_back reason
                    | NONE =>
                        (Scheduling.require_probe_blocks ();
                         HolbuildStatus.message_stderr ("holbuild: remote execution: " ^ HolbuildRemoteBuildFollow.progress_message progress ^ "\n");
                         if not (null (!deferred)) then submit_deferred settled []
                         else if not (null skip) then restore_after_failures NONE skip
                         else restore skip logs settled)
                end
            | HolbuildRemoteExec.Failed (reason, failures) =>
              let
                val proof_failure = List.exists (fn {kind, ...} => HolbuildRemoteBuildFollow.is_proof_failure kind) failures
                val reason = batch_status reason
              in
                case retry_batch proof_failure reason {misfit = misfit, fast = fast, batch_id = batch_id, seen = seen_logs, logs = logs} of
                    SOME forced => (settle_logs true logs failed (HolbuildRemoteBuildFollow.failure_logs proof_keys failures); export_and_submit false NONE skip forced)
                  | NONE =>
                      let
                        val skip = skip @ failed
                        val build_deferred = not fail_fast andalso not (null (!deferred))
                        val _ = settle_logs true logs failed (HolbuildRemoteBuildFollow.failure_logs proof_keys failures)
                        (* A marked build retries a failure that is not a proof's
                           locally, as when its batch failed for that alone. *)
                        val retry_locally = !Base.show_probe_handles andalso
                          List.exists (fn {kind, ...} => not (HolbuildRemoteBuildFollow.is_proof_failure kind)) failures
                        fun restore_failed () =
                          ((if build_deferred then () else restore_after_failures settled skip);
                           HolbuildHolSharedCache.local_build_needed := false)
                        (* A marked build restores once the diagnosis has fetched every log. *)
                        val marked = !Base.show_probe_handles
                        val _ = if marked then () else restore_failed ()
                        fun restore_finished_logs () = fetch_finished_logs false logs failed
                        fun deferred_errors () =
                          if not build_deferred then []
                          else (submit_deferred settled skip; [])
                               handle Thread.Interrupt => raise Thread.Interrupt
                                    | e => [("theories deferred for early cutoff", e)]
                      in
                        if proof_failure andalso not retry_locally then
                          proof_failed reason failures (#spans failure_spans) early restore_finished_logs
                            (if marked then restore_failed else (fn () => ())) deferred_errors
                        else
                          (settle_reporting failures false logs failed (HolbuildRemoteBuildFollow.failure_logs proof_keys failures);
                           (if marked then restore_failed () else ());
                           List.app (fn (_, e) => HolbuildStatus.message_stderr
                                       ("holbuild: remote execution: " ^ Scheduling.build_error_message e ^ "\n"))
                             (deferred_errors ());
                           if remote_only then List.app report_failed_theory failures else ();
                           fall_back reason)
                      end
              end
            | HolbuildRemoteExec.Cancelled (cancelled_logs, failed_before) =>
                let val reason = batch_status "cancelled"
                in
                  List.app (fn (log as {kind, theory, ...} : HolbuildRemoteExec.action_failure) =>
                              (if kind = "cancelled" then ()
                               else HolbuildStatus.message_stderr ("holbuild: remote " ^ theory ^ ": " ^ kind ^ "\n")))
                           cancelled_logs;
                  let
                    val listed = map (fn ({input_key, ...} : HolbuildRemoteExec.action_failure) => input_key) (failed_before @ cancelled_logs)
                    val omitted = List.filter (fn (key, _, _) => not (List.exists (fn k => k = key) listed))
                                              (unfetched seen_logs proof_keys logs)
                  in
                    settle_reporting cancelled_logs true logs []
                      (HolbuildRemoteBuildFollow.failure_logs proof_keys failed_before @
                       HolbuildRemoteBuildFollow.stopped_logs
                         (List.filter (fn {input_key, ...} => not (List.exists (fn (k, _) => k = input_key) logs)) cancelled_logs) @ omitted)
                  end;
                  (* Whoever cancelled it stopped this work, so a --remote-only
                     build doesn't ask for it to be built locally instead. *)
                  if remote_only then raise Error ("remote execution: " ^ reason) else fall_back reason
                end
            | HolbuildRemoteExec.Unfollowable reason => (settle_logs true logs [] (lost_stream_logs seen_logs proof_keys logs batch_id); abandon batch_id (batch_status reason))
            | HolbuildRemoteExec.Unreachable reason =>
                (* Reattachment expects a build that can restore outputs. *)
                (settle_logs true logs [] (lost_stream_logs seen_logs proof_keys logs batch_id);
                if remote_only
                then fall_back (with_progress reason progress ^
                                (if check_only then "" else
                                 "; reattach with --attach " ^ batch_id ^
                                 (if priority = 0 then "" else " --priority " ^ Int.toString priority) ^
                                 (case speculative_loading of
                                      SOME n => " --speculative-loading=" ^ Int.toString n
                                    | NONE => "")))
                else abandon batch_id (with_progress reason progress))
          end
        (* An attached build can't retry a restore miss without starting a batch of its own. *)
        and restore skip logs settled =
          let
            fun restore_all () = HolbuildToolchain.time_phase "build.execute"
              (fn () => build_checked settled [] (restore_options (#restore_only build_options)))
          in
            if Option.isSome attach orelse not remote_only orelse not (can_retry ())
            then (restore_all (); run_pending pending_resubmit_record)
            else
              (ignore (LocalBuild.take_restore_misses ());
               (HolbuildStatus.suppressing_failures restore_all; run_pending pending_resubmit_record)
               handle Thread.Interrupt => raise Thread.Interrupt
                    | e =>
                        let
                          val recorded = LocalBuild.take_restore_misses ()
                        in
                          case retry_restore (!submitted_keys) recorded logs of
                              SOME forced => export_and_submit false NONE skip forced
                            | NONE =>
                                (List.app (fn (key, _) => Option.app (fn node =>
                                   let val name = HolbuildBuildPlan.logical_name node
                                   in HolbuildStatus.report_remote_failure (Base.status_identity node)
                                        (LocalBuild.not_in_remote_cache name) HolbuildStatus.no_debug_artifacts
                                   end) (node_with_input_key key)) recorded;
                                 raise e)
                        end)
          end
        and submit settled skip batch =
          case batch_keys batch of
              [] =>
                (record_pending ();
                 let val logs = restore_carried ()
                     val _ = Scheduling.require_probe_blocks ()
                 in
                   if not (null (!deferred)) then submit_deferred settled skip
                   else if not (null skip) then restore_after_failures settled skip
                   else
                     (HolbuildStatus.message_stderr "holbuild: remote execution: nothing to build remotely\n";
                      if remote_only orelse Option.isSome settled then restore skip logs settled
                      else build_locally ())
                 end)
            | action_keys =>
                (case submit_batch (later_wave orelse not (null (!held_back))) batch of
                     (HolbuildRemoteExec.Refused {reason, ...}, timing) =>
                       (HolbuildToolchain.append_timing timing; record_pending (); fall_back reason)
                   | (HolbuildRemoteExec.Ok batch_id, timing) =>
                       let
                         (* Register before writing the timing so that an interrupt can cancel. *)
                         fun submitted () =
                           (HolbuildToolchain.append_timing timing;
                            HolbuildStatus.message_stderr ("holbuild: remote batch " ^ batch_id ^ "\n");
                            submitted_keys := action_keys @ !submitted_keys;
                            if detach then record_pending () else finish false skip action_keys batch_id)
                       in
                         if detach then submitted ()
                         else HolbuildRemoteExec.while_followed url batch_id submitted
                       end)
        (* Settles the deferred theories; those early cutoff can't reuse, and
           those that depend on them, go in the next batch, except those
           that are or depend on a theory with its input key in skip.  So
           do those it reused whose entries the remote cache lacks and
           can't take from the local cache. *)
        and submit_deferred settled skip =
          let
            val held = !deferred
            val _ = (deferred := []; held_back := held)
            val (reused, settled) =
              HolbuildToolchain.time_phase "early_cutoff.settle"
                (fn () => Scheduling.settle_deferred settled build_options tc project plan keys toolchain_key held)
          in
            HolbuildStatus.message_stderr
              ("holbuild: remote execution: early cutoff reused " ^ Int.toString reused ^ " of " ^
               Int.toString (length held) ^ " deferred theories\n");
            export_and_submit false (SOME settled) skip []
          end
        and export_and_submit defer settled skip forced =
          case HolbuildRemoteExec.Ok (export defer skip forced)
               handle Base.Error reason => HolbuildRemoteExec.Refused {reason = reason, http_status = NONE} of
              HolbuildRemoteExec.Ok batch => submit settled skip batch
            | HolbuildRemoteExec.Refused {reason, ...} => (record_pending (); fall_back reason)
      in
        (* The outcomes a restore carried are this plan's alone. *)
        after_remote_build HolbuildStatus.forget_carried_outcomes (fn () =>
          ((case (attach, fast) of
              (SOME batch_id, _) => finish false [] [] batch_id
            | (NONE, SOME batch_id) =>
                let
                  val key = HolbuildBuildPlan.input_key_for keys (hd (HolbuildBuildPlan.root_nodes plan))
                  fun finish_fast () = finish true [] [key] batch_id
                in
                  submitted_keys := [key];
                  (* A batch whose early follow saw it end has nothing
                     left for an interrupt to cancel. *)
                  if still_running #result fast_followed
                  then HolbuildRemoteExec.while_followed url batch_id finish_fast
                  else finish_fast ()
                end
            | (NONE, NONE) => export_and_submit (not detach) NONE [] []);
           write_checkout ()))
      end
    (* The owner's batch must not publish the requested plan's record. *)
    fun build_owners (options, owner_plan, toolchain_key) =
      let val requested_write = !pending_plan_write
      in
        pending_plan_write := ignore;
        after_remote_build (fn () => pending_plan_write := requested_write) (fn () =>
          remote_build_plan (options, owner_plan, build_input_keys tc project options owner_plan toolchain_key,
                             toolchain_key) {rebuilt = false, attach = NONE, fast = NONE, record_verdict = false})
      end
    val reason = "theories that write SML sources build before the rest is planned"
    (* The batch's keys cannot be matched until the generated sources exist. *)
    fun follow_then_build batch_id =
      let
        val (outcome, _) =
          HolbuildRemoteExec.while_followed url batch_id (fn () => HolbuildRemoteExec.follow url batch_id (fn _ => ()))
        fun show ({theory, kind, log_sha256, ...} : HolbuildRemoteExec.action_failure) =
          Option.app (fn sha =>
            (HolbuildStatus.message_stderr ("holbuild: remote " ^ theory ^ ": " ^ kind ^ "; its worker log:\n");
             Scheduling.report_batch_log project theory sha)) log_sha256
        val (ended, failed) =
          case outcome of
              HolbuildRemoteExec.Done => ("finished", false)
            | HolbuildRemoteExec.Failed (why, failures) => (List.app show failures; (why, true))
            | HolbuildRemoteExec.Cancelled (stopped, failed) => (List.app show (failed @ stopped); ("cancelled", true))
            | HolbuildRemoteExec.Unfollowable why => (why, false)
            | HolbuildRemoteExec.Unreachable why => (why, false)
        val ended = "remote execution: batch " ^ batch_id ^ " " ^ ended ^ "; " ^ reason
      in
        if failed andalso remote_only then raise Error (ended ^ ", so this build restored nothing from it")
        else if remote_only then HolbuildStatus.message_stderr ("holbuild: " ^ ended ^ "; restoring from the cache\n")
        else Base.warn (ended ^ "; building locally");
        write_pending_plan ();
        execute_build ()
      end
  in
    case (HolbuildBuildPlan.generated_source_owners plan, detach, attach) of
        (_ :: _, true, _) => raise Error ("remote execution: " ^ reason)
      | (_ :: _, false, SOME batch_id) => follow_then_build batch_id
      | _ =>
          let
            val (arguments as (_, actual, _, _), rebuilt) =
              (let
                 val (({plan, toolchain_key, ...} : planned, options, keys), rebuilt) =
                   plan_after_source_owners true build_owners initial
               in ((options, plan, keys (), toolchain_key), rebuilt) end)
              handle e => (HolbuildCommandSummary.observe_plan project plan; raise e)
          in
            HolbuildCommandSummary.observe_plan project actual;
            remote_build_plan arguments
              {rebuilt = rebuilt, attach = if rebuilt then NONE else attach, fast = fast_batch, record_verdict = true}
          end
  end
  (* The fast path's batch stays registered until its follow starts: a
     failure before then cancels it. *)
  handle Thread.Interrupt => raise Thread.Interrupt
       | e => (HolbuildRemoteExec.cancel_followed (); raise e)

end

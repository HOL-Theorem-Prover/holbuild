use "sml/holbuild-script.sml";
val _ = HolbuildCommandSummary.initialize ();

fun reset () = (HolbuildCommandSummary.actions := Binarymap.mkDict String.compare;
                HolbuildCommandSummary.batches := Binaryset.empty String.compare);
fun reset_failures () = (HolbuildCommandSummary.failures := [];
                         HolbuildCommandSummary.first_failure := NONE);
fun event state attempt timing =
  "{\"input_key\":\"key\",\"state\":\"" ^ state ^ "\",\"attempts\":" ^ Int.toString attempt ^ timing ^ "}";
fun result state attempt started failure = event state attempt
  (",\"last_failure\":\"" ^ failure ^ "\",\"timings\":{\"started\":" ^ Int.toString started ^
   ",\"finished\":" ^ Int.toString (started + 500) ^ "}");
fun observe line = HolbuildCommandSummary.observe_action ("batch", line);
fun observe_failure (theory, detail) =
  !HolbuildStatus.command_failure
    (theory, HolbuildStatus.inferred_failure detail HolbuildStatus.no_debug_artifacts);
fun entries kind = List.filter (fn line => HolbuildRemoteExec.json_string_field "observation" line = SOME kind)
  (map #2 (Binarymap.listItems (!HolbuildCommandSummary.actions)));
fun assert condition message = if condition then () else raise Fail message;

(* A result first seen during a running retry must survive that retry. *)
val _ = observe (event "running" 1 "");
val _ = observe (result "running" 2 1000 "internal");
val first = hd (entries "result");
val _ = observe (result "done" 2 2000 "");
val _ = observe (result "done" 2 2000 "");
val _ = assert (length (entries "result") = 2 andalso length (entries "attempt") = 2)
  "lost observed results or running markers across coalesced snapshots";
val _ = assert (List.exists (fn line => line = first) (entries "result"))
  "changed an immutable observed result";
val _ = assert (List.all (fn line => not (Option.isSome (HolbuildStatus.find_substring "timings" line)))
  (entries "attempt")) "attached result timings to a running marker";

(* Reused counters still retain distinct results; repeated inherited payloads do not duplicate them. *)
val _ = reset ();
val _ = observe (result "ready" 0 1000 "unavailable");
val _ = observe (result "running" 0 1000 "unavailable");
val _ = observe (result "done" 0 2000 "");
val _ = assert (length (entries "result") = 2 andalso length (entries "attempt") = 1)
  "lost observed executions when the coordinator reused its counter";

(* Each lease's run has its own deps_heap: a refunded attempt's next lease starts unknown, and a cancel's
   line fills in the run it stopped. *)
val _ = reset ();
fun claimed at heap = ",\"last_claimed_at\":\"" ^ at ^ "\"" ^ heap;
fun attempt_heaps () = map (HolbuildRemoteExec.json_string_field "deps_heap") (entries "attempt");
val _ = observe (event "running" 1 (claimed "t1" ",\"deps_heap\":\"cold\""));
val _ = observe (event "running" 1 (claimed "t2" ""));
val _ = assert (attempt_heaps () = [SOME "cold", SOME "unknown"]) "gave a new lease the previous run's deps_heap";
val _ = observe (event "cancelled" 1 (claimed "t2" ",\"deps_heap\":\"remote\""));
val _ = assert (attempt_heaps () = [SOME "cold", SOME "remote"]) "missed where a cancelled run started";

(* Lease expiry has no result; retain the marker whether or not a retry's running state was polled. *)
val _ = reset ();
val _ = List.app observe [event "running" 1 "", event "waiting" 1 "", event "done" 2 ""];
val _ = assert (length (entries "attempt") = 1 andalso null (entries "result"))
  "invented an execution result for an expired lease";
val _ = assert (not (HolbuildCommandSummary.fleet_history_complete ()))
  "claimed complete history after a missed result";

(* Attaching during a retry sees an old result and a separate running marker, never a binding between them. *)
val _ = reset ();
val _ = observe (result "running" 2 1000 "unavailable");
val _ = observe (result "waiting" 2 1000 "unavailable");
val _ = observe (result "running" 3 1000 "unavailable");
val _ = observe (result "done" 3 5000 "");
val _ = assert (length (entries "result") = 2 andalso length (entries "attempt") = 2)
  "late attachment lost an observed result or expired running marker";
val _ = assert (not (HolbuildCommandSummary.fleet_history_complete ()))
  "claimed complete history after late attachment";

(* Worker failures with no timings can first appear in a running retry. *)
val _ = reset ();
val failed = ",\"last_failure\":\"memory\",\"failure_detail\":\"oom\",\"log_sha256\":\"log\",\"timings\":null";
val _ = observe (event "running" 2 failed);
val untimed = hd (entries "untimed");
val _ = observe (event "waiting" 2 failed);
val _ = observe (event "running" 3 failed);
val _ = assert (entries "untimed" = [untimed] andalso length (entries "attempt") = 2)
  "lost or duplicated an untimed failure across retry states";
val _ = assert (HolbuildRemoteExec.json_string_field "failure_detail" untimed = SOME "oom" andalso
                HolbuildRemoteExec.json_string_field "log_sha256" untimed = SOME "log" andalso
                not (HolbuildCommandSummary.fleet_history_complete ()))
  "dropped untimed failure fields or claimed complete coverage";
val _ = reset ();
val _ = HolbuildCommandSummary.batches := Binaryset.add (!HolbuildCommandSummary.batches, "submitted");
val _ = assert (not (HolbuildCommandSummary.fleet_history_complete ()))
  "claimed complete history for an unobserved batch";

(* A theory's failure is recorded once, when first seen: replayed failed
   snapshots don't repeat it, and its diagnostic replaces the fleet's kind. *)
fun failed theory = "{\"input_key\":\"k-" ^ theory ^ "\",\"theory\":\"pkg:" ^ theory ^
                    "\",\"state\":\"failed\",\"attempts\":1,\"last_failure\":\"proof\",\"log_sha256\":\"log\"}";
fun failures () = map #3 (!HolbuildCommandSummary.failures);
val _ = assert (not (Option.isSome (!HolbuildCommandSummary.first_failure))) "a failure before any failed";
val _ = observe (event "running" 1 "");
val _ = assert (null (failures ())) "recorded a running action as failed";
val _ = observe (failed "BTheory");
val first_seen = !HolbuildCommandSummary.first_failure;
val _ = observe (failed "BTheory");
val _ = assert (failures () = ["{\"theory\":\"BTheory\",\"kind\":\"proof\"}"] andalso
                Option.isSome first_seen)
  "fleet failure not recorded once under its logical name";
val diagnostic =
  "proof failed on a remote worker while building BTheory\ntheorem: b_thm (line 4)\n" ^
  "proof: line 7\nfragment: b_thm / simp[]\n" ^
  "source: /p/src/BScript.sml:7:3-9\n  7 | simp[]\nchild failure:\nException raised at boolLib.store_thm_at:\n" ^
  "no solution found\n\ninstrumented log: /p/build.log\n";
val _ = observe_failure ("BTheory", diagnostic);
val _ = observe_failure ("BTheory", "later report");
val _ = observe (failed "BTheory");
val _ = assert (failures () =
                  ["{\"theory\":\"BTheory\",\"kind\":\"proof_failure\",\"theorem\":\"b_thm\",\"line\":7," ^
                   "\"error\":\"Exception raised at boolLib.store_thm_at: no solution found\"}"] andalso
                !HolbuildCommandSummary.first_failure = first_seen)
  "diagnostic did not replace the fleet's failure once, or moved the first failure";
val _ = assert (HolbuildStatus.failure_brief diagnostic =
                "proof failed on a remote worker while building BTheory: theorem b_thm (line 4): " ^
                "Exception raised at boolLib.store_thm_at: no solution found (full diagnostic above)")
  "brief failure line";

(* A non-proof worker failure keeps its kind in both report message forms. *)
fun failed_kind theory kind =
  "{\"input_key\":\"k-" ^ theory ^ "\",\"theory\":\"pkg:" ^ theory ^
  "\",\"state\":\"failed\",\"attempts\":1,\"last_failure\":\"" ^ kind ^ "\"}";
val _ = reset ();
val _ = reset_failures ();
val _ = observe_failure
          ("MemoryTheory", "MemoryTheory failed on a remote worker: memory");
val _ = assert (failures () =
                  ["{\"theory\":\"MemoryTheory\",\"kind\":\"memory\",\"error\":" ^
                   "\"MemoryTheory failed on a remote worker: memory\"}"])
  "remote worker kind was not retained in the summary";
val _ = reset ();
val _ = reset_failures ();
val _ = observe_failure
          ("MissingLogTheory", "could not fetch the failed theory's build log: MissingLogTheory (publish)");
val _ = assert (failures () =
                  ["{\"theory\":\"MissingLogTheory\",\"kind\":\"publish\",\"error\":" ^
                   "\"could not fetch the failed theory's build log: MissingLogTheory (publish)\"}"])
  "missing-log worker kind was not retained in the summary";
val _ = reset ();
val _ = reset_failures ();
val _ = observe (failed_kind "UnknownDiagnosticTheory" "memory");
val _ = observe_failure
          ("UnknownDiagnosticTheory", "unrecognized diagnostic");
val _ = assert (failures () =
                  ["{\"theory\":\"UnknownDiagnosticTheory\",\"kind\":\"memory\",\"error\":\"unrecognized diagnostic\"}"])
  "an unknown diagnostic downgraded the fleet failure kind";
val _ = List.app (fn i => observe (failed ("T" ^ Int.toString i ^ "Theory"))) (List.tabulate (30, fn i => i));
val _ = assert (length (failures ()) = HolbuildCommandSummary.max_failures) "failures not capped";

(* An inline log, up to 128 KiB of hex, is read whole but not kept in the
   summary; the other fields are. *)
val long_log = CharVector.tabulate (131072, fn i => String.sub ("0123456789abcdef", i mod 16));
val failed_inline =
  "{\"input_key\": \"key\", \"state\": \"failed\", \"attempts\": 1, \"last_failure\": \"proof\", " ^
  "\"log_sha256\": \"" ^ String.implode (List.tabulate (64, fn _ => #"a")) ^ "\", " ^
  "\"timings\": {\"wall\": 7}, \"log_inline\": \"" ^ long_log ^ "\", \"theory\": \"pkg:T\\\"x\"}";
val _ = assert (HolbuildRemoteExec.json_string_field "log_inline" failed_inline = SOME long_log andalso
                HolbuildRemoteExec.json_string_field "theory" failed_inline = SOME "pkg:T\"x")
  "a long or escaped field was not read whole";
val _ = reset ();
val _ = observe failed_inline;
val kept = map #2 (Binarymap.listItems (!HolbuildCommandSummary.actions));
val _ = assert (List.all (fn line => not (Option.isSome (HolbuildStatus.find_substring long_log line))) kept andalso
                List.exists (fn line => Option.isSome (HolbuildStatus.find_substring "\"timings\": {\"wall\": 7}" line))
                  kept)
  "kept the inline log or dropped its timings";

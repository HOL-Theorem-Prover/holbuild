use "sml/holbuild-script.sml";

val coordinator = valOf (OS.Process.getEnv "HOLBUILD_CANCEL_TEST_URL");
val state_dir = valOf (OS.Process.getEnv "HOLBUILD_CANCEL_TEST_STATE");
val path = "/v1/batches/cancel-busy/events";
val slots = 64;

val () = HolbuildRemoteCacheConfig.set_url coordinator;
val () = HolbuildRemoteCacheConfig.setup_client ();
val () = if HolbuildRemoteCacheConfig.uses_libcurl () then () else raise Fail "libcurl required";

fun hold_slot () =
  ignore (HolbuildHttp.get_with_headers NONE {url = coordinator ^ path, dst = "/dev/null", headers = [], timeout = 60});
val () = List.app (fn () => ignore (Thread.fork (hold_slot, []))) (List.tabulate (slots, fn _ => ()));

fun wait_for_pool () =
  let
    val requests = String.tokens (fn c => c = #"\n") (HolbuildFileUtil.read_text (state_dir ^ "/requests.log"))
  in
    if length (List.filter (fn line => line = "GET " ^ path ^ " -") requests) = slots then ()
    else (OS.Process.sleep (Time.fromMilliseconds 10); wait_for_pool ())
  end;
val () = wait_for_pool ();
val () = print "All libcurl slots are busy\n";
val () = HolbuildRemoteExec.register coordinator "cancel-busy";
val () = HolbuildRemoteExec.cancel_followed ();
val () = OS.Process.exit OS.Process.success;

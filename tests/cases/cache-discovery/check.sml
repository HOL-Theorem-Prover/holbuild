val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";
structure D = HolbuildCacheDiscovery;
structure RC = HolbuildRemoteCache;
fun assert message ok = if ok then () else raise Fail message;
val dir = valOf (OS.Process.getEnv "DISCOVERY_DIR");
val defaults = ["https://ci:password@a.example", "https://ci:password@b.example"];
(* Discovered members must resolve here; permanent ones are kept even when they don't. *)
val identities = ["https://a.example", "https://b.example"] @
  map (fn port => "https://localhost:" ^ port) ["4403", "4404", "4405", "4406"];
val header = "holbuild-cache-members-v1\n";
val snapshot = header ^ String.concatWith "\n" identities ^ "\n";
val _ = HolbuildFileUtil.write_text (dir ^ "/body") snapshot;
val nodes = D.urls defaults;
val _ = assert "discovered all six members" (length nodes = 6);
val _ = assert "credentials come from local config" (List.all (String.isSubstring "ci:password@") nodes);
val _ = assert "one snapshot per thirty seconds" (D.urls defaults = nodes andalso
  HolbuildFileUtil.read_text (dir ^ "/requests") = "Bearer fixture-token\n");
val _ = assert "reject a new credential recipient"
  ((ignore (D.parse defaults (D.allowed defaults) (snapshot ^ "https://attacker.example\n")); false)
   handle D.Error _ => true);
val _ = assert "reject API credentials"
  ((ignore (D.parse defaults (D.allowed defaults) (header ^ String.concatWith "\n" nodes)); false)
   handle D.Error _ => true);
val _ = assert "reject missing permanent member"
  ((ignore (D.parse defaults (D.allowed defaults) (header ^ String.concatWith "\n" (tl identities))); false)
   handle D.Error _ => true);
fun refused f = (ignore (f ()); false) handle D.Error _ => true;
val _ = assert "credentials never reach a plain-HTTP endpoint"
  (refused (fn () => D.check_plain_http defaults "http://g.example"));
val plain = ["http://a.example"];
val _ = assert "a credential-free pool may use plain HTTP"
  (D.check_plain_http plain "http://g.example" = "http://g.example");
val _ = HolbuildRemoteCacheConfig.set_local_curl_config (SOME (dir ^ "/cache.curl"));
val _ = assert "a cache curl config counts as credentials"
  (refused (fn () => D.check_plain_http plain "http://g.example") andalso refused (fn () => D.allowed plain));
val _ = HolbuildRemoteCacheConfig.set_local_curl_config NONE;
val _ = assert "plain-HTTP permanent nodes with credentials disable discovery"
  (refused (fn () => D.allowed ["http://ci:password@a.example"]));
(* Drive normal cache operations with a transport that records which
   discovered nodes were asked. *)
val asked = ref ([] : string list);
val asked_mutex = Mutex.mutex ();
val answer = ref (fn (_ : string) => HolbuildHttp.Response 404);
val body = ref "";
fun respond url =
  let
    val _ = Mutex.lock asked_mutex
    val _ = asked := url :: !asked
    val _ = Mutex.unlock asked_mutex
  in (!answer) url end;
structure HolbuildRemoteCacheConfig =
struct
  open HolbuildRemoteCacheConfig
  fun uses_libcurl () = true
end;
structure HolbuildHttp =
struct
  open HolbuildHttp
  fun head {url, headers, timeout} = respond url
  fun get_with_headers {url, dst, headers, timeout} =
    let val result = respond url
    in if result = Response 200 then HolbuildFileUtil.write_text dst (!body) else (); result end
  fun put {url, src, headers, timeout} = respond url
end;
use "sml/cache/remote_cache.sml";
structure RC = HolbuildRemoteCache;
val cache = RC.remote (String.concatWith "," defaults);
val key = "join-window";
val ranked = RC.action_urls cache key;
val former = List.last ranked;
val _ = body := RC.action_metadata cache key "present";
fun ask with_answer operation =
  (asked := []; answer := with_answer; operation ());
fun reader url = HolbuildHttp.Response (if url = former then 200 else 404);
fun get () = RC.get_action cache key;
fun put () = RC.publish_action cache {key = key, text = "present"};
val _ = assert "an optional read asks one node"
  (ask reader get = NONE andalso length (!asked) = 1);
val _ = assert "required reads reach a node below rank two"
  (ask reader (fn () => RC.required get) = SOME "present" andalso length (!asked) = 7);
val digest = RC.remote_action_key key;
fun head_reader url = reader (String.substring (url, 0, size url - size digest - 5) ^ "/ac/" ^ digest);
val _ = assert "a required HEAD reaches a node below rank two"
  (ask head_reader (fn () => RC.required (fn () => RC.blob_confirmed cache digest)) andalso length (!asked) = 6);
val _ = assert "writes retain two-node bound"
  (ask (fn _ => HolbuildHttp.Response 503) put <> HolbuildCacheBackend.Published andalso length (!asked) = 2);
val no_answer = HolbuildHttp.Failed "Couldn't resolve host name";
fun unresolved url = if url = List.nth (ranked, 2) then HolbuildHttp.Response 201 else no_answer;
val _ = assert "writes pass nodes that never answered"
  (ask unresolved put = HolbuildCacheBackend.Published andalso length (!asked) = 3);
fun answered url = if url = hd ranked then no_answer else HolbuildHttp.Response 503;
val _ = assert "writes stop at two nodes once one answered"
  (ask answered put <> HolbuildCacheBackend.Published andalso length (!asked) = 2);
fun missing _ = HolbuildHttp.Response 404;
val _ = assert "a required miss asks every node"
  (ask missing (fn () => RC.required get) = NONE andalso length (!asked) = 6);
fun two_retired url =
  HolbuildHttp.Response (if url = former then 200 else if url = List.nth (ranked, 2) then 404 else 503);
val _ = assert "optional readers go past drained listeners to the first 404"
  (ask two_retired get = NONE andalso length (!asked) = 3);
val _ = assert "stale readers bypass concurrent drained listeners on transport errors"
  (ask two_retired (fn () => RC.required get) = SOME "present" andalso length (!asked) = 6);
val _ = D.attempted := Time.zeroTime;
val _ = HolbuildFileUtil.write_text (dir ^ "/body") "invalid";
val _ = assert "bad snapshot retains last complete ring" (D.urls defaults = nodes);
val _ = D.succeeded := Time.- (Time.now (), Time.fromSeconds 61);
val _ = assert "stale discovery falls back to permanent pair" (D.urls defaults = defaults);
val _ = D.attempted := Time.zeroTime;
val _ = HolbuildFileUtil.write_text (dir ^ "/body") snapshot;
val _ = assert "recovery from permanent fallback restores the ring" (D.urls defaults = nodes);
val _ = D.attempted := Time.zeroTime;
val _ = HolbuildFileUtil.write_text (dir ^ "/body") (header ^ String.concatWith "\n" (List.take (identities, 2)));
val _ = assert "scale-in withdraws burst members" (D.urls defaults = defaults);
val _ = D.attempted := Time.zeroTime;
val _ = HolbuildFileUtil.write_text (dir ^ "/body") (snapshot ^ "https://g.invalid\n");
val _ = assert "a member whose name does not resolve is left out" (D.urls defaults = nodes);
val _ = print "cache discovery passed\n";

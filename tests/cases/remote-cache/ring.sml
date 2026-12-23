val root = valOf (OS.Process.getEnv "HOLBUILD_ROOT");
val _ = OS.FileSys.chDir root;
use "sml/holbuild-script.sml";
structure RC = HolbuildRemoteCache;
structure CB = HolbuildCacheBackend;
structure Stats = HolbuildCacheRequestStats;
fun env name = valOf (OS.Process.getEnv name);
val dir = env "RING_DIR";
val one = env "RING_ONE";
val two = env "RING_TWO";
val three = env "RING_THREE";
val four = env "RING_FOUR";
fun assert message ok = if ok then () else raise Fail message;
val _ =
  let
    val caller = Thread.self ()
    fun check () =
      (assert "cache scope checked on a worker thread" (not (Thread.equal (caller, Thread.self ())));
       assert "worker inherits required cache reads" (RC.reads_required ());
       assert "worker inherits cache revalidation" (RC.reads_revalidate ()))
  in
    RC.required (fn () => RC.revalidating (fn () =>
      HolbuildBuildExecProofSetup.parallel_all 2 check [(), ()]))
  end;
val cache = RC.remote (one ^ "///, " ^ two ^ "/ " ^ one);
val reversed = RC.remote (two ^ "," ^ one);
val _ = assert "normalize ring" (RC.base_url cache = one ^ "," ^ two);
fun authenticated url = "http://user:pass@" ^ String.extract (url, 7, NONE);
val auth_cache = RC.remote (authenticated one ^ "," ^ authenticated two ^ "," ^ one);
val _ = assert "identity deduplicates credentials" (RC.base_url auth_cache = authenticated one ^ "," ^ authenticated two);
val _ = assert "IPv6 and path userinfo"
  (HolbuildRemoteCacheConfig.node_identity "http://user:p@ss@[::1]:8080/path@name" = "http://[::1]:8080/path@name");
val _ = assert "query userinfo remains outside authority"
  (HolbuildRemoteCacheConfig.node_identity "http://host?name@value" = "http://host?name@value");
val _ = HolbuildRemoteCacheConfig.set_url (RC.base_url cache);
val _ = if env "RING_TRANSPORT" = "libcurl" then HolbuildRemoteCacheConfig.setup_client () else ();
val _ = assert "requested HTTP transport"
  (HolbuildRemoteCacheConfig.uses_libcurl () = (env "RING_TRANSPORT" = "libcurl"));
val _ = RC.fail_closed := true;
fun node_dir node =
  dir ^ (if node = one then "/one" else if node = two then "/two" else if node = three then "/three" else "/four");
fun control node name = node_dir node ^ "/control/" ^ name;
fun stored node kind digest = node_dir node ^ "/store/" ^ kind ^ "/" ^ digest;
fun put node name text = RC.write_text (control node name) text;
fun clear node name = HolbuildFileUtil.remove_file (control node name);
val src = dir ^ "/source";
val dst = dir ^ "/download";
fun fetch remote digest = RC.fetch_unlisted_blob remote {hash = digest, dst = dst};
fun publish remote digest = RC.put_blob remote {hash = digest, src = src};

fun check_cancelled_upload () =
  let
    val text = "held upload with a cancellable owner"
    val digest = HolbuildHash.string_sha256 text
    val [primary, backup] = RC.ranked_urls cache digest
    val _ = RC.write_text src text
    val _ = clear primary "cas-put-release"
    val _ = put primary "cas-put-key" digest
    val _ = put primary "cas-put-enable" ""
    val _ = put primary ("cas-put-status-" ^ digest) "503"
    val thread = Thread.fork (fn () =>
      HolbuildProcessGroup.with_cancellation_token (fn _ =>
        ignore (publish cache digest) handle RC.Unavailable _ => ()), [])
    fun wait seconds ready =
      let
        val deadline = Time.+ (Time.now (), Time.fromSeconds seconds)
        fun poll () = ready () orelse
          (Time.< (Time.now (), deadline) andalso (OS.Process.sleep (Time.fromMilliseconds 10); poll ()))
      in poll () end
    fun finished () = not (Thread.isActive thread)
    val count = control primary "cas-put-count"
    val started = wait 8 (fn () =>
      HolbuildFileUtil.path_exists count andalso HolbuildFileUtil.read_text count = "1")
    val held = not (HolbuildFileUtil.path_exists (control primary "cas-put-release"))
    val _ = HolbuildProcessGroup.kill_thread_children thread
    val stopped = env "RING_TRANSPORT" <> "cli" orelse wait 3 finished
    val _ = put primary "cas-put-release" ""
    val _ = assert "the PUT reached the cache gate" started
    val _ = assert "the cache held the PUT until cancellation" held
    val _ = assert "the cancelled CLI PUT stopped before release" stopped
    val _ = assert "the cancelled upload returned" (wait 5 finished)
    val _ = assert "the cancelled PUT reached the backup" (not (HolbuildFileUtil.path_exists (stored backup "cas" digest)))
    val _ = List.app (clear primary) ["cas-put-enable", "cas-put-count", "cas-put-key", "cas-put-status-" ^ digest]
  in () end;
val _ = check_cancelled_upload ();

(* Expectations come from Python's hashlib against actual node URLs. *)
val vectors = String.tokens (fn c => c = #"\n") (HolbuildFileUtil.read_text (dir ^ "/vectors"));
fun check_vector line =
  let
    val [digest, primary, backup] = String.tokens Char.isSpace line
    val _ = assert "SML/Python ranking agrees" (RC.ranked_urls cache digest = [primary, backup])
    val _ = assert "credentials do not change rankings"
      (RC.ranked_urls auth_cache digest = map authenticated [primary, backup])
    val _ = assert "order independent" (RC.ranked_urls reversed digest = [primary, backup])
    val _ = RC.write_text src digest
    (* curl PUT takes arbitrary digest paths; publish a real digest below. *)
    val _ = assert "CAS primary PUT"
      (RC.curl_put_urls [] {urls = RC.cas_urls cache digest, src = src} = CB.Published)
    val _ = assert "CAS sharding" (HolbuildFileUtil.path_exists (stored primary "cas" digest) andalso
                                  not (HolbuildFileUtil.path_exists (stored backup "cas" digest)))
    val _ = assert "AC primary PUT"
      (RC.publish_action_metadata cache digest (RC.metadata_text digest []) = CB.Published)
    val ac = RC.remote_action_key digest
    val owner = hd (RC.ranked_urls cache ac)
    val _ = assert "AC sharding" (HolbuildFileUtil.path_exists (stored owner "ac" ac))
  in () end;
val _ = List.app check_vector vectors;

val text = "ring payload";
val digest = HolbuildHash.string_sha256 text;
val [primary, backup] = RC.ranked_urls cache digest;
val _ = RC.write_text src text;
val _ = RC.write_text (stored backup "cas" digest) text;
val _ = put backup "authorization" "Basic dXNlcjpwYXNz";
val _ = assert "request keeps inline credentials" (RC.required (fn () => fetch auth_cache digest) = CB.Hit);
val _ = clear backup "authorization";
val _ = assert "an optional GET ends at the primary's 404" (fetch cache digest = CB.Miss);
val _ = assert "an optional HEAD ends at the primary's 404" (not (RC.blob_present cache digest));
val _ = assert "GET 404 handoff" (RC.required (fn () => fetch cache digest) = CB.Hit andalso HolbuildFileUtil.read_text dst = text);
val _ = assert "HEAD 404 handoff"
  (RC.required (fn () => RC.blob_present cache digest));
(* blob_probe asks each node to check its store: only a 404 the answering
   node marks says the store lost the blob. *)
val _ = assert "a probe's unmarked 404" (RC.blob_probe cache digest = RC.BlobUnknown);
val _ = put primary ("cas-head-redirect-" ^ digest) "";
val _ = assert "a redirect's mark doesn't mark the 404 after it" (RC.blob_probe cache digest = RC.BlobUnknown);
val _ = clear primary ("cas-head-redirect-" ^ digest);
val _ = put primary "refresh-checks" "";
val _ = assert "a probe's marked 404" (RC.blob_probe cache digest = RC.BlobMissing);
val _ = put primary ("cas-head-status-" ^ digest) "503";
val _ = assert "a probe past a failed check" (RC.blob_probe cache digest = RC.BlobPresent);
val _ = put backup "refresh-checks" "";
val _ = HolbuildFileUtil.remove_file (stored backup "cas" digest);
val _ = assert "a probe's marked 404 past a failed check" (RC.blob_probe cache digest = RC.BlobMissing);
val _ = clear primary ("cas-head-status-" ^ digest);
val _ = RC.write_text (stored primary "cas" digest) text;
val _ = assert "a probe's 200" (RC.blob_probe cache digest = RC.BlobPresent);
val _ = HolbuildFileUtil.remove_file (stored primary "cas" digest);
val _ = RC.write_text (stored backup "cas" digest) text;
val _ = clear primary "refresh-checks";
val _ = clear backup "refresh-checks";
val key = "handoff-action";
val ac = RC.remote_action_key key;
val [ac_primary, ac_backup] = RC.ranked_urls cache ac;
val _ = RC.write_text (stored ac_backup "ac" ac) (RC.metadata_text text []);
val _ = assert "AC GET 404 handoff" (RC.required (fn () => RC.get_action cache key) = SOME text);
fun transient_case code =
  (put primary "get-status" code;
   put primary "head-status" code;
   put primary "cas-put-status" code;
   assert "GET transient fallback" (fetch cache digest = CB.Hit);
   assert "HEAD transient fallback" (RC.blob_present cache digest);
   assert "PUT transient fallback" (publish cache digest = CB.Published);
   clear primary "get-status"; clear primary "head-status"; clear primary "cas-put-status";
   put ac_primary "get-status" code; put ac_primary "ac-put-status" code;
   assert "AC GET transient fallback" (RC.get_action cache key = SOME text);
   assert "AC PUT transient fallback" (RC.publish_action_metadata cache key (RC.metadata_text text []) = CB.Published);
   clear ac_primary "get-status"; clear ac_primary "ac-put-status");
val _ = List.app transient_case ["503", "429"];
val _ = put primary "get-status" "401";
val _ = assert "authorization error is not retried"
  (case fetch cache digest of CB.Corrupt _ => true | _ => false);
val _ = clear primary "get-status";
val _ = HolbuildFileUtil.remove_file (stored backup "cas" digest);
val _ = assert "both missing" (fetch cache digest = CB.Miss);
fun unavailable f = (ignore (f ()); false) handle RC.Unavailable _ => true;
val _ = put primary "get-status" "503";
val _ = assert "transient plus missing is a miss" (fetch cache digest = CB.Miss);
val _ = assert "a required read of transient plus missing is unavailable"
  (unavailable (fn () => RC.required (fn () => fetch cache digest)));
val _ = assert "a required read ends with its thread" (fetch cache digest = CB.Miss);
val _ = put backup "get-status" "503";
val _ = assert "both transient reports backup"
  ((ignore (fetch auth_cache digest); false)
   handle RC.Unavailable message =>
     String.isSubstring (RC.redact_userinfo (authenticated backup) ^ "/cas/" ^ digest) message andalso
     not (String.isSubstring "user:pass" message));
val _ = clear primary "get-status";
val _ = assert "missing plus transient is a miss" (fetch cache digest = CB.Miss);
val _ = assert "a required read of missing plus transient is unavailable"
  (unavailable (fn () => RC.required (fn () => fetch cache digest)));
val _ = put backup "get-status" "403";
val _ = assert "an optional read never asks the backup after a 404" (fetch auth_cache digest = CB.Miss);
val _ = assert "backup authorization failure overrides miss and names backup"
  (case RC.required (fn () => fetch auth_cache digest) of
       CB.Corrupt message => String.isSubstring (RC.redact_userinfo (authenticated backup) ^ "/cas/" ^ digest) message andalso
                             not (String.isSubstring "user:pass" message)
     | _ => false);
val _ = clear backup "get-status";
val _ = put primary "head-status" "503";
val _ = assert "HEAD transient plus missing" (not (RC.blob_present cache digest));
val _ = clear primary "head-status";
val _ = put backup "head-status" "503";
val _ = assert "HEAD missing plus transient" (not (RC.blob_present cache digest));
val _ = clear backup "head-status";

val down = "http://127.0.0.1:1";
val degraded = RC.remote (down ^ "," ^ one);
fun down_digest i =
  let val text = "down " ^ Int.toString i
      val hash = HolbuildHash.string_sha256 text
  in if hd (RC.ranked_urls degraded hash) = down then (text, hash) else down_digest (i + 1) end;
val (down_text, down_hash) = down_digest 0;
val _ = RC.write_text src down_text;
(* More than three successful failovers must not trip the transport breaker. *)
val _ = List.app (fn _ => assert "PUT down-primary fallback" (publish degraded down_hash = CB.Published)) [1,2,3,4];
val _ = assert "GET down-primary fallback" (fetch degraded down_hash = CB.Hit andalso HolbuildFileUtil.read_text dst = down_text);
val _ = assert "HEAD down-primary fallback" (RC.blob_present degraded down_hash);
val _ = assert "healthy backup keeps ring enabled" (not (RC.disabled ()));

val replicas = RC.remote (one ^ "," ^ two ^ "," ^ three);
val theory_key = "replica-timeout-contract";
val theory_ac = RC.remote_action_key theory_key;
val [first, second, third] = RC.ranked_urls replicas theory_ac;
fun theory_manifest timeout =
  String.concatWith "\n"
    ["holbuild-cache-action-v4", "input_key=" ^ theory_key, "kind=theory",
     "proof-timeout=" ^ timeout, "load-metadata-v1",
     "blob sig " ^ digest, "blob sml " ^ digest, "blob dat " ^ digest, ""];
val blob = {sha256 = digest, size = Int.toString (size text)};
fun seed node manifest = RC.write_text (stored node "ac" theory_ac) (RC.metadata_text manifest [blob]);
fun manifest_at node = #manifest (RC.metadata_manifest (HolbuildFileUtil.read_text (stored node "ac" theory_ac)));
fun timed manifest = HolbuildBuildExecTheoryCache.manifest_timeout_satisfies false (SOME 10.0) manifest;
val _ = RC.write_text (stored first "ac" theory_ac) "incomplete action metadata";
val _ = seed second (theory_manifest "10.0");
val _ = assert "an unreadable entry does not hide a readable replica"
  (RC.get_action replicas theory_key = SOME (theory_manifest "10.0"));
fun cancelled read =
  HolbuildProcessGroup.with_cancellation_token (fn token => (token := true; SOME (read ())))
  handle Thread.Interrupt => NONE;
val _ = assert "a cancelled read is not a miss"
  (cancelled (fn () => RC.get_action replicas theory_key) <> SOME NONE);
val _ = assert "a cancelled probe is not an unreadable entry"
  (case cancelled (fn () => RC.probe_action replicas theory_key) of SOME RC.ActionUnreadable => false | _ => true);
val _ = HolbuildFileUtil.remove_file (stored second "ac" theory_ac);
val _ = clear first "no-cache-gets";
val _ = assert "an entry unreadable everywhere is a miss" (RC.get_action replicas theory_key = NONE);
val _ = assert "an entry unreadable everywhere is revalidated once"
  (HolbuildFileUtil.read_text (control first "no-cache-gets") = theory_ac ^ "\n");
val _ = seed first (theory_manifest "none");
val _ = seed second (theory_manifest "none");
val _ = seed third (theory_manifest "10.0");
val _ = assert "two weak replicas do not hide a strict third"
  (RC.get_action_using timed replicas theory_key = SOME (theory_manifest "10.0"));
val _ = HolbuildFileUtil.remove_file (stored first "ac" theory_ac);
val _ = HolbuildFileUtil.remove_file (stored second "ac" theory_ac);
val _ = assert "an optional miss ends at the first node" (RC.get_action replicas theory_key = NONE);
val _ = assert "a required miss walks the whole ring"
  (RC.required (fn () => RC.get_action replicas theory_key) = SOME (theory_manifest "10.0"));
val _ = HolbuildFileUtil.remove_file (stored third "ac" theory_ac);
val _ = assert "missing everywhere is a miss" (RC.get_action replicas theory_key = NONE);

(* Past two 404s a read probes the rest of the ring with HEAD, then GETs
   only from the nodes whose probe found the entry, in rank order. *)
val quad = RC.remote (String.concatWith "," [one, two, three, four]);
fun requests node =
  String.tokens (fn c => c = #"\n") (HolbuildFileUtil.read_text (node_dir node ^ "/state/requests.log"));
fun asked_during f =
  let
    val nodes = RC.ranked_urls quad theory_ac
    val before = map (length o requests) nodes
    val result = f ()
  in
    (result, ListPair.map (fn (node, n) =>
       List.mapPartial (fn line => case String.tokens Char.isSpace line of
                                       [method, path] => if String.isSuffix theory_ac path then SOME method else NONE
                                     | _ => NONE)
                       (List.drop (requests node, n))) (nodes, before))
  end;
val [q1, _, q3, q4] = RC.ranked_urls quad theory_ac;
fun required f = RC.required f;
(* An optional read ends at the first plain 404: every node serves what the
   shared backing store holds, so it misses only an entry another node took
   moments ago.  A required read still walks the ring. *)
val _ = seed q4 (theory_manifest "10.0");
val _ = assert "an optional miss asks one node"
  (asked_during (fn () => RC.get_action quad theory_key) = (NONE, [["GET"], [], [], []]));
val _ = assert "a required read finds an entry only the last node holds"
  (asked_during (fn () => required (fn () => RC.get_action quad theory_key)) =
   (SOME (theory_manifest "10.0"), [["GET"], ["GET"], ["HEAD"], ["HEAD", "GET"]]));
val _ = seed q3 (theory_manifest "none");
val _ = assert "probes pass a weaker copy over for a stronger later one"
  (asked_during (fn () => required (fn () => RC.get_action_using timed quad theory_key)) =
   (SOME (theory_manifest "10.0"), [["GET"], ["GET"], ["HEAD", "GET"], ["HEAD", "GET"]]));
val _ = HolbuildFileUtil.remove_file (stored q3 "ac" theory_ac);
val _ = seed q1 (theory_manifest "none");
val _ = assert "an optional read past a weaker copy looks on for a stronger one"
  (asked_during (fn () => RC.get_action_using timed quad theory_key) =
   (SOME (theory_manifest "10.0"), [["GET"], ["GET"], ["GET"], ["HEAD", "GET"]]));
val _ = HolbuildFileUtil.remove_file (stored q1 "ac" theory_ac);
(* A client restoring what a remote batch reported done reads it as
   required, on whichever thread copies it. *)
val local_root = dir ^ "/local-cache";
val _ = List.app (fn node => RC.write_text (stored node "cas" digest) text) (RC.ranked_urls quad digest);
fun copy () = HolbuildBuildExecTheoryCache.copy_remote_cache_entry local_root (RC.base_url quad) theory_key;
val _ = assert "a client reads a key no batch reported done as optional"
  (asked_during copy = (false, [["GET"], [], [], []]));
(* The blobs a found entry names are read as required, as the entry can
   reach the store before them. *)
val _ = seed q1 (theory_manifest "10.0");
val _ = List.app (fn node => HolbuildFileUtil.remove_file (stored node "cas" digest)) (List.take (RC.ranked_urls quad digest, 3));
val _ = assert "a client restores an entry whose blob only the last node holds"
  (HolbuildBuildExecTheoryCache.copy_remote_cache_entry (dir ^ "/local-cache-2") (RC.base_url quad) theory_key andalso
   HolbuildCache.get_action (dir ^ "/local-cache-2") theory_key = SOME (theory_manifest "10.0"));
val _ = HolbuildFileUtil.remove_file (stored q1 "ac" theory_ac);
val _ = List.app (fn node => RC.write_text (stored node "cas" digest) text) (RC.ranked_urls quad digest);
val _ = HolbuildBuildExecTheoryCache.expect_remote_entry theory_key;
val _ = assert "a client reads a key a batch reported done as required"
  (#1 (asked_during copy) andalso
   HolbuildCache.get_action local_root theory_key = SOME (theory_manifest "10.0"));
(* A shared-checkpoint blob is read as required: the manifest naming it can
   reach the store before the blob does. *)
val blob_nodes = RC.ranked_urls quad digest;
val _ = List.app (fn node => HolbuildFileUtil.remove_file (stored node "cas" digest)) (List.take (blob_nodes, 3));
val placed = dir ^ "/placed-blob";
val _ = HolbuildBuildExecSharedCheckpoints.place_shared_blob quad (dir ^ "/shared-store") "family"
          {sha = digest, dst = placed, save = false};
val _ = assert "a shared blob only the last node holds is placed" (HolbuildFileUtil.read_text placed = text);
val _ = HolbuildFileUtil.remove_file (stored q4 "ac" theory_ac);
val stats = Stats.create ();
fun stat name = Option.map #2 (List.find (fn (field, _) => field = name) (Stats.fields stats));
val _ = assert "missing local blobs add no hash time"
  (Stats.phase (SOME stats) Stats.Install (fn () =>
     List.all (fn _ => not (HolbuildCache.verify_blob (dir ^ "/empty-cache") digest))
              (List.tabulate (64, fn i => i))) andalso
   stat "cacheinstallhashus" = NONE);
val _ = assert "a required miss asks two nodes, then probes the rest"
  (asked_during (fn () => Stats.phase (SOME stats) Stats.Walk (fn () =>
     required (fn () => RC.get_action quad theory_key))) =
   (NONE, [["GET"], ["GET"], ["HEAD"], ["HEAD"]]));
val _ = assert "every miss and replica probe is attributed to the walk"
  (stat "cachewalkmanifestmissn" = SOME 4 andalso stat "cachewalkmanifestreplican" = SOME 3);
val _ = put q1 "get-status" "503";
val _ = RC.fail_closed := false;
val _ = Stats.phase (SOME stats) Stats.Install (fn () => RC.get_action (RC.remote q1) theory_key);
val _ = RC.fail_closed := true;
val _ = assert "a retry shares the outcome totals and is also counted separately"
  (stat "cacheinstallmanifestservern" = SOME 2 andalso stat "cacheinstallmanifestretryn" = SOME 1);
val _ = assert "an optional read goes past a failed node to the next one's 404"
  (asked_during (fn () => RC.get_action quad theory_key) = (NONE, [["GET"], ["GET"], [], []]));
val _ = clear q1 "get-status";
val _ = put q3 "head-status" "503";
val _ = assert "a required read with a probe's 503 beside 404s is unavailable"
  (unavailable (fn () => required (fn () => RC.get_action quad theory_key)));
val _ = seed q4 (theory_manifest "10.0");
val _ = assert "a probe's 503 does not hide a later hit"
  (#1 (asked_during (fn () => required (fn () => RC.get_action quad theory_key))) = SOME (theory_manifest "10.0"));
val _ = clear q3 "head-status";
val _ = HolbuildFileUtil.remove_file (stored q4 "ac" theory_ac);

(* A preferred node takes writes and is read first; the rest keep rendezvous order. *)
val _ = HolbuildRemoteCacheConfig.set_preferred_urls (authenticated third);
val _ = assert "preferred node ranks first"
  (RC.ranked_urls replicas theory_ac = [third, first, second]);
val preferred_text = "written near";
val preferred_hash = HolbuildHash.string_sha256 preferred_text;
val _ = RC.write_text src preferred_text;
val _ = assert "PUT goes to the preferred node"
  (publish replicas preferred_hash = CB.Published andalso
   HolbuildFileUtil.path_exists (stored third "cas" preferred_hash) andalso
   not (HolbuildFileUtil.path_exists (stored first "cas" preferred_hash)) andalso
   not (HolbuildFileUtil.path_exists (stored second "cas" preferred_hash)));
val _ = HolbuildRemoteCacheConfig.set_preferred_urls (authenticated first ^ "," ^ authenticated second);
val _ = assert "an optional reader preferring other nodes misses a fresh write"
  (fetch replicas preferred_hash = CB.Miss);
val _ = assert "a required reader preferring other nodes still finds it"
  (RC.required (fn () => fetch replicas preferred_hash) = CB.Hit andalso HolbuildFileUtil.read_text dst = preferred_text);
val _ = HolbuildRemoteCacheConfig.set_preferred_urls "";
val _ = assert "no preference keeps rendezvous order"
  (RC.ranked_urls replicas theory_ac = [first, second, third]);

val _ = seed first (theory_manifest "10.0");
val _ = seed second (theory_manifest "none");
val _ = seed third (theory_manifest "2.5");
val _ = RC.remember_blob replicas blob;
fun publish_timed () = HolbuildBuildExecTheoryCache.put_remote_theory_action replicas CB.PutIfAbsentOrSame
  {key = theory_key, text = theory_manifest "10.0"};
val _ = assert "strict primary repairs weaker secondary" (publish_timed () = CB.AlreadyPresent);
val _ = assert "weak secondary strengthened" (manifest_at second = theory_manifest "10.0");
val _ = assert "stronger secondary preserved" (manifest_at third = theory_manifest "2.5");
val _ = HolbuildFileUtil.remove_file (stored second "ac" theory_ac);
val _ = publish_timed ();
val _ = assert "repair does not replicate absent entries" (not (HolbuildFileUtil.path_exists (stored second "ac" theory_ac)));
val different = theory_manifest "none" ^ "parent different\n";
val _ = seed second different;
val _ = assert "conflicting secondary does not fail primary" (publish_timed () = CB.AlreadyPresent);
val _ = assert "different secondary untouched" (manifest_at second = different);
val _ = seed second (theory_manifest "none");
val _ = put second "get-status" "503";
val _ = List.app (fn _ => assert "secondary outage does not fail publication" (publish_timed () = CB.AlreadyPresent)) [1,2,3,4];
val _ = clear second "get-status";
val _ = assert "secondary outages do not trip primary breaker" (not (RC.disabled ()));
val _ = assert "unavailable secondary untouched" (manifest_at second = theory_manifest "none");
val _ = put second "ac-put-status" "503";
val _ = assert "failed secondary repair does not fail primary" (publish_timed () = CB.AlreadyPresent);
val _ = clear second "ac-put-status";
val _ = assert "failed secondary repair leaves resident intact" (manifest_at second = theory_manifest "none");
val _ = seed second "malformed manifest";
val _ = assert "malformed secondary does not fail primary" (publish_timed () = CB.AlreadyPresent);
val _ = assert "malformed secondary untouched" (manifest_at second = "malformed manifest");

(* A worker's entry records the parents the cache holds, so a replica that
   differs from it only in the .dat is the same entry: a weaker one is
   repaired on every node, a stronger one stays.  A client's .dat may record
   parents it built itself, so a client never puts it over another. *)
val other_dat_text = "other dat";
val other_dat = HolbuildHash.string_sha256 other_dat_text;
val _ = RC.remember_blob replicas {sha256 = other_dat, size = Int.toString (size other_dat_text)};
fun other_dat_manifest timeout =
  String.concatWith "\n"
    ["holbuild-cache-action-v4", "input_key=" ^ theory_key, "kind=theory",
     "proof-timeout=" ^ timeout, "load-metadata-v1",
     "blob sig " ^ digest, "blob sml " ^ digest, "blob dat " ^ other_dat, ""];
fun publish_worker () =
  #1 (HolbuildBuildExecTheoryCache.publish_theory_action true replicas (RC.get_action replicas theory_key)
        {key = theory_key, text = theory_manifest "10.0"});
val _ = seed first (theory_manifest "10.0");
val _ = seed second (other_dat_manifest "none");
val _ = seed third (other_dat_manifest "2.5");
val _ = assert "a client leaves a weaker replica with another .dat"
  (publish_timed () = CB.AlreadyPresent andalso manifest_at second = other_dat_manifest "none");
val _ = assert "a worker repairs a weaker replica with another .dat"
  (publish_worker () = CB.AlreadyPresent andalso manifest_at second = theory_manifest "10.0");
val _ = assert "a stronger replica with another .dat stays" (manifest_at third = other_dat_manifest "2.5");
val _ = seed first (other_dat_manifest "none");
val _ = seed second (other_dat_manifest "none");
val _ = HolbuildFileUtil.remove_file (stored third "ac" theory_ac);
val _ = assert "a worker replaces weaker replicas with another .dat on every node"
  (publish_worker () = CB.Published andalso
   manifest_at first = theory_manifest "10.0" andalso manifest_at second = theory_manifest "10.0" andalso
   not (HolbuildFileUtil.path_exists (stored third "ac" theory_ac)));
val _ = seed first (other_dat_manifest "2.5");
val _ = seed second (other_dat_manifest "none");
val _ = assert "a worker leaves a stronger primary with another .dat"
  (publish_worker () = CB.AlreadyPresent andalso manifest_at first = other_dat_manifest "2.5" andalso
   manifest_at second = theory_manifest "10.0");
val _ = HolbuildFileUtil.remove_file (stored first "ac" theory_ac);
val _ = HolbuildFileUtil.remove_file (stored second "ac" theory_ac);

(* An entry replaced in place (a checkpoint index) goes to every node: a node
   answers from its own disk, so one still holding the old entry would serve
   it.  A node failing that write doesn't fail the publication or trip the
   breaker; ranked theory entries keep the single write. *)
val index_key = "replica-checkpoint-index";
val index_ac = RC.remote_action_key index_key;
fun index_text n = "holbuild-shared-checkpoint-index-v1\ncheckpoint=" ^ Int.toString n ^ "\n";
fun index_at node = #manifest (RC.metadata_manifest (HolbuildFileUtil.read_text (stored node "ac" index_ac)));
fun seed_index node text = RC.write_text (stored node "ac" index_ac) (RC.metadata_text text []);
val _ = List.app (fn node => seed_index node (index_text 1)) [first, second, third];
val _ = assert "replace everywhere publishes"
  (RC.replace_action_everywhere replicas {key = index_key, text = index_text 2} = CB.Published);
val _ = assert "replace everywhere refreshes every node"
  (List.all (fn node => index_at node = index_text 2) [first, second, third]);
val [index_first, index_second, index_third] = RC.ranked_urls replicas index_ac;
val _ = put index_third "ac-put-status" "503";
val _ = assert "a failed replica write does not fail the publication"
  (RC.replace_action_everywhere replicas {key = index_key, text = index_text 3} = CB.Published);
val _ = clear index_third "ac-put-status";
val _ = assert "the other nodes took it"
  (index_at index_first = index_text 3 andalso index_at index_second = index_text 3);
val _ = assert "the failed node keeps its entry" (index_at index_third = index_text 2);
(* A node that takes the write and never answers costs the refresh its
   short stall timeout, not the ordinary one. *)
val _ = put index_third "ac-put-hold" "";
val hold_timer = Timer.startRealTimer ();
val _ = RC.replace_action_everywhere replicas {key = index_key, text = index_text 7};
val hold_seconds = Time.toSeconds (Timer.checkRealTimer hold_timer);
val _ = clear index_third "ac-put-hold";
val _ = assert ("a stalled replica held the refresh " ^ LargeInt.toString hold_seconds ^ " s") (hold_seconds < 15);
(* Three nodes with no answer, which as primary writes would trip the
   breaker, are skipped by the refresh without counting. *)
val dead = RC.remote (one ^ ",http://127.0.0.1:1,http://127.0.0.1:2,http://127.0.0.1:3");
fun dead_key n =
  let val key = "replica-dead-" ^ Int.toString n
  in if hd (RC.ranked_urls dead (RC.remote_action_key key)) = one then key else dead_key (n + 1) end;
val _ = assert "unanswered replica writes do not fail the publication"
  (RC.replace_action_everywhere dead {key = dead_key 0, text = index_text 5} = CB.Published);
val _ = assert "unanswered replica writes do not trip the breaker" (not (RC.tripped ()));
val _ = List.app (fn node => seed_index node (index_text 1)) [first, second, third];
val _ = RC.refresh_replicas := false;
val _ = assert "an interrupted action's replacement writes one node"
  (RC.replace_action_everywhere replicas {key = index_key, text = index_text 6} = CB.Published andalso
   length (List.filter (fn node => index_at node = index_text 6) [first, second, third]) = 1);
val _ = RC.refresh_replicas := true;
val _ = List.app (fn node => seed_index node (index_text 1)) [first, second, third];
val _ = RC.replace_action_unconditionally replicas {key = index_key, text = index_text 4};
val _ = assert "a plain replacement writes one node"
  (length (List.filter (fn node => index_at node = index_text 4) [first, second, third]) = 1);

val _ = HolbuildRemoteCacheConfig.set_url one;
val _ = RC.write_text (stored one "cas" digest) text;
val _ = seed one (theory_manifest "10.0");
val broken_action = RC.metadata_text (other_dat_manifest "10.0")
  [blob, {sha256 = other_dat, size = Int.toString (size other_dat_text)}];
fun hydrate_case name run expected revalidations =
  let
    val local_root = dir ^ "/hydrate-" ^ env "RING_TRANSPORT" ^ "-" ^ name
    val log = control one "no-cache-gets"
    val _ = HolbuildFileUtil.remove_file log
    val hydrated = run (fn () => HolbuildBuildExecTheoryCache.hydrate_remote_cache_key_using timed local_root theory_key)
  in
    assert (name ^ ": hydration") (hydrated = expected);
    assert (name ^ ": local action")
      (HolbuildCache.get_action local_root theory_key =
       (if expected then SOME (theory_manifest "10.0") else NONE));
    assert (name ^ ": action revalidations")
      ((if HolbuildFileUtil.path_exists log then HolbuildFileUtil.read_text log else "") = revalidations)
  end;
val _ = hydrate_case "normal-hit" (fn f => f ()) true "";
val _ = put one ("ac-stale-" ^ theory_ac) broken_action;
val _ = hydrate_case "stale-manifest" (fn f => f ()) true (theory_ac ^ "\n");
val _ = RC.write_text (stored one "ac" theory_ac) broken_action;
val _ = hydrate_case "blob-still-missing" (fn f => f ()) false (theory_ac ^ "\n");
val _ = hydrate_case "already-revalidating" RC.revalidating false (theory_ac ^ "\n");

val heap_key = "many-module-heap";
val heap_refs = List.tabulate (8192, HolbuildHash.string_sha256 o Int.toString);
val heap_manifest = String.concat
  (map (fn hash => "blob=" ^ hash ^ " file module.pmo\n") heap_refs) ^
  "blob=" ^ hd heap_refs ^ " file duplicate.pmo\n";
val _ = assert "heap blobs keep first occurrence order"
  (HolbuildCacheTransfer.unique_blobs heap_manifest = heap_refs);
val heap_metadata = RC.metadata_text heap_manifest
  (map (fn hash => {sha256 = hash, size = "1"}) heap_refs);
val heap_ac = RC.remote_action_key heap_key;
val _ = RC.write_text (stored one "ac" heap_ac) heap_metadata;
val heap_cache = RC.remote one;
val _ = assert "read an action wrapper with thousands of module records"
  (RC.get_action heap_cache heap_key = SOME heap_manifest andalso RC.has_blob heap_cache (List.last heap_refs));
val _ = RC.write_text (stored one "ac" heap_ac) (heap_metadata ^ "stale");
val _ = assert "reject a corrupt action wrapper" (RC.get_action heap_cache heap_key = NONE);

val listed = "listed restore payload";
val listed_hash = HolbuildHash.string_sha256 listed;
val _ = RC.write_text (stored one "cas" listed_hash) listed;
val _ = RC.remember_blob heap_cache {sha256 = listed_hash, size = Int.toString RC.large_blob_bytes};
fun fetch_listed () = RC.fetch_blob heap_cache {hash = listed_hash, dst = dst};
fun corrupt what (CB.Corrupt message) = String.isSubstring what message | corrupt _ _ = false;
val _ = assert "listed restore checks the decoded size" (corrupt "size mismatch" (fetch_listed ()));
val _ = RC.remember_blob heap_cache {sha256 = listed_hash, size = Int.toString (size listed)};
val _ = assert "listed restore returns decoded content" (fetch_listed () = CB.Hit andalso HolbuildFileUtil.read_text dst = listed);
val _ = RC.write_text (stored one "cas" listed_hash) (CharVector.map (fn _ => #"x") listed);
val _ = assert "listed restore checks the decoded digest" (corrupt "SHA256 mismatch" (fetch_listed ()));

val _ =
  if env "RING_TRANSPORT" = "libcurl" then
    let
      val src = dir ^ "/large-listed"
      val hash = env "RING_LARGE_LISTED_HASH"
      val _ = Posix.FileSys.link {old = src, new = stored one "cas" hash}
      val _ = RC.remember_blob heap_cache {sha256 = hash, size = Position.toString (OS.FileSys.fileSize src)}
    in
      assert "large listed restore returns decoded content"
        (RC.fetch_blob heap_cache {hash = hash, dst = dst} = CB.Hit andalso
         HolbuildHash.file_sha256 dst = hash);
      assert "large guarded restore returns decoded content"
        (RC.fetch_blob_while (fn () => true) heap_cache {hash = hash, dst = dst} = CB.Hit andalso
         HolbuildHash.file_sha256 dst = hash)
    end
  else ();
val _ = RC.write_text src text;
val _ = put primary "cas-put-status" "503";
val _ = put backup "cas-put-status" "405";
val _ = assert "a read-only member does not hide a writable member's temporary outage"
  (unavailable (fn () => publish auth_cache digest));
val _ = clear primary "cas-put-status";
val _ = clear backup "cas-put-status";
val _ = put primary "cas-put-status" "405";
val _ = HolbuildFileUtil.remove_file (stored backup "cas" digest);
val _ = assert "a read-only primary hands off publication to its backup"
  (publish cache digest = CB.Published andalso HolbuildFileUtil.path_exists (stored backup "cas" digest));
val _ = RC.write_text (stored primary "cas" digest) text;
val _ = assert "read-only primary still serves GET and HEAD"
  (fetch (RC.remote primary) digest = CB.Hit andalso RC.blob_confirmed (RC.remote primary) digest);

val actions = RC.remote (four ^ "," ^ three);
val _ = HolbuildRemoteCacheConfig.set_preferred_urls four;
val _ = RC.remember_blob actions blob;
val _ = seed four (theory_manifest "none");
val _ = seed three (theory_manifest "2.5");
val _ = put four "ac-put-status" "405";
val _ = assert "a refused theory update preserves the backup's stronger entry"
  ((case HolbuildBuildExecTheoryCache.put_remote_theory_action actions CB.PutIfAbsentOrSame
          {key = theory_key, text = theory_manifest "10.0"} of
        CB.Conflict detail => String.isSubstring "HTTP 405" detail
      | _ => false) andalso manifest_at three = theory_manifest "2.5");
val _ = HolbuildRemoteCacheConfig.set_preferred_urls "";
val metadata = RC.metadata_text text [];
val probe = RC.remote (authenticated three);
val _ = assert "an AC write can succeed before any CAS write"
  (RC.publish_action_metadata probe key metadata = CB.Published);
val _ = put three "cas-put-status" "403";
val _ = RC.fail_closed := false;
val _ = RC.probe_write_access probe (Time.+ (Time.now (), Time.fromSeconds 10));
val _ = assert "an AC success does not suppress the CAS write-access probe" (RC.read_only probe);
val _ = HolbuildRemoteCacheConfig.set_preferred_urls four;
val backup_action = stored three "ac" theory_ac;
val backup_bytes = HolbuildFileUtil.read_text backup_action;
fun traffic node = OS.FileSys.fileSize (node_dir node ^ "/state/requests.log");
val before_put = (traffic four, traffic three);
val unreachable = RC.remote "http://127.0.0.1:1";
fun unanswered () =
  assert "no answer from the unreachable cache" (corrupt "failed" (fetch unreachable digest));
val _ = unanswered ();
val _ = unanswered ();
val _ = assert "a remembered action refusal sends no PUT and leaves the backup intact"
  ((case RC.publish_action_metadata actions theory_key metadata of
        CB.Conflict detail => String.isSubstring "HTTP 405" detail
      | _ => false) andalso (traffic four, traffic three) = before_put andalso
   HolbuildFileUtil.read_text backup_action = backup_bytes);
val _ = unanswered ();
val _ = assert "a remembered refusal does not clear unanswered requests" (RC.tripped ());
val _ = clear primary "cas-put-status";
val _ = clear four "ac-put-status";
val _ = clear three "cas-put-status";
val _ = print "cache ring passed\n";

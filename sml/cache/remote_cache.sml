structure HolbuildRemoteCache =
struct

structure FS = OS.FileSys
structure File = HolbuildFileUtil
structure Stats = HolbuildCacheRequestStats

exception Error of string

exception Unavailable of string
exception RequestStopped

fun requests_active NONE = true
  | requests_active (SOME active) = active ()

fun check_request_active active = if requests_active active then () else raise RequestStopped

(* A worker can report success only once the remote cache holds its result. *)
val fail_closed = ref false

type blob_entry = {sha256 : string, size : string}
type blob_map = (string, blob_entry) Redblackmap.dict
datatype t = RemoteCache of {urls : string list, blobs : blob_map ref}

val metadata_header = "holbuild-remote-cache-action-v2"
val manifest_marker = "manifest-text-v1\n"

val stall_timeout_seconds = 30

(* A node refilling a large blob from the shared store sends no data until it has the complete blob. *)
val large_blob_bytes = 64 * 1024 * 1024
val large_blob_stall_timeout_seconds = 120

fun empty_blob_map () = Redblackmap.mkDict String.compare

fun remote url =
  RemoteCache {urls = HolbuildRemoteCacheConfig.urls url, blobs = ref (empty_blob_map ())}

fun base_url (RemoteCache {urls, ...}) = String.concatWith "," urls

fun current_urls (RemoteCache {urls, ...}) = HolbuildCacheDiscovery.urls urls

fun fixed_single_node (RemoteCache {urls = [_], ...}) = not (HolbuildCacheDiscovery.enabled ())
  | fixed_single_node _ = false

(* Authentication does not change node identity; full URLs are kept for requests.
   Preferred nodes come first, each group in rendezvous order. *)
fun ranked_urls cache digest =
  let
    val urls = current_urls cache
    fun score url =
      let val identity = HolbuildRemoteCacheConfig.node_identity url
      in ((HolbuildHash.string_sha256 (identity ^ ":" ^ digest), identity), url) end
    fun compare (((a, u), _), ((b, v), _)) =
      case String.compare (b, a) of EQUAL => String.compare (u, v) | order => order
    val preferred = HolbuildRemoteCacheConfig.preferred_identities ()
    fun is_preferred url =
      List.exists (fn identity => identity = HolbuildRemoteCacheConfig.node_identity url) preferred
  in
    case urls of
        [_] => urls
      | _ =>
          let
            val ranked = map #2 (Redblackset.listItems (Redblackset.fromList compare (map score urls)))
            val (first, rest) = List.partition is_preferred ranked
          in first @ rest end
  end

fun request_urls cache kind digest =
  let val ranked = ranked_urls cache digest
  in map (fn url => url ^ "/" ^ kind ^ "/" ^ digest) ranked end

fun blob_map (RemoteCache {blobs, ...}) = blobs

fun write_text path text =
  let
    val _ = File.ensure_parent path
    val output = TextIO.openOut path
      handle Thread.Interrupt => raise Thread.Interrupt
           | e => raise Error ("could not write " ^ path ^ ": " ^ General.exnMessage e)
  in File.write_text_and_close (output, text) end

fun temp_path label =
  HolbuildTempPath.temporary ("remote-cache-" ^ label)

fun curl_config_args () =
  case HolbuildRemoteCacheConfig.curl_config () of
      SOME path => ["--config", path]
    | NONE => []

val redact_userinfo = HolbuildRemoteCacheConfig.replace_userinfo "<redacted>@"

fun first_token text =
  case String.tokens Char.isSpace text of
      token :: _ => token
    | [] => ""

fun remove_file_before result path = (File.remove_file path; result)

fun run program args =
  HolbuildProcessGroup.run_output {program = program, args = args, stderr = HolbuildSpawn.Inherit}

fun completed_line text =
  case List.find (String.isSubstring "Completed in") (String.fields (fn c => c = #"\n") text) of
      SOME line => Substring.string (#2 (Substring.position "Completed in" (Substring.full line)))
    | NONE => "no zstd completion line"

(* One thread per blob: the transfer pools already compress many blobs at
   once, and -T0 would start a thread per host core in each, whatever the
   process's CPU allowance.  Level 1 costs much less CPU than the default
   level 3 for about the same ratio on build artifacts.  Under
   HOLBUILD_CACHE_TRACE, zstd runs verbosely so its wall time and CPU load
   show how it competes with the build. *)
fun zstd_compress_cli url src dst =
  if HolbuildStatus.cache_trace_enabled () then
    let
      val result = HolbuildProcessGroup.run_output
        {program = "zstd", args = ["-1", "-vv", "-f", "-T1", "-o", dst, src], stderr = HolbuildSpawn.Merge}
      val ok = HolbuildSpawn.succeeded result
    in
      HolbuildStatus.cache_trace
        ("remote cache zstd " ^ redact_userinfo url ^ " " ^
         (if ok then completed_line (#output result) else "failed: " ^ #output result));
      ok
    end
  else
    HolbuildSpawn.succeeded (run "zstd" ["-1", "-q", "-f", "-T1", "-o", dst, src])

fun zstd_compress url src dst =
  let
    fun fallback () = zstd_compress_cli url src dst
  in
    (HolbuildZstd.encode_file {src = src, dst = dst};
     HolbuildStatus.cache_trace ("remote cache zstd " ^ redact_userinfo url ^ " libzstd");
     true)
    handle HolbuildZstd.Error _ => fallback ()
         | OS.SysErr _ => fallback ()
  end

fun zstd_content_headers size =
  ["Content-Encoding: zstd", "X-Digest-SizeBytes: " ^ size]

val restore_warning_emitted = ref false
val restore_warning_mutex = Mutex.mutex ()

fun warn_restore_once message =
  let
    val _ = Mutex.lock restore_warning_mutex
    val emit = not (!restore_warning_emitted)
    val _ = restore_warning_emitted := true
    val _ = Mutex.unlock restore_warning_mutex
  in
    if emit then
      (HolbuildBoundedOutput.text (TextIO.stdErr, "holbuild: warning: remote cache restore failed: " ^ message ^ "\n");
       TextIO.flushOut TextIO.stdErr)
    else ()
  end

fun cas_request url = OS.Path.file (OS.Path.dir url) = "cas"

fun observe_request url f =
  Stats.request (fn () => if cas_request url then Stats.Blob else Stats.Manifest) f

fun cli_request timeout options url = observe_request url (fn () =>
  let
    val _ = HolbuildOffline.require_online "contact the remote cache"
    val (default_limit, scoped_limit) =
      case HolbuildHttp.deadline () of
          NONE => (["--max-time", Int.toString HolbuildHttp.max_transfer_seconds], [])
        | SOME _ => ([], ["--retry", "0", "--max-time",
                     Time.fmt 3 (Time.fromMilliseconds (Int.toLarge (HolbuildHttp.transfer_timeout_ms ())))])
    fun transfer format =
      run "curl" (["-q", "-sS", "-L", "--connect-timeout", Int.toString HolbuildHttp.connect_timeout_seconds,
                   "--speed-limit", "1", "--speed-time", Int.toString timeout] @ default_limit @
                  curl_config_args () @ options @ scoped_limit @ ["-w", format, url])
  in
    case Stats.begin () of
        NONE => transfer "%{http_code}"
      | SOME attempt =>
          let
            val result = transfer "%{http_code} %{size_download} %{time_total}"
              handle e => (Stats.finish attempt {status = NONE, us = 0, bytes = 0}; raise e)
            val (status, bytes, us) =
              case String.tokens Char.isSpace (#output result) of
                  code :: size :: time :: _ =>
                    (if HolbuildSpawn.succeeded result then Int.fromString code else NONE,
                     Option.getOpt (LargeInt.fromString size, 0),
                     Time.toMicroseconds (Option.getOpt (Time.fromString time, Time.zeroTime)))
                | _ => (NONE, 0, 0)
          in
            Stats.finish attempt {status = status, us = us, bytes = bytes};
            result
          end
  end)

fun cli_response result =
  case (HolbuildSpawn.succeeded result, Int.fromString (first_token (#output result))) of
      (true, SOME http_code) => HolbuildHttp.Response http_code
    | _ => HolbuildHttp.Failed "the curl command failed"

fun cli_status timeout options url = cli_response (cli_request timeout options url)

fun curl_headers headers = List.concat (map (fn header => ["-H", header]) headers)

fun cli_put timeout options headers {url, src} =
  let
    val read_error = Posix.Process.W_EXITSTATUS 0w26
    val result = cli_request timeout (options @ curl_headers headers @ ["-T", src, "-o", "/dev/null"]) url
  in
    if #status result = read_error then raise Error ("could not open or read " ^ src)
    else cli_response result
  end

fun request_check active = Option.map (fn _ => fn () => check_request_active active) active

fun get_status_with cli_options active headers {url, dst, timeout} =
  if HolbuildRemoteCacheConfig.uses_libcurl () then
    observe_request url (fn () =>
      HolbuildHttp.get_with_headers (request_check active) {url = url, dst = dst, headers = headers, timeout = timeout})
  else
    cli_status timeout (["--compressed", "-o", dst] @ curl_headers headers @ cli_options) url

fun get_status_using active headers =
  get_status_with (if Option.isSome active then ["--retry", "0"] else []) active headers

val get_status = get_status_using NONE []

(* libcurl decodes on one thread. Decode separately to use several. *)
val decode_threads = 4

fun trace_decode url how =
  HolbuildStatus.cache_trace ("remote cache decode " ^ redact_userinfo url ^ " " ^ how)

fun get_status_parallel_decode headers (request as {url, dst, timeout}) =
  if not (HolbuildRemoteCacheConfig.uses_libcurl () andalso HolbuildZstd.available ()) then
    get_status_using NONE headers request
  else
    let
      val get = get_status_using NONE headers
      val encoded = HolbuildTempPath.near dst ".zstd-get"
      fun remove () = File.remove_file encoded
      val (result, encoding) =
        observe_request url (fn () => HolbuildHttp.get_zstd {url = url, dst = encoded, headers = headers, timeout = timeout})
        handle e => (remove (); raise e)
    in
      case (result, encoding) of
          (HolbuildHttp.Response 200, HolbuildHttp.Zstd) =>
            ((Stats.timed Stats.Decode (fn () => HolbuildZstd.decode_file {src = encoded, dst = dst, threads = decode_threads});
              remove ();
              trace_decode url ("zstd threads=" ^ Int.toString decode_threads);
              result)
             handle HolbuildZstd.Error message =>
                      (remove (); trace_decode url ("fallback: " ^ message);
                       Stats.retry (fn () => get request))
                  | e => (remove (); raise e))
        | (HolbuildHttp.Response 200, HolbuildHttp.Identity) =>
            (Stats.timed Stats.Place (fn () => FS.rename {old = encoded, new = dst}); trace_decode url "identity"; result)
        | (HolbuildHttp.Response 200, HolbuildHttp.OtherEncoding) =>
            (remove (); trace_decode url "fallback: another encoding";
             Stats.retry (fn () => get request))
        | _ => (remove (); result)
    end

(* No HTTP response counts as a transport failure; any HTTP status resets
   the count. After tripping, only one request probes each cooldown. *)
val max_consecutive_transport_failures = 3
val transport_cooldown = Time.fromSeconds 60
val transport_failures = ref 0
val retry_after = ref Time.zeroTime
val probe_in_flight = ref false
val transport_generation = ref 0
val transport_mutex = Mutex.mutex ()

(* A check never reserves the probe: publication checks this before send. *)
fun disabled_unlocked () =
  !transport_failures >= max_consecutive_transport_failures andalso
  (!probe_in_flight orelse Time.< (Time.now (), !retry_after))

val disabled_message = "the remote cache is disabled after repeated failures"

fun disabled () =
  let
    val _ = Mutex.lock transport_mutex
    val result = disabled_unlocked ()
    val _ = Mutex.unlock transport_mutex
  in
    if result andalso !fail_closed then raise Unavailable disabled_message else result
  end

(* Advisory requests leave recovery probes to send. *)
fun tripped () =
  (Mutex.lock transport_mutex;
   !transport_failures >= max_consecutive_transport_failures
   before Mutex.unlock transport_mutex)

fun begin_request () =
  let
    val _ = Mutex.lock transport_mutex
    val admission =
      if disabled_unlocked () then NONE
      else
        let
          val probe = !transport_failures >= max_consecutive_transport_failures
          val _ = if probe then probe_in_flight := true else ()
        in SOME (!transport_generation, probe) end
  in admission before Mutex.unlock transport_mutex end

(* curl times a transfer on its own clock, which can run slower than
   Time.now's, so a transfer its caller's deadline cut short may end a few
   milliseconds before Time.now reaches that deadline. *)
val deadline_grace = Time.fromSeconds 1

fun record_transport_outcome (generation, probe) result =
  let
    (* A transfer cut short by its caller's deadline does not tell us
       whether the cache would have answered within its stall budget. *)
    val expired =
      case (result, HolbuildHttp.deadline ()) of
          (HolbuildHttp.Failed _, SOME limit) => Time.>= (Time.+ (Time.now (), deadline_grace), limit)
        | _ => false
    val _ = Mutex.lock transport_mutex
    val current = generation = !transport_generation
    val _ =
      if not current orelse expired then ()
      else
        case result of
            HolbuildHttp.Failed _ =>
              if probe then () else transport_failures := !transport_failures + 1
          | HolbuildHttp.Response _ => transport_failures := 0
    val tripped = current andalso not expired andalso
      !transport_failures >= max_consecutive_transport_failures
    val recovered = current andalso probe andalso not expired andalso not tripped
    val _ = if current then probe_in_flight := false else ()
    (* Ignore completions from requests admitted before this trip. *)
    val _ = if tripped then
      (retry_after := Time.+ (Time.now (), transport_cooldown);
       transport_generation := !transport_generation + 1)
      else ()
    val _ = Mutex.unlock transport_mutex
  in
    case (tripped, recovered, result) of
        (true, _, HolbuildHttp.Failed message) =>
          (HolbuildBoundedOutput.text (TextIO.stdErr,
             "holbuild: warning: remote cache disabled for 60 seconds after " ^
             (if probe then "a recovery probe failed"
              else Int.toString max_consecutive_transport_failures ^
                   " requests in a row failed") ^
             "; the last: " ^ message ^ "\n");
           TextIO.flushOut TextIO.stdErr)
      | (_, true, _) =>
          (HolbuildBoundedOutput.text (TextIO.stdErr, "holbuild: remote cache available again\n");
           TextIO.flushOut TextIO.stdErr)
      | _ => ()
  end

fun traced method url path request =
  if not (HolbuildStatus.cache_trace_enabled ()) then request ()
  else
    let
      val timer = Timer.startRealTimer ()
      val result = request ()
      val wall = LargeInt.toString (Time.toMilliseconds (Timer.checkRealTimer timer))
      val outcome =
        case result of
            HolbuildHttp.Failed message => "failed: " ^ message
          | HolbuildHttp.Response code =>
              Int.toString code ^ " bytes=" ^
              (if File.path_exists path then Position.toString (FS.fileSize path) else "0")
    in
      HolbuildStatus.cache_trace
        ("remote cache " ^ method ^ " " ^ redact_userinfo url ^ " wall=" ^ wall ^ "ms " ^ outcome);
      result
    end

fun require_answer method url result =
  let val request = method ^ " " ^ redact_userinfo url
  in
    case result of
        HolbuildHttp.Failed message =>
          raise Unavailable ("no answer from the remote cache to " ^ request ^ ": " ^ message)
      | HolbuildHttp.Response code =>
          if code = 429 orelse code >= 500 then
            raise Unavailable ("remote cache server error: HTTP " ^ Int.toString code ^ " for " ^ request)
          else ()
  end

fun transient (HolbuildHttp.Failed _) = true
  | transient (HolbuildHttp.Response code) = code = 429 orelse (code >= 500 andalso code < 600)

(* Required reads walk past 404s and report an outage if a failed replica could hold the entry.
   Ordinary lookups can miss beside a failed replica and let a build or publication proceed. *)
val required_tag : bool Universal.tag = Universal.tag ()

fun reads_required () = Option.getOpt (Thread.getLocal required_tag, false)

fun with_thread_local tag default value f =
  let
    val outer = Option.getOpt (Thread.getLocal tag, default)
    fun restore () = Thread.setLocal (tag, outer)
  in
    Thread.setLocal (tag, value);
    (f () before restore ()) handle e => (restore (); raise e)
  end

fun required f = with_thread_local required_tag false true f

(* Action keys don't fix their manifest bytes. Revalidation bypasses stale copies in front of the origin. *)
val revalidating_tag : bool Universal.tag = Universal.tag ()

fun reads_revalidate () = Option.getOpt (Thread.getLocal revalidating_tag, false)

fun revalidating f = with_thread_local revalidating_tag false true f

fun revalidation_headers revalidate = if revalidate then ["Cache-Control: no-cache"] else []

fun action_get () = get_status_using NONE (revalidation_headers (reads_revalidate ()))

fun head_status_with revalidate url =
  let val headers = revalidation_headers revalidate
  in
    if HolbuildRemoteCacheConfig.uses_libcurl () then
      observe_request url (fn () => HolbuildHttp.head {url = url, headers = headers, timeout = stall_timeout_seconds})
    else
      cli_status stall_timeout_seconds
        (["-I", "--ignore-content-length", "-o", "/dev/null"] @ curl_headers headers) url
  end

fun head_status url = head_status_with (reads_revalidate ()) url

(* A host cache marks a 404 with X-Bazel-Remote-Refresh only if the origin confirms the miss. *)
val refresh_header = "X-Bazel-Remote-Refresh: 1"

fun head_refresh_with options url =
  if HolbuildRemoteCacheConfig.uses_libcurl () then
    observe_request url (fn () => HolbuildHttp.head_refresh_mark {url = url, headers = [refresh_header], timeout = stall_timeout_seconds})
  else
    let
      val headers_file = temp_path "head-headers"
      val result =
        cli_status stall_timeout_seconds
          (["-I", "--ignore-content-length", "-o", "/dev/null", "-D", headers_file, "-H", refresh_header] @ options) url
        handle e => (File.remove_file headers_file; raise e)
      val lines = String.fields (fn c => c = #"\n") (File.read_text headers_file) handle _ => []
      fun last_response acc [] = acc
        | last_response acc (line :: rest) =
            last_response (if String.isPrefix "http/" (String.map Char.toLower line) then [] else line :: acc) rest
    in
      File.remove_file headers_file;
      (result, List.exists HolbuildHttp.refresh_mark_line (last_response [] lines))
    end

val head_refresh = head_refresh_with []

(* The caller joins in and helper threads are bounded across all probes. *)
val probe_helpers = 16
val free_helpers = ref probe_helpers
val helpers_mutex = Mutex.mutex ()

fun with_mutex mutex f =
  (Mutex.lock mutex; f () before Mutex.unlock mutex)
  handle e => (Mutex.unlock mutex; raise e)

datatype write_access = Unknown | Writable | Refused of int

val write_accesses : (string, write_access) Redblackmap.dict ref =
  ref (Redblackmap.mkDict String.compare)
val write_access_mutex = Mutex.mutex ()

fun write_access endpoint =
  with_mutex write_access_mutex (fn () =>
    Option.getOpt (Redblackmap.peek (!write_accesses, endpoint), Unknown))

fun put_endpoint url = OS.Path.dir (OS.Path.dir url)
fun put_refused url code = code = 405 orelse (code = 403 andalso cas_request url)
fun successful_put_code code = code = 200 orelse code = 201 orelse code = 204

fun refused endpoint =
  case write_access endpoint of Refused _ => true | _ => false

fun read_only cache = List.all refused (current_urls cache)
fun write_urls urls = List.filter (not o refused o put_endpoint) urls

fun remember_write_access endpoint access =
  with_mutex write_access_mutex (fn () =>
    case Redblackmap.peek (!write_accesses, endpoint) of
        SOME (Refused _) => ()
      | _ => write_accesses := Redblackmap.insert (!write_accesses, endpoint, access))

fun put_status_within timeout active observe {headers, cli_options} {url, src} =
  let val endpoint = put_endpoint url
  in
    case write_access endpoint of
        Refused code => HolbuildHttp.Response code
      | access =>
          let
            val result = traced "PUT" url src (fn () =>
              if HolbuildRemoteCacheConfig.uses_libcurl () then
                observe_request url (fn () =>
                  HolbuildHttp.put (request_check active) {url = url, src = src, headers = headers, timeout = timeout})
              else
                cli_put timeout cli_options headers {url = url, src = src})
          in
            observe result;
            (case result of
                 HolbuildHttp.Response code =>
                   if put_refused url code then remember_write_access endpoint (Refused code)
                   else if access = Unknown andalso successful_put_code code andalso cas_request url
                   then remember_write_access endpoint Writable
                   else ()
               | _ => ());
            result
          end
  end

val put_status = put_status_within stall_timeout_seconds

fun map_probes probe on_error urls =
  let
    val nodes = Vector.fromList urls
    val count = Vector.length nodes
    val results = Array.array (count, NONE)
    val mutex = Mutex.mutex ()
    val finished = ConditionVar.conditionVar ()
    val next = ref 0
    val running = ref 0
    fun take () =
      with_mutex mutex (fn () => if !next < count then SOME (!next before next := !next + 1) else NONE)
    fun work () =
      case take () of
          NONE => ()
        | SOME i =>
            (Array.update (results, i, SOME (probe (Vector.sub (nodes, i)) handle e => on_error e));
             work ())
    fun release slots = with_mutex helpers_mutex (fn () => free_helpers := !free_helpers + slots)
    fun stopped () = with_mutex mutex (fn () => (running := !running - 1; ConditionVar.broadcast finished))
    val deadline = HolbuildHttp.deadline ()
    fun helper () = (HolbuildHttp.with_deadline deadline work; release 1; stopped ())
    val helper = Stats.inherit_scope () helper
    fun start 0 = ()
      | start slots =
          (with_mutex mutex (fn () => running := !running + 1);
           ignore (Thread.fork (helper, []));
           start (slots - 1))
          handle _ => (release slots; stopped ())
    val slots = with_mutex helpers_mutex (fn () =>
      let val slots = Int.min (Int.max (0, count - 1), !free_helpers)
      in free_helpers := !free_helpers - slots; slots end)
    fun wait () = if !running > 0 then (ConditionVar.wait (finished, mutex); wait ()) else ()
  in
    start slots;
    work ();
    with_mutex mutex wait;
    (* A cancelled probe is recorded above as a failure. *)
    Option.app HolbuildProcessGroup.require_uncancelled (HolbuildProcessGroup.current_cancellation_token ());
    Array.foldr (fn (result, done) => valOf result :: done) [] results
  end

fun probe_all probe = map_probes probe (HolbuildHttp.Failed o General.exnMessage)

(* The breaker observes the whole request: a dead primary must not disable a healthy backup.
   A blob write passes over read-only nodes. Other PUTs can depend on the
   manifest read on their selected node, so a refusal ends their walk.
   PUT goes past the first two candidates only while neither has answered.
   Every node serves what the shared backing store holds, and a node writes an
   entry there shortly after it answers the PUT, so until then only the
   writer's node holds it.  A read goes past a node that failed and ends at
   the first 404: it misses only an entry another node took moments ago, which
   a build or a submission then makes again.  A required read (`required`),
   of an entry that must be there, and a read that passed over a weaker copy
   below, which looks on for a stronger one, instead reach every node before a
   miss: they ask their nodes in turn until two of them answer 404, which finds
   what a writer ranking the nodes the same way wrote, then probe all the rest
   at once and go on through their answers in rank order; a GET asks a node
   whose probe found the entry for its body.
   A read whose 200 body fails `usable` counts as that node's 404, so a replica
   holding a weaker copy does not hide a better one on another node.
   A required read that saw a node fail ends with that failure rather than a
   404.
   A build's cache of one node gets the second attempt on that node: a 429
   or 5xx answer to its first request is asked again once.  No answer at all
   is not, so an unreachable cache still costs a build one attempt per
   request until the breaker trips.  exec-action (fail_closed) instead waits
   on such a cache on retrying_one_node's schedule, below. *)
fun routed_status_using active usable method probe urls path request =
  let
    val read = method = "GET" orelse method = "HEAD"
    fun unanswered (HolbuildHttp.Failed _) = true
      | unanswered (HolbuildHttp.Response _) = false
    fun ask node () =
      (check_request_active active;
       if read then traced method node path (fn () => request node) else request node)
    fun ask_replica node () = Stats.replica (ask node)
    fun probed node result () =
      if method = "GET" andalso result = HolbuildHttp.Response 200 then ask_replica node () else result
    fun probe_rest rest =
      case probe of
          NONE => rest
        | SOME head =>
            let val nodes = map #1 rest
            in
              ListPair.mapEq (fn (node, result) => (node, probed node result))
                (nodes, Stats.replica (fn () => probe_all (fn node => traced "HEAD" node "" (fn () => head node)) nodes))
            end
    val required = read andalso reads_required ()
    fun write_refusal (node, HolbuildHttp.Response code) =
          not read andalso cas_request node andalso put_refused node code
      | write_refusal _ = false
    fun outcome missing failed last =
      if write_refusal last then Option.getOpt (failed, last)
      else
        case (missing, failed) of
            (SOME found, SOME failure) => if required then failure else found
          | _ => Option.getOpt (missing, last)
    fun loop [] _ _ _ _ missing failed last = outcome missing failed last
      | loop ((node, answer) :: rest) count misses silent passed missing failed last =
          if not read andalso count >= 2 andalso not silent then
            outcome missing failed last
          else
            let
              val result = answer ()
              val rejected = read andalso result = HolbuildHttp.Response 200 andalso not (usable path)
              val _ =
                if rejected then
                  HolbuildStatus.cache_trace ("remote cache " ^ method ^ " " ^ redact_userinfo node ^
                                              ": entry passed over")
                else ()
              val miss = read andalso result = HolbuildHttp.Response 404
              val passed = passed orelse rejected
              val result = if rejected then HolbuildHttp.Response 404 else result
              val misses = if miss then misses + 1 else misses
              val missing = if read andalso result = HolbuildHttp.Response 404 then SOME (node, result) else missing
              val rest =
                if count = 0 andalso null rest andalso not (!fail_closed) andalso transient result andalso
                   not (unanswered result) then
                  [(node, fn () => Stats.retry (ask node))]
                else rest
              val failed = if transient result then SOME (node, result) else failed
            in
              if write_refusal (node, result) then
                loop rest count misses silent passed missing failed (node, result)
              else if miss andalso not required andalso not passed then outcome missing failed (node, result)
              else if transient result orelse (read andalso result = HolbuildHttp.Response 404) then
                (* A guarded transfer occupies one request slot, including replica walks. *)
                loop (if miss andalso misses = 2 andalso not (null rest) andalso not (isSome active)
                      then probe_rest rest else rest)
                     (count + 1) misses (silent andalso unanswered result) passed missing failed (node, result)
              else (node, result)
            end
  in
    case urls of
        first :: rest =>
          loop ((first, ask first) :: map (fn node => (node, ask_replica node)) rest) 0 0 true false NONE NONE
               (first, HolbuildHttp.Failed "no cache response")
      | [] => raise Empty
  end

fun routed_status method urls path request = routed_status_using NONE (fn _ => true) method (SOME request) urls path request

fun send_result transport method url request =
  case begin_request () of
      NONE =>
        if !fail_closed then
          raise Unavailable (disabled_message ^ "; not sent: " ^ method ^ " " ^ redact_userinfo url)
        else NONE
    | SOME (admission as (generation, probe)) =>
        let
          fun finish fallback =
            case transport fallback of
                SOME outcome => record_transport_outcome admission outcome
              | NONE => if probe then with_mutex transport_mutex (fn () =>
                          if generation = !transport_generation then probe_in_flight := false else ())
                        else ()
          val (answered_url, result) = request ()
            handle RequestStopped => (finish NONE; raise Unavailable "cache request stopped")
                 | Thread.Interrupt => (finish NONE; raise Thread.Interrupt)
                 | e =>
              (finish (if probe then SOME (HolbuildHttp.Failed (General.exnMessage e)) else NONE);
               raise e)
        in
          finish (SOME result);
          if !fail_closed then require_answer method answered_url result else ();
          SOME (answered_url, result)
        end

fun send method url path request =
  Option.map #2 (send_result (fn result => result) method url (fn () => (url, traced method url path request)))

(* exec-action's cache of one node, as each fleet host's own: a request it
   leaves without a usable answer (none at all, 429 or 5xx), as while that
   node's daemon restarts, is asked again after each of these waits that
   still ends within their sum, 90 s, of the first attempt; only then does
   it fail.  A ring's other nodes stand in instead, and a build goes on
   without the cache.  Tests shorten them with
   HOLBUILD_TEST_CACHE_RETRY_DELAYS, comma-separated seconds. *)
fun one_node_retry_delays () =
  case OS.Process.getEnv "HOLBUILD_TEST_CACHE_RETRY_DELAYS" of
      SOME text => List.mapPartial Int.fromString (String.tokens (fn c => c = #",") text)
    | NONE => [1, 2, 4, 8, 15, 15, 15, 15, 15]

fun whole_seconds n = Time.fromSeconds (Int.toLarge n)

(* Cleared by exec-action's interrupt: a request then fails at its next
   unavailable answer, and a wait under way ends within a second. *)
val retry_one_node = ref true

fun wait_seconds active n =
  if n <= 0 orelse not (active ()) then ()
  else (OS.Process.sleep (whole_seconds 1); wait_seconds active (n - 1))

(* Reserve a full stall timeout only when the HTTP client has no deadline of its own. *)
val retry_deadline_tag : Time.time option Universal.tag = Universal.tag ()

fun retry_deadline () = Option.join (Thread.getLocal retry_deadline_tag)

fun retrying_within deadline f = with_thread_local retry_deadline_tag NONE (SOME deadline) f

fun retrying_one_node active method urls attempt =
  case urls of
      [_] =>
        if not (!fail_closed) then attempt ()
        else
          let
            val delays = one_node_retry_delays ()
            val window = Time.+ (Time.now (), whole_seconds (foldl op+ 0 delays))
            val own = retry_deadline ()
            val bounded = HolbuildHttp.deadline ()
            fun can_retry () = !retry_one_node andalso requests_active active
            fun within_deadline start =
              case bounded of
                  SOME limit => Time.< (start, limit) andalso
                    (case own of SOME deadline => Time.< (start, deadline) | NONE => true)
                | NONE =>
                    (case own of
                         SOME deadline => Time.<= (Time.+ (start, whole_seconds stall_timeout_seconds), deadline)
                       | NONE => true)
            fun fits delay =
              let val start = Time.+ (Time.now (), whole_seconds delay)
              in Time.<= (start, window) andalso within_deadline start end
            fun loop run delays =
              let val (url, result) = run ()
              in
                case delays of
                    delay :: rest =>
                      if transient result andalso can_retry () andalso fits delay then
                        (HolbuildBoundedOutput.text (TextIO.stdErr,
                           "holbuild: remote cache " ^ method ^ " " ^ redact_userinfo url ^ " " ^
                           (case result of
                                HolbuildHttp.Failed message => "got no answer: " ^ message
                              | HolbuildHttp.Response code => "answered HTTP " ^ Int.toString code) ^
                           "; retrying in " ^ Int.toString delay ^ " s\n");
                         TextIO.flushOut TextIO.stdErr;
                         wait_seconds can_retry delay;
                         if can_retry () andalso not (HolbuildHttp.deadline_elapsed ())
                         then loop (fn () => Stats.retry attempt) rest else (url, result))
                      else (url, result)
                  | [] => (url, result)
              end
          in
            loop attempt delays
          end
    | _ => attempt ()

fun send_urls_probing probe active transport usable method urls path request =
  send_result transport method (hd urls) (fn () =>
    retrying_one_node active method urls (fn () => routed_status_using active usable method probe urls path request))

fun send_urls_using active transport usable method urls path request =
  send_urls_probing (SOME (head_status_with (reads_revalidate ()))) active transport usable method urls path request

fun send_urls method urls path request =
  send_urls_using NONE (fn result => result) (fn _ => true) method urls path request

fun curl_get_urls_by active get usable {urls, dst, timeout} =
  (case send_urls_using active (fn result => result) usable "GET" urls dst
          (fn url => get {url = url, dst = dst, timeout = timeout}) of
        NONE => if reads_required () then HolbuildCacheBackend.Corrupt disabled_message
                else HolbuildCacheBackend.Miss
      | SOME (url, HolbuildHttp.Failed message) =>
          HolbuildCacheBackend.Corrupt ("GET " ^ redact_userinfo url ^ " failed: " ^ message)
      | SOME (_, HolbuildHttp.Response 200) => HolbuildCacheBackend.Hit
      | SOME (_, HolbuildHttp.Response 404) => HolbuildCacheBackend.Miss
      | SOME (url, HolbuildHttp.Response code) =>
          HolbuildCacheBackend.Corrupt ("HTTP " ^ Int.toString code ^ " from " ^ redact_userinfo url))
  handle Thread.Interrupt => raise Thread.Interrupt
       | e as Unavailable _ => raise e
       | e => (HolbuildCacheBackend.Corrupt (General.exnMessage e))

fun curl_get_urls_using usable {urls, dst} =
  curl_get_urls_by NONE get_status usable {urls = urls, dst = dst, timeout = stall_timeout_seconds}

fun curl_get_urls request = curl_get_urls_using (fn _ => true) request

fun curl_get {url, dst} = curl_get_urls {urls = [url], dst = dst}

fun put_conflict url code =
  HolbuildCacheBackend.Conflict ("HTTP " ^ Int.toString code ^ " from " ^ redact_userinfo url)

fun with_write_urls [] _ = (NONE, HolbuildCacheBackend.Skipped)
  | with_write_urls (url :: rest) put =
      let val eligible = write_urls rest
      in
        case write_access (put_endpoint url) of
            Refused code => if null eligible then (SOME url, put_conflict url code) else put eligible
          | _ => put (url :: eligible)
      end

fun curl_put_urls_at_using before_put headers {urls, src} =
  let
    val observed = ref NONE
    val active = Option.map (fn token => fn () => not (!token)) (HolbuildProcessGroup.current_cancellation_token ())
    fun observe result = observed := SOME result
    fun put url = before_put observe url (fn () =>
      put_status active observe {headers = headers, cli_options = []} {url = url, src = src})
  in
    case send_urls_using active (fn _ => !observed) (fn _ => true) "PUT" urls src put of
        NONE => (NONE, HolbuildCacheBackend.Skipped)
      | SOME (url, HolbuildHttp.Failed message) =>
          (SOME url, HolbuildCacheBackend.Conflict ("PUT " ^ redact_userinfo url ^ " failed: " ^ message))
      | SOME (url, HolbuildHttp.Response code) =>
          (SOME url,
           if successful_put_code code then HolbuildCacheBackend.Published
           else put_conflict url code)
  end
  handle Thread.Interrupt => raise Thread.Interrupt
       | e as Unavailable _ => raise e
       | e => (NONE, HolbuildCacheBackend.Conflict (General.exnMessage e))

fun curl_put_urls_at headers request =
  curl_put_urls_at_using (fn _ => fn _ => fn put => put ()) headers request

fun curl_put_urls headers request = #2 (curl_put_urls_at headers request)

(* Whether a PUT's Conflict, as curl_put_urls_at words it, is one a later try
   may not meet: no answer, or a 429 or 5xx answer. *)
fun transient_put_failure message =
  (String.isPrefix "PUT " message andalso String.isSubstring " failed: " message) orelse
  (case String.tokens (fn c => c = #" ") message of
       "HTTP" :: code :: "from" :: _ =>
         (case Int.fromString code of
              SOME code => transient (HolbuildHttp.Response code)
            | NONE => false)
     | _ => false)

fun curl_put_zstd {urls, src, size} =
  if disabled () then HolbuildCacheBackend.Skipped
  else #2 (with_write_urls urls (fn eligible =>
    let
      val compressed = temp_path "zstd-put"
      fun put () =
        if zstd_compress (hd eligible) src compressed then
          curl_put_urls_at (zstd_content_headers size) {urls = eligible, src = compressed}
        else
          curl_put_urls_at [] {urls = eligible, src = src}
    in
      remove_file_before (put () handle e => (File.remove_file compressed; raise e)) compressed
    end))
  handle e as Unavailable _ => raise e
       | e => HolbuildCacheBackend.Conflict (General.exnMessage e)

fun remote_action_key key =
  HolbuildHash.string_sha256 ("holbuild-remote-ac-v1\n" ^ key ^ "\n")

fun action_urls cache key = request_urls cache "ac" (remote_action_key key)
fun cas_urls cache sha256 = request_urls cache "cas" sha256

(* A real CAS PUT exercises the write policy applied by HTTP proxies. Keep
   its payload small, fixed and nonempty so a successful probe is harmless. *)
fun probe_write_access cache deadline =
  if !fail_closed orelse disabled () orelse Time.>= (Time.now (), deadline) then ()
  else
    let
      val payload = "holbuild cache write probe\n"
      val urls = cas_urls cache (HolbuildHash.string_sha256 payload)
      fun access url = write_access (put_endpoint url)
    in
      if List.exists (fn url => access url = Writable) urls then ()
      else
        case List.filter (fn url => access url = Unknown) urls of
            [] => ()
          | unknown =>
              (let val tmp = temp_path "write-probe"
               in
                 (write_text tmp payload;
                  HolbuildHttp.with_deadline (SOME deadline) (fn () =>
                    ignore (curl_put_urls [] {urls = unknown, src = tmp}));
                  File.remove_file tmp)
                 handle e => (File.remove_file tmp; raise e)
               end
               handle Error _ => () | IO.Io _ => () | OS.SysErr _ => ())
    end

fun lookup_blob cache sha256 =
  Redblackmap.peek (!(blob_map cache), sha256)

fun large_blob size =
  case Position.fromString size of
      SOME bytes => bytes >= Position.fromInt large_blob_bytes
    | NONE => false

fun blob_stall_timeout cache sha256 =
  case lookup_blob cache sha256 of
      SOME {size, ...} => if large_blob size then large_blob_stall_timeout_seconds else stall_timeout_seconds
    | NONE => stall_timeout_seconds

(* A worker's transfer threads share one handle. *)
val blobs_mutex = Mutex.mutex ()

fun remember_blob cache entry =
  let
    val blobs = blob_map cache
    val {sha256, ...} = entry
  in
    Mutex.lock blobs_mutex;
    blobs := Redblackmap.insert (!blobs, sha256, entry);
    Mutex.unlock blobs_mutex
  end

fun split_at_marker text =
  let
    val (header, tail) = Substring.position manifest_marker (Substring.full text)
  in
    if Substring.isEmpty tail then NONE
    else SOME (Substring.string header, Substring.string (Substring.triml (size manifest_marker) tail))
  end

fun parse_blob_line line =
  case String.tokens Char.isSpace line of
      ["blob", sha256, size] =>
        if HolbuildHash.valid_sha256 sha256 then
          SOME {sha256 = sha256, size = size}
        else NONE
    | _ => NONE

fun line_value name line =
  case String.tokens Char.isSpace line of
      [field, value] => if field = name then SOME value else NONE
    | _ => NONE

fun first_value name lines =
  case List.mapPartial (line_value name) lines of
      value :: _ => SOME value
    | [] => NONE

fun require_manifest_checksum lines manifest =
  case first_value "manifest-sha256" lines of
      SOME expected =>
        if HolbuildHash.valid_sha256 expected andalso
           Stats.timed Stats.Hash (fn () => HolbuildHash.string_sha256 manifest) = expected then ()
        else raise Error "remote action metadata manifest SHA256 mismatch"
    | NONE => raise Error "remote action metadata missing manifest SHA256"

fun require_manifest_size lines manifest =
  case first_value "manifest-size" lines of
      SOME expected =>
        if expected = Int.toString (size manifest) then ()
        else raise Error "remote action metadata manifest size mismatch"
    | NONE => raise Error "remote action metadata missing manifest size"

fun metadata_manifest text =
  let
    val (header, manifest) =
      Stats.timed Stats.Decode (fn () =>
        case split_at_marker text of
            SOME (header_text, manifest) =>
              (case String.tokens (fn c => c = #"\n") header_text of
                   lines as first :: _ =>
                     if first = metadata_header then (lines, manifest)
                     else raise Error "remote action metadata has unsupported header"
                 | [] => raise Error "remote action metadata is empty")
          | NONE => raise Error "remote action metadata missing manifest marker")
    val _ = require_manifest_checksum header manifest
  in
    Stats.timed Stats.Decode (fn () =>
      (require_manifest_size header manifest;
       {blobs = List.mapPartial parse_blob_line header, manifest = manifest}))
  end

fun metadata_text manifest blobs =
  String.concatWith "\n"
    ([metadata_header,
      "manifest-sha256 " ^ HolbuildHash.string_sha256 manifest,
      "manifest-size " ^ Int.toString (size manifest)] @
     map (fn {sha256, size} => "blob " ^ sha256 ^ " " ^ size) blobs @
     [manifest_marker ^ manifest])

(* If a GET sees only unusable or unreadable replicas, revalidate once in case the origin has a newer manifest. *)
fun fetch_action_using usable cache key =
  let
    val _ = Stats.manifest_read key
    val tmp = temp_path "action"
    fun cleanup () = File.remove_file tmp
    val passed_over = ref false
    val parsed = ref NONE
    fun usable_body path =
      let val action = metadata_manifest (File.read_text path)
      in
        if usable (#manifest action) then (parsed := SOME action; true)
        else (passed_over := true; false)
      end
      handle Error _ => (passed_over := true; false)
    val get = action_get ()
    fun again () = !passed_over andalso not (reads_revalidate ())
    fun revalidated () = Stats.retry (fn () => revalidating (fn () => fetch_action_using usable cache key))
    val result =
      curl_get_urls_by NONE get usable_body {urls = action_urls cache key, dst = tmp, timeout = stall_timeout_seconds}
      before cleanup ()
      handle e => (cleanup (); raise e)
  in
    case result of
        HolbuildCacheBackend.Hit => !parsed
      | HolbuildCacheBackend.Miss => if again () then revalidated () else NONE
      | HolbuildCacheBackend.Corrupt message =>
          if again () then revalidated () else (warn_restore_once message; NONE)
  end
  handle Thread.Interrupt => raise Thread.Interrupt
       | e as Unavailable _ => raise e
       | _ => NONE

fun remember_action cache {blobs, manifest} =
  (List.app (remember_blob cache) blobs; manifest)

fun fetch_action cache key = fetch_action_using (fn _ => true) cache key

fun get_action_using usable cache key = Option.map (remember_action cache) (fetch_action_using usable cache key)

fun get_action cache key = get_action_using (fn _ => true) cache key

datatype 'a action_probe = ActionFound of 'a | ActionMissing | ActionCorrupt | ActionUnreadable

fun probe_action cache key =
  let
    val tmp = temp_path "action"
    fun found () =
      ActionFound (remember_action cache (metadata_manifest (File.read_text tmp)))
      handle Error _ => ActionCorrupt
    val get = action_get ()
    val result =
      (case send_urls "GET" (action_urls cache key) tmp
              (fn url => get {url = url, dst = tmp, timeout = stall_timeout_seconds}) of
           SOME (_, HolbuildHttp.Response 200) => found ()
         | SOME (_, HolbuildHttp.Response 404) => ActionMissing
         | _ => ActionUnreadable)
      handle e => (File.remove_file tmp; raise e)
  in
    File.remove_file tmp; result
  end
  handle Thread.Interrupt => raise Thread.Interrupt
       | e as Unavailable _ => raise e
       | _ => ActionUnreadable

type run_entry = {text : string, outputs : (string * string) list, blobs : blob_entry list}

fun decode_run_entry key names {manifest = text, blobs} : run_entry =
  let
    val outputs = HolbuildTheoryCacheManifest.run_manifest_outputs key text
    val _ = Option.app (fn expected =>
      if HolbuildTheoryCacheManifest.run_outputs_named expected outputs then ()
      else raise Unavailable ("unexpected outputs in remote run entry " ^ key)) names
  in
    {text = text, outputs = outputs, blobs = blobs}
  end handle HolbuildTheoryCacheManifest.Error msg =>
    raise Unavailable ("invalid remote run entry " ^ key ^ ": " ^ msg)

val revalidate_run_action = get_status_with ["--retry", "0"] NONE (revalidation_headers true)

(* The proxy can retain a complete disk entry when it cannot revalidate it. *)
fun read_current_run_action {fallback_on_error} request =
  let val strict = revalidate_run_action request
  in
    if strict = HolbuildHttp.Response 404 orelse (fallback_on_error andalso transient strict) then
      let val status = get_status request
      in {status = status, disk_only = status = HolbuildHttp.Response 200} end
    else {status = strict, disk_only = false}
  end

fun validated_run_action_status {status, disk_only} =
  if disk_only then HolbuildHttp.Failed "could not revalidate the resident entry" else status

(* The outer metadata can have a damaged replica. A valid wrapper around
   an invalid run manifest is instead an unavailable run entry. The
   consumer inspects outputs after the metadata request has finished, so
   its CAS requests can use the cache's transport breaker independently. *)
fun find_run_entry_using get_for_read send_get cache key names use_entry =
  let
    fun read [] = NONE
      | read urls =
          let
            val tmp = temp_path "run-action"
            val parsed = ref NONE
            val corrupt = ref false
            fun usable path =
              let val action = metadata_manifest (File.read_text path)
              in parsed := SOME action; true end
              handle Error _ => (corrupt := true; false)
            val get = get_for_read ()
            fun request () =
              send_get NONE (fn result => result) usable "GET" urls tmp
                (fn url => get {url = url, dst = tmp, timeout = stall_timeout_seconds})
            fun retry_corrupt () = !corrupt andalso not (reads_revalidate ())
            fun unreadable msg =
              if retry_corrupt () then
                Stats.retry (fn () => revalidating (fn () => required (fn () => read urls)))
              else raise Unavailable msg
            val status = (request () before File.remove_file tmp)
              handle Thread.Interrupt => (File.remove_file tmp; raise Thread.Interrupt)
                   | e as Unavailable _ =>
                       (File.remove_file tmp; if retry_corrupt () then NONE else raise e)
                   | _ => (File.remove_file tmp; NONE)
          in
            case status of
                SOME (url, HolbuildHttp.Response 200) =>
                  let
                    val metadata = valOf (!parsed)
                    val entry = decode_run_entry key names metadata
                    val _ = remember_action cache metadata
                  in
                    case use_entry entry of
                        SOME result => SOME result
                      | NONE => read (List.filter (fn candidate => candidate <> url) urls)
                  end
              | SOME (_, HolbuildHttp.Response 404) =>
                  if !corrupt then unreadable ("corrupt remote action entry " ^ key) else NONE
              | _ => unreadable ("could not read remote action entry " ^ key)
          end
  in
    Stats.manifest_read key;
    read (action_urls cache key)
  end

fun find_run_entry cache key names use_entry =
  find_run_entry_using action_get send_urls_using cache key names use_entry

fun get_run_entry cache key names = find_run_entry cache key names SOME

fun get_current_run_entry cache key names =
  find_run_entry_using (fn () => #status o read_current_run_action {fallback_on_error = true})
    (send_urls_probing NONE) cache key names SOME

fun get_revalidated_run_entry cache key names =
  find_run_entry_using (fn () => validated_run_action_status o read_current_run_action {fallback_on_error = false})
    (send_urls_probing NONE) cache key names SOME

fun action_metadata cache key text =
  let
    val refs = HolbuildCacheTransfer.unique_blobs text
    val known_blobs = List.mapPartial (lookup_blob cache) refs
    val _ =
      if length refs = length known_blobs then ()
      else raise Error ("remote action is missing published blob metadata for " ^ key)
  in
    metadata_text text known_blobs
  end

(* Optional replica maintenance must not trip the primary's breaker. *)
fun repair_action_replicas cache {key, text, attempts, should_replace} =
  if tripped () then ()
  else
    let
      val urls = write_urls (action_urls cache key)
      val download = temp_path "action-repair-get"
      val upload = temp_path "action-repair-put"
      fun cleanup () = (File.remove_file download; File.remove_file upload)
      val get = action_get ()
      fun repair url =
        let
          fun warning detail =
            warn_restore_once ("could not reconcile cache replica " ^ redact_userinfo url ^ ": " ^ detail)
          fun loop remaining =
            case traced "GET" url download (fn () => get {url = url, dst = download, timeout = stall_timeout_seconds}) of
                HolbuildHttp.Response 404 => ()
              | HolbuildHttp.Response 200 =>
                  if not (should_replace (#manifest (metadata_manifest (File.read_text download)))) then ()
                  else if remaining = 0 then warning "entry still needs repair"
                  else
                    (case put_status NONE ignore {headers = [], cli_options = []} {url = url, src = upload} of
                         HolbuildHttp.Response code =>
                           if successful_put_code code orelse remaining > 1 then loop (remaining - 1)
                           else warning ("HTTP " ^ Int.toString code ^ " during repair")
                       | HolbuildHttp.Failed message =>
                           if remaining > 1 then loop (remaining - 1) else warning message)
              | result =>
                  HolbuildStatus.cache_trace
                    ("cache replica repair skipped: " ^ redact_userinfo url ^
                     (case result of HolbuildHttp.Failed message => ": " ^ message
                                   | HolbuildHttp.Response code => ": HTTP " ^ Int.toString code))
        in
          loop attempts handle Error detail => warning detail
                             | IO.Io {name, function, ...} => warning (function ^ ": " ^ name)
                             | OS.SysErr (detail, _) => warning detail
        end
    in
      if null urls then ()
      else
        (write_text upload (action_metadata cache key text);
         List.app repair urls;
         cleanup ())
        handle Error detail => (cleanup (); warn_restore_once detail)
             | IO.Io {name, function, ...} => (cleanup (); warn_restore_once (function ^ ": " ^ name))
             | OS.SysErr (detail, _) => (cleanup (); warn_restore_once detail)
    end

fun repair_run_action_replicas cache
    {key, entry = {text, outputs}, attempts, allow_unreachable, lost_blob, conflict, begin_repair, check_cancelled} =
  let
    val decode = decode_run_entry key (SOME (map #1 outputs))
    fun matches (resident : run_entry) = #outputs resident = outputs
    val download = temp_path "action-repair-get"
    val upload = temp_path "action-repair-put"
    fun cleanup () = (File.remove_file download; File.remove_file upload)
    fun unavailable url detail =
      raise Unavailable ("could not repair cache replica " ^ redact_userinfo url ^ ": " ^ detail)
    fun read on_transient url =
      case traced "GET" url download (fn () =>
        validated_run_action_status (read_current_run_action {fallback_on_error = false}
          {url = url, dst = download, timeout = stall_timeout_seconds})) of
          HolbuildHttp.Response 404 => NONE
        | HolbuildHttp.Response 200 =>
            (SOME (decode (metadata_manifest (File.read_text download)))
             handle Error detail => unavailable url detail)
        | result as HolbuildHttp.Response code =>
            (if transient result then on_transient else unavailable) url ("GET returned HTTP " ^ Int.toString code)
        | HolbuildHttp.Failed detail => on_transient url detail
    fun eligible on_transient url =
      case read on_transient url of
          NONE => NONE
        | SOME current =>
            if matches current then NONE
            else if lost_blob (#outputs current) then SOME (url, current)
            else (conflict (); NONE)
    fun repair url old remaining =
      if matches old then ()
      else
        let val lost = lost_blob (#outputs old)
        in
          case read unavailable url of
              NONE => ()
            | SOME current =>
                if #text current <> #text old then
                  if remaining = 0 then unavailable url "entry kept changing"
                  else repair url current (remaining - 1)
                else if not lost then conflict ()
                else if remaining = 0 then unavailable url "entry still needs repair"
                else
                  (check_cancelled ();
                   case put_status NONE ignore {headers = [], cli_options = ["--retry", "0"]}
                          {url = url, src = upload} of
                       HolbuildHttp.Response code =>
                         if successful_put_code code then
                           (case read unavailable url of
                                NONE => unavailable url "entry disappeared after publication"
                              | SOME stored => repair url stored (remaining - 1))
                         else unavailable url ("PUT returned HTTP " ^ Int.toString code)
                     | HolbuildHttp.Failed detail => unavailable url detail)
        end
    fun run () =
      let
        val unanswered = ref NONE
        fun record_failure url detail =
          if allow_unreachable then (unanswered := SOME (url, detail); NONE)
          else unavailable url detail
      in
        case List.mapPartial (eligible record_failure) (action_urls cache key) of
            [] => ()
          | replicas =>
              (Option.app (fn (url, detail) => unavailable url detail) (!unanswered);
               begin_repair ();
               write_text upload (action_metadata cache key text);
               (* Keep the preferred replica eligible for another attempt if a backup fails. *)
               List.app (fn (url, old) => repair url old attempts) (rev replicas))
      end
  in
    (run () before cleanup ()) handle e => (cleanup (); raise e)
  end

fun publish_action_metadata_at_using put cache key metadata =
  let
    val tmp = temp_path "action-put"
    val urls = action_urls cache key
    fun cleanup () = File.remove_file tmp
    fun publish () =
      ((write_text tmp metadata; put [] {urls = urls, src = tmp} before cleanup ())
       handle e => (cleanup (); raise e))
  in
    publish ()
  end

val publish_action_metadata_at = publish_action_metadata_at_using curl_put_urls_at

fun publish_action_metadata cache key metadata = #2 (publish_action_metadata_at cache key metadata)

(* Checked first, as the blobs an action lists go unpublished while the
   remote cache is disabled. *)
fun publish_action cache {key, text} =
  if disabled () then HolbuildCacheBackend.Skipped
  else publish_action_metadata cache key (action_metadata cache key text)
  handle e as Unavailable _ => raise e
       | e => HolbuildCacheBackend.Conflict (General.exnMessage e)

(* Refresh the other replicas after a replacement so they don't keep serving old bytes.
   These best-effort writes don't trip the breaker and stop on interruption. *)
val replica_stall_seconds = 2
val refresh_replicas = ref true
fun refresh_action_replicas cache key metadata taken =
  case List.filter (fn url => SOME url <> taken) (write_urls (action_urls cache key)) of
      [] => ()
    | urls =>
        if tripped () orelse not (!refresh_replicas) then ()
        else
          let
            val tmp = temp_path "action-replica-put"
            fun put url = put_status_within replica_stall_seconds NONE ignore
              {headers = [], cli_options = []} {url = url, src = tmp}
            fun skipped detail url =
              HolbuildStatus.cache_trace ("cache replica refresh skipped: " ^ redact_userinfo url ^ ": " ^ detail)
            fun report (url, HolbuildHttp.Response code) =
                  if successful_put_code code then () else skipped ("HTTP " ^ Int.toString code) url
              | report (url, HolbuildHttp.Failed message) = skipped message url
          in
            (write_text tmp metadata;
             ListPair.app report (urls, probe_all put urls);
             File.remove_file tmp)
            handle e => (File.remove_file tmp;
                         HolbuildStatus.cache_trace ("cache replica refresh failed: " ^ General.exnMessage e))
          end

(* The HTTP write is unconditional.  Callers must authorize replacement from
   action-kind-specific semantics before using this operation. *)
fun replace_action_unconditionally cache request = publish_action cache request

(* For an entry that is replaced in place as it changes (a checkpoint index,
   say), which a reader takes from whichever node it asks: replaced as above,
   then sent to every node.  Not for entries whose replicas are ranked by
   strength (theory actions), which repair_action_replicas handles. *)
fun replace_action_everywhere cache {key, text} =
  if disabled () then HolbuildCacheBackend.Skipped
  else
    let val metadata = action_metadata cache key text
    in
      case publish_action_metadata_at cache key metadata of
          (taken, HolbuildCacheBackend.Published) =>
            (refresh_action_replicas cache key metadata taken; HolbuildCacheBackend.Published)
        | (_, result) => result
    end
    handle e as Unavailable _ => raise e
         | e => HolbuildCacheBackend.Conflict (General.exnMessage e)

fun put_action_if fits cache policy {key, text} =
  if disabled () then HolbuildCacheBackend.Skipped
  else
    let
      val urls = action_urls cache key
      val metadata = action_metadata cache key text
    in
      case get_action cache key of
          SOME existing =>
            (case policy of
                 HolbuildCacheBackend.PutIfAbsent => HolbuildCacheBackend.Conflict (hd urls)
               | HolbuildCacheBackend.PutIfAbsentOrSame =>
                   if existing = text then HolbuildCacheBackend.AlreadyPresent
                   else HolbuildCacheBackend.Conflict (hd urls))
        | NONE => if fits () then publish_action_metadata cache key metadata else HolbuildCacheBackend.Skipped
    end
  handle e as Unavailable _ => raise e
       | e => HolbuildCacheBackend.Conflict (General.exnMessage e)

fun put_action cache policy entry = put_action_if (fn () => true) cache policy entry

fun put_run_action check cache names {key, text} =
  if disabled () then HolbuildCacheBackend.Skipped
  else
    let
      fun before_put observe url put =
        let
          val _ = check ()
          val result = traced "GET" url "/dev/null" (fn () =>
            #status (read_current_run_action {fallback_on_error = false}
              {url = url, dst = "/dev/null", timeout = stall_timeout_seconds}))
          val _ = observe result
        in
          case result of
              HolbuildHttp.Response 404 => (check (); put ())
            (* A resident goes through the worker's checked reconciliation. *)
            | HolbuildHttp.Response code =>
                if successful_put_code code then HolbuildHttp.Response 409 else result
            | _ => result
        end
    in
      case get_run_entry cache key (SOME names) of
          SOME existing =>
            if #text existing = text then HolbuildCacheBackend.AlreadyPresent
            else HolbuildCacheBackend.Conflict (hd (action_urls cache key))
        | NONE =>
            #2 (publish_action_metadata_at_using (curl_put_urls_at_using before_put) cache key
                  (action_metadata cache key text))
    end
  handle Thread.Interrupt => raise Thread.Interrupt
       | e as Unavailable _ => raise e
       | e => HolbuildCacheBackend.Conflict (General.exnMessage e)

fun has_blob cache sha256 = Option.isSome (lookup_blob cache sha256)

(* Action entries can outlive their blobs. Only a 404 establishes that a blob is gone. *)
fun blob_present cache sha256 =
  let val urls = cas_urls cache sha256
  in
    case send_urls "HEAD" urls "" head_status of
        SOME (_, HolbuildHttp.Response 404) => false
      | _ => true
  end
  handle e as Unavailable _ => raise e
       | _ => true

(* Only a HEAD 200 lets publication skip uploading the blob. *)
fun blob_confirmed cache sha256 =
  (case send_urls "HEAD" (cas_urls cache sha256) "" head_status of
       SOME (_, HolbuildHttp.Response 200) => true
     | _ => false)
  handle e as Unavailable _ => raise e
       | _ => false

(* An origin-confirmed 404 is distinct from an unmarked 404 from an older cache. *)
datatype blob_probe = BlobPresent | BlobMissing | BlobUnknown

fun blob_probe cache sha256 =
  let
    val mutex = Mutex.mutex ()
    val marked_urls = ref []
    fun request url =
      let val (result, marked) = head_refresh url
      in
        with_mutex mutex (fn () =>
          marked_urls := (if marked then url :: !marked_urls
                          else List.filter (fn u => u <> url) (!marked_urls)));
        result
      end
    fun marked url = with_mutex mutex (fn () => List.exists (fn u => u = url) (!marked_urls))
  in
    case send_urls "HEAD" (cas_urls cache sha256) "" request of
        SOME (_, HolbuildHttp.Response 200) => BlobPresent
      | SOME (url, HolbuildHttp.Response 404) => if marked url then BlobMissing else BlobUnknown
      | _ => BlobUnknown
  end
  handle Thread.Interrupt => raise Thread.Interrupt
       | _ => BlobUnknown

fun get_blob_to_null headers timeout url =
  if HolbuildRemoteCacheConfig.uses_libcurl () then
    #1 (observe_request url (fn () =>
      HolbuildHttp.get_zstd {url = url, dst = "/dev/null", headers = headers, timeout = timeout}))
  else
    cli_status timeout (curl_headers ("Accept-Encoding: zstd" :: headers) @ ["-o", "/dev/null"]) url

(* A node can answer an ordinary HEAD for a blob its store lost. *)
fun blob_get_status cache sha256 =
  send_urls "GET" (cas_urls cache sha256) ""
    (get_blob_to_null (revalidation_headers (reads_revalidate ())) (blob_stall_timeout cache sha256))

fun blob_served cache sha256 =
  (case blob_get_status cache sha256 of
       SOME (_, HolbuildHttp.Response 404) => false
     | _ => true)
  handle e as Unavailable _ => raise e
       | _ => true

fun run_blob_served cache headers sha256 =
  let
    val get = get_blob_to_null headers (blob_stall_timeout cache sha256)
    (* Only a marked miss is decisive. Otherwise a GET decides the read's
       outcome, including when a refresh request gets an origin error. *)
    fun request url =
      case head_refresh_with ["--retry", "0"] url of
          (HolbuildHttp.Response 404, true) => HolbuildHttp.Response 404
        | _ => get url
    val status = required (fn () =>
      send_urls_probing NONE NONE (fn result => result) (fn _ => true) "GET" (cas_urls cache sha256) "" request)
  in
    case status of
      SOME (_, HolbuildHttp.Response 200) => true
    | SOME (_, HolbuildHttp.Response 404) => false
    | SOME (url, HolbuildHttp.Response code) =>
        raise Unavailable ("remote cache GET " ^ redact_userinfo url ^ " returned HTTP " ^ Int.toString code)
    | SOME (url, HolbuildHttp.Failed detail) =>
        raise Unavailable ("remote cache GET " ^ redact_userinfo url ^ " failed: " ^ detail)
    | NONE => raise Unavailable ("could not read remote blob " ^ sha256)
  end

fun run_blobs_served cache hashes =
  let
    val check = run_blob_served cache (revalidation_headers (reads_revalidate ()))
  in
    case hashes of
        [] => true
      | [hash] => check hash
      | hashes =>
          let fun probe hash = let val served = check hash in fn () => served end
          in List.all (fn result => result ()) (map_probes probe (fn e => fn () => raise e) hashes) end
  end

(* GET rather than HEAD: a node can answer HEAD for a blob its store lost. *)
fun action_lost_blob cache manifest =
  required (fn () =>
    List.exists (not o blob_served cache) (HolbuildCacheTransfer.unique_blobs manifest))

fun blob_confirmed_by_get cache sha256 =
  (case blob_get_status cache sha256 of
       SOME (_, HolbuildHttp.Response 200) => true
     | _ => false)
  handle Unavailable _ => false

fun fetch_cas_blob active get cache {hash, dst, timeout, size} =
  (case curl_get_urls_by active get (fn _ => true)
                         {urls = cas_urls cache hash, dst = dst, timeout = timeout} of
       HolbuildCacheBackend.Hit =>
         if Option.isSome size andalso SOME (Position.toString (FS.fileSize dst)) <> size then
           HolbuildCacheBackend.Corrupt ("downloaded blob size mismatch: " ^ hash)
         else if Stats.timed Stats.Hash (fn () => HolbuildHash.file_sha256 dst) <> hash then
           HolbuildCacheBackend.Corrupt ("downloaded blob SHA256 mismatch: " ^ hash)
         else HolbuildCacheBackend.Hit
     | result as HolbuildCacheBackend.Corrupt message =>
         (Option.app (fn _ => warn_restore_once message) size; result)
     | other => other)
  handle Thread.Interrupt => raise Thread.Interrupt
       | e as Unavailable _ => raise e
       | e => HolbuildCacheBackend.Corrupt (General.exnMessage e)

fun fetch_listed_blob active cache {hash, dst, size} =
  let
    val large = large_blob size
    (* Guarded reads run inside the fill's bounded transfer pool. *)
    val headers = revalidation_headers (reads_revalidate ())
    val get = if large andalso not (Option.isSome active) then get_status_parallel_decode headers
              else get_status_using active headers
    val timeout = if large then large_blob_stall_timeout_seconds else stall_timeout_seconds
  in
    fetch_cas_blob active get cache {hash = hash, dst = dst, timeout = timeout, size = SOME size}
  end

fun fetch_blob_using active cache {hash, dst} =
  case lookup_blob cache hash of
      NONE => HolbuildCacheBackend.Miss
    | SOME {size, ...} => fetch_listed_blob active cache {hash = hash, dst = dst, size = size}

val fetch_blob = fetch_blob_using NONE
fun fetch_blob_while active = fetch_blob_using (SOME active)

fun fetch_unlisted_blob_within timeout cache {hash, dst} =
  fetch_cas_blob NONE (get_status_parallel_decode (revalidation_headers (reads_revalidate ())))
    cache {hash = hash, dst = dst, timeout = timeout, size = NONE}

fun fetch_unlisted_blob cache (request as {hash, ...}) =
  fetch_unlisted_blob_within (blob_stall_timeout cache hash) cache request

fun fetch_run_output cache {hash, dst, size} =
  case size of
      SOME bytes => fetch_listed_blob NONE cache {hash = hash, dst = dst, size = bytes}
    | NONE => fetch_unlisted_blob_within stall_timeout_seconds cache {hash = hash, dst = dst}

fun put_blob_using upload cache {hash, src} =
  let
    val size = Position.toString (FS.fileSize src)
    val result =
      upload {urls = cas_urls cache hash, src = src, size = size}
  in
    case result of
        HolbuildCacheBackend.Published => (remember_blob cache {sha256 = hash, size = size}; result)
      | HolbuildCacheBackend.AlreadyPresent => (remember_blob cache {sha256 = hash, size = size}; result)
      | other => other
  end
  handle e as Unavailable _ => raise e
       | e => HolbuildCacheBackend.Conflict (General.exnMessage e)

val put_blob = put_blob_using curl_put_zstd

(* With a short deadline, send the file without waiting for compression
   or an optional HTTP 100 Continue response. *)
val put_blob_uncompressed = put_blob_using (fn {urls, src, ...} =>
  #2 (with_write_urls urls (fn eligible => curl_put_urls_at ["Expect:"] {urls = eligible, src = src})))

fun publish_blob cache {hash, src} =
  let val sha256 = HolbuildHash.file_sha256 src
  in
    if sha256 = hash then put_blob cache {hash = hash, src = src}
    else HolbuildCacheBackend.Conflict ("blob SHA256 mismatch: expected " ^ hash ^ " got " ^ sha256)
  end
  handle e as Unavailable _ => raise e
       | e => HolbuildCacheBackend.Conflict (General.exnMessage e)

(* For a src the caller hashed in this process and has not changed since:
   the upload skips hashing it again. *)
val publish_hashed_blob = put_blob

end

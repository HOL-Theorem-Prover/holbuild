use "tests/lib/remote-cache-prerequisites.sml";
use "sml/cache/remote_cache.sml";

fun assert message condition = if condition then () else raise Fail message;
val url = valOf (OS.Process.getEnv "HTTP_TEST_URL");
val dir = valOf (OS.Process.getEnv "HTTP_TEST_DIR");
val cache = HolbuildRemoteCache.remote url;
val _ = HolbuildRemoteCacheConfig.set_url url;
(* Until the client is set up, requests go through the curl command. *)
val _ = assert "the curl command takes a HEAD answered with Content-Length -1"
               (HolbuildRemoteCache.blob_confirmed cache "negative-length");
val _ = HolbuildRemoteCacheConfig.setup_client ();

fun fetch path = HolbuildRemoteCache.fetch_unlisted_blob cache {hash = path, dst = dir ^ "/cache-client.out"};
val _ = assert "the remote cache reads a 404 as a miss" (fetch "missing" = HolbuildCacheBackend.Miss);
val _ = assert "the remote cache reads a 500 as corrupt"
               (case fetch "error" of
                    HolbuildCacheBackend.Corrupt message => String.isSubstring "HTTP 500" message
                  | _ => false);

(* Capture the budget at the transport boundary. A cache node refilling a
   large listed blob has a longer stall budget. *)
val timeout_seen = ref 0;
structure HolbuildHttp =
struct
  open HolbuildHttp
  fun get_zstd {url, dst, timeout} =
    (timeout_seen := timeout; (Response 200, Identity))
end;
use "sml/cache/remote_cache.sml";
val cache = HolbuildRemoteCache.remote url;
fun listed digest bytes = HolbuildRemoteCache.remember_blob cache {sha256 = digest, size = bytes};
fun budget digest =
  (assert "blob served" (HolbuildRemoteCache.blob_confirmed_by_get cache digest); !timeout_seen);
val _ = listed "large" "67108864";
val _ = listed "small" "67108863";
val _ = assert "a large listed blob gets the long stall budget" (budget "large" = 120);
val _ = assert "a smaller listed blob keeps the usual stall budget" (budget "small" = 30);
val _ = assert "an unlisted blob keeps the usual stall budget" (budget "unlisted" = 30);

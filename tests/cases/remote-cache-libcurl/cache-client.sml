use "tests/lib/remote-cache-prerequisites.sml";
use "sml/cache/remote_cache.sml";

fun assert message condition = if condition then () else raise Fail message
val url = valOf (OS.Process.getEnv "HTTP_TEST_URL")
val dir = valOf (OS.Process.getEnv "HTTP_TEST_DIR")
val _ = HolbuildRemoteCacheConfig.set_url url
(* Until the client is set up, requests go through the curl command. *)
val _ = assert "the curl command takes a HEAD answered with Content-Length -1"
               (HolbuildRemoteCache.head_status (url ^ "/negative-length") = HolbuildHttp.Response 200)
val _ = HolbuildRemoteCacheConfig.setup_client ()

(* A GET of a blob an action entry lists as large waits longer for a node
   that refills it from the shared store; others keep the usual budget. *)
local
  val cache = HolbuildRemoteCache.remote url
  fun listed sha256 size = HolbuildRemoteCache.remember_blob cache {sha256 = sha256, size = size}
  fun budget sha256 = HolbuildRemoteCache.blob_stall_timeout cache sha256
  val _ = listed "large" "67108864"
  val _ = listed "small" "67108863"
in
  val _ = assert "a large listed blob gets the long stall budget" (budget "large" = 120)
  val _ = assert "a smaller listed blob keeps the usual stall budget" (budget "small" = 30)
  val _ = assert "an unlisted blob keeps the usual stall budget" (budget "unlisted" = 30)
end

val _ = assert "the remote cache reads a 404 as a miss"
               (HolbuildRemoteCache.curl_get {url = url ^ "/missing", dst = dir ^ "/missing.out"}
                = HolbuildCacheBackend.Miss)
val _ = assert "the remote cache reads a 500 as corrupt"
               (case HolbuildRemoteCache.curl_get {url = url ^ "/error", dst = dir ^ "/error.out"} of
                    HolbuildCacheBackend.Corrupt message => String.isSubstring "HTTP 500" message
                  | _ => false)

(* Stop once the TLS server accepts the first connection. Its certificate is
   untrusted, so a CA-directory fallback must consult the guard again. *)
val tls_cache = HolbuildRemoteCache.remote (valOf (OS.Process.getEnv "HTTPS_TEST_URL"))
val tls_hash = HolbuildHash.string_sha256 "ok\n"
val _ = HolbuildRemoteCache.remember_blob tls_cache {sha256 = tls_hash, size = "3"}
fun tls_accepted () =
  let val path = dir ^ "/tls-accepted"
  in
    if HolbuildFileUtil.path_exists path then valOf (Int.fromString (HolbuildFileUtil.read_text path)) else 0
  end
val before_connect = tls_accepted ()
val _ = HolbuildRemoteCache.fail_closed := true
val _ = assert "a stopped guarded fetch does not succeed"
  ((ignore (HolbuildRemoteCache.fetch_blob_while (fn () => tls_accepted () = before_connect)
      tls_cache {hash = tls_hash, dst = dir ^ "/tls-guarded.out"}); false)
   handle HolbuildRemoteCache.Unavailable _ => true)
val _ = assert ("a stopped guarded fetch connects once, got " ^ Int.toString (tls_accepted () - before_connect))
  (tls_accepted () = before_connect + 1)

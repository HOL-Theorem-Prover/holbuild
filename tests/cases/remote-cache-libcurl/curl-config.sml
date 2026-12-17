use "tests/lib/cache-primitives.sml";
use "sml/core/offline.sml";
use "sml/core/http.sml";
use "sml/cache/remote_cache_config.sml";

fun assert message condition = if condition then () else raise Fail message
fun user text =
  case HolbuildRemoteCacheConfig.parse_curl_config text of
      [] => NONE
    | [("user", value)] => SOME value
    | _ => raise Fail "expected one user option"
val _ = assert "unquoted user" (user "user = name:secret\n" = SOME "name:secret")
val _ = assert "user with colon separator" (user "user: name:secret" = SOME "name:secret")
val _ = assert "user with space separator" (user "  user name:secret  \n" = SOME "name:secret")
val _ = assert "user with a run of separators" (user "user : = \"name:secret\"" = SOME "name:secret")
val _ = assert "--user" (user "--user name:secret" = SOME "name:secret")
val _ = assert "a dashed option followed by = is refused, as curl reads it into the value"
               ((ignore (user "--user = name:secret"); false)
                handle HolbuildRemoteCacheConfig.Error _ => true)
val _ = assert "quoted user with escapes"
               (user "user = \"na me:se\\\"cr\\\\et\"\n" = SOME "na me:se\"cr\\et")
val _ = assert "comments and blank lines"
               (user "# credentials\n\n# user = other:one\nuser = name:secret\n" = SOME "name:secret")
val _ = assert "no user" (user "# nothing here\n" = NONE)
val config = OS.FileSys.tmpName ()
val _ =
  let
    val out = TextIO.openOut config
    val _ = (TextIO.output (out, "user = name:secret\nproxy = http://proxy\n"); TextIO.closeOut out)
    val _ = HolbuildRemoteCacheConfig.set_local_curl_config (SOME config)
    val _ = HolbuildRemoteCacheConfig.set_url "http://127.0.0.1:1"
    val _ = HolbuildRemoteCacheConfig.setup_client ()
  in
    OS.FileSys.remove config;
    assert "an unsupported option makes the client use curl" (not (HolbuildRemoteCacheConfig.uses_libcurl ()))
  end

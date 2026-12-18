use "tests/lib/cache-primitives.sml";
use "sml/core/offline.sml";
use "sml/core/cache_request_stats.sml";
use "sml/core/http.sml";
use "sml/cache/remote_cache_config.sml";

fun assert message condition = if condition then () else raise Fail message
fun user text = HolbuildRemoteCacheConfig.parse_curl_config_user text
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
val _ = assert "an unsupported option is reported by name"
               ((ignore (user "user = name:secret\nproxy = http://proxy\n"); false)
                handle HolbuildRemoteCacheConfig.Error message => String.isSubstring "proxy" message)

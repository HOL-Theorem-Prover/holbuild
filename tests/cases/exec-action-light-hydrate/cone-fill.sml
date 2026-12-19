val () = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";

val cache = valOf (OS.Process.getEnv "FILL_CACHE");
val url = valOf (OS.Process.getEnv "FILL_REMOTE");
val () = HolbuildRemoteCacheConfig.set_url url;
val () = HolbuildRemoteCacheConfig.setup_client ();
val remote = HolbuildRemoteCache.remote url;
val keys = String.tokens Char.isSpace (valOf (OS.Process.getEnv "FILL_KEYS"));
val budget = Time.fromSeconds (valOf (LargeInt.fromString (valOf (OS.Process.getEnv "FILL_BUDGET"))));
val () = HolbuildRemoteCache.fail_closed := true;
val () = HolbuildFSCacheBackend.ensure_layout (HolbuildFSCacheBackend.filesystem cache);
val hints = List.foldl
  (fn (key, entries) =>
    Binarymap.insert (entries, key,
      {text = valOf (HolbuildRemoteCache.get_action remote key), reason = HolbuildBuildExecWorkerInputs.LocalMiss}))
  (Binarymap.mkDict String.compare) keys;
val timer = Timer.startRealTimer ();
val () = HolbuildBuildExecWorkerCache.fill_cone_hints
  {cache = cache, remote = remote, hints = hints, deadline = Time.+ (Time.now (), budget),
   cancelled = fn () => false, attempt = "test"};
val () = if Time.< (Timer.checkRealTimer timer, Time.+ (budget, Time.fromSeconds 5)) then ()
         else raise Fail "fill exceeded its deadline";

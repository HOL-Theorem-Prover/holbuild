open Thread;
use "vendor/hol/tools-poly/poly/Binarymap.sig";
use "vendor/hol/tools-poly/poly/Binarymap.sml";
use "sml/sha256.sml";
use "sml/bounded_output.sml";
use "sml/spawn.sml";
use "sml/temp_path.sml";
use "sml/hash.sml";
use "sml/core/process_group.sml";
use "sml/core/file_util.sml";
use "sml/core/stat_cache.sml";

val store = valOf (OS.Process.getEnv "VERIFY_STORE");
val mode = valOf (OS.Process.getEnv "VERIFY_MODE");
structure HolbuildStatCache =
struct
  open HolbuildStatCache
  fun same_ident stamps =
    (if mode = "evict" then OS.FileSys.rename {old = store, new = store ^ ".evicted"} else ();
     HolbuildStatCache.same_ident stamps)
end;
use "sml/core/module_verification.sml";

val reads = ref 0;
val hashes = ref 0;
val fake_id = "\000\t\n\\abc\255";

fun present path = OS.FileSys.access (path, []);

fun wait_for_peer _ =
  let
    val mine = store ^ "." ^ mode;
    val peer = store ^ "." ^ (if mode = "A" then "B" else "A");
    fun wait 0 = raise Fail "other process did not reach its read"
      | wait n =
          if present peer then ()
          else (OS.Process.sleep (Time.fromMilliseconds 10); wait (n - 1));
  in TextIO.closeOut (TextIO.openOut mine); wait 1000 end;

fun read_id path =
  (reads := !reads + 1;
   if mode = "A" orelse mode = "B" then wait_for_peer path else ();
   HolbuildModuleVerification.read_id path);

fun hash path = (hashes := !hashes + 1; HolbuildHash.file_sha256 path);

val inspect = HolbuildModuleVerification.inspect_with_stamp
  {store = store, read_id = read_id, read_sha256 = hash};
fun verify name = Option.map #2 (inspect name);
fun check name id =
  let val expected = HolbuildHash.file_sha256 (OS.Path.concat (store, name))
  in
    if verify name = SOME {sha256 = expected, id = id} then ()
    else raise Fail ("wrong digest or ID for " ^ name)
  end;

fun count n =
  if (!reads, !hashes) = (n, n) then () else
    raise Fail ("unexpected header and digest reads: " ^ Int.toString (!reads) ^ ", " ^ Int.toString (!hashes));

val _ =
  case mode of
      "A" => (check "A" (SOME fake_id); count 1)
    | "B" => (check "B" NONE; count 1)
    | "hit" => (check "A" (SOME fake_id); check "B" NONE; count 0)
    | "rewrite" => (check "A" (SOME fake_id); check "B" NONE; count 1)
    | "racy-hit" =>
        let
          val path = OS.Path.concat (store, "fresh")
          val _ = HolbuildFileUtil.write_text path (HolbuildFileUtil.read_text (OS.Path.concat (store, "A")))
          val stamp = valOf (HolbuildStatCache.stat_ident path)
          val digest = HolbuildHash.file_sha256 path
          val record = OS.Path.concat (store, ".verified-modules-v2/fresh.stamp")
          val _ = HolbuildFileUtil.write_text record
                    (HolbuildStatCache.ident_text stamp ^ "\t" ^ digest ^ "\t" ^ String.toString fake_id)
        in
          check "fresh" (SOME fake_id); count 1
        end
    | "racy" =>
        let
          val path = OS.Path.concat (store, "A")
          val stamp = OS.FileSys.modTime path
          val record = OS.Path.concat (store, ".verified-modules-v2/A.stamp")
          val previous = HolbuildFileUtil.read_text record
          val data = HolbuildFileUtil.read_text path
          val output = BinIO.openOut path
          val _ = BinIO.output (output, Byte.stringToBytes (String.substring (data, 0, 44) ^ "B"))
          val _ = BinIO.closeOut output
          val _ = OS.FileSys.setTime (path, SOME stamp)
        in
          check "A" (SOME fake_id); check "B" NONE; count 1;
          if HolbuildFileUtil.read_text record = previous then ()
          else raise Fail "recorded a racy rewrite"
        end
    | "evict" =>
        (check "A" (SOME fake_id); count 1;
         if present store then raise Fail "verification recreated the evicted store" else ())
    | "seed-scaling" =>
        let
          fun path name = OS.Path.concat (store, name)
          val a_digest = HolbuildHash.file_sha256 (path "A")
          val b_digest = HolbuildHash.file_sha256 (path "B")
          val stream = OS.FileSys.openDir store
          fun entries acc =
            case OS.FileSys.readDir stream of
                NONE => rev acc
              | SOME name =>
                  if name = "A" orelse name = "B" orelse String.isSuffix ".pmo" name then
                    let
                      val ident = valOf (HolbuildStatCache.stat_ident (path name))
                      val (digest, id) = if name = "B" then (b_digest, "-")
                                         else (a_digest, String.toString fake_id)
                      val _ = HolbuildFileUtil.write_text (path (".verified-modules-v2/" ^ name ^ ".stamp"))
                                (HolbuildStatCache.ident_text ident ^ "\t" ^ digest ^ "\t" ^ id)
                    in entries ((name ^ "\t" ^ HolbuildStatCache.ident_text ident ^ "\t" ^ digest ^ "\n") :: acc) end
                  else entries acc
          val legacy = "holbuild-stat-cache-v4\n" ^ String.concat (entries [])
          val _ = OS.FileSys.closeDir stream
        in HolbuildFileUtil.write_text (path ".verified-modules") legacy end
    | "seed" =>
        (case verify (valOf (OS.Process.getEnv "VERIFY_MODULE")) of
             SOME {id = SOME _, ...} => count 1
           | _ => raise Fail "fixture did not have a known module header")
    | _ => raise Fail ("unexpected mode " ^ mode);

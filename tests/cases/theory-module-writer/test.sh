#!/usr/bin/env bash
set -euo pipefail
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
source "$ROOT/tests/lib.sh"
tmpdir=$(make_temp_dir)
other_fs=
server_pids=()
cleanup() {
  cleanup_pids TERM ${server_pids[@]+"${server_pids[@]}"}
  cleanup_temp_dir "$tmpdir" "$1"
  [[ -z $other_fs ]] || rm -rf "$other_fs"
}
trap 'cleanup "$?"' EXIT
mkdir -p "$tmpdir/cache" "$tmpdir/root/src" "$tmpdir/root/.holbuild"
start_remote_cache_server "$tmpdir/remote2" "$tmpdir/server2"
server_pids+=("$server_pid")
remote2_url=$remote_url
start_remote_cache_server "$tmpdir/remote" "$tmpdir/server" "$tmpdir/control"
server_pids+=("$server_pid")

sha() { sha1sum "$1" | cut -d' ' -f1; }
for hol in hol1 hol2 hol3 hol4 hol5 hol6 hol7 hol8 hol9 hol10 hol11 hol12; do
  mkdir -p "$tmpdir/$hol/bin" "$tmpdir/$hol/sigobj" "$tmpdir/$hol/tools-poly/poly"
  : > "$tmpdir/$hol/bin/hol.state"
  : > "$tmpdir/$hol/sigobj/boolTheory.uo"
  printf '(theory ("bool" ("min" . "")) (core-data\n' > "$tmpdir/$hol/sigobj/boolTheory.dat"
  cat > "$tmpdir/$hol/bin/hol" <<SH
#!/usr/bin/env bash
echo run >> "$tmpdir/$hol.runs"
cp "\${@: -1}" "$tmpdir/$hol.script"
out=\$(dirname "\$(grep -o 'openOut "[^"]*/unsupported"' "\${@: -1}" | cut -d'"' -f2)")
stat -L -c %d "\$out" > "$tmpdir/$hol.output-device"
while read -r file; do
  case \$file in *.pmo) date +%s%N > "\$out/\$file" ;; *) : > "\$out/\$file" ;; esac
done < "$tmpdir/writes"
[[ ! -e "$tmpdir/report" ]] || cp "$tmpdir/report" "\$out/writer-report"
[[ ! -e "$tmpdir/plant" ]] || { bash "$tmpdir/plant"; rm "$tmpdir/plant"; }
[[ ! -e "$tmpdir/hang" ]] || sleep 20
SH
  chmod +x "$tmpdir/$hol/bin/hol"
done
bool_sha=$(sha "$tmpdir/hol1/sigobj/boolTheory.dat")
printf '(theory ("A" ("bool" . "%s")) (core-data\n' "$bool_sha" > "$tmpdir/root/src/ATheory.dat"
a_sha=$(sha "$tmpdir/root/src/ATheory.dat")
printf '(theory ("B" ("A" . "%s") ("bool" . "%s")) (core-data\n' "$a_sha" "$bool_sha" > "$tmpdir/root/src/BTheory.dat"
b_sha=$(sha "$tmpdir/root/src/BTheory.dat")
# The writer threshold for a store with its base theories is 16 missing modules.
for i in $(seq 1 16); do
  printf '(theory ("P%s" ("bool" . "%s")) (core-data\n' "$i" "$bool_sha" > "$tmpdir/root/src/P${i}Theory.dat"
  echo "\"ab12-P$i-$(sha "$tmpdir/root/src/P${i}Theory.dat").pmo\""
done | paste -sd, > "$tmpdir/p-modules"

# Scripts the fake HOL starts in a session of its own (detach), so they
# outlive it.  replace-entry ENTRY FILE: once ENTRY is put on either node,
# it is replaced with FILE on both.
cat > "$tmpdir/replace-entry" <<SH
for _ in \$(seq 3000); do
  [[ -e "$tmpdir/remote/ac/\$1" || -e "$tmpdir/remote2/ac/\$1" ]] && break
  sleep 0.01
done
for node in remote remote2; do cp "\$2" "$tmpdir/\$node-entry"; mv "$tmpdir/\$node-entry" "$tmpdir/\$node/ac/\$1"; done
SH
# put-during-upload ENTRY FILE: puts FILE as ENTRY once a blob upload is held.
cat > "$tmpdir/put-during-upload" <<SH
for _ in \$(seq 3000); do [[ -e "$tmpdir/control/cas-put-count" ]] && break; sleep 0.01; done
mv "\$2" "$tmpdir/remote/ac/\$1"
touch "$tmpdir/control/cas-put-release"
SH
cat > "$tmpdir/hold-lookups" <<SH
sleep 16
touch "$tmpdir/control/action-get-release"
SH
# drop-new-entry baseline: lists the entries on both nodes, run while the
# fake HOL runs, before the writer puts any.  drop-new-entry: then removes
# from both nodes the first entry put that the list lacks.
cat > "$tmpdir/drop-new-entry" <<SH
list() { ls "$tmpdir/remote/ac" "$tmpdir/remote2/ac" 2>/dev/null | grep -v -e : -e '^\$' | LC_ALL=C sort -u; }
[[ \${1:-} != baseline ]] || { list > "$tmpdir/entries-before"; exit; }
for _ in \$(seq 3000); do
  new=\$(LC_ALL=C comm -13 "$tmpdir/entries-before" <(list))
  [[ -n \$new ]] && break
  sleep 0.01
done
for entry in \$new; do rm -f "$tmpdir/remote/ac/\$entry" "$tmpdir/remote2/ac/\$entry"; done
SH

writer_prelude='use "sml/holbuild-script.sml";
structure Base = HolbuildBuildExecBase;
structure Storage = HolbuildBuildExecCheckpointStorage;
structure ProofSetup = HolbuildBuildExecProofSetup;
structure Modules = HolbuildBuildExecWorkerModules;
fun check message condition = if condition then () else raise Fail message;
fun exists path = OS.FileSys.access (path, []);
fun deadline seconds = Time.+ (Time.now (), Time.fromSeconds seconds);'

run_writer() {
  (cd "$ROOT" && HOLBUILD_CACHE="$tmpdir/cache" \
    "${HOLBUILD_POLY:-poly}" -q --error-exit --script "$tmpdir/$1.sml")
}

cat > "$tmpdir/writer.sml" <<SML
$writer_prelude
fun runs hol =
  let val path = "$tmpdir/" ^ hol ^ ".runs"
  in if exists path then length (String.tokens Char.isSpace (Base.read_text path)) else 0 end;
fun writes files = Base.write_text "$tmpdir/writes" (String.concat (map (fn f => f ^ "\n") files));
fun dep name = {target = "p:" ^ name ^ "Theory", stem = "src/" ^ name ^ "Theory", key = ""};
val ps = [$(cat "$tmpdir/p-modules")];
val wanted = {deps = [dep "A", dep "B"] @ List.tabulate (16, fn i => dep ("P" ^ Int.toString (i + 1))),
              loads = [Base.LoadTheory "boolTheory"]};
fun tc hol = {holdir = "$tmpdir/" ^ hol, maxheap = NONE,
              kernel_variant = HolbuildToolchain.StandardKernel};
val remote = HolbuildRemoteCache.remote "$remote_url";
fun fill_by hol seconds =
  Modules.fill_module_store remote "$tmpdir/root" (tc hol) wanted (deadline seconds);
fun fill hol = ignore (fill_by hol 100);
fun store hol = Base.module_store (tc hol);
fun stored hol file = exists (OS.Path.concat (store hol, file));
val a = "ab12-A-$a_sha.pmo";
val b = "ab12-B-$b_sha.pmo";
(* Returns once the script runs, so it watches the cache before the fake
   HOL ends and the writer's requests start. *)
fun detach script =
  "rm -f $tmpdir/helper-started\n" ^
  "setsid bash -c 'touch $tmpdir/helper-started; exec bash $tmpdir/" ^ script ^ "' </dev/null >/dev/null 2>&1 &\n" ^
  "for _ in \$(seq 3000); do [[ -e $tmpdir/helper-started ]] && break; sleep 0.01; done\n";
fun script_has hol text = String.isSubstring text (Base.read_text ("$tmpdir/" ^ hol ^ ".script"));

(* The cone keeps the raw digest even when base-state metadata appears later. *)
val cone = Modules.cached_module_cone (ref NONE) (fn _ => NONE) "$tmpdir/root" (tc "hol11") wanted;
val initial = #expected (cone ());
val dat = "$tmpdir/root/src/ATheory.dat";
val _ = OS.FileSys.rename {old = dat, new = dat ^ ".saved"};
val _ = Base.ensure_dir (store "hol11");
val _ = Base.write_text (OS.Path.concat (store "hol11", "base-theories")) "bool\n";
val _ = check "refreshing base theories re-read the installed cone"
  (#expected (cone ()) = List.filter (not o String.isPrefix "bool-" o #1) initial andalso
   List.exists (fn (part, _) => part = "A-$a_sha.pmo") initial);
val _ = OS.FileSys.rename {old = dat ^ ".saved", new = dat};

(* A HOL without the module helper. *)
val _ = writes [a, b];
val _ = fill "hol1";
val _ = check "a writer ran for a HOL without the module helper" (runs "hol1" = 0);
val _ = check "a HOL without the module helper got a store" (not (exists (store "hol1")));

(* The first writer also records the base state's theories, and runs
   for however few modules are missing. *)
val _ = Base.write_text "$tmpdir/hol1/tools-poly/poly/theory_modules.ML" "";
val _ = OS.FileSys.mkDir (Base.module_stores ()) handle OS.SysErr _ => ();
val _ = OS.FileSys.mkDir (store "hol1");
val _ = List.app (fn p => Base.write_text (OS.Path.concat (store "hol1", p)) "") ps;
val _ = writes [a, b, "base-theories", "ab12-C-$b_sha.pmo", "other"];
val _ = fill "hol1";
val _ = check "no writer ran for an empty store" (runs "hol1" = 1);
val _ = check "the writer was not asked for the base theories" (script_has "hol1" "Theory.ancestry");
val _ = check "the writer was not given the action's theories"
          (script_has "hol1" "ATheory.sml" andalso script_has "hol1" "BTheory.sml");
val _ = check "a module or the base theories were not stored"
          (List.all (stored "hol1") [a, b, "base-theories"]);
val _ = check "an unwanted file was stored"
          (not (stored "hol1" "ab12-C-$b_sha.pmo") andalso not (stored "hol1" "other"));

(* Every module stored: bool is a base theory. *)
val _ = Base.write_text (OS.Path.concat (store "hol1", "base-theories")) "min\nbool\n";
val {trace, ...} = fill_by "hol1" 100;
val _ = check "a writer ran for a filled store" (runs "hol1" = 1);
val _ = check ("the trace of a filled store: " ^ trace) (String.isSuffix " modules_writer=none:covered" trace);

(* Fewer than 16 modules missing: the action loads them from .dat files. *)
fun remove files = List.app (fn f => OS.FileSys.remove (OS.Path.concat (store "hol1", f))) files;
val _ = remove (b :: List.take (ps, 14));
val {trace, ...} = fill_by "hol1" 100;
val _ = check "a writer ran for 15 missing modules" (runs "hol1" = 1);
val _ = check ("the trace of 15 missing modules: " ^ trace)
          (String.isSubstring " modules_expected=18 modules_neither=15 modules_base=unavailable" trace andalso
           String.isSuffix " modules_writer=none:threshold" trace);

fun lock_store hol =
  let val {infd, outfd} = Posix.IO.pipe ()
  in
    case Posix.Process.fork () of
        NONE =>
          (Posix.IO.close infd;
           case HolbuildFileLock.try_acquire_path
                  {path = OS.Path.concat (store hol, "writer.lock"), obsolete_kind = NONE} of
               NONE => Posix.Process.exit 0w1
             | SOME _ =>
                 (ignore (Posix.IO.writeVec (outfd, Word8VectorSlice.full (Byte.stringToBytes "1")));
                  Posix.IO.close outfd;
                  OS.Process.sleep (Time.fromSeconds 60);
                  Posix.Process.exit 0w0))
      | SOME pid =>
          (Posix.IO.close outfd;
           check ("could not hold writer lock for " ^ hol)
             (Word8Vector.length (Posix.IO.readVec (infd, 1) before Posix.IO.close infd) = 1);
           pid)
  end;
fun unlock pid =
  (Posix.Process.kill (Posix.Process.K_PROC pid, Posix.Signal.kill);
   ignore (Posix.Process.waitpid (Posix.Process.W_CHILD pid, [])));

(* No writer while another process writes to the store. *)
val _ = remove [List.nth (ps, 14)];
val holder = lock_store "hol1";
val _ = fill "hol1";
val _ = check "a writer ran while another held the store's lock" (runs "hol1" = 1);
val _ = unlock holder;

(* 16 missing once B, which the first writer published, is fetched: the
   writer runs, without asking for the base theories again. *)
val _ = remove [List.nth (ps, 15)];
val _ = writes (ps @ ["base-theories"]);
val _ = Base.write_text (OS.Path.concat (store "hol1", "base-theories")) "bool\n";
val {installed, fetched, ...} = fill_by "hol1" 100;
val _ = check "B was not fetched" (fetched = 1);
val _ = check "no writer ran for 16 missing modules" (runs "hol1" = 2 andalso installed = 16);
val _ = check "the missing modules were not stored" (List.all (stored "hol1") (b :: ps));
val _ = check "the base theories were asked for again" (not (script_has "hol1" "Theory.ancestry"));
val _ = check "the base theories were replaced"
          (Base.read_text (OS.Path.concat (store "hol1", "base-theories")) = "bool\n");

(* A toolchain that can't write modules is not asked again. *)
val _ = Base.write_text "$tmpdir/hol2/tools-poly/poly/theory_modules.ML" "";
val _ = writes ["unsupported"];
val _ = fill "hol2";
val _ = check "the unsupported marker was not stored" (runs "hol2" = 1 andalso stored "hol2" "unsupported");
val _ = fill "hol2";
val _ = check "a writer ran for an unsupported toolchain" (runs "hol2" = 1);

(* The cache cap's sweep skips a store while its writer holds the lock. *)
fun sweep cache pinned =
  HolbuildBuildExecCacheGc.enforce_worker_cache_cap pinned false
    {cache = cache, private_root = "$tmpdir/project", limit_bytes = 0,
     min_free_bytes = 0, refresh = false, reserve_bytes = 0};
val writer = lock_store "hol1";
val _ = sweep "$tmpdir/cache" [];
val _ = check "the sweep evicted a store its writer was filling" (stored "hol1" b);
val _ = check "the sweep kept an idle store" (not (exists (store "hol2")));
val _ = unlock writer;
val _ = Posix.FileSys.symlink {old = "$tmpdir/cache", new = "$tmpdir/cache-alias"};
val _ = HolbuildCache.with_module_store_pin (OS.FileSys.fullPath (store "hol1")) (fn () => ()) (fn () =>
  (sweep "$tmpdir/cache-alias" [OS.FileSys.fullPath (store "hol1")];
   check "a sweep through a cache alias evicted its own pinned store" (stored "hol1" b)));
val _ = sweep "$tmpdir/cache" [];
val _ = check "the sweep kept an idle store once its writer finished" (not (exists (store "hol1")));
val _ = check "the sweep left an evicted store behind"
          (null (HolbuildCache.children (Base.module_stores ())));

(* Too close to its deadline, no writer starts; one that runs past it is
   killed there, and the modules it finished are stored. *)
val _ = Base.write_text "$tmpdir/hol4/tools-poly/poly/theory_modules.ML" "";
val _ = writes [a, b];
val _ = check "a writer started with 3 s left" (#installed (fill_by "hol4" 3) = 0 andalso runs "hol4" = 0);
val _ = Base.write_text "$tmpdir/hang" "";
val t0 = Time.now ();
val {installed, missing, published, trace, ...} = fill_by "hol4" 6;
val _ = OS.FileSys.remove "$tmpdir/hang";
val _ = check ("a writer killed at its deadline was not traced as killed: " ^ trace)
          (String.isSubstring " modules_writer=killed," trace);
val _ = check "the writer was not stopped at its deadline"
          (runs "hol4" = 1 andalso Time.< (Time.- (Time.now (), t0), Time.fromSeconds 15));
val _ = check "a stopped writer's modules were not stored"
          (installed = 2 andalso missing > 2 andalso List.all (stored "hol4") [a, b]);
val _ = check "a module was published without the time for a stalled request"
          (published = 0);
val _ = check "a stopped writer left its output" (not (exists (OS.Path.concat (store "hol4", ".writer"))));
val _ = check "a stopped writer left its script or log"
          (not (exists "$tmpdir/root/.holbuild/theory-module-writer.sml") andalso
           not (exists "$tmpdir/root/.holbuild/theory-module-writer.log"));

(* A writer with the time publishes the modules it stored.  A store of
   the same toolchain on another host fetches them instead of writing
   them. *)
fun remove_store hol =
  (List.app OS.FileSys.remove (HolbuildCache.children (store hol));
   OS.FileSys.rmDir (store hol));
val _ = remove_store "hol4";
val {installed, published, ...} = fill_by "hol4" 100;
val _ = check "the writer did not publish the modules it stored" (installed = 2 andalso published = 2);
val _ = remove_store "hol4";
val _ = writes [];
val {installed, fetched, published, ...} = fill_by "hol4" 100;
val _ = check "published modules were not fetched"
          (fetched = 2 andalso installed = 0 andalso published = 0 andalso List.all (stored "hol4") [a, b]);
val _ = check "the writer did not run for the modules still missing" (runs "hol4" = 3);

(* The cache lost A's blob, before its entry: the next writer rewrites A
   and replaces the entry, so a store after it fetches both again. *)
fun blob_path hol file = "$tmpdir/remote/cas/" ^ HolbuildHash.file_sha256 (OS.Path.concat (store hol, file));
val _ = OS.FileSys.remove (blob_path "hol4" a);
val _ = remove_store "hol4";
val _ = writes [a, b];
val {fetched, published, ...} = fill_by "hol4" 100;
val _ = check "A's lost blob was not replaced" (fetched = 1 andalso published = 1);
val _ = remove_store "hol4";
val _ = writes [];
val {fetched, ...} = fill_by "hol4" 100;
val _ = check "A's replaced entry was not fetched" (fetched = 2);

(* The cache loses A's blob again, and another host puts it back while
   this writer runs: the module is fetched, and the entry stays. *)
val a_blob_path = blob_path "hol4" a;
val _ = Base.copy_binary a_blob_path "$tmpdir/a-blob";
val _ = OS.FileSys.remove a_blob_path;
val _ = remove_store "hol4";
val _ = writes [a];
val _ = Base.write_text "$tmpdir/plant" ("cp $tmpdir/a-blob " ^ a_blob_path ^ "\n");
val {fetched, published, ...} = fill_by "hol4" 100;
val _ = check "an entry healed while the writer ran was replaced" (fetched = 2 andalso published = 0);

(* An entry the writer can't fetch from, but that names a blob the cache
   holds, stays, and the module the writer wrote for it isn't uploaded. *)
fun cas_puts () =
  length (List.filter (String.isPrefix "PUT /cas/")
            (String.tokens (fn c => c = #"\n") (Base.read_text "$tmpdir/server/requests.log")));
val _ = Base.write_text (blob_path "hol4" b) "corrupt\n";
val _ = remove_store "hol4";
val _ = writes [a, b];
val puts = cas_puts ();
val {fetched, published, ...} = fill_by "hol4" 100;
val _ = check "a module of a present entry was published"
          (fetched = 1 andalso published = 0 andalso cas_puts () = puts);

(* Another host published A while this writer ran, with other bytes:
   its module is stored, not this writer's, which isn't uploaded. *)
val _ = Base.write_text "$tmpdir/hol5/tools-poly/poly/theory_modules.ML" "";
fun entries dir = Storage.sort_strings (map OS.Path.file (HolbuildCache.children dir));
val earlier = entries "$tmpdir/remote/ac";
val _ = writes [a];
val _ = fill_by "hol5" 100;
val a_entry = hd (List.filter (fn e => not (List.exists (fn x => x = e) earlier)) (entries "$tmpdir/remote/ac"));
val winner = Base.read_text (OS.Path.concat (store "hol5", a));
val _ = Base.copy_binary ("$tmpdir/remote/ac/" ^ a_entry) "$tmpdir/a-entry-saved";
val _ = OS.FileSys.rename {old = "$tmpdir/remote/ac/" ^ a_entry, new = "$tmpdir/a-entry"};
val _ = remove_store "hol5";
val _ = Base.write_text "$tmpdir/plant" ("mv $tmpdir/a-entry $tmpdir/remote/ac/" ^ a_entry ^ "\n");
val puts = cas_puts ();
val {installed, fetched, published, ...} = fill_by "hol5" 100;
val _ = check "the writer's module was stored over the published one"
          (runs "hol5" = 2 andalso installed = 0 andalso fetched = 1 andalso published = 0 andalso
           Base.read_text (OS.Path.concat (store "hol5", a)) = winner);
val _ = check "a module another host published was uploaded" (cas_puts () = puts);

(* A module a restore put in the store while the writer ran stays. *)
val _ = remove_store "hol5";
val _ = OS.FileSys.remove ("$tmpdir/remote/ac/" ^ a_entry);
val _ = Base.write_text "$tmpdir/plant" ("printf restored > " ^ OS.Path.concat (store "hol5", a) ^ "\n");
val {installed, published, ...} = fill_by "hol5" 100;
val _ = check "a module in the store was replaced"
          (installed = 0 andalso published = 1 andalso Base.read_text (OS.Path.concat (store "hol5", a)) = "restored");
(* On a cache of one node too, an entry put is read back before its
   module is stored: another host can have put one at the same time. *)
val requests_after_put =
  List.foldl (fn (line, after) => if line = "PUT /ac/" ^ a_entry then [] else line :: after) []
    (String.tokens (fn c => c = #"\n") (Base.read_text "$tmpdir/server/requests.log"));
val _ = check "an entry put on a cache of one node was not read back"
          (List.exists (fn line => line = "GET /ac/" ^ a_entry) requests_after_put);

(* Another host published A, and a restore put A in the store, while
   this writer ran: the published module isn't stored over it. *)
val _ = OS.FileSys.rename {old = "$tmpdir/remote/ac/" ^ a_entry, new = "$tmpdir/a-aside"};
val _ = remove_store "hol5";
val _ = writes [a];
val _ = Base.write_text "$tmpdir/plant"
          ("mv $tmpdir/a-aside $tmpdir/remote/ac/" ^ a_entry ^ "\n" ^
           "printf restored > " ^ OS.Path.concat (store "hol5", a) ^ "\n");
val {installed, fetched, trace, ...} = fill_by "hol5" 100;
val _ = check "a published module was stored over one a restore put in the store"
          (installed = 0 andalso fetched = 0 andalso Base.read_text (OS.Path.concat (store "hol5", a)) = "restored");
val _ = check ("a published module the store had was not traced as existing: " ^ trace)
          (String.isSubstring
             " modules_outputs=files:1,discarded:0,installed:0,existing:1,other:0,absent:0 modules_won=0" trace);

(* Another host publishes A while this writer uploads its module: the
   put conflicts, and the other host's module is stored. *)
val _ = OS.FileSys.rename {old = "$tmpdir/remote/ac/" ^ a_entry, new = "$tmpdir/a-mine"};
val _ = remove_store "hol5";
val _ = Base.write_text "$tmpdir/plant"
          ("touch $tmpdir/control/cas-put-enable\n" ^
           detach ("put-during-upload " ^ a_entry ^ " $tmpdir/a-entry-winner"));
val _ = Base.copy_binary "$tmpdir/a-entry-saved" "$tmpdir/a-entry-winner";
val {installed, fetched, published, ...} = fill_by "hol5" 100;
val _ = List.app (fn f => OS.FileSys.remove ("$tmpdir/control/" ^ f) handle OS.SysErr _ => ())
          ["cas-put-enable", "cas-put-count", "cas-put-release"];
val _ = check "a module whose put conflicted was stored over the published one"
          (installed = 0 andalso fetched = 1 andalso published = 0 andalso
           Base.read_text (OS.Path.concat (store "hol5", a)) = winner);

(* A malformed entry holds A's key: nothing is stored or uploaded. *)
val _ = OS.FileSys.remove ("$tmpdir/remote/ac/" ^ a_entry);
(* A blob line with no role, naming A's blob. *)
val a_blob =
  hd (List.mapPartial
        (fn line => if String.isPrefix "blob=" line andalso String.isSubstring " file " line
                    then SOME (hd (String.tokens (fn c => c = #" ") (String.extract (line, 5, NONE))))
                    else NONE)
        (String.tokens (fn c => c = #"\n") (Base.read_text "$tmpdir/a-entry-saved")));
val earlier = entries "$tmpdir/remote/ac";
val _ = check "a malformed entry was not put"
          (HolbuildRemoteCache.put_action remote HolbuildCacheBackend.PutIfAbsent
             {key = "malformed", text = "blob=" ^ a_blob ^ "\n"} = HolbuildCacheBackend.Published);
val _ = OS.FileSys.rename
          {old = "$tmpdir/remote/ac/" ^ hd (List.filter (fn e => not (List.exists (fn x => x = e) earlier))
                                              (entries "$tmpdir/remote/ac")),
           new = "$tmpdir/remote/ac/" ^ a_entry};
val _ = remove_store "hol5";
val puts = cas_puts ();
val {installed, fetched, published, trace, ...} = fill_by "hol5" 100;
val _ = check "a module was stored or uploaded under a malformed entry"
          (installed = 0 andalso fetched = 0 andalso published = 0 andalso not (stored "hol5" a) andalso
           cas_puts () = puts);
val _ = check ("an unwritten module was not traced as absent: " ^ trace)
          (String.isSubstring ",installed:0,existing:0,other:0,absent:1 " trace);

(* A restore stores the missing module under another base ID. *)
val _ = remove_store "hol5";
val other_a = "beef-A-$a_sha.pmo";
val _ = Base.write_text "$tmpdir/plant" ("printf restored > " ^ OS.Path.concat (store "hol5", other_a) ^ "\n");
val {installed, trace, ...} = fill_by "hol5" 100;
val _ = check ("a module under another base ID was not traced as other: " ^ trace)
          (installed = 0 andalso not (stored "hol5" a) andalso stored "hol5" other_a andalso
           String.isSubstring ",installed:0,existing:0,other:1,absent:0 " trace);
(* A restore stores A's own name while the malformed entry keeps the
   writer's module out: A counts as existing. *)
val _ = remove_store "hol5";
val _ = Base.write_text "$tmpdir/plant" ("printf restored > " ^ OS.Path.concat (store "hol5", a) ^ "\n");
val {installed, trace, ...} = fill_by "hol5" 100;
val _ = check ("a module stored under its own name was not traced as existing: " ^ trace)
          (installed = 0 andalso Base.read_text (OS.Path.concat (store "hol5", a)) = "restored" andalso
           String.isSubstring ",installed:0,existing:1,other:0,absent:0 " trace);
val _ = Base.copy_binary "$tmpdir/a-entry-saved" ("$tmpdir/remote/ac/" ^ a_entry);

(* On a cache of two nodes, a writer stores the modules it published once
   it reads their entries back, and puts them on the other node too. *)
val remote2 = HolbuildRemoteCache.remote "$remote_url,$remote2_url";
val _ = Base.write_text "$tmpdir/hol6/tools-poly/poly/theory_modules.ML" "";
val _ = writes [a, b];
val {installed, published, ...} =
  Modules.fill_module_store remote2 "$tmpdir/root" (tc "hol6") wanted (Time.+ (Time.now (), Time.fromSeconds 100));
val _ = check "a writer on two nodes did not store or publish its modules"
          (installed = 2 andalso published = 2 andalso List.all (stored "hol6") [a, b]);
val _ = check "an entry is not on both nodes"
          (length (entries "$tmpdir/remote2/ac") >= 2 andalso
           List.all (fn e => exists ("$tmpdir/remote/ac/" ^ e)) (entries "$tmpdir/remote2/ac"));

(* Another host publishes a module between this writer's entry and its
   read back: its module is stored, not this writer's, and this writer's
   entry is on neither node. *)
val p16 = List.nth (ps, 15);
fun fill6 () =
  Modules.fill_module_store remote2 "$tmpdir/root" (tc "hol6") wanted (Time.+ (Time.now (), Time.fromSeconds 100));
val earlier = entries "$tmpdir/remote/ac";
val _ = writes [p16];
val _ = fill6 ();
val p16_entry = hd (List.filter (fn e => not (List.exists (fn x => x = e) earlier)) (entries "$tmpdir/remote/ac"));
val winner = Base.read_text (OS.Path.concat (store "hol6", p16));
val _ = OS.FileSys.rename {old = "$tmpdir/remote/ac/" ^ p16_entry, new = "$tmpdir/p16-entry"};
val _ = OS.FileSys.remove ("$tmpdir/remote2/ac/" ^ p16_entry);
val _ = OS.FileSys.remove (OS.Path.concat (store "hol6", p16));
val _ = Base.write_text "$tmpdir/plant" (detach ("replace-entry " ^ p16_entry ^ " $tmpdir/p16-entry"));
fun entry_puts () =
  length (List.filter (fn line => line = "PUT /ac/" ^ p16_entry)
            (List.concat (map (fn log => String.tokens (fn c => c = #"\n") (Base.read_text log))
                              ["$tmpdir/server/requests.log", "$tmpdir/server2/requests.log"])));
val puts_before = entry_puts ();
val {installed, fetched, published, trace, ...} = fill6 ();
val _ = check "the writer's entry was sent to a second node" (entry_puts () = puts_before + 1);
val _ = check ("the trace doesn't show the module published first stored: " ^ trace)
          (String.isSubstring " modules_outputs=files:1,discarded:0,installed:0,existing:0,other:0,absent:0 modules_won=1"
                              trace);
val _ = check "the writer's module was stored over the one published before its read back"
          (installed = 0 andalso fetched = 1 andalso published = 0 andalso
           Base.read_text (OS.Path.concat (store "hol6", p16)) = winner);
val _ = check "the writer's entry was put on a node over the one published before its read back"
          (List.all (fn node => Base.read_text ("$tmpdir/" ^ node ^ "/ac/" ^ p16_entry) = Base.read_text "$tmpdir/p16-entry")
                    ["remote", "remote2"]);
(* Its entry gone at the read back, the writer stores its module. *)
val p15 = List.nth (ps, 14);
val _ = OS.FileSys.remove (OS.Path.concat (store "hol6", p16));
val _ = List.app (fn node => OS.FileSys.remove ("$tmpdir/" ^ node ^ "/ac/" ^ p16_entry)) ["remote", "remote2"];
val earlier = entries "$tmpdir/remote/ac" @ entries "$tmpdir/remote2/ac";
fun fresh dir = List.filter (fn e => not (List.exists (fn x => x = e) earlier)) (entries dir);
val _ = writes [p15];
val _ = Base.write_text "$tmpdir/plant" ("bash $tmpdir/drop-new-entry baseline\n" ^ detach "drop-new-entry");
val {installed, fetched, published, ...} = fill6 ();
val _ = check "a writer whose entry was gone at its read back did not store its module"
          (installed = 1 andalso fetched = 0 andalso published = 1 andalso stored "hol6" p15 andalso
           null (fresh "$tmpdir/remote/ac") andalso null (fresh "$tmpdir/remote2/ac"));

(* P14's blob is only on the node a fetch asks second: the writer asks
   both, and fetches P14's module rather than replacing its entry. *)
val p14 = List.nth (ps, 13);
val _ = writes [p14];
val _ = check "a writer on two nodes did not publish P14" (#published (fill6 ()) = 1);
val p14_bytes = Base.read_text (OS.Path.concat (store "hol6", p14));
val p14_sha = HolbuildHash.file_sha256 (OS.Path.concat (store "hol6", p14));
val (first_node, second_node) =
  if String.compare (HolbuildHash.string_sha256 ("$remote2_url:" ^ p14_sha),
                     HolbuildHash.string_sha256 ("$remote_url:" ^ p14_sha)) = GREATER
  then ("remote2", "remote") else ("remote", "remote2");
val _ = Base.write_text ("$tmpdir/" ^ second_node ^ "/cas/" ^ p14_sha) p14_bytes;
val _ = OS.FileSys.remove ("$tmpdir/" ^ first_node ^ "/cas/" ^ p14_sha) handle OS.SysErr _ => ();
val _ = OS.FileSys.remove (OS.Path.concat (store "hol6", p14));
val {installed, fetched, published, ...} = fill6 ();
val _ = check "a module whose blob one node lacks was not fetched from the other"
          (installed = 0 andalso fetched = 1 andalso published = 0 andalso
           Base.read_text (OS.Path.concat (store "hol6", p14)) = p14_bytes);

(* Before an action's first child, a new store fetches what another host
   published, when it lacks 16 or more modules not found unpublished
   before; it records those found unpublished, and stops waiting for the
   store's lock after a while. *)
val _ = Base.write_text "$tmpdir/hol7/tools-poly/poly/theory_modules.ML" "";
val _ = Base.ensure_dir (store "hol7");
val base7 = Modules.base_theories_path (tc "hol7");
val _ = Base.write_text base7 "bool\n";
val published16 = a :: b :: List.take (ps, 14);
val _ = writes published16;
val {published, ...} = fill_by "hol7" 100;
val _ = check "the first writer did not publish 16 modules" (published = 16 andalso runs "hol7" = 1);
(* A's entry outlives its blob. *)
val a7_blob = blob_path "hol7" a;
val a7_bytes = Base.read_text a7_blob;
val _ = OS.FileSys.remove a7_blob;
val _ = remove_store "hol7";
val _ = Base.write_text base7 "bool\n";
fun requests () = length (String.tokens (fn c => c = #"\n") (Base.read_text "$tmpdir/server/requests.log"));
fun prefetch () = Modules.prefetch_modules remote "$tmpdir/root" (tc "hol7")
  (Modules.cached_module_cone (ref NONE) (fn _ => NONE) "$tmpdir/root" (tc "hol7") wanted);
val _ = prefetch ();
val probed = OS.Path.concat (store "hol7", ".probed-missing");
fun probed_lines () = String.tokens (fn c => c = #"\n") (Base.read_text probed);
val _ = check "published modules were not prefetched" (List.all (stored "hol7") (tl published16));
val _ = check "a module whose blob is gone was stored" (not (stored "hol7" a));
val _ = check "the unpublished modules were not recorded, or one whose blob is gone was"
          (exists probed andalso
           Storage.sort_strings (map (hd o String.tokens Char.isSpace) (probed_lines ())) =
           Storage.sort_strings (List.mapPartial Modules.module_file_theory_part (List.drop (ps, 14))));
val _ = Base.write_text a7_blob a7_bytes;
val _ = Base.write_text (OS.Path.concat (store "hol7", a)) a7_bytes;
val _ = check "a writer ran to prefetch" (runs "hol7" = 1);
fun remove7 files = List.app (fn f => OS.FileSys.remove (OS.Path.concat (store "hol7", f))) files;
val _ = remove7 (List.take (published16, 15));
val before_requests = requests ();
val _ = prefetch ();
val _ = check "a store lacking 15 modules, besides 2 unpublished, was prefetched"
          (requests () = before_requests);
(* Found unpublished over 10 minutes ago, or before lines had a time,
   modules count as missing again: one published since it was found
   unpublished is fetched, and the two still unpublished are recorded
   again with their time. *)
val late = List.nth (published16, 14);
val _ = Base.write_text probed
          (valOf (Modules.module_file_theory_part late) ^ "\n" ^
           String.concat (map (fn file => valOf (Modules.module_file_theory_part file) ^ " 0\n") (List.drop (ps, 14))));
val _ = prefetch ();
val _ = check "modules found unpublished long ago were not looked up again" (requests () > before_requests);
val _ = check "a module published since it was found unpublished long ago was not fetched" (stored "hol7" late);
val _ = check "the unpublished modules weren't recorded again, alone, with their time"
          (Storage.sort_strings (map (hd o String.tokens Char.isSpace) (probed_lines ())) =
           Storage.sort_strings (List.mapPartial Modules.module_file_theory_part (List.drop (ps, 14))) andalso
           List.all (fn line => case String.tokens Char.isSpace line of [_, t] => t <> "0" | _ => false)
                    (probed_lines ()));
val _ = remove7 (List.take (published16, 15));
val before_requests = requests ();
val _ = remove7 [List.nth (published16, 15)];
val holder = lock_store "hol7";
val t0 = Time.now ();
val _ = prefetch ();
val _ = check "a prefetch didn't fetch without a lock held too long, in time"
          (Time.< (Time.- (Time.now (), t0), Time.fromSeconds 25) andalso stored "hol7" (List.nth (published16, 15)));
val _ = unlock holder;
val _ = prefetch ();
val _ = check "16 missing modules were not prefetched" (List.all (stored "hol7") published16);
(* Another writer fills the store while a prefetch waits for its lock:
   with the lock, the prefetch finds nothing left to fetch. *)
val saved16 = map (fn f => (f, Base.read_text (OS.Path.concat (store "hol7", f)))) published16;
val _ = remove7 published16;
val holder = lock_store "hol7";
val before_requests = requests ();
val t0 = Time.now ();
val _ = Thread.fork (fn () =>
          (OS.Process.sleep (Time.fromSeconds 2);
           List.app (fn (f, bytes) => Base.write_text (OS.Path.concat (store "hol7", f)) bytes) saved16;
           unlock holder), []);
val _ = prefetch ();
val _ = check "a prefetch didn't wait for the lock" (Time.>= (Time.- (Time.now (), t0), Time.fromSeconds 2));
val _ = check "a prefetch fetched modules another writer stored while it waited"
          (requests () = before_requests);
(* A store whose base theories no writer has recorded yet (a host's first
   action for a toolchain) fetches too. *)
val _ = remove_store "hol7";
val _ = prefetch ();
val _ = check "a store without its base theories was not prefetched" (List.all (stored "hol7") published16);

(* The worker must kill the child before its 20 s sleep ends and still publish. *)
val _ = Base.write_text "$tmpdir/hol8/tools-poly/poly/theory_modules.ML" "";
val _ = writes [a, b];
val _ = Base.write_text "$tmpdir/hang" "";
val _ = HolbuildRemoteCache.fail_closed := true;
val {installed, published, trace, ...} = fill_by "hol8" 40 before HolbuildRemoteCache.fail_closed := false;
val _ = OS.FileSys.remove "$tmpdir/hang";
val _ = check ("a writer's child ran past the time to publish its modules: " ^ trace)
          (String.isSubstring " modules_writer=killed," trace andalso installed = 2 andalso published = 2);
(* A lookup that ends with no time left for an upload: the module is
   stored, and not uploaded. *)
val _ = writes [List.nth (ps, 0)];
val _ = Base.write_text "$tmpdir/plant"
          ("touch $tmpdir/control/action-get-enable\n" ^
           detach "hold-lookups");
val puts = cas_puts ();
val {installed, published, ...} = fill_by "hol8" 33;
val _ = List.app (fn f => OS.FileSys.remove ("$tmpdir/control/" ^ f) handle OS.SysErr _ => ())
          ["action-get-enable", "action-get-count", "action-get-release"];
val _ = check "a module with no time left to publish was not stored, or was uploaded"
          (installed = 1 andalso published = 0 andalso stored "hol8" (List.nth (ps, 0)) andalso cas_puts () = puts);

(* The trace on the line after the result.  The store holds A's module
   only under another base id: the writer, of base id ab12, writes A and
   B, and only B, which the worker found missing, is stored. *)
val _ = Base.write_text "$tmpdir/hol9/tools-poly/poly/theory_modules.ML" "";
val _ = OS.FileSys.mkDir (store "hol9");
val _ = Base.write_text (OS.Path.concat (store "hol9", "cd34-A-$a_sha.pmo")) "";
val _ = writes [a, b];
val _ = Base.write_text "$tmpdir/report" "base ab12\nneeded 2\nwritten A\nwritten B\n";
val {installed, trace, ...} = fill_by "hol9" 100;
val _ = OS.FileSys.remove "$tmpdir/report";
val _ = check ("the trace of a store with another base id: " ^ trace)
          (installed = 1 andalso
           trace = " modules_ids=1:cd34x1 modules_expected=19 modules_neither=18" ^
                   " modules_base=ab12 modules_exact=0 modules_foreign=1" ^
                   " modules_writer=ran,needed:2,unvisited:0,written:2" ^
                   " modules_outputs=files:2,discarded:1,installed:1,existing:0,other:0,absent:0 modules_won=0" ^
                   " modules_examples=discarded:" ^ a);
(* A writer that leaves no report, and none while another holds the lock. *)
val _ = writes [];
val {trace, ...} = fill_by "hol9" 100;
val _ = check ("the trace of a writer with no report: " ^ trace)
          (String.isSubstring (" modules_base=unavailable modules_exact=? modules_foreign=?" ^
                               " modules_writer=noreport,needed:0,unvisited:0 modules_outputs=files:0,") trace);
(* What the writer reports is checked before it is printed. *)
val _ = Base.write_text "$tmpdir/report" "base zz\nstatus weird\nneeded 1x\nerror A bad\tmessage\n";
val {trace, ...} = fill_by "hol9" 100;
val _ = OS.FileSys.remove "$tmpdir/report";
val _ = check ("the trace of a malformed report: " ^ trace)
          (String.isSubstring " modules_base=unavailable " trace andalso
           String.isSubstring " modules_writer=?,needed:?,unvisited:0,error:1 " trace andalso
           String.isSubstring " modules_examples=error:A(bad_message)" trace);
val holder = lock_store "hol9";
val {trace, ...} = fill_by "hol9" 100;
val _ = unlock holder;
val _ = check ("the trace with no writer: " ^ trace) (String.isSuffix " modules_writer=none:locked" trace);

(* The remote key of a module is the v1 store's. *)
val _ = check "a module's remote key changed"
          (Modules.module_remote_keys "$tmpdir/root" (tc "hol1") [("w", "src/ATheory.dat")] =
           [("w", HolbuildHash.string_sha256
                    ("holbuild-theory-module-v2\ntoolchain=" ^ HolbuildToolchain.toolchain_key (tc "hol1") ^
                     "\nstore=" ^ HolbuildHash.string_sha256 "$tmpdir/hol1" ^ "\nmodule=w\ndat-sha256=" ^
                     HolbuildHash.file_sha256 "$tmpdir/root/src/ATheory.dat" ^ "\n"))]);

(* A writer whose lock file the sweep unlinked between its open and its
   lock holds a lock nobody else sees: it must not write. *)
val stale = valOf (HolbuildFileLock.try_acquire_path {path = "$tmpdir/stale.lock", obsolete_kind = NONE});
val _ = check "a fresh lock is not at its path" (HolbuildFileLock.at_path stale);
val _ = OS.FileSys.remove "$tmpdir/stale.lock";
val _ = Base.write_text "$tmpdir/stale.lock" "";
val _ = check "an unlinked lock is at its path" (not (HolbuildFileLock.at_path stale));
val _ = HolbuildFileLock.release stale;
SML
if [[ -d /dev/shm && -w /dev/shm && $(stat -c %d /dev/shm) != $(stat -c %d "$tmpdir") ]]; then
  other_fs=$(mktemp -d /dev/shm/holbuild-module-writer.XXXXXX)
  cat >> "$tmpdir/writer.sml" <<SML
(* A store on another file system: rename can't reach it, so modules are copied in. *)
val _ = Base.write_text "$tmpdir/hol3/tools-poly/poly/theory_modules.ML" "";
val _ = Posix.FileSys.symlink {old = "$other_fs", new = store "hol3"};
val _ = writes [a, b, "base-theories"];
val _ = fill "hol3";
val _ = check "modules were not stored on another file system"
          (runs "hol3" = 1 andalso List.all (stored "hol3") [a, b, "base-theories"]);
val _ = check "the writer wrote off the store's file system"
          (Base.read_text "$tmpdir/hol3.output-device" =
           Int.toString (SysWord.toInt (Posix.FileSys.devToWord (Posix.FileSys.ST.dev
             (Posix.FileSys.stat "$other_fs")))) ^ "\n");
SML
else
  echo "skipping the store on another file system: no /dev/shm on another file system"
fi
run_writer writer

# A HOL rebuilt in its directory has a base state of another id, so its
# modules go in a store of their own: its writer stores A's module though
# the first build's store holds A's under the old id.  Each build is used
# by a process of its own, as each action is.
cat > "$tmpdir/rebuilt.sml" <<SML
$writer_prelude
val tc = {holdir = "$tmpdir/hol10", maxheap = NONE, kernel_variant = HolbuildToolchain.StandardKernel};
val module = valOf (OS.Process.getEnv "MODULE");
val {installed, ...} =
  Modules.fill_module_store (HolbuildRemoteCache.remote "$remote_url") "$tmpdir/root" tc
    {deps = [{target = "p:ATheory", stem = "src/ATheory", key = ""}], loads = []}
    (deadline 100);
val _ = check ("the writer did not store " ^ module)
          (installed = 1 andalso exists (OS.Path.concat (Base.module_store tc, module)));
SML
: > "$tmpdir/hol10/tools-poly/poly/theory_modules.ML"
rm -f "$tmpdir/report"
rebuilt() {
  echo "$1" > "$tmpdir/writes"
  MODULE=$1 run_writer rebuilt
}
rebuilt "ab12-A-$a_sha.pmo"
printf 'rebuilt\n' > "$tmpdir/hol10/bin/hol.state"
rebuilt "cd34-A-$a_sha.pmo"

race_prelude='structure Cache = HolbuildRemoteCache;
fun await_race_event missing event =
  let
    val limit = deadline 10
    fun wait () =
      if exists event then ()
      else if Time.< (Time.now (), limit) then (OS.Process.sleep (Time.fromMilliseconds 10); wait ())
      else raise Fail (missing ^ event)
  in wait () end;'

# Hold a pre-child fill just before it publishes, then enter the same store
# on another build thread. A separate process checks that the lock survives.
pause="$tmpdir/threaded-pause"
mkdir "$pause"
: > "$tmpdir/hol12/tools-poly/poly/theory_modules.ML"
printf '%s\n' 'ab12-A-'"$a_sha"'.pmo' > "$tmpdir/writes"
cat > "$tmpdir/check-writer-lock.py" <<'PY'
import fcntl
import sys

path, expected = sys.argv[1:]
with open(path, "r+") as lock:
    try:
        fcntl.lockf(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        actual = "locked"
    else:
        actual = "free"
if actual != expected:
    sys.exit(f"writer.lock was {actual}, expected {expected}")
PY
cat > "$tmpdir/threaded-writer.sml" <<SML
$writer_prelude
$race_prelude
val _ = HolbuildRemoteCacheConfig.set_url "$remote_url";
val _ = HolbuildRemoteCacheConfig.setup_client ();
val remote = Cache.remote "$remote_url";
val root = "$tmpdir/root";
val tc = {holdir = "$tmpdir/hol12", maxheap = NONE, kernel_variant = HolbuildToolchain.StandardKernel};
val wanted = {deps = [{target = "p:ATheory", stem = "src/ATheory", key = ""}], loads = []};
val store = Base.module_store tc;
fun kernel_lock expected =
  OS.Process.isSuccess (HolbuildToolchain.run
    ["python3", "$tmpdir/check-writer-lock.py", OS.Path.concat (store, "writer.lock"), expected]);
fun release_writer () = Base.write_text "$pause/release" "";
fun contend () =
  let
    val _ = await_race_event "writer did not reach " "$pause/reached"
    (* An expired budget keeps an unguarded second writer from pausing too. *)
    val {trace, ...} = Modules.fill_module_store remote root tc wanted (deadline 0)
    val still_locked = kernel_lock "locked"
  in
    release_writer ();
    check ("competing writer did not skip: " ^ trace) (String.isSuffix " modules_writer=none:locked" trace);
    check "competing thread dropped the kernel writer lock" still_locked
  end handle e => (release_writer (); raise e);
val _ = ProofSetup.parallel_all 2 (fn f => f ())
  [fn () => Modules.fill_module_store_before_child {root = root, tc = tc, wanted = wanted}, contend];
val _ = check "the first writer lost its staged module" (exists (OS.Path.concat (store, "ab12-A-$a_sha.pmo")));
val _ = check "the writer did not release its kernel lock" (kernel_lock "free");
SML
if ! HOLBUILD_TEST_WRITER_PAUSE="$pause" run_writer threaded-writer > "$tmpdir/threaded-writer.log" 2>&1; then
  cat "$tmpdir/threaded-writer.log" >&2
  exit 1
fi
if grep -E 'theory module(s not written| not published):.*ENOENT' "$tmpdir/threaded-writer.log" >&2; then
  exit 1
fi

# Separate one-URL workers reach the same upstream. Each first sees a
# miss, then both PUT. A third worker reads the first entry between the
# PUTs. The first host cache keeps that entry until asked to revalidate.
start_remote_cache_server "$tmpdir/upstream" "$tmpdir/host1" "$tmpdir/host1-control"
host1_url=$remote_url
server_pids+=("$server_pid")
start_remote_cache_server "$tmpdir/upstream" "$tmpdir/host2" "$tmpdir/host2-control"
host2_url=$remote_url
server_pids+=("$server_pid")

cat > "$tmpdir/worker-writer.sml" <<SML
$writer_prelude
$race_prelude
val host1 = Cache.remote "$host1_url";
val host2 = Cache.remote "$host2_url";
val _ = HolbuildRemoteCacheConfig.set_url "$host1_url";
val _ = HolbuildRemoteCacheConfig.setup_client ();
val _ = Cache.fail_closed := true;

fun dir name = let val path = "$tmpdir/" ^ name in Base.ensure_dir path; path end;
fun install remote store staging modules until =
  Modules.converge_modules remote {store = store, staging = staging, modules = modules, deadline = until};
val store1 = dir "worker1-store";
val store2 = dir "worker2-store";
val reader_store = dir "reader-store";
val staged1 = dir "worker1-stage";
val staged2 = dir "worker2-stage";
val reader_stage = dir "reader-stage";
val control1 = "$tmpdir/host1-control/";
val control2 = "$tmpdir/host2-control/";
val file = "ab12-A-$a_sha.pmo";
val race = HolbuildHash.string_sha256 "racing module";
val key = Cache.remote_action_key race;
val action = "$tmpdir/upstream/ac/" ^ key;
val stale = control1 ^ "ac-stale-" ^ key;
val first_action = "$tmpdir/first-module-action";
val read_between_writes = "$tmpdir/read-between-writes";
val _ = Base.write_text (staged1 ^ "/" ^ file) "first module";
val _ = Base.write_text (staged2 ^ "/" ^ file) "second module";
val _ = Base.write_text (reader_stage ^ "/" ^ file) "reader module";
fun put_gate control sequence phase = control ^ "action-put-" ^ Int.toString sequence ^ "-" ^ phase;
fun enable control sequence phase = Base.write_text (put_gate control sequence phase ^ "-enable") "";
fun release control sequence phase = Base.write_text (put_gate control sequence phase ^ "-release") "";
val await_event = await_race_event "worker did not reach ";
fun await control sequence phase = await_event (put_gate control sequence phase ^ "-event");
val _ = List.app (fn control => (enable control 1 "before"; enable control 1 "after")) [control1, control2];
val _ = Base.write_text (control2 ^ "download-enable") "";
fun interleave () =
  (await control1 1 "before"; await control2 1 "before";
   release control1 1 "before"; await control1 1 "after";
   Base.copy_binary action first_action;
   Base.copy_binary action stale;
   Base.write_text read_between_writes "";
   await_event (control2 ^ "download-event");
   check "the third worker did not read the first module between writes"
     (String.isSubstring ("GET /cas/" ^ HolbuildHash.string_sha256 "first module" ^ "\n")
       (Base.read_text "$tmpdir/host2/requests.log"));
   release control2 1 "before"; await control2 1 "after";
   Base.write_text (control2 ^ "download-release") "";
   release control1 1 "after"; release control2 1 "after");
val until = deadline 60;
val interleaved = ref false;
val _ = ProofSetup.parallel_all 4 (fn f => f ()) [
  fn () => ignore (install host1 store1 staged1 [(file, race)] until),
  fn () => ignore (install host2 store2 staged2 [(file, race)] until),
  fn () => (await_event read_between_writes; ignore (install host2 reader_store reader_stage [(file, race)] until)),
  fn () => (interleave (); interleaved := true)];
val _ = check "the two host-cache writes did not overlap" (!interleaved);
val _ = check "single-URL workers did not install the upstream winner"
  (Base.read_text (store1 ^ "/" ^ file) = "second module" andalso
   Base.read_text (store2 ^ "/" ^ file) = "second module" andalso not (exists stale));
val _ = check "the reader installed the first module before confirming the upstream winner"
  (Base.read_text (reader_store ^ "/" ^ file) = "second module");

(* The first fill and prefetch use this path before the writer sees a
   missing module. A stale host action still points to an intact blob. *)
val _ = Base.copy_binary first_action stale;
val prefetch_store = dir "prefetch-store";
val {installed, ...} = Modules.fetch_published_modules host1
  {store = prefetch_store, staging = dir "prefetch-stage",
   wanted = [(valOf (Modules.module_file_theory_part file), race)], deadline = deadline 15};
val _ = check "prefetch installed the stale host-cache module"
  (installed = 1 andalso Base.read_text (prefetch_store ^ "/" ^ file) = "second module" andalso not (exists stale));

(* Both workers see a broken entry. The first confirms and installs its
   repair while the second's blob upload is still in flight. *)
val repair = HolbuildHash.string_sha256 "repairing module";
val repair_action = "$tmpdir/upstream/ac/" ^ Cache.remote_action_key repair;
val repair_store1 = dir "repair-store1";
val repair_store2 = dir "repair-store2";
val _ = Base.copy_binary first_action repair_action;
val _ = OS.FileSys.remove ("$tmpdir/upstream/cas/" ^ HolbuildHash.string_sha256 "first module");
val _ = Base.write_text (staged1 ^ "/" ^ file) "first repair";
val _ = Base.write_text (staged2 ^ "/" ^ file) "second repair";
val _ = Base.write_text (control2 ^ "cas-put-enable") "";
val repair_until = deadline 60;
val _ = ProofSetup.parallel_all 2 (fn f => f ()) [
  fn () => ignore (install host2 repair_store2 staged2 [(file, repair)] repair_until),
  fn () =>
    (await_event (control2 ^ "cas-put-count");
     check "the first worker did not confirm its repair"
       (#published (install host1 repair_store1 staged1 [(file, repair)] repair_until) = 1);
     Base.write_text (control2 ^ "cas-put-release") "")];
val _ = check "the second worker overwrote a confirmed repair"
  (Base.read_text (repair_store1 ^ "/" ^ file) = "first repair" andalso
   Base.read_text (repair_store2 ^ "/" ^ file) = "first repair");

(* The action PUT has succeeded but becomes unreadable before the worker
   can confirm it. The published bytes alone do not permit installation. *)
val unconfirmed = HolbuildHash.string_sha256 "unconfirmed module";
val unconfirmed_key = Cache.remote_action_key unconfirmed;
val unconfirmed_store = dir "unconfirmed-store";
val _ = enable control1 3 "after";
val _ = ProofSetup.parallel_all 2 (fn f => f ()) [
  fn () => ignore (install host1 unconfirmed_store staged1 [(file, unconfirmed)] (deadline 15)),
  fn () =>
    (await control1 3 "after";
     Base.write_text (control1 ^ "ac-get-status-" ^ unconfirmed_key) "404";
     release control1 3 "after")];
val _ = check "the worker stored a module after the read-back missed"
  (exists ("$tmpdir/upstream/ac/" ^ unconfirmed_key) andalso not (exists (unconfirmed_store ^ "/" ^ file)));

(* A stopped deep writer gets a useful publish window even with less than
   the 30 s stall timeout left. The fixture supplies the 512 finished files. *)
val batch_store = dir "batch-store";
val batch_stage = dir "batch-stage";
val batch = List.tabulate (512, fn i =>
  let
    val name = "ab12-P" ^ Int.toString i ^ "-$a_sha.pmo"
    val key = HolbuildHash.string_sha256 name
  in
    Base.write_text (batch_stage ^ "/" ^ name) ("module " ^ name);
    (name, key)
  end);
val {installed, published, ...} = install host1 batch_store batch_stage batch (deadline 25);
val _ = check "the deep writer could not publish within the remaining budget"
  (published >= 32 andalso published = length installed);
val _ = check "the worker installed a module without its remote entry"
  (List.all (fn (file, key) =>
     not (exists (batch_store ^ "/" ^ file)) orelse exists ("$tmpdir/upstream/ac/" ^ Cache.remote_action_key key)) batch);

(* A retryable failure within the short budget still allows publication. *)
val retry_store = dir "retry-store";
val retry = HolbuildHash.string_sha256 "module to retry";
val _ = Base.write_text (staged1 ^ "/" ^ file) "retry module upload";
val _ = Base.write_text (control1 ^ "cas-put-fail-once") "503\n";
val {installed, published, ...} = install host1 retry_store staged1 [(file, retry)] (deadline 15);
val _ = check "the worker did not retry publication within the deadline"
  (published = 1 andalso installed = [file] andalso not (exists (control1 ^ "cas-put-fail-once")));

SML
run_writer worker-writer

cat > "$tmpdir/worker-stalled.sml" <<SML
$writer_prelude
structure Cache = HolbuildRemoteCache;
val host1 = Cache.remote "$host1_url";
val prefix = valOf (OS.Process.getEnv "HOLBUILD_TEST_STALL_TRANSPORT");
val _ = HolbuildRemoteCacheConfig.set_url "$host1_url";
val _ = if prefix = "libcurl" then HolbuildRemoteCacheConfig.setup_client () else ();
val _ = Cache.fail_closed := true;
val store1 = "$tmpdir/worker1-store";
val staged1 = "$tmpdir/worker1-stage";
val control1 = "$tmpdir/host1-control/";
val retry = HolbuildHash.string_sha256 "module to retry";
fun install remote store staging modules until =
  Modules.converge_modules remote {store = store, staging = staging, modules = modules, deadline = until};

(* Four transfers cut off by their caller must not trip the breaker or
   admit unpublished files to the worker's store. *)
fun check_stalled_lookups prefix =
  let
    val modules = List.tabulate (4, fn i =>
      let val file = "ab12-" ^ prefix ^ Int.toString i ^ "-$b_sha.pmo"
      in
        Base.write_text (staged1 ^ "/" ^ file) "unpublished module";
        (file, HolbuildHash.string_sha256 file)
      end)
    val count = control1 ^ "action-get-count"
    val _ = List.app (fn stem => Base.remove_file (control1 ^ stem)) ["action-get-count", "action-get-release"]
    val _ = Base.write_text (control1 ^ "action-get-enable") ""
    val until = deadline 7
    val {installed, published, ...} = install host1 store1 staged1 modules until
    val _ = Base.write_text (control1 ^ "action-get-release") ""
  in
    check "stalled module lookups were not bounded by the publish deadline"
      (exists count andalso Int.fromString (Base.read_text count) = SOME 4 andalso
       Time.< (Time.now (), Time.+ (until, Time.fromSeconds 1)));
    check "a worker installed its unpublished module after a timeout"
      (null installed andalso published = 0 andalso List.all (fn (file, _) => not (exists (store1 ^ "/" ^ file))) modules);
    check "the scoped timeouts disabled subsequent cache requests"
      (not (Cache.tripped ()) andalso isSome (Cache.get_action host1 retry))
  end;
val _ = if prefix = "cli" orelse HolbuildRemoteCacheConfig.uses_libcurl () then check_stalled_lookups prefix else ();
SML
HOLBUILD_TEST_STALL_TRANSPORT=libcurl run_writer worker-stalled
printf 'max-time = 30\n' > "$tmpdir/writer.curl"
HOLBUILD_TEST_STALL_TRANSPORT=cli HOLBUILD_REMOTE_CACHE_CURL_CONFIG="$tmpdir/writer.curl" run_writer worker-stalled

# Two local builds' fills (not fail-closed) race the same way: each keeps
# the module the upstream ends with, and so does a fetch that read the
# first entry between the writes.
start_remote_cache_server "$tmpdir/local-upstream" "$tmpdir/host3" "$tmpdir/host3-control"
host3_url=$remote_url
server_pids+=("$server_pid")
start_remote_cache_server "$tmpdir/local-upstream" "$tmpdir/host4" "$tmpdir/host4-control"
host4_url=$remote_url
server_pids+=("$server_pid")
cat > "$tmpdir/local-writer.sml" <<SML
$writer_prelude
$race_prelude
val host3 = Cache.remote "$host3_url";
val host4 = Cache.remote "$host4_url";
val _ = HolbuildRemoteCacheConfig.set_url "$host3_url";
val _ = HolbuildRemoteCacheConfig.setup_client ();
val _ = check "a local build's fill is fail-closed" (not (!Cache.fail_closed));
fun dir name = let val path = "$tmpdir/local-" ^ name in Base.ensure_dir path; path end;
val store1 = dir "store1";
val store2 = dir "store2";
val reader_store = dir "reader-store";
val staged1 = dir "stage1";
val staged2 = dir "stage2";
val control1 = "$tmpdir/host3-control/";
val control2 = "$tmpdir/host4-control/";
val file = "ab12-A-$a_sha.pmo";
val race = HolbuildHash.string_sha256 "racing local module";
val key = Cache.remote_action_key race;
val action = "$tmpdir/local-upstream/ac/" ^ key;
val read_between_writes = "$tmpdir/local-read-between-writes";
val _ = Base.write_text (staged1 ^ "/" ^ file) "first local module";
val _ = Base.write_text (staged2 ^ "/" ^ file) "second local module";
fun put_gate control phase = control ^ "action-put-1-" ^ phase;
val await_event = await_race_event "a fill did not reach ";
fun await control phase = await_event (put_gate control phase ^ "-event");
fun release control phase = Base.write_text (put_gate control phase ^ "-release") "";
val _ = List.app (fn control => List.app (fn phase => Base.write_text (put_gate control phase ^ "-enable") "")
                                   ["before", "after"]) [control1, control2];
fun interleave () =
  (await control1 "before"; await control2 "before";
   release control1 "before"; await control1 "after";
   Base.write_text read_between_writes "";
   release control2 "before"; await control2 "after";
   release control1 "after"; release control2 "after");
val until = deadline 60;
fun install remote store staging =
  ignore (Modules.converge_modules remote {store = store, staging = staging, modules = [(file, race)], deadline = until});
val _ = ProofSetup.parallel_all 4 (fn f => f ()) [
  fn () => install host3 store1 staged1,
  fn () => install host4 store2 staged2,
  fn () =>
    (await_event read_between_writes;
     ignore (Modules.fetch_published_modules host4
               {store = reader_store, staging = dir "reader-stage", wanted = [(valOf (Modules.module_file_theory_part file), race)],
                deadline = until})),
  interleave];
val winner = Base.read_text (reader_store ^ "/" ^ file) handle _ => "none";
val _ = check ("local fills did not all keep the upstream's module, " ^ winner)
  (winner = "second local module" andalso
   Base.read_text (store1 ^ "/" ^ file) = winner andalso Base.read_text (store2 ^ "/" ^ file) = winner);
SML
run_writer local-writer

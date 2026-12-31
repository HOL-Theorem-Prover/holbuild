use "sml/holbuild-script.sml";

structure Base = HolbuildBuildExecBase;
fun env name = valOf (OS.Process.getEnv name);
val control = env "RESTORE_CONTROL";
val objects = OS.Path.concat (env "RESTORE_REMOTE", "cas");
val remote = HolbuildRemoteCache.remote (env "RESTORE_URL");

fun check what ok = if ok then () else raise Fail what;

fun write path text =
  let val out = BinIO.openOut path
  in BinIO.output (out, Byte.stringToBytes text); BinIO.closeOut out end;

type theory_module = {id : string, path : string, digest : string, bytes : string};

fun store_dir store = OS.Path.concat (Base.module_stores (), store);

fun theory_module store name : theory_module =
  let
    val label = store ^ "/" ^ name
    val id = String.substring (HolbuildHash.string_sha256 label, 0, 8)
    (* A Poly/ML module header up to the module's ID. *)
    val bytes =
      "POLYMODU\004\000\000\000\104\000\000\000" ^ CharVector.tabulate (20, fn _ => #"\000") ^ id ^ label
    val digest = HolbuildHash.string_sha256 bytes
    val file = name ^ "-" ^ String.substring (digest, 0, 40) ^ ".pmo"
  in {id = id, path = OS.Path.concat (store_dir store, file), digest = digest, bytes = bytes} end;

fun blob ({digest, ...} : theory_module) = OS.Path.concat (objects, digest);
fun publish (wanted as {bytes, ...} : theory_module) = write (blob wanted) bytes;
fun installed ({path, digest, ...} : theory_module) =
  OS.FileSys.access (path, []) andalso HolbuildHash.file_sha256 path = digest;

fun restore stop (wanted : theory_module list) =
  HolbuildRemoteCallState.restore_modules remote stop (map (fn {id, path, ...} => (id, path)) wanted)
    (map (fn {id, path, digest, ...} =>
       {id = HolbuildBuildExecTheoryActions.module_id_hex id, digest = digest, file = OS.Path.file path})
       wanted);
fun unstopped wanted = restore (fn () => ()) wanted;

fun no_staging store =
  let
    val stream = OS.FileSys.openDir (store_dir store)
    fun loop () =
      case OS.FileSys.readDir stream of
          NONE => ()
        | SOME name => (check (store ^ " kept " ^ name) (not (String.isSubstring ".restore" name)); loop ())
  in loop () before OS.FileSys.closeDir stream end;

(* The server holds a gated blob's GET until release. *)
fun gate_file ({digest, ...} : theory_module) suffix =
  OS.Path.concat (control, "download-gate-" ^ digest ^ "-" ^ suffix);
fun gate wanted = write (gate_file wanted "enable") "";
fun release wanted = write (gate_file wanted "release") "";
fun requested wanted = OS.FileSys.access (gate_file wanted "event", []);

fun await what ready =
  let
    val limit = Time.+ (Time.now (), Time.fromSeconds 30)
    fun loop () =
      if ready () then ()
      else if Time.>= (Time.now (), limit) then raise Fail ("timed out: " ^ what)
      else (OS.Process.sleep (Time.fromMilliseconds 10); loop ())
  in loop () end;

(* Runs f on its own thread; the result is read once it returns. *)
fun background f =
  let
    val result = ref NONE
    val mutex = Mutex.mutex ()
    val _ = Thread.fork (fn () =>
      let val value = f () in Mutex.lock mutex; result := SOME value; Mutex.unlock mutex end, [])
  in fn () => (Mutex.lock mutex; !result before Mutex.unlock mutex) end;

fun returned what result = (await what (isSome o result); valOf (result ()));

val pair = [theory_module "parallel" "a", theory_module "parallel" "b"];
val _ = (List.app publish pair; List.app gate pair);
val result = background (fn () => unstopped pair);
val _ = await "both downloads in flight together" (fn () => List.all requested pair);
val _ = List.app release pair;
val _ = check "parallel restore failed" (returned "parallel restore" result);
val _ = check "parallel restore lost a module" (List.all installed pair);
val _ = no_staging "parallel";

(* One blob arrives, the other is missing: the first is placed at once,
   needs no store lock to be used, and is not downloaded again. *)
val first = theory_module "partial" "first";
val second = theory_module "partial" "second";
val _ = (List.app publish [first, second]; List.app gate [first, second]);
val result = background (fn () => unstopped [first, second]);
val _ = await "both downloads started" (fn () => requested first andalso requested second);
val _ = release first;
val _ = await "the first module placed" (fn () => installed first);
val other = background (fn () => unstopped [first]);
val _ = check "a stored module was not used" (returned "restore of a stored module" other);
val _ = (OS.FileSys.remove (blob second); release second);
val _ = check "a missing blob was restored" (not (returned "restore with a missing blob" result));
val _ = check "a later failure removed a placed module" (installed first);
val _ = no_staging "partial";
val _ = (publish second; OS.FileSys.remove (blob first));
val _ = check "a stored module was downloaded again" (unstopped [first, second]);

val wrong = theory_module "wrong" "wrong";
val _ = publish wrong;
val _ = check "a module with another ID was restored"
  (not (unstopped [{id = "otherid!", path = #path wrong, digest = #digest wrong, bytes = #bytes wrong}]));
val _ = check "a module with another ID was installed" (not (installed wrong));
val _ = no_staging "wrong";

val corrupt = theory_module "corrupt" "corrupt";
val _ = write (blob corrupt) "something else";
val _ = check "a corrupt blob did not raise"
  ((unstopped [corrupt]; false) handle Base.Error _ => true);
val _ = no_staging "corrupt";

val stale = theory_module "stale" "stale";
val _ = (publish stale; Base.ensure_dir (store_dir "stale"); write (#path stale) "another module");
val _ = check "a mismatched module was not replaced" (unstopped [stale] andalso installed stale);
val _ = no_staging "stale";

(* Runs DURING while holding STORE's writer lock, once the restore of WANTED
   has made its first check and is retrying the lock, asking stop each time. *)
fun while_locked store wanted during =
  let
    val asked = ref 0
    val _ = Base.ensure_dir (store_dir store)
    val result =
      HolbuildCache.with_module_store_writer (store_dir store)
        {busy = fn () => raise Fail (store ^ " is locked"),
         held = fn _ =>
           let val result = background (fn () => restore (fn () => asked := !asked + 1) wanted)
           in await "restore waiting for the lock" (fn () => !asked > 20); during (); result end}
  in returned "restore after the lock" result end;

val raced = theory_module "raced" "raced";
val _ = publish raced;
val _ = check "a module stored by another writer was downloaded"
  (while_locked "raced" [raced] (fn () => (write (#path raced) (#bytes raced); OS.FileSys.remove (blob raced))));
val _ = no_staging "raced";

(* Eviction after the first check takes the module that was there too. *)
val lost = theory_module "retired" "lost";
val kept = theory_module "retired" "kept";
val _ = (List.app publish [lost, kept]; Base.ensure_dir (store_dir "retired"); write (#path kept) (#bytes kept));
val _ = check "a restore into an evicted store failed"
  (while_locked "retired" [lost, kept] (fn () =>
     OS.FileSys.rename {old = store_dir "retired", new = store_dir "retired.evicted"}));
val _ = check "an evicted store lost a module" (List.all installed [lost, kept]);
val _ = no_staging "retired";

(* A stop during the downloads wins over a missing blob. *)
exception Stopped;
val stopping = ref false;
val stopped = [theory_module "stopped" "a", theory_module "stopped" "b"];
val _ = (List.app publish stopped; List.app gate stopped);
val result = background (fn () =>
  (restore (fn () => if !stopping then raise Stopped else ()) stopped; false) handle Stopped => true);
val _ = await "stopped downloads started" (fn () => List.all requested stopped);
val _ = (stopping := true; OS.FileSys.remove (blob (hd stopped)); List.app release stopped);
val _ = check "a stopped restore returned" (returned "stopped restore" result);
val _ = check "a stopped restore placed a module" (not (List.exists installed stopped));
val _ = no_staging "stopped";

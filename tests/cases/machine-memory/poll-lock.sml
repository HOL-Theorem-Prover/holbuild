open Thread;
use "vendor/hol/tools-poly/poly/Binarymap.sig";
use "vendor/hol/tools-poly/poly/Binarymap.sml";
use "vendor/hol/tools/Holmake/util/terminal_primitives.sig";
use "vendor/hol/tools/Holmake/util/poly-terminal-prims.ML";
use "sml/sha256.sml";
use "sml/bounded_output.sml";
use "sml/spawn.sml";
use "sml/temp_path.sml";
use "sml/hash.sml";
use "sml/core/process_group.sml";
use "sml/core/file_util.sml";
use "sml/core/status.sml";
use "sml/core/machine_memory.sml";

val dir = valOf (OS.Process.getEnv "TEST_MEMORY_POLL_DIR");
val lock = Posix.FileSys.openf (OS.Path.concat (dir, "lock"), Posix.FileSys.O_RDWR, Posix.FileSys.O.flags []);
val flock = Foreign.buildCall2 (Foreign.getSymbol (Foreign.loadExecutable ()) "flock",
  (Foreign.cInt, Foreign.cInt), Foreign.cInt);
val 0 = flock (SysWord.toInt (Posix.FileSys.fdToWord lock), 2);
val _ = HolbuildMachineMemory.configure {dir = dir, budget_mb = SOME 4096, charge_mb = 1024};

val first_poll = ref NONE : Time.time option ref;
fun before_try () =
  case !first_poll of
      NONE => first_poll := SOME (Time.now ())
    | SOME started =>
        let val elapsed = Time.toMilliseconds (Time.- (Time.now (), started))
        in
          Posix.IO.close lock;
          first_poll := NONE;
          print ("admission lock retry: " ^ LargeInt.toString elapsed ^ " ms\n");
          if elapsed < 450 then () else raise Fail "short lock contention used the memory wait backoff"
        end;

val _ = HolbuildMachineMemory.reserve_regular before_try
  (fn SOME _ => if isSome (!first_poll) then raise Fail "lock was bypassed" else ()
    | NONE => raise Fail "child started without a reservation");

val preparation_dir = OS.Path.concat (dir, "preparation");
val _ = OS.FileSys.mkDir preparation_dir;
val budget = TextIO.openOut (OS.Path.concat (preparation_dir, "budget"));
val _ = TextIO.output (budget, "2147483648\n");
val _ = TextIO.closeOut budget;
val _ = HolbuildMachineMemory.configure {dir = preparation_dir, budget_mb = NONE, charge_mb = 1024};
fun waiter_present () =
  let
    val dir = OS.FileSys.openDir preparation_dir
    fun scan () =
      case OS.FileSys.readDir dir of
          NONE => false
        | SOME name => String.isPrefix "preparation-wait-" name orelse scan ()
  in scan () before OS.FileSys.closeDir dir end;
val ready = ref false;
val granted_a = ref NONE : LargeInt.int option ref;
val granted_b = ref NONE : LargeInt.int option ref;
val finish = ref false;

fun until description predicate =
  let
    val deadline = Time.+ (Time.now (), Time.fromSeconds 5)
    fun wait () =
      if predicate () then ()
      else if Time.now () > deadline then raise Fail description
      else (OS.Process.sleep (Time.fromMilliseconds 1); wait ())
  in wait () end;

fun foreground grant () =
  (until "preparation never acquired its lease" (fn () => !ready);
   let val began = Time.now () in
     HolbuildMachineMemory.reserve_regular (fn () => ()) (fn _ =>
       (grant := SOME (Time.toMicroseconds (Time.- (Time.now (), began)));
        until "foreground reservation was never released" (fn () => !finish)))
   end);

val first = Thread.fork (foreground granted_a, []);
val second = Thread.fork (foreground granted_b, []);
val SOME () = HolbuildMachineMemory.reserve_preparation 1024 (fn SOME _ =>
  (ready := true;
   until "foreground reservations did not ask the preparation to yield"
     waiter_present)
  | NONE => raise Fail "preparation ran without an admission lease");
val _ = until "foreground reservations did not take the preparation's memory"
  (fn () => isSome (!granted_a) andalso isSome (!granted_b));
val a = valOf (!granted_a);
val b = valOf (!granted_b);
val _ = print ("foreground reservation handoffs took " ^ LargeInt.toString a ^ " and " ^
  LargeInt.toString b ^ " us\n");
val _ = if IntInf.max (a, b) < 100000 then () else raise Fail "foreground reservation missed 0.1 s";
val NONE = HolbuildMachineMemory.reserve_preparation 1024 (fn _ =>
  raise Fail "preparation admitted while foreground held both reservations");
val _ = finish := true;
val _ = until "foreground reservations did not finish"
  (fn () => not (Thread.isActive first orelse Thread.isActive second));

val race_dir = OS.Path.concat (dir, "release-race");
val _ = OS.FileSys.mkDir race_dir;
val preparation_path = OS.Path.concat (race_dir, "lease-preparation-race");
val preparation = valOf (HolbuildMachineMemory.create_named_lease preparation_path 1073741824);
val scans = ref 0;
fun open_racing_file path =
  (if path = preparation_path then
     (scans := !scans + 1;
      if !scans = 2 then HolbuildMachineMemory.release preparation else ())
   else ();
   HolbuildMachineMemory.open_existing true path);
val began = Time.now ();
val SOME granted = HolbuildMachineMemory.acquire open_racing_file (HolbuildMachineMemory.Polling (fn () => ())) false
  (fn () => ()) (fn _ => fn _ => ()) HolbuildMachineMemory.release
  {dir = race_dir, budget_mb = SOME 2048, charge_mb = 2048};
val _ = HolbuildMachineMemory.release granted;
val elapsed = Time.toMicroseconds (Time.- (Time.now (), began));
val _ = print ("reservation after a racing preparation release took " ^ LargeInt.toString elapsed ^ " us\n");
val _ = if elapsed < 100000 then () else raise Fail "preparation release missed the handoff retry";

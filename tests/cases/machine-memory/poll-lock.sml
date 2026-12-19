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

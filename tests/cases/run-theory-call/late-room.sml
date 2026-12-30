val _ = OS.FileSys.chDir (valOf (OS.Process.getEnv "HOLBUILD_ROOT"));
use "sml/holbuild-script.sml";
structure Results = HolbuildCallResults;

(* The pipe gets room while a frame waits for it, and the frame's time ends before the next attempt. *)
fun left_out write time_ends =
  let
    val {infd, outfd} = Posix.IO.pipe ()
    val results = Results.descriptor outfd
    val filler = Word8VectorSlice.full (Word8Vector.tabulate (4096, fn _ => 0w0))
    fun fill size =
      fill (size + Posix.IO.writeVec (outfd, filler))
      handle OS.SysErr (_, SOME error) => if error = Posix.Error.again then size else raise Fail "could not fill the pipe"
    fun empty 0 = ()
      | empty size = empty (size - Word8Vector.length (Posix.IO.readVec (infd, size)))
    val size = fill 0
    val limit = Time.+ (Time.now (), Time.fromSeconds 1)
    val waited = ref false
    val _ = Results.stop_when results
      (fn () => if !waited then time_ends limit else (waited := true; empty size; false))
  in
    (write results (SOME limit) "saved" "state"; false) handle Fail _ => !waited
  end;

fun stopped _ = true;
fun limit_passed limit = (OS.Process.sleep (Time.+ (Time.- (limit, Time.now ()), Time.fromMilliseconds 1)); false);
val _ = app (fn (name, write, time_ends) =>
    if left_out write time_ends then () else raise Fail (name ^ " wrote a frame after its time"))
  [("write_until, stopped", Results.write_until, stopped), ("write_until, limit", Results.write_until, limit_passed),
   ("write_whole, stopped", Results.write_whole, stopped), ("write_whole, limit", Results.write_whole, limit_passed)];
print "late-room-left-out\n";

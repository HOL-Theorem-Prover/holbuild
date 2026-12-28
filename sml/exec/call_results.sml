structure HolbuildCallResults : sig
  type results
  exception ResultsBusy
  val stop_grace : Time.time
  val write : results -> string -> string -> unit
  val write_until : results -> Time.time option -> string -> string -> unit
  val can_write : results -> bool
  val with_file : {path : string, check : unit -> unit} -> (results -> 'a) -> 'a
  val descriptor : Posix.IO.file_desc -> results
  val stop_when : results -> (unit -> bool) -> unit
end =
struct

exception ResultsBusy

datatype results =
    File of {fd : Posix.IO.file_desc, offset : Position.int option ref}
  | Descriptor of {fd : Posix.IO.file_desc, live : bool ref, stopped : (unit -> bool) ref}

val stop_grace = Time.fromSeconds 2

(* Without room in the pipe, a write waits for its reader until its limit, and a stopped call only this long. *)
fun await_reader fd stopped limit =
  let
    val writable = OS.IO.pollOut (valOf (OS.IO.pollDesc (Posix.FileSys.fdToIOD fd)))
    val grace = ref NONE
    fun passed until = Option.getOpt (Option.map (fn at => Time.>= (Time.now (), at)) until, false)
  in
    fn () =>
      (ignore (OS.IO.poll ([writable], SOME (Time.fromMilliseconds 20)));
       if isSome (!grace) orelse not (!stopped ()) then ()
       else grace := SOME (Time.+ (Time.now (), stop_grace));
       if passed limit orelse passed (!grace) then raise Fail "the call results were not read" else ())
  end

fun put fd wait text =
  let
    fun write_slice slice =
      if Word8VectorSlice.length slice = 0 then ()
      else
        let
          val count = Int.min (Word8VectorSlice.length slice, HolbuildBoundedOutput.max_write)
          val written =
            SOME (Posix.IO.writeVec (fd, Word8VectorSlice.subslice (slice, 0, SOME count)))
            handle e as OS.SysErr (_, SOME error) => if error = Posix.Error.again then NONE else raise e
        in
          case written of
              NONE => (wait (); write_slice slice)
            | SOME 0 => raise Fail "could not write call results"
            | SOME count => write_slice (Word8VectorSlice.subslice (slice, count, NONE))
        end
  in write_slice (Word8VectorSlice.full (Byte.stringToBytes text)) end

fun write_until results limit tag text =
  (* A pipe takes a single write of up to PIPE_BUF bytes whole or not at all, so a short frame is never cut. *)
  let val frame = HolbuildCallChannel.header tag text ^ text
  in
    case results of
        File {fd, offset} =>
          let
            val start = valOf (!offset)
            val put = put fd (fn () => raise Fail "could not write call results")
          in
            (put frame; Posix.IO.fsync fd;
             offset := SOME (Position.+ (start, Position.fromInt (size frame))))
            handle e =>
              (offset := NONE;
               Posix.FileSys.ftruncate (fd, start);
               ignore (Posix.IO.lseek (fd, start, Posix.IO.SEEK_SET));
               offset := SOME start;
               raise e)
          end
      | Descriptor {fd, live, stopped} =>
          put fd (await_reader fd stopped limit) frame handle e => (live := false; raise e)
  end

fun write results = write_until results NONE

fun can_write (File {offset, ...}) = isSome (!offset)
  | can_write (Descriptor {live, ...}) = !live

fun descriptor fd =
  let val (flags, _) = Posix.IO.getfl fd
  in
    Posix.IO.setfl (fd, Posix.IO.O.flags [flags, Posix.IO.O.nonblock]);
    Descriptor {fd = fd, live = ref true, stopped = ref (fn () => false)}
  end

fun stop_when (File _) _ = ()
  | stop_when (Descriptor {stopped, ...}) stop = stopped := stop

fun with_file {path, check} use =
  let
    val permissions = Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.iwusr]
    fun open_file () =
      Posix.FileSys.createf (path, Posix.FileSys.O_WRONLY, Posix.FileSys.O.nonblock, permissions)
    fun write_results fd =
      (check ();
       Posix.FileSys.ftruncate (fd, 0);
       use (File {fd = fd, offset = ref (SOME 0)}))
  in
    case HolbuildFileLock.with_regular_exclusive {path = path, open_file = open_file} write_results of
        SOME ending => ending
      | NONE => raise ResultsBusy
  end

end

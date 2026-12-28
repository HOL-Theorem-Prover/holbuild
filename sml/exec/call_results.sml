structure HolbuildCallResults : sig
  type results
  exception ResultsBusy
  val stop_grace : Time.time
  val write : results -> string -> string -> unit
  (* Leaves the frame out if there is no room to begin it by the time given. *)
  val write_until : results -> Time.time option -> string -> string -> unit
  (* The same, but fails before it writes to a descriptor that could keep only part of the frame. *)
  val write_whole : results -> Time.time option -> string -> string -> unit
  val can_write : results -> bool
  val with_file : {path : string, check : unit -> unit} -> (results -> 'a) -> 'a
  val descriptor : Posix.IO.file_desc -> results
  val stop_when : results -> (unit -> bool) -> unit
end =
struct

exception ResultsBusy

datatype results =
    File of {fd : Posix.IO.file_desc, live : bool ref, ending : Posix.IO.whence, durable : bool}
  | Descriptor of {fd : Posix.IO.file_desc, live : bool ref, stopped : (unit -> bool) ref}

val stop_grace = Time.fromSeconds 2

(* Without room in the pipe, a write that hasn't begun waits for its reader until its limit, if it has
   one, or until the call is stopped. Any other write of a stopped call waits only this long. *)
fun await_reader fd stopped begun limit =
  let
    val writable = OS.IO.pollOut (valOf (OS.IO.pollDesc (Posix.FileSys.fdToIOD fd)))
    val grace = ref NONE
    fun passed until = Option.getOpt (Option.map (fn at => Time.>= (Time.now (), at)) until, false)
    fun check () =
      (if isSome (!grace) orelse not (!stopped ()) then ()
       else grace := SOME (Time.+ (Time.now (), stop_grace));
       if isSome limit andalso not (!begun) andalso (isSome (!grace) orelse passed limit) orelse passed (!grace)
       then raise Fail "the call results were not read" else ())
  in
    fn () => (check (); ignore (OS.IO.poll ([writable], SOME (Time.fromMilliseconds 20))); check ())
  end

fun put fd wait begun text =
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
            | SOME count => (begun := true; write_slice (Word8VectorSlice.subslice (slice, count, NONE)))
        end
  in write_slice (Word8VectorSlice.full (Byte.stringToBytes text)) end

fun can_write (File {live, ...}) = !live
  | can_write (Descriptor {live, ...}) = !live

fun file_size fd = Posix.FileSys.ST.size (Posix.FileSys.fstat fd)

fun write_until results limit tag text =
  let
    val frame = HolbuildCallChannel.header tag text ^ text
    val begun = ref false
    val _ = if can_write results then () else raise Fail "the call results ended early"
  in
    case results of
        File {fd, live, ending, durable} =>
          let
            val start = Posix.IO.lseek (fd, 0, ending)
            val size_before = file_size fd
          in
            (put fd (fn () => raise Fail "could not write call results") begun frame;
             if durable then Posix.IO.fsync fd else ())
            handle e =>
              (live := false;
               Posix.FileSys.ftruncate (fd, size_before);
               ignore (Posix.IO.lseek (fd, start, Posix.IO.SEEK_SET));
               live := true;
               raise e)
          end
      | Descriptor {fd, live, stopped} =>
          put fd (await_reader fd stopped begun limit) begun frame
          handle e => (live := (isSome limit andalso not (!begun)); raise e)
  end

fun write results = write_until results NONE

(* A pipe takes a single write of up to PIPE_BUF bytes whole or not at all: 4096 on Linux, 512 on macOS.
   A file can be cut back only if the frame goes to its end. *)
fun write_whole results limit tag text =
  let
    fun takes_whole (File {fd, ending, ...}) = Posix.IO.lseek (fd, 0, ending) = file_size fd
      | takes_whole (Descriptor {fd, ...}) =
          Posix.FileSys.ST.isFIFO (Posix.FileSys.fstat fd) andalso
          size (HolbuildCallChannel.header tag text ^ text) <=
            SysWord.toInt (valOf (Posix.FileSys.fpathconf (fd, "PIPE_BUF")))
  in
    if takes_whole results then write_until results limit tag text
    else raise Fail ("the results might keep only part of a " ^ tag ^ " frame")
  end

fun descriptor fd =
  let val (flags, _) = Posix.IO.getfl fd
  in
    Posix.IO.setfl (fd, Posix.IO.O.flags [flags, Posix.IO.O.nonblock]);
    if Posix.FileSys.ST.isReg (Posix.FileSys.fstat fd) then
      File {fd = fd, live = ref true, durable = false,
            ending = if Posix.IO.O.anySet (Posix.IO.O.append, flags) then Posix.IO.SEEK_END else Posix.IO.SEEK_CUR}
    else Descriptor {fd = fd, live = ref true, stopped = ref (fn () => false)}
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
       use (File {fd = fd, live = ref true, ending = Posix.IO.SEEK_CUR, durable = true}))
  in
    case HolbuildFileLock.with_regular_exclusive {path = path, open_file = open_file} write_results of
        SOME ending => ending
      | NONE => raise ResultsBusy
  end

end

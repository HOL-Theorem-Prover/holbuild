structure HolbuildCallResults : sig
  type result_file
  exception ResultsBusy
  val write : result_file -> string -> string -> unit
  val can_write : result_file -> bool
  val with_file : {path : string, check : unit -> unit} -> (result_file -> 'a) -> 'a
end =
struct

exception ResultsBusy

type result_file = {fd : Posix.IO.file_desc, offset : Position.int option ref}

fun write ({fd, offset} : result_file) tag text =
  let
    val start = valOf (!offset)
    val header = HolbuildCallChannel.header tag text
    fun write_slice slice =
      if Word8VectorSlice.length slice = 0 then ()
      else
        let
          val count = Int.min (Word8VectorSlice.length slice, HolbuildBoundedOutput.max_write)
          val written = Posix.IO.writeVec (fd, Word8VectorSlice.subslice (slice, 0, SOME count))
        in
          if written = 0 then raise Fail "could not write call results"
          else write_slice (Word8VectorSlice.subslice (slice, written, NONE))
        end
    fun put bytes = write_slice (Word8VectorSlice.full (Byte.stringToBytes bytes))
  in
    (put header; put text; Posix.IO.fsync fd;
     offset := SOME (Position.+ (start, Position.fromInt (size header + size text))))
    handle e =>
      (offset := NONE;
       Posix.FileSys.ftruncate (fd, start);
       ignore (Posix.IO.lseek (fd, start, Posix.IO.SEEK_SET));
       offset := SOME start;
       raise e)
  end

fun can_write ({offset, ...} : result_file) = isSome (!offset)

fun with_file {path, check} use =
  let
    val permissions = Posix.FileSys.S.flags [Posix.FileSys.S.irusr, Posix.FileSys.S.iwusr]
    fun open_file () =
      Posix.FileSys.createf (path, Posix.FileSys.O_WRONLY, Posix.FileSys.O.nonblock, permissions)
    fun write_results fd =
      (check ();
       Posix.FileSys.ftruncate (fd, 0);
       use {fd = fd, offset = ref (SOME 0)})
  in
    case HolbuildFileLock.with_regular_exclusive {path = path, open_file = open_file} write_results of
        SOME ending => ending
      | NONE => raise ResultsBusy
  end

end

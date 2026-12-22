structure HolbuildCallResults : sig
  type results
  exception ResultsBusy
  val write : results -> string -> string -> unit
  val can_write : results -> bool
  val with_file : {path : string, check : unit -> unit} -> (results -> 'a) -> 'a
  val descriptor : Posix.IO.file_desc -> results
end =
struct

exception ResultsBusy

datatype results =
    File of {fd : Posix.IO.file_desc, offset : Position.int option ref}
  | Descriptor of {fd : Posix.IO.file_desc, live : bool ref}

fun put fd text =
  let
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
  in write_slice (Word8VectorSlice.full (Byte.stringToBytes text)) end

fun write results tag text =
  let val header = HolbuildCallChannel.header tag text
  in
    case results of
        File {fd, offset} =>
          let val start = valOf (!offset)
          in
            (put fd header; put fd text; Posix.IO.fsync fd;
             offset := SOME (Position.+ (start, Position.fromInt (size header + size text))))
            handle e =>
              (offset := NONE;
               Posix.FileSys.ftruncate (fd, start);
               ignore (Posix.IO.lseek (fd, start, Posix.IO.SEEK_SET));
               offset := SOME start;
               raise e)
          end
      | Descriptor {fd, live} =>
          (put fd header; put fd text) handle e => (live := false; raise e)
  end

fun can_write (File {offset, ...}) = isSome (!offset)
  | can_write (Descriptor {live, ...}) = !live

fun descriptor fd = Descriptor {fd = fd, live = ref true}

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

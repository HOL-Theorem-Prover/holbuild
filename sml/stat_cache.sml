structure HolbuildStatCache =
struct

type ident = {dev : string, ino : string, size : int,
              mtime_ns : LargeInt.int, ctime_ns : LargeInt.int}

type entry = ident * string

type instance =
  {path : string option,
   entries : (string, entry) Binarymap.dict ref,
   mutex : Mutex.mutex,
   enabled : bool,
   hits : int ref,
   recomputes : int ref}

val version = "holbuild-stat-cache-v4"

fun empty_entries () = Binarymap.mkDict String.compare

fun new_instance enabled path entries =
  {path = path,
   entries = ref entries,
   mutex = Mutex.mutex (),
   enabled = enabled,
   hits = ref 0,
   recomputes = ref 0}

val no_op_instance = new_instance false NONE (empty_entries ())

val global_instance : instance option ref = ref NONE

fun current_instance () =
  case !global_instance of
      SOME instance => instance
    | NONE => no_op_instance

fun clear_current_instance () = global_instance := NONE

fun with_lock (instance : instance) f =
  let val mutex = #mutex instance
  in
    Mutex.lock mutex;
    (f () before Mutex.unlock mutex)
    handle e => (Mutex.unlock mutex; raise e)
  end

fun stats (instance : instance) =
  with_lock instance
    (fn () => {hits = !(#hits instance), recomputes = !(#recomputes instance)})

fun ident_of_stat st : ident =
  {dev = SysWord.toString (Posix.FileSys.devToWord (Posix.FileSys.ST.dev st)),
   ino = SysWord.toString (Posix.FileSys.inoToWord (Posix.FileSys.ST.ino st)),
   size = Position.toInt (Posix.FileSys.ST.size st),
   mtime_ns = Time.toNanoseconds (Posix.FileSys.ST.mtime st),
   ctime_ns = Time.toNanoseconds (Posix.FileSys.ST.ctime st)}

fun stat_ident path =
  SOME (ident_of_stat (Posix.FileSys.stat path))
  handle _ => NONE

(* A same-size edit in the timestamp tick of a scan may keep its stamp. *)
fun racy_at start_ns ({mtime_ns, ctime_ns, ...} : ident) =
  let val window = start_ns - 1000000000
  in mtime_ns >= window orelse ctime_ns >= window end

fun same_ident ({dev = dev1, ino = ino1, size = size1,
                 mtime_ns = mtime1, ctime_ns = ctime1} : ident,
                {dev = dev2, ino = ino2, size = size2,
                 mtime_ns = mtime2, ctime_ns = ctime2} : ident) =
  dev1 = dev2 andalso ino1 = ino2 andalso size1 = size2 andalso
  mtime1 = mtime2 andalso ctime1 = ctime2

fun read_text path =
  let val input = TextIO.openIn path
      val text = TextIO.inputAll input handle e => (TextIO.closeIn input; raise e)
  in
    TextIO.closeIn input;
    text
  end

val remove_file = HolbuildFileUtil.remove_file

fun rename_replace {old, new} =
  OS.FileSys.rename {old = old, new = new}
  handle e =>
    (remove_file new;
     OS.FileSys.rename {old = old, new = new}
     handle _ => raise e)

fun tmp_path_for path = HolbuildTempPath.near path ".tmp"

fun write_text_atomically path text =
  let
    val tmp = tmp_path_for path
    val output = TextIO.openOut tmp
    fun close_output () = TextIO.closeOut output handle _ => ()
  in
    (HolbuildBoundedOutput.text (output, text);
     TextIO.closeOut output;
     rename_replace {old = tmp, new = path})
    handle e => (close_output (); remove_file tmp; raise e)
  end

fun drop_trailing_cr text =
  if size text > 0 andalso String.sub (text, size text - 1) = #"\r" then
    String.substring (text, 0, size text - 1)
  else text

fun parse_entry line =
  case String.fields (fn c => c = #"\t") line of
      [path_text, dev, ino, size_text, mtime_text, ctime_text, hash] =>
        (case (String.fromString path_text,
               Int.fromString size_text,
               LargeInt.fromString mtime_text,
               LargeInt.fromString ctime_text) of
             (SOME path, SOME size, SOME mtime_ns, SOME ctime_ns) =>
               if HolbuildHash.valid_sha256 hash then
                 SOME (path, ({dev = dev, ino = ino, size = size,
                               mtime_ns = mtime_ns, ctime_ns = ctime_ns}, hash))
               else NONE
           | _ => NONE)
    | _ => NONE

fun parse_entries lines =
  let
    fun loop [] entries = SOME entries
      | loop (line :: rest) entries =
          let val line' = drop_trailing_cr line
          in
            if line' = "" then loop rest entries
            else
              case parse_entry line' of
                  SOME (path, entry) =>
                    loop rest (Binarymap.insert (entries, path, entry))
                | NONE => NONE
          end
  in
    loop lines (empty_entries ())
  end

fun load {path} =
  let
    val entries =
      case (SOME (read_text path) handle _ => NONE) of
          NONE => empty_entries ()
        | SOME text =>
            (case String.fields (fn c => c = #"\n") text of
                 [] => empty_entries ()
               | first :: rest =>
                   if drop_trailing_cr first <> version then empty_entries ()
                   else
                     case parse_entries rest of
                         SOME parsed => parsed
                       | NONE => empty_entries ())
  in
    new_instance true (SOME path) entries
  end

fun ident_text ({dev, ino, size, mtime_ns, ctime_ns} : ident) =
  String.concatWith "\t"
    [dev, ino, Int.toString size, LargeInt.toString mtime_ns, LargeInt.toString ctime_ns]

fun entry_line (path, (ident, hash)) =
  String.toString path ^ "\t" ^ ident_text ident ^ "\t" ^ hash ^ "\n"

fun prune_missing_entries (instance : instance) =
  with_lock instance
    (fn () =>
        let
          val live =
            List.filter (fn (path, _) => Option.isSome (stat_ident path))
                        (Binarymap.listItems (!(#entries instance)))
          val entries =
            List.foldl (fn ((path, entry), dict) => Binarymap.insert (dict, path, entry))
                       (empty_entries ())
                       live
        in
          #entries instance := entries
        end)

fun flush (instance : instance) =
  if not (#enabled instance) then ()
  else
    case #path instance of
        NONE => ()
      | SOME path =>
          let
            (* Build stage artifacts are keyed by transient inputs and are
               removed after publication.  Do not retain their dead paths in
               the persistent cache forever. *)
            val _ = prune_missing_entries instance
            val items =
              with_lock instance
                (fn () => Binarymap.listItems (!(#entries instance)))
            val text = version ^ "\n" ^ String.concat (map entry_line items)
          in
            write_text_atomically path text
          end

fun file_sha256 (instance : instance) path =
  if not (#enabled instance) then HolbuildHash.file_sha256 path
  else
    case stat_ident path of
        NONE => HolbuildHash.file_sha256 path
      | SOME ident =>
          (* No combination of portable stat fields is a content identity:
             a same-size write can preserve inode, mtime, and ctime on a
             filesystem tick, including one with nonzero subsecond values.
             Therefore an entry is retained only as a record of a hash we
             computed; it must never be used to return a source hash without
             reading the source again. *)
          rehash_file_sha256 instance path ident

and rehash_file_sha256 (instance : instance) path ident =
  let val hash = HolbuildHash.file_sha256 path
  in
    (* The identity used to index the hash must describe the bytes we just
       read.  Otherwise a same-size write on a coarse-timestamp filesystem can
       persist a hash for the wrong action input. *)
    case stat_ident path of
        SOME final_ident =>
          if same_ident (ident, final_ident) then
            with_lock instance
              (fn () =>
                  (#recomputes instance := !(#recomputes instance) + 1;
                   #entries instance :=
                     Binarymap.insert (!(#entries instance), path, (final_ident, hash));
                   hash))
          else file_sha256 instance path
      | NONE => file_sha256 instance path
  end

end

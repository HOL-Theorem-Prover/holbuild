structure HolbuildStatCache =
struct

type ident = {dev : string, ino : string, size : int,
              mtime_ns : LargeInt.int, ctime_ns : LargeInt.int}

type entry = ident * string

type instance =
  {path : string option,
   entries : (string, entry) Binarymap.dict ref,
   mutex : Mutex.mutex,
   enabled : bool}

val version = "holbuild-stat-cache-v4"

fun empty_entries () = Binarymap.mkDict String.compare

fun new_instance enabled path entries =
  {path = path,
   entries = ref entries,
   mutex = Mutex.mutex (),
   enabled = enabled}

fun with_lock (instance : instance) f =
  let val mutex = #mutex instance
  in
    Mutex.lock mutex;
    (f () before Mutex.unlock mutex)
    handle e => (Mutex.unlock mutex; raise e)
  end

fun ident_of_stat st : ident =
  {dev = SysWord.toString (Posix.FileSys.devToWord (Posix.FileSys.ST.dev st)),
   ino = SysWord.toString (Posix.FileSys.inoToWord (Posix.FileSys.ST.ino st)),
   size = Position.toInt (Posix.FileSys.ST.size st),
   mtime_ns = Time.toNanoseconds (Posix.FileSys.ST.mtime st),
   ctime_ns = Time.toNanoseconds (Posix.FileSys.ST.ctime st)}

fun stat_where accepts path =
  let val info = Posix.FileSys.stat path
  in if accepts info then SOME (ident_of_stat info) else NONE end
  handle _ => NONE

val stat_ident = stat_where (fn _ => true)
val regular_ident = stat_where Posix.FileSys.ST.isReg

(* A same-size edit in the timestamp tick of a scan may keep its stamp. *)
fun racy_at start_ns ({mtime_ns, ctime_ns, ...} : ident) =
  let val window = start_ns - 1000000000
  in mtime_ns >= window orelse ctime_ns >= window end

fun same_ident_except_ctime (a : ident, b : ident) =
  #dev a = #dev b andalso #ino a = #ino b andalso
  #size a = #size b andalso #mtime_ns a = #mtime_ns b

fun same_ident (a, b) =
  same_ident_except_ctime (a, b) andalso #ctime_ns a = #ctime_ns b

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
      case (SOME (HolbuildFileUtil.read_text path) handle _ => NONE) of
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
            HolbuildFileUtil.write_text_atomic path text
          end

end

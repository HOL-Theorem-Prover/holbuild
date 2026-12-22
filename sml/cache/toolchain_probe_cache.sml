structure HolbuildToolchainProbeCache : sig
  val resolve_executable: string -> string option
  val disable_poly_version_writes: unit -> unit
  val poly_version: string -> (unit -> string) -> string
  val exact_key: {path: string, inputs: string list} -> (unit -> string) -> string
end =
struct

structure File = HolbuildFileUtil
structure Stat = HolbuildStatCache
structure Witness = HolbuildLoaderWitness
structure P = HolbuildAnalysisProtocol

fun resolve_executable command =
  let
    fun executable path =
      isSome (Stat.regular_ident path) andalso OS.FileSys.access (path, [OS.FileSys.A_EXEC])
      handle OS.SysErr _ => false
    fun in_dir dir = OS.Path.concat (if dir = "" then "." else dir, command)
    val candidates =
      if String.isSubstring "/" command then [command]
      else case OS.Process.getEnv "PATH" of
               SOME path => map in_dir (String.fields (fn c => c = #":") path)
             | NONE => []
  in Option.map OS.FileSys.fullPath (List.find executable candidates) end
  handle OS.SysErr _ => NONE

exception Miss

fun stamp path =
  case Stat.regular_ident path of SOME info => info | NONE => raise Miss

fun settled scan info = if Stat.racy_at scan info then raise Miss else Stat.ident_text info

fun file_row scan (path, info) = ["file", path, settled scan info]
fun live_file_row scan path = file_row scan (path, stamp path)

fun read path =
  case rev (HolbuildKVCodec.lines (File.read_text path)) of
      "end" :: rows => map P.split (rev rows)
    | _ => raise Miss

fun write path rows =
  (File.ensure_parent path;
   File.write_text_atomic path (HolbuildKVCodec.render (map P.join rows @ ["end"])))
  handle OS.SysErr _ => () | IO.Io _ => ()

fun cache_or_miss f = SOME (f ())
  handle Miss => NONE | OS.SysErr _ => NONE | IO.Io _ => NONE | HolbuildCacheConfig.Error _ => NONE

val write_poly_version = ref true
fun disable_poly_version_writes () = write_poly_version := false

fun poly_version executable probe =
  let
    val scan = Time.toNanoseconds (Time.now ())
    val library_path = case OS.Process.getEnv "LD_LIBRARY_PATH" of NONE => [] | SOME path => [path]
    val header = ["holbuild-poly-probe-v1", executable] @ library_path
    fun path () = OS.Path.concat (HolbuildCacheConfig.cache_root (),
      "hol-toolchains/.poly-probe/" ^ HolbuildHash.string_sha256 executable)
    fun matches ["file", file, saved] = live_file_row scan file = ["file", file, saved]
      | matches ["absent", file] = not (File.entry_exists true file)
      | matches ["binding", file, resolved] =
          (OS.FileSys.fullPath file handle e as OS.SysErr (_, SOME code) =>
             if code = Posix.Error.noent then "" else raise e) = resolved
      | matches _ = false
    fun cached () =
      case read (path ()) of
          key :: ["version", version] :: files =>
            if key = header andalso not (null files) andalso List.all matches files
            then version else raise Miss
        | _ => raise Miss
    fun record version =
      case Witness.poly_version executable of
          SOME (observed, {files, absent, bindings}) =>
            if observed = version then
              ignore (cache_or_miss (fn () =>
                write (path ()) (header :: ["version", version] ::
                  map (file_row scan) files @ map (fn file => ["absent", file]) absent @
                  map (fn (file, resolved) => ["binding", file, resolved]) bindings)))
            else ()
        | NONE => ()
  in
    if Witness.allowed () then
      case cache_or_miss cached of
          SOME version => version
        | NONE =>
            let
              val version = probe ()
              val _ = if !write_poly_version then record version else ()
            in version end
    else probe ()
  end

fun exact_key {path, inputs} compute =
  let
    val scan = Time.toNanoseconds (Time.now ())
    fun snapshot () =
      if List.all File.readable inputs
      then map (fn path => ["stamp", settled scan (stamp path)]) inputs
      else raise Miss
    val header = ["holbuild-exact-toolchain-key-v1"]
    fun cached files =
      case read path of
          key :: ["digest", digest] :: recorded =>
            if key = header andalso recorded = files andalso HolbuildHash.valid_sha256 digest
            then digest else raise Miss
        | _ => raise Miss
  in
    case cache_or_miss snapshot of
        NONE => compute ()
      | SOME files =>
          case cache_or_miss (fn () => cached files) of
              SOME digest => digest
            | NONE =>
                let
                  val digest = compute ()
                  val _ = if cache_or_miss snapshot = SOME files
                          then write path (header :: ["digest", digest] :: files) else ()
                in digest end
  end

end

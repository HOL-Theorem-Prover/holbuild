structure HolbuildLoaderWitness : sig
  type evidence = {files: (string * HolbuildStatCache.ident) list,
                   absent: string list, bindings: (string * string) list}
  val allowed: unit -> bool
  val unchanged: evidence -> bool
  val poly_version: string -> (string * evidence) option
  val hol_runtime: string -> string -> string -> (string * evidence) option
end =
struct

type evidence = {files: (string * HolbuildStatCache.ident) list,
                 absent: string list, bindings: (string * string) list}

val preload = "/etc/ld.so.preload"
fun present path = HolbuildFileUtil.entry_exists true path
fun resolved path = OS.FileSys.fullPath path
  handle e as OS.SysErr (_, SOME code) => if code = Posix.Error.noent then "" else raise e
fun poly_runtime_library path = String.isPrefix "libpolyml.so." (OS.Path.file path)
fun trim text = Substring.string (Substring.dropr Char.isSpace (Substring.dropl Char.isSpace (Substring.full text)))

fun allowed () =
  not (List.exists (fn entry => String.isPrefix "GLIBC_TUNABLES=" entry orelse
              (String.isPrefix "LD_" entry andalso not (String.isPrefix "LD_LIBRARY_PATH=" entry)))
                   (Posix.ProcEnv.environ ())) andalso not (present preload)
  handle OS.SysErr _ => false

fun command_output command =
  let val {status, output} = HolbuildProcessGroup.run_shell_output (command ^ " 2>&1")
  in if OS.Process.isSuccess status then output else raise Fail "could not observe native loader" end

exception Unobserved
fun require ok = if ok then () else raise Unobserved

fun lines text = String.tokens (fn c => c = #"\n") text

fun elf_interpreter path =
  let
    val prefix = "[Requesting program interpreter: "
    val headers = command_output ("LC_ALL=C readelf -W -l -- " ^ HolbuildHash.quote path)
    fun interpreter line =
      let val text = trim line
      in if String.isPrefix prefix text andalso String.isSuffix "]" text
         then SOME (String.substring (text, size prefix, size text - size prefix - 1))
         else NONE
      end
  in
    case List.mapPartial interpreter (lines headers) of
        [loader] =>
          (require (OS.Path.isAbsolute loader andalso String.isPrefix "ld-linux" (OS.Path.file loader)); loader)
      | _ => raise Unobserved
  end

fun unique xs = Binaryset.listItems (Binaryset.addList (Binaryset.empty String.compare, xs))

fun trace_loader loader executable =
  let
    val command =
      case loader of
          NONE => HolbuildHash.quote executable ^ " -v"
        | SOME path => HolbuildHash.quote path ^ " --list " ^ HolbuildHash.quote executable
    val output = lines (command_output ("LD_DEBUG=libs " ^ command))
    fun message line =
      let val (pid, rest) = Substring.position ":\t" (Substring.full (trim line))
      in if Substring.isEmpty pid orelse not (List.all Char.isDigit (String.explode (Substring.string pid)))
         then "" else trim (Substring.string (Substring.triml 2 rest)) end
    val version = List.find (String.isPrefix "Poly/ML " o trim) output
    val trace = map message output
    fun after prefix =
      List.mapPartial (fn line => if String.isPrefix prefix line
        then SOME (String.extract (line, size prefix, NONE)) else NONE) trace
    fun mapped_file line =
      let
        val (name, address) = Substring.position " (0x" (Substring.full (trim line))
        val (_, mapped) = Substring.position " => " name
        val path = Substring.string (if Substring.isEmpty mapped then name else Substring.triml 4 mapped)
      in
        if not (Substring.isEmpty address) andalso OS.Path.isAbsolute path then SOME path else NONE
      end
    val loaded =
      case loader of NONE => after "calling init: " | SOME _ => List.mapPartial mapped_file output
    val library =
      case List.filter poly_runtime_library loaded of
          [path] => path
        | _ => raise Unobserved
    val paths = unique (loaded @ after "trying file=" @ after "search cache=")
    val directories = unique
      (List.concat (map (String.fields (fn c => c = #":") o
                         Substring.string o Substring.takel (fn c => c <> #"\t") o Substring.full)
                        (after "search path=")))
    val _ = require ((case loader of
                          NONE => after "transferring control: " = [executable] andalso
                                  isSome version
                        | SOME _ => not (List.exists (String.isSuffix " => not found" o trim) output)) andalso
                     List.all OS.Path.isAbsolute (paths @ directories))
  in {library = library, loaded = loaded, paths = paths, directories = directories,
      version = Option.map trim version} end

fun native path = HolbuildFileUtil.with_input path
  (fn input => TextIO.inputN (input, 4) = "\127ELF")


fun unchanged ({files, absent, bindings} : evidence) =
  List.all (fn (path, stamp) => HolbuildStatCache.regular_ident path = SOME stamp) files andalso
  List.all (not o present) absent andalso
  List.all (fn (path, real) => resolved path = real) bindings

fun capture observe =
  let
    val observation as (value, loaded, paths, directories) = observe ()
    val (present_paths, missing) = List.partition present (unique paths)
    fun stamp path =
      case HolbuildStatCache.regular_ident path of SOME info => info | NONE => raise Unobserved
    val facts = {files = map (fn path => (path, stamp path)) present_paths,
                 absent = preload :: missing,
                 bindings = map (fn path => (path, resolved path)) (unique directories)}
    val _ = require (List.all present loaded andalso observation = observe () andalso unchanged facts)
  in SOME (value, facts) end
  handle Unobserved => NONE | OS.SysErr _ => NONE | IO.Io _ => NONE | Fail _ => NONE
       | HolbuildProcessGroup.Error _ => NONE

fun poly_version poly =
  capture (fn () =>
    let
      val _ = require (allowed () andalso native poly)
      val {loaded, paths, directories, version, ...} = trace_loader NONE poly
    in case version of
           SOME version => (version, loaded, poly :: paths, directories)
         | NONE => raise Unobserved
    end)

fun hol_runtime poly hol version =
  capture (fn () =>
    let
      val _ = require (allowed () andalso native poly andalso native hol)
      val observed = trace_loader NONE poly
      val loader = elf_interpreter hol
      val _ = require (#version observed = SOME version andalso List.exists (fn path => path = loader) (#loaded observed))
      val {library, loaded, paths, directories, ...} = trace_loader (SOME loader) hol
    in
      (library, #loaded observed @ loaded, poly :: hol :: loader :: #paths observed @ paths,
       hol :: loader :: #directories observed @ directories)
    end)

end

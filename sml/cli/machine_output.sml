structure HolbuildMachineOutput : sig
  exception EventOutput of exn
  val parse_fd : string -> string -> int
  val output_fd : string -> int -> unit
  val with_events : int -> ((string -> unit) -> 'a) -> 'a
  val object : string list -> string
  val array : string list -> string
  val field : string -> string -> string
  val string : string -> string
  val nullable : ('a -> string) -> 'a option -> string
end =
struct

exception EventOutput of exn

fun parse_fd name text =
  case (Int.fromString text handle Overflow => NONE) of
      SOME n => if HolbuildVersion.all_digits text andalso n <= 2147483647 then n
                else raise HolbuildCliOptions.Error ("invalid " ^ name)
    | NONE => raise HolbuildCliOptions.Error ("invalid " ^ name)

fun output_fd name fd =
  ((if fd = 2 orelse #2 (Posix.IO.getfl (Posix.FileSys.wordToFD (SysWord.fromInt fd))) = Posix.FileSys.O_RDONLY
    then raise HolbuildCliOptions.Error (name ^ " must be writable and distinct from stderr") else ())
   handle OS.SysErr _ => raise HolbuildCliOptions.Error (name ^ " is not open"))

fun with_events fd run =
  let
    val _ = TextIO.flushOut TextIO.stdOut
    val original = Posix.FileSys.wordToFD (SysWord.fromInt fd)
    val out = Posix.IO.dup original
    val _ = Posix.IO.setfd (out, Posix.IO.FD.cloexec)
    val _ = if fd > 2 then Posix.IO.setfd (original, Posix.IO.FD.cloexec) else ()
    val _ = Posix.IO.dup2 {old = Posix.FileSys.stderr, new = Posix.FileSys.stdout}
    val stream =
      TextIO.mkOutstream (TextIO.StreamIO.mkOutstream
        (Posix.IO.mkTextWriter {fd = out, name = "event stream", appendMode = false,
                              chunkSize = 65536, initBlkMode = true}, IO.LINE_BUF))
    fun emit text =
      (HolbuildBoundedOutput.text (stream, text); TextIO.output1 (stream, #"\n"); TextIO.flushOut stream)
      handle e as IO.Io _ => raise EventOutput e
           | e as OS.SysErr _ => raise EventOutput e
  in
    (run emit before TextIO.closeOut stream)
    handle e => (TextIO.closeOut stream handle IO.Io _ => (); raise e)
  end

fun object fields = "{" ^ String.concatWith "," fields ^ "}"
fun array values = "[" ^ String.concatWith "," values ^ "]"
fun field name value = "\"" ^ name ^ "\":" ^ value
fun string value = "\"" ^ HolbuildStatus.json_escape value ^ "\""
fun nullable encode value = case value of NONE => "null" | SOME x => encode x

end

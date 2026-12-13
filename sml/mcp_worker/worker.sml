(* The HOL worker of holbuild mcp, loaded into HOL by source:
     holbuild run --from THEORY bootstrap.sml
   It reads one request line on the descriptor named by HOLMCP_REQUEST_FD and
   writes one reply line on its standard output, both as JSON objects. *)

structure HolbuildWorker =
struct

val protocol = "holmcp-worker/1"

fun fail message = raise Fail message

fun env name =
  case OS.Process.getEnv name of
      SOME text => text
    | NONE => fail (name ^ " is not set")

(* Replies go to their own descriptor, not to standard output, which HOL
   prints on while it compiles and the run in between may hold back. *)
(* The two ends of the pipes the worker talks over. *)
fun outstream_of fd =
  TextIO.mkOutstream
    (TextIO.StreamIO.mkOutstream
       (Posix.IO.mkTextWriter {fd = fd, name = "reply", appendMode = false,
                               chunkSize = 0, initBlkMode = true},
        IO.BLOCK_BUF))

fun fd_instream number =
  let
    val reader = Posix.IO.mkTextReader
                   {fd = Posix.FileSys.wordToFD (SysWord.fromInt number),
                    name = "request", initBlkMode = true}
  in
    TextIO.mkInstream (TextIO.StreamIO.mkInstream (reader, ""))
  end

(* Replies go to their own descriptor, not to standard output, which HOL
   prints on while it compiles and the run in between may hold back. *)
val reply_out =
  outstream_of
    (Posix.FileSys.wordToFD
       (SysWord.fromInt
          (case OS.Process.getEnv "HOLMCP_REPLY_FD" of
                SOME text => valOf (Int.fromString text)
              | NONE => 1)))

fun say text = (TextIO.output (reply_out, text ^ "\n"); TextIO.flushOut reply_out)

fun request_stream () =
  fd_instream (valOf (Int.fromString (env "HOLMCP_REQUEST_FD")))

(* A digest of the sources the worker was loaded from, so a reply says which
   worker it came from without trusting a version number. *)
fun digest_file path =
  let
    val input = TextIO.openIn path
    fun loop (hash, count) =
      case TextIO.input1 input of
          NONE => (hash, count)
        | SOME c =>
            loop (Word.andb (hash * 0w33 + Word.fromInt (Char.ord c), 0wxFFFFFF), count + 1)
  in
    (loop (0w5381, 0) before TextIO.closeIn input)
    handle _ => (0w0, 0)
  end

fun digest (paths, hol_rev) =
  let
    val (hash, count) =
      List.foldl (fn (path, (h, n)) =>
                     let val (h', n') = digest_file path
                     in (Word.andb (h * 0w33 + h', 0wxFFFFFF), n + n') end)
                 (0w5381, 0) paths
  in
    String.concatWith "/" [Int.toString count, Int.toString (Word.toInt hash), hol_rev]
  end

(* Source compiled at the worker's own top level, so that the names it
   defines and opens stay visible to everything compiled after it. This is
   what holbuild's own proof runtime does for a proof fragment. *)
fun compile_text text =
  let
    val stream = TextIO.openString (HOLSource.fromString {quietOpen = false, print = fn _ => ()} text)
    fun infn () = TextIO.input1 stream
  in
    (while not (TextIO.endOfStream stream) do PolyML.compiler (infn, []) ();
     TextIO.closeIn stream; true)
    handle Interrupt => (TextIO.closeIn stream; raise Interrupt)
         | _ => (TextIO.closeIn stream; false)
  end

(* --- replies ------------------------------------------------------------ *)

fun object fields = JSON.OBJECT fields
fun str name text = (name, JSON.STRING text)
fun num name n = (name, JSON.INT (IntInf.fromInt n))
fun flag name b = (name, JSON.BOOL b)
fun strings name items = (name, JSON.ARRAY (List.map JSON.STRING items))

fun reply id fields =
  say (HolbuildMcpJson.encode (object ((str "id" id) :: flag "ok" true :: fields)))

fun refusal id kind message =
  say (HolbuildMcpJson.encode
         (object [str "id" id, flag "ok" false, str "kind" kind, str "message" message]))

(* --- the fields of a request ------------------------------------------- *)

fun lookup name value =
  case value of
      JSON.OBJECT fields =>
        (case List.find (fn (key, _) => key = name) fields of
             SOME (_, found) => SOME found
           | NONE => NONE)
    | _ => NONE

fun as_string value =
  case value of
      JSON.STRING text => SOME text
    | _ => NONE

fun text_field value name fallback =
  case lookup name value of
      SOME found => (case as_string found of SOME text => text | NONE => fallback)
    | NONE => fallback

fun strings_field value name =
  case lookup name value of
      SOME (JSON.ARRAY items) => List.mapPartial as_string items
    | _ => []

(* --- the operations this worker has so far ----------------------------- *)

fun hello id request =
  let
    val theory = text_field request "theory" ""
    val opens = strings_field request "opens"
  in
    reply id [str "protocol" protocol,
              str "runtime" (case OS.Process.getEnv "HOLMCP_RUNTIME" of SOME t => t | NONE => ""),
              str "theory" theory,
              strings "opens" opens]
  end

fun ping id _ = reply id [str "pong" "true"]

(* The scope of the script a session belongs to: the names its own open lines
   bring in, then its own theory, opened at the worker's top level. *)
fun scope id request =
  let
    val theory = text_field request "theory" ""
    val opens = strings_field request "opens"
    val names = opens @ (if theory = "" then [] else [theory])
    val text = if null names then "" else "open " ^ String.concatWith " " names ^ ";"
  in
    if compile_text text then
      reply id [str "scope" "ok", str "opened" (String.concatWith " " names)]
    else
      refusal id "compile_failed"
        ("the scope did not compile: " ^ String.concatWith " " names)
  end

fun dispatch request =
  let
    val id = text_field request "id" ""
    val op_name = text_field request "op" ""
    fun run () =
      case op_name of
          "hello" => hello id request
        | "ping" => ping id request
        | "scope" => scope id request
        | "" => refusal id "bad_request" "the request has no op"
        | other => refusal id "bad_request" ("unknown op: " ^ other)
  in
    run () handle e => refusal id "worker_error" (General.exnName e)
  end

fun loop stream =
  let
    fun next () =
      case TextIO.inputLine stream of
          NONE => ()
        | SOME line =>
            (ignore ((dispatch (HolbuildMcpJson.decode line))
                       handle HolbuildMcpJson.NotJson message =>
                         refusal "" "bad_request" message);
             next ())
  in
    next ()
  end

fun main () =
  let
    val stream = request_stream ()
  in
    (loop stream; TextIO.closeIn stream; OS.Process.success)
    handle e =>
      (say (HolbuildMcpJson.encode
              (object [str "id" "", flag "ok" false, str "kind" "worker_error",
                       str "message" (General.exnName e)]));
       OS.Process.failure)
  end

end

structure HolbuildAnalyserDependencyExtract : sig
  exception Error of string

  type t =
    {loads : string list, uses : string list, extra_deps : string list,
     extra_outputs : string list, holdep_mentions : string list}

  (* The dependency facts of a script, given its path and text. *)
  val extract: {headers : bool} -> string -> string -> {deps : t, headers : string list}
end =
struct

structure Scan = HolbuildSmlDependencyScan
structure AST = HOLSourceAST
exception Error = Scan.Error

type t =
  { loads : string list,
    uses : string list,
    extra_deps : string list,
    extra_outputs : string list,
    holdep_mentions : string list }

fun insert_sorted item items =
  case items of
      [] => [item]
    | x :: xs =>
        case String.compare(item, x) of
            LESS => item :: items
          | EQUAL => items
          | GREATER => x :: insert_sorted item xs

fun sort_unique items = List.foldl (fn (item, acc) => insert_sorted item acc) [] items

fun once text =
  let val remaining = ref text
  in fn _ => !remaining before remaining := "" end

(* HOL's plain-SML translation of a script, one declaration at a time. *)
fun translation path text print =
  let
    val pending = ref []
    val {push, ...} =
      HOLSource.ToSML.mkPushTranslator
        {read = once text, filename = path, parseError = HOLSourceParser.filelineParseError print, quietOpen = false}
        {str = fn s => pending := s :: !pending, startSpan = fn _ => (), stopSpan = fn () => ()}
    val finished = ref false
    fun read () =
      if !finished then ""
      else
        (finished := push ();
         case String.concat (rev (!pending) before pending := []) of "" => read () | chunk => chunk)
  in read end

fun instream name read =
  let
    val buffered = ref (Substring.full "")
    fun read_vec n =
      let
        val chunk = if Substring.isEmpty (!buffered) then Substring.full (read ()) else !buffered
        val (now, later) = Substring.splitAt (chunk, Int.min (n, Substring.size chunk))
      in buffered := later; Substring.string now end
  in
    TextIO.mkInstream (TextIO.StreamIO.mkInstream
      (TextPrimIO.RD
         {name = name, chunkSize = 65536, readVec = SOME read_vec, readArr = NONE, readVecNB = NONE,
          readArrNB = NONE, block = NONE, canInput = NONE, avail = fn () => NONE, getPos = NONE, setPos = NONE,
          endPos = NONE, verifyPos = NONE, close = fn () => (), ioDesc = NONE}, ""))
  end

fun holdep_mentions path text =
  let
    val parse_error = ref NONE
    fun record_error msg =
      if isSome (!parse_error) then () else parse_error := SOME msg
    val mentions =
      Holdep_tokens.stream_deps (path, instream path (translation path text record_error))
      (* HOL can report an unclosed literal and then throw while decoding it.
         Keep letting dependency discovery proceed when recovery succeeds. *)
      handle e as Subscript =>
        raise Error (case !parse_error of
                         SOME msg => msg
                       | NONE => "Holdep failed for " ^ path ^ ": " ^ General.exnMessage e)
  in
    sort_unique (Binarymap.foldl (fn (name, _, acc) => name :: acc) [] mentions)
  end
  handle Holdep_tokens.LEX_ERROR msg =>
    raise Error ("Holdep failed for " ^ path ^ ": " ^ msg)
       | e as IO.Io _ =>
    raise Error ("Holdep failed for " ^ path ^ ": " ^ General.exnMessage e)

fun has_theory_keyword text =
  let
    fun search from =
      let val (_, suffix) = Substring.position "Theory" from
          val (whole, start, size) = Substring.base suffix
      in
        size <> 0 andalso
        ((start = 0 orelse not (Scan.is_word_char (String.sub (whole, start - 1)))) andalso
         (size = 6 orelse not (Scan.is_word_char (Substring.sub (suffix, 6)))) orelse
         search (Substring.triml 6 suffix))
      end
  in search (Substring.full text) end

fun header_facts path text =
  if not (has_theory_keyword text) then []
  else
    let
      val {parseDec, ...} =
        HOLSourceParser.parseSML path (once text) (fn _ => fn _ => fn _ => ()) HOLSourceParser.initialScope
      val join = HolbuildAnalysisProtocol.join
      fun attr ({key = (_, name), bind} : AST.kvals) =
        join (name :: (case bind of NONE => [] | SOME {vals, ...} => map #2 vals))
      fun attrs NONE = []
        | attrs (SOME {attrs = {args, ...}, ...} : AST.kvals AST.attrs) = map attr args
      fun elem ({id = (_, name), attrs = flags} : AST.header_elem) =
        join (name :: attrs flags)
      fun section name flags elems = join (name :: join (attrs flags) :: map elem elems)
      fun header (AST.HOLAncestors {attrs, elems, ...}) = section "Ancestors" attrs elems
        | header (AST.HOLLibs {attrs, elems, ...}) = section "Libs" attrs elems
      fun scan () =
        case parseDec () of
            NONE => []
          | SOME (AST.HOLTheory {id = (_, name), attrs = flags, elems, ...}) =>
              join ("Theory" :: name :: attrs flags) :: map header elems
          | SOME _ => scan ()
    in scan () end

fun extract {headers = want_headers} path text =
  let
    val {loads, uses, extra_deps, extra_outputs} = Scan.scan_dependencies text
    val libs = Scan.header_libs text
    val headers = if want_headers then header_facts path text else []
  in
    {deps = {loads = sort_unique loads, uses = sort_unique uses,
             extra_deps = sort_unique extra_deps, extra_outputs = sort_unique extra_outputs,
             holdep_mentions = sort_unique (holdep_mentions path text @ libs)},
     headers = headers}
  end

end

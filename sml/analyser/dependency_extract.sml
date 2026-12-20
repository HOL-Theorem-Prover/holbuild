structure HolbuildAnalyserDependencyExtract : sig
  exception Error of string

  type t =
    {loads : string list, uses : string list, extra_deps : string list,
     extra_outputs : string list, holdep_mentions : string list}

  val extract: {headers : bool} -> string -> {deps : t, headers : string list}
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

fun holdep_mentions path =
  let
    val parse_error = ref NONE
    fun record_error msg =
      if isSome (!parse_error) then () else parse_error := SOME msg
    val mentions =
      (let
         val reader = HOLSource.fileToReader {quietOpen = false, print = record_error} path
       in Holdep_tokens.reader_deps (path, #read reader) end)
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

fun read_all path =
  let
    val input = TextIO.openIn path
      handle e => raise Error ("could not read " ^ path ^ ": " ^ General.exnMessage e)
  in
    TextIO.inputAll input before TextIO.closeIn input
    handle e => (TextIO.closeIn input; raise e)
  end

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
      val fed = ref false
      fun read _ = if !fed then "" else (fed := true; text)
      val {parseDec, ...} =
        HOLSourceParser.parseSML path read (fn _ => fn _ => fn _ => ()) HOLSourceParser.initialScope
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

fun extract {headers = want_headers} path =
  let
    val text = read_all path
    val {loads, uses, extra_deps, extra_outputs} = Scan.scan_dependencies text
    val libs = Scan.header_libs text
    val headers = if want_headers then header_facts path text else []
  in
    {deps = {loads = sort_unique loads, uses = sort_unique uses,
             extra_deps = sort_unique extra_deps, extra_outputs = sort_unique extra_outputs,
             holdep_mentions = sort_unique (holdep_mentions path @ libs)},
     headers = headers}
  end

end

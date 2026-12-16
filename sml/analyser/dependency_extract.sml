structure HolbuildAnalyserDependencyExtract : sig
  exception Error of string

  type t =
    {loads : string list, uses : string list, extra_deps : string list,
     extra_outputs : string list, holdep_mentions : string list}

  val extract: string -> t
end =
struct

structure Scan = HolbuildSmlDependencyScan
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

fun extract path =
  let
    (* Holdep reads the file again itself: keep the text no longer than
       the scans that need it. *)
    val ({loads, uses, extra_deps, extra_outputs}, libs) =
      let val text = read_all path in (Scan.scan_dependencies text, Scan.header_libs text) end
  in
    {loads = sort_unique loads, uses = sort_unique uses,
     extra_deps = sort_unique extra_deps,
     extra_outputs = sort_unique extra_outputs,
     holdep_mentions = sort_unique (holdep_mentions path @ libs)}
  end

end

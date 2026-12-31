structure HolbuildMismatchNotes : sig
  type note = {kind : string, text : string, sibling_index : int, sibling_count : int, slice_sha256 : string}
  val read : string -> int -> string -> note list
end =
struct
type note = {kind : string, text : string, sibling_index : int, sibling_count : int, slice_sha256 : string}
structure Report = HolbuildMismatchReport
exception Damaged

fun number s =
  case Int.fromString s of
      SOME n => if Int.toString n = s then n else raise Damaged
    | NONE => raise Damaged

fun decode line =
  case String.fields (fn c => c = #"\t") line of
      [row, kind, index, total, sha, escaped] =>
        let val text = valOf (String.fromString escaped)
        in
          if not (List.exists (fn k => k = kind) ["lookalike", "hidden_tyvar", "match_mismatch"])
             orelse size text > 240 orelse String.toString text <> escaped then raise Damaged
          else (number row, {kind = kind, text = text, sibling_index = number index,
                              sibling_count = number total, slice_sha256 = sha} : note)
        end
    | _ => raise Damaged

fun file path =
  let
    val input = TextIO.openIn path
    val data = TextIO.inputN (input, 1048577) before TextIO.closeIn input
      handle e => (TextIO.closeIn input; raise e)
    val body = String.extract (data, 65, NONE)
  in
    if size data > 1048576 orelse String.substring (data, 0, 65) <> HolbuildSha256.string_hex body ^ "\n"
    then raise Damaged else map decode (String.tokens (fn c => c = #"\n") body)
  end

fun verify notes index row =
  let
    val fields = String.fields (fn c => c = #"\t") row
    val shown = Report.slices (valOf (String.fromString (List.nth (fields, 9))))
    fun digest (i, total, slice) = (i, total, HolbuildSha256.string_hex (Report.normalized slice))
    val hashes = map digest shown
    fun valid (n, {sibling_index, sibling_count, slice_sha256, ...} : note) =
      n = index andalso List.exists (fn key => key = (sibling_index, sibling_count, slice_sha256)) hashes
  in map #2 (List.filter valid notes) end
  handle Option => [] | Subscript => [] | Overflow => []

fun empty _ _ = []

fun read path =
  let
    fun load () =
      let val notes = file path
      in fn index => fn row => if index >= 64 orelse null notes then [] else verify notes index row end
  in
    if Report.enabled () then load () else empty
  end
  handle IO.Io _ => empty | OS.SysErr _ => empty
       | Subscript => empty | Option => empty
       | Overflow => empty | Damaged => empty
end

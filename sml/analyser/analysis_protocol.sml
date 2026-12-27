structure HolbuildAnalysisProtocol : sig
  val analyser_format_version: string
  val decode_proof_attrs: string -> (string * string list) list
  val encode_proof_attrs: (string * string list) list -> string
  val escape: string -> string
  val join: string list -> string
  val protocol_version: string
  val split: string -> string list
  val unescape: string -> string
end =
struct

val protocol_version = "1"
val analyser_format_version = "holbuild-hol-analyser-v2"

(* Fields run to hundreds of kilobytes, so the runs between escapes are
   copied whole. *)
fun replace_runs plain replace s =
  let
    fun loop rest runs =
      let val (run, tail) = Substring.splitl plain rest
      in
        case (Substring.getc tail, runs) of
            (NONE, []) => s
          | (NONE, _) => Substring.concat (rev (run :: runs))
          | (SOME (c, rest), _) =>
              let val (text, rest) = replace (c, rest)
              in loop rest (Substring.full text :: run :: runs) end
      end
  in
    loop (Substring.full s) []
  end

val escape =
  replace_runs (fn c => c <> #"\\" andalso c <> #"\n" andalso c <> #"\t" andalso c <> #" ")
    (fn (#"\\", rest) => ("\\\\", rest)
      | (#"\n", rest) => ("\\n", rest)
      | (#"\t", rest) => ("\\t", rest)
      | (_, rest) => ("\\s", rest))

val unescape =
  replace_runs (fn c => c <> #"\\")
    (fn (_, rest) =>
        case Substring.getc rest of
            NONE => ("\\", rest)
          | SOME (#"\\", rest) => ("\\", rest)
          | SOME (#"n", rest) => ("\n", rest)
          | SOME (#"t", rest) => ("\t", rest)
          | SOME (#"s", rest) => (" ", rest)
          | SOME (c, rest) => (String.implode [#"\\", c], rest))

fun join fields = String.concatWith " " (map escape fields)
fun split line = map unescape (String.fields (fn c => c = #" ") line)

(* Nested fields use the same escaping, with separators that preserve empty
   values. The tag keeps an empty attribute list a nonempty outer field. *)
fun encode_proof_attrs attrs =
  String.concatWith "\n" ("attrs" ::
    map (fn (key, values) => String.concatWith "\t" (map escape (key :: values))) attrs)

fun decode_proof_attrs text =
  case String.fields (fn c => c = #"\n") text of
      "attrs" :: rows =>
        map (fn row => case map unescape (String.fields (fn c => c = #"\t") row) of
                          key :: values => (key, values)
                        | [] => raise Fail "bad proof attribute record") rows
    | _ => raise Fail "bad proof attributes"

end

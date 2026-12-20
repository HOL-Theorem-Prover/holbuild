structure HolbuildAnalysisProtocol : sig
  val analyser_format_version: string
  val decode_proof_attrs: string -> (string * string list) list
  val move_diagnostic: string -> string -> string -> string option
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

fun move_diagnostic from_path to_path text =
  let
    val marker = "\nsource: " ^ from_path ^ ":"
    val (prefix, rest) = Substring.position marker (Substring.full text)
  in
    if Substring.isEmpty rest then NONE
    else SOME (Substring.string prefix ^ "\nsource: " ^ to_path ^ ":" ^
               Substring.string (Substring.triml (size marker) rest))
  end

fun escape s =
  let
    fun add (c, acc) =
      case c of
          #"\\" => #"\\" :: #"\\" :: acc
        | #"\n" => #"n" :: #"\\" :: acc
        | #"\t" => #"t" :: #"\\" :: acc
        | #" " => #"s" :: #"\\" :: acc
        | c => c :: acc
  in
    String.implode (rev (List.foldl add [] (String.explode s)))
  end

fun unescape s =
  let
    val n = size s
    fun loop i acc =
      if i >= n then String.implode (rev acc)
      else
        case String.sub(s, i) of
            #"\\" =>
              if i + 1 >= n then loop (i + 1) (#"\\" :: acc)
              else
                (case String.sub(s, i + 1) of
                     #"\\" => loop (i + 2) (#"\\" :: acc)
                   | #"n" => loop (i + 2) (#"\n" :: acc)
                   | #"t" => loop (i + 2) (#"\t" :: acc)
                   | #"s" => loop (i + 2) (#" " :: acc)
                   | c => loop (i + 2) (c :: #"\\" :: acc))
          | c => loop (i + 1) (c :: acc)
  in
    loop 0 []
  end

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

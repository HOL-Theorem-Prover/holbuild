structure HolbuildMcpJson =
struct

(* HOL's portable JSON library, in the two forms the worker protocol and the
   MCP transport exchange: a value printed as one compact line, and a line
   read back as one value. A line is written with no whitespace outside
   strings, object keys in the order given, and only backslash escapes. *)

exception NotJson of string

local
  fun hex c =
    let val n = Char.ord c
        fun digit d = if d < 10 then Char.chr (Char.ord #"0" + d) else Char.chr (Char.ord #"a" + d - 10)
    in String.implode [#"\\", #"u", #"0", #"0", digit (n div 16), digit (n mod 16)]
    end
  fun char c =
    case c of
        #"\"" => "\\\""
      | #"\\" => "\\\\"
      | #"\n" => "\\n"
      | #"\r" => "\\r"
      | #"\t" => "\\t"
      | #"\b" => "\\b"
      | #"\f" => "\\f"
      | _ => if Char.ord c < 32 then hex c else String.str c
in
  fun string s = "\"" ^ String.concat (List.map char (String.explode s)) ^ "\""
end

(* SML writes a negative number with a tilde; JSON has the minus sign. *)
fun number s = String.map (fn #"~" => #"-" | c => c) s

fun encode (JSON.OBJECT fields) =
      "{" ^ String.concatWith "," (List.map (fn (k, v) => string k ^ ":" ^ encode v) fields) ^ "}"
  | encode (JSON.ARRAY items) = "[" ^ String.concatWith "," (List.map encode items) ^ "]"
  | encode JSON.NULL = "null"
  | encode (JSON.BOOL b) = if b then "true" else "false"
  | encode (JSON.INT i) = number (IntInf.toString i)
  | encode (JSON.FLOAT r) = number (Real.toString r)
  | encode (JSON.STRING s) = string s

(* One value, then nothing but whitespace. The parser leaves the stream
   where the value ended. *)
fun decode text =
  let
    val source = JSONParser.openString text
    val value = JSONParser.parse source
    fun blank strm =
      case TextIO.StreamIO.input1 strm of
          NONE => true
        | SOME (c, rest) => if Char.isSpace c then blank rest else false
  in
    case !source of
        NONE => raise NotJson "not JSON: the text was closed"
      | SOME (strm, _) =>
          if blank strm then value
          else raise NotJson "not JSON: text follows the value"
  end
  handle NotJson message => raise NotJson message
       | other => raise NotJson ("not JSON: " ^ General.exnName other)

fun object fields = JSON.OBJECT fields
fun string_field name = (name, JSON.STRING)
fun int_field name n = (name, JSON.INT (IntInf.fromInt n))
fun bool_field name b = (name, JSON.BOOL b)
fun strings_field name items = (name, JSON.ARRAY (List.map JSON.STRING items))

(* Reads the value of a named field of an object, or NONE. *)
fun find name =
  let fun look [] = NONE
        | look (JSON.OBJECT fields :: _) =
            (case List.find (fn (k, _) => k = name) fields of
                 SOME (_, v) => SOME v
               | NONE => NONE)
          | look _ = NONE
  in fn values => look values
  end

fun as_string (JSON.STRING s) = SOME s | as_string _ = NONE

end

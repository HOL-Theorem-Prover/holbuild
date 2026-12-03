structure HolbuildKVCodec =
struct

val join = String.concatWith "\n"
fun render lines = join lines ^ "\n"
fun lines text = String.tokens (fn c => c = #"\n") text

fun field (key, value) = key ^ "=" ^ value

fun strip_prefix prefix line =
  if String.isPrefix prefix line then SOME (String.extract(line, size prefix, NONE))
  else NONE

fun value key = strip_prefix (key ^ "=")

fun find key lines =
  let
    val get = value key
    fun first [] = NONE
      | first (line :: rest) =
          case get line of SOME text => SOME text | NONE => first rest
  in first lines end

fun values key = List.mapPartial (value key)

fun split_field text =
  case Substring.position "=" (Substring.full text) of
      (key, value) =>
        if Substring.isEmpty value then NONE
        else SOME (Substring.string key, Substring.string (Substring.triml 1 value))

fun pair text =
  case String.fields (fn c => c = #"=") text of
      [key, value] => SOME (key, value)
    | _ => NONE

end

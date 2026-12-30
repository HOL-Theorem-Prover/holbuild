structure HolbuildMismatchReport : sig
  val enabled : unit -> bool
  val normalized : string -> string
  val slices : string -> (int * int * string) list
end =
struct

fun enabled () = OS.Process.getEnv "HOLBUILD_INTERNAL_MISMATCH_HINTS" = SOME "1"

fun normalized text =
  let
    fun line s =
      if String.isSuffix "\r" s then String.substring (s, 0, size s - 1) else s
    val lines = map line (String.fields (fn c => c = #"\n") text)
    fun trim (s :: rest) = if CharVector.all Char.isSpace s then trim rest else s :: rest
      | trim [] = []
  in String.concatWith "\n" (rev (trim (rev lines))) end

(* The top goal may have a larger display budget than the numbered copy. *)
fun slices text =
  let
    fun split marker input =
      let val (left, right) = Substring.position marker input
      in if Substring.isEmpty right then NONE
         else SOME (Substring.string left, Substring.triml (size marker) right)
      end
    fun after marker input = Option.map #2 (split marker input)
    fun header i total = "holbuild goal " ^ Int.toString i ^ " of " ^ Int.toString total ^ ":\n"
    fun numbered i total input =
      let val prefix = header i total
      in
        if not (Substring.isPrefix prefix input) then []
        else
          let
            val rest = Substring.triml (size prefix) input
            val marker = if i = total then "holbuild end all failed tactic input goals\n"
                         else header (i + 1) total
          in
            case split marker rest of
                NONE => []
              | SOME (body, _) =>
                  (i, total, body) ::
                  (if i = total then [] else numbered (i + 1) total (Substring.triml (size body) rest))
          end
      end
    val input = Substring.full text
    val all = after "holbuild all failed tactic input goals:\n" input
    val top = case after "holbuild failed tactic top input goal:\n" input of
                  NONE => []
                | SOME rest =>
                    (case split "holbuild end failed tactic top input goal\n" rest of
                         SOME (body, _) => if body = "" then [] else [(1, 1, body)]
                       | NONE => [])
    fun siblings rest =
      case after "holbuild goal 1 of " rest of
          NONE => []
        | SOME digits =>
            (case Int.scan StringCvt.DEC Substring.getc digits of
                 SOME (total, _) =>
                   let val rows = numbered 1 total rest
                   in
                     case top of
                         [(_, _, body)] => (1, total, body) :: (if null rows then [] else tl rows)
                       | _ => rows
                   end
               | NONE => [])
  in case all of NONE => top | SOME rest => siblings rest end

end

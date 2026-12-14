(* A HOL script read as text: what it declares, and where each proof body
   sits, so that a verified proof can be written back without touching a byte
   of anything else. The text is the source of truth; this module only finds
   offsets. *)

structure HolbuildMcpScript =
struct

exception Error of string

type body = {start : int, stop : int, cheat : bool}

type declaration =
  {kind : string, name : string, statement : string, body : body option}

(* The script's lines, each with the offset of its first character. *)
fun lines text =
  let
    fun loop (position, line_start, acc) =
      if position >= size text then
        let val line = String.substring (text, line_start, size text - line_start)
        in if line = "" then rev acc else rev ((line_start, line) :: acc) end
      else if String.sub (text, position) = #"\n" then
        loop (position + 1, position + 1,
              (line_start, String.substring (text, line_start, position - line_start)) :: acc)
      else loop (position + 1, line_start, acc)
  in
    loop (0, 0, [])
  end

fun trim_left text =
  let
    fun count i = if i < size text andalso Char.isSpace (String.sub (text, i)) then count (i + 1) else i
    val n = count 0
  in String.substring (text, n, size text - n) end

fun trim_right text =
  let
    fun count i = if i > 0 andalso Char.isSpace (String.sub (text, i - 1)) then count (i - 1) else i
    val n = count (size text)
  in String.substring (text, 0, n) end

val trim = trim_right o trim_left

fun is_word_char c = Char.isAlphaNum c orelse c = #"_" orelse c = #"'" orelse c = #"."

fun word text =
  let
    fun take i = if i < size text andalso is_word_char (String.sub (text, i)) then take (i + 1) else i
    val n = take 0
  in if n = 0 then "" else String.substring (text, 0, n) end

val kinds = ["Theorem", "Triviality", "Definition", "Inductive", "CoInductive"]

fun is_kind w = List.exists (fn k => k = w) kinds

fun drop_while pred xs = case xs of [] => [] | x :: rest => if pred x then drop_while pred rest else xs

fun take_until pred xs acc =
  case xs of
      [] => (rev acc, [])
    | x :: rest => if pred x then (rev acc, xs) else take_until pred rest (x :: acc)

fun joined text_lines =
  String.concatWith " " (List.mapPartial (fn s => let val t = trim s in if t = "" then NONE else SOME t end)
                                      text_lines)

(* The declarations of TEXT, in order. The proof body of a theorem is the text
   between its `Proof` line and the `QED` that closes it; a body that is just
   `cheat` is marked as one. *)
fun outline text =
  let
    val all = lines text
    fun starts keyword (_, line) = let val t = trim line in t = keyword orelse String.isPrefix (keyword ^ " ") t end
    val is_proof_start = fn l => starts "Proof" l orelse starts "Termination" l
    val is_end = fn (_, line) => trim line = "QED" orelse trim line = "End"
    (* A statement ends at its proof, at the End of a definition that has no
       proof, or at the next declaration: never at a later theorem's Proof. *)
    val is_statement_end = fn l => is_proof_start l orelse trim (#2 l) = "End" orelse is_kind (word (trim_left (#2 l)))
    fun parse acc [] = rev acc
      | parse acc ((offset, line) :: rest) =
          let val trimmed = trim_left line
              val kind = word trimmed
          in
            if not (is_kind kind) then parse acc rest
            else
              let
                val after_kind = trim_left (String.substring (trimmed, size kind, size trimmed - size kind))
                val name = word after_kind
                val first_line = if String.isPrefix ":" after_kind then [String.substring (after_kind, 1, size after_kind - 1)] else []
                val (statement_lines, rest1) = take_until is_statement_end rest []
                val (body, rest2) =
                  case rest1 of
                      [] => (NONE, [])
                    | (l as (_, text)) :: more =>
                        if trim text = "End" then (NONE, more)
                        else if not (is_proof_start l) then (NONE, rest1)
                        else
                        let val proof_line = l in
                        let
                          val (body_lines, after) = take_until is_end more []
                          val start = case body_lines of
                                          (first_offset, _) :: _ => first_offset
                                        | [] => #1 proof_line + size (#2 proof_line) + 1
                          val stop = case after of
                                         (end_offset, _) :: _ => end_offset
                                       | [] => start
                          val cheat = joined (List.map #2 body_lines) = "cheat"
                          val body : body = {start = start, stop = stop, cheat = cheat}
                        in
                          (SOME body, case after of [] => [] | _ :: tail => tail)
                        end
                        end
              in
                parse ({kind = kind, name = name,
                        statement = joined (first_line @ List.map #2 statement_lines),
                        body = body} :: acc) rest2
              end
          end
  in
    parse [] all
  end

fun find_declaration (text, name) =
  case List.find (fn ({name = key, ...} : declaration) => key = name) (outline text) of
      SOME declaration => declaration
    | NONE => raise Error ("the script declares no " ^ name)

(* TEXT with the body of DECLARATION replaced by BODY, and nothing else
   changed. *)
fun replace_body (text, declaration, body) =
  case declaration of
      {body = NONE, name, ...} : declaration =>
        raise Error ("the declaration " ^ name ^ " has no proof body to replace")
    | {body = SOME range, name, ...} =>
        let val {start, stop, cheat = _} : body = range
        in
          if start < 0 orelse stop > size text orelse stop < start then
            raise Error ("the body of " ^ name ^ " is not inside the script")
          else
            (* The body ends where QED's line starts: a body without a final
               newline would run into QED and hide every later declaration. *)
            let val body = if body = "" orelse String.isSuffix "\n" body then body
                           else body ^ "\n"
            in
              String.substring (text, 0, start) ^ body ^
              String.substring (text, stop, size text - stop)
            end
        end

end

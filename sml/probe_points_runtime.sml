(* Probe points: what a build marked "probes may follow" reports about a
   checked proof, and the states it saves there.

   A point is a failing step or a hole.  A hole is an unqualified `cheat` in
   the script's text.  A `cheat` that is a step of the proof plan is a hole
   with a state, saved just before the step; one inside a tactic the plan does
   not split is compiled as a tactic that reports its point and then runs the
   `cheat` in scope, wherever the proof applies it, and has no state.

   Each point is reported as a handle line in the points directory's list,
   which the host prints, and a point with a state also leaves `GEN.save`, `GEN.ok` and
   `GEN.point` (the handle line) in the points directory, for the host to
   store.  Nothing here runs unless a marked build's config file was loaded. *)
structure HolbuildProbePoints =
struct

type config = {points_dir : string, generations_dir : string, family : string, file_hash : string,
               deps_key : string, runtime : string, generation : string, action : string, attempt : string,
               tactic_spans : (int, int * int) Binarymap.dict}

val config_ref : config option ref = ref NONE
fun enabled () = Option.isSome (!config_ref)

(* The host of a marked build writes this file in the script's stage
   directory; any other build has none. *)
val config_file = ".holbuild/probe-points"

(* The file of the points dir that says the run could not record a point (the
   host fails the build then, as a worker's internal failure). *)
val failed_file = "failed"

(* The file of the points dir that holds the handles of the run, one per
   line, for the host to print. *)
val handles_file = "handles"
val executions_file = "executions"

(* What the script can read of its run: INPUTS, which the host digests of
   the action, and the process environment but for the entries that start
   with one of PLUMBING. *)
fun generation inputs plumbing =
  let fun read entry = not (List.exists (fn prefix => String.isPrefix prefix entry) plumbing)
  in
    HolbuildSha256.string_hex
      (String.concat
         (map HolbuildSha256.string_hex
            (inputs :: Listsort.sort String.compare (List.filter read (Posix.ProcEnv.environ ())))))
  end

fun load stage_dir =
  let
    val path = Option.map (fn dir => OS.Path.concat (dir, config_file)) stage_dir
    fun read path =
      let val input = TextIO.openIn path
      in String.fields (fn c => c = #"\n") (TextIO.inputAll input) before TextIO.closeIn input end
    fun configure lines =
      let
        fun field name =
          case List.find (String.isPrefix (name ^ "=")) lines of
              SOME line => String.extract (line, size name + 1, NONE)
            | NONE => raise Fail ("probe points config lacks " ^ name)
        fun add_span (span, spans) =
          case String.tokens (fn c => c = #":") span of
              [decl, first, last] =>
                Binarymap.insert (spans, valOf (Int.fromString decl),
                                  (valOf (Int.fromString first), valOf (Int.fromString last)))
            | _ => raise Fail "invalid proof span in probe points config"
      in
        SOME {points_dir = field "points_dir", generations_dir = field "generations_dir", family = field "family",
              file_hash = field "file", deps_key = field "deps", runtime = field "runtime",
              generation = generation (field "inputs") (String.fields (fn c => c = #",") (field "plumbing")),
              action = field "action", attempt = field "attempt",
              tactic_spans = List.foldl add_span (Binarymap.mkDict Int.compare)
                (String.tokens (fn c => c = #",") (field "tactic_spans"))}
      end
  in
    config_ref :=
      (case path of
           SOME path => if OS.FileSys.access (path, []) then configure (read path) else NONE
         | NONE => NONE)
  end

val visits_ref : (string, int) Binarymap.dict ref = ref (Binarymap.mkDict String.compare)

fun next_visit key =
  let val n = 1 + Option.getOpt (Binarymap.peek (!visits_ref, key), 0)
  in visits_ref := Binarymap.insert (!visits_ref, key, n); n end

(* The tokens of TEXT with their spans, outside comments, strings and
   quotations: identifiers (qualified ones whole), runs of symbols and single
   punctuation characters. *)
fun tokens text =
  let
    val n = size text
    fun at i = String.sub (text, i)
    fun has i s = i + size s <= n andalso String.substring (text, i, size s) = s
    fun ident c = Char.isAlphaNum c orelse c = #"_" orelse c = #"'"
    fun symbolic c = Char.contains "!%&$#+-/:<=>?@\\~^|*" c
    fun comment i depth =
      if i >= n then n
      else if has i "(*" then comment (i + 2) (depth + 1)
      else if has i "*)" then (if depth = 1 then i + 2 else comment (i + 2) (depth - 1))
      else comment (i + 1) depth
    fun string i =
      if i >= n then n
      else
        case at i of
            #"\\" => if i + 1 < n andalso Char.isSpace (at (i + 1)) then gap (i + 2) else string (i + 2)
          | #"\"" => i + 1
          | _ => string (i + 1)
    and gap i = if i >= n then n else if at i = #"\\" then string (i + 1) else gap (i + 1)
    fun until s i = if i >= n then n else if has i s then i + size s else until s (i + 1)
    fun stop ok j = if j < n andalso ok (at j) then stop ok (j + 1) else j
    fun long j =
      let val k = stop ident j
      in if k + 1 < n andalso at k = #"." andalso Char.isAlpha (at (k + 1)) then long (k + 1) else k end
    fun scan i acc =
      if i >= n then rev acc
      else if has i "(*" then scan (comment (i + 2) 1) acc
      else if has i "``" then scan (until "``" (i + 2)) acc
      else if has i "`" then scan (until "`" (i + 1)) acc
      else if has i "\226\128\152" then scan (until "\226\128\153" (i + 3)) acc
      else if has i "\226\128\156" then scan (until "\226\128\157" (i + 3)) acc
      else
        let
          val c = at i
          fun token j = scan j ((String.substring (text, i, j - i), i, j) :: acc)
        in
          if c = #"\"" then scan (string (i + 1)) acc
          else if c = #"#" andalso has (i + 1) "\"" then scan (string (i + 2)) acc
          else if Char.isAlpha c orelse c = #"_" orelse (c = #"'" andalso i + 1 < n andalso ident (at (i + 1)))
          then token (long i)
          else if Char.isDigit c then token (stop Char.isAlphaNum i)
          else if symbolic c then token (stop symbolic i)
          else if Char.contains "()[]{},;" c then token (i + 1)
          else scan (i + 1) acc
        end
  in scan 0 [] end

val reserved = ["val", "fun", "fn", "in", "end", "let", "then", "else", "if", "while", "do", "orelse", "andalso", "case",
                "local", "open", "raise", "datatype", "type", "structure", "signature", "functor",
                "struct", "sig", "where", "withtype", "abstype", "exception", "infix", "infixr", "nonfix"]

fun member word words = List.exists (fn w => w = word) words

fun is_name word = Char.isAlpha (String.sub (word, 0)) orelse member (String.str (String.sub (word, 0))) ["_", "'"]

(* Whether WORD is in a type, datatype, exception or fixity declaration (whose
   names no hole is, and none is bound by): DECL says the
   words since its keyword were all type syntax, which only a reserved word
   (`in`, `end`, `val`, ..), `;`, `=>` or `:=` ends. *)
fun type_head decl word =
  member word ["type", "withtype", "eqtype", "datatype", "abstype", "exception", "infix", "infixr", "nonfix"] orelse
  (decl andalso not (member word reserved) andalso not (member word [";", "=>", ":="]))

(* Whether a name that follows PREVIOUS in a type, datatype or exception
   declaration is declared there: after its keyword, `and`, a constructor's
   `|`, a type variable or the parentheses around some before the `=` (EQ
   says it was seen), or after `=` in a datatype (KIND is the keyword of the
   declaration, which `and` continues), its first constructor.  After `=` in
   a type, or after `of`, or after parentheses that follow the `=`, it is a
   type that is no binder. *)
fun declared kind eq previous =
  member previous ["type", "withtype", "eqtype", "datatype", "abstype", "exception", "and", "|"] orelse
  ((previous = ")" orelse String.isPrefix "'" previous) andalso not eq) orelse
  (previous = "=" andalso member kind ["datatype", "abstype"])

(* Whether a token after PREVIOUS, with the brackets STACK open, is in a type:
   after `:` or `->` (a `*` in a type is carried on as `:`, one that
   multiplies is not), or inside a bracket of one. *)
fun in_type stack previous =
  member previous [":", "->"] orelse (case stack of (_, typed) :: _ => typed | [] => false)

val infix_words = ["THEN", "THENL", "THEN1", "THEN_LT", "ORELSE", "ORELSE_LT", "THENC", "ORELSEC", "o", "before",
                   "handle", "as", "mod", "div"]

(* Whether WORD, after PREVIOUS in a declaration, is the `datatype` of a
   replication (`datatype t = datatype u`), after which comes a type, not a
   name the declaration binds. *)
fun replicates previous word = previous = "=" andalso word = "datatype"

(* What the next token sees as the one before it, when WORD follows PREVIOUS
   with STACK open: a name inside a type, or the parenthesis that closes a
   type's bracket, goes on the type, as in the postfix `tactic cheat`, so it
   is `:`, unless it is an infix, which ends it. *)
fun carry stack previous decl word =
  if decl then (if replicates previous word then ":" else word)
  else if member word [")", "}"] andalso (case stack of (_, typed) :: _ => typed | [] => false) then ":"
  else if in_type stack previous andalso (word = "*" orelse
          (is_name word andalso not (member word reserved) andalso not (member word infix_words) andalso not (member word ["and", "of"])))
  then ":" else word

(* A `cheat` that is the tactic: neither in a type, nor a record selector,
   which follows a `#`, nor a record label, which after `{` or a comma is
   followed by `=`. *)
fun is_cheat stack previous rest (word, _, _) =
  word = "cheat" andalso not (in_type stack previous) andalso previous <> "#" andalso
  not (case (stack, rest) of
           (("{", _) :: _, ("=", _, _) :: _) => previous = "{" orelse previous = ","
         | _ => false)

(* The brackets open around a token, each with whether it stands in a type
   (after `:`, `->` or `*`, in a type declaration, or inside one): STACK
   updated for WORD, which follows PREVIOUS; DECL is as for type_head after
   PREVIOUS. *)
fun brackets stack previous decl word =
  if word = "(" orelse word = "[" orelse word = "{" then
    (word, decl orelse in_type stack previous) :: stack
  else if word = ")" orelse word = "]" orelse word = "}" then (case stack of _ :: rest => rest | [] => [])
  else stack

(* Whether the name `cheat` is bound in TOKENS: an occurrence of it is a
   binder when, going back over what a pattern is made of (names, brackets,
   commas, `:`, `::`, `->`, `*`, `~`), the first other token is a word that
   starts a pattern (`val`, `fun`, `fn`, `and`, `rec`, `as`, `of`, `handle`
   or `|`), a record field's `=` after its label included.  Anything else
   before it, an operator, `=>`, `=`, `in`, `then`, puts it in an expression. *)
fun binds_cheat tokens =
  let
    val starts = ["val", "fun", "fn", "and", "rec", "as", "of", "handle", "|"]
    val pattern_marks = ["(", ")", ",", "{", "}", "[", "]", ":", "::", "->", "*", "~", "#"]
    val words = Vector.fromList (map #1 tokens)
    fun opens_field i = i >= 0 andalso member (Vector.sub (words, i)) ["{", ","]
    fun is_label word = is_name word orelse Char.isDigit (String.sub (word, 0))
    fun field_label i = (i >= 1 andalso opens_field (i - 1)) orelse
                        (i >= 2 andalso is_label (Vector.sub (words, i - 1)) andalso opens_field (i - 2))
    fun pattern_start i =
      i >= 0 andalso
      (let val word = Vector.sub (words, i)
       in member word starts orelse
          ((member word pattern_marks orelse is_label word andalso not (member word reserved) orelse
            (word = "=" andalso field_label i)) andalso
           pattern_start (i - 1))
       end)
    val declarations = ["type", "withtype", "eqtype", "datatype", "abstype", "exception"]
    fun go i kind eq stack previous decl ((token as (word, _, _)) :: rest) =
          (is_cheat stack previous rest token andalso (if decl then declared kind eq previous else pattern_start (i - 1))) orelse
          go (i + 1) (if member word declarations andalso not (replicates previous word) then word else kind)
             (if (member word declarations andalso not (replicates previous word)) orelse word = "and" then false
              else eq orelse word = "=")
             (brackets stack previous decl word) (if word = "op" then previous else carry stack previous decl word)
             (type_head decl word) rest
      | go _ _ _ _ _ _ [] = false
  in go 0 "" false [] "" false tokens end

(* The spans, in TEXT, of the unqualified `cheat` identifiers, an `op cheat`
   whole, none in a type declaration. A text that
   binds the name or opens a structure has none: its `cheat` is not the
   tactic. *)
fun holes text =
  let
    val toks = tokens text
    fun found stack (previous, start) decl ((token as (word, a, b)) :: rest) =
          (if not decl andalso is_cheat stack previous rest token then [(if previous = "op" then start else a, b)] else []) @
          found (brackets stack previous decl word) (carry stack previous decl word, a) (type_head decl word) rest
      | found _ _ _ [] = []
    val spans = found [] ("", 0) false toks
  in
    if binds_cheat toks orelse List.exists (fn (word, _, _) => word = "open") toks then []
    else spans
  end

(* Whether TEXT holds only spaces, parentheses and comments. *)
fun blank text =
  let
    val n = size text
    fun has i s = i + size s <= n andalso String.substring (text, i, size s) = s
    fun comment i depth =
      i < n andalso
      (if has i "(*" then comment (i + 2) (depth + 1)
       else if has i "*)" then (if depth = 1 then plain (i + 2) else comment (i + 2) (depth - 1))
       else comment (i + 1) depth)
    and plain i =
      i >= n orelse
      (if has i "(*" then comment (i + 2) 1
       else if Char.isSpace (String.sub (text, i)) orelse has i "(" orelse has i ")" then plain (i + 1)
       else false)
  in plain 0 end

(* Whether PROGRAM is just one `cheat`, possibly in parentheses and comments. *)
fun is_hole program =
  case holes program of
      [(a, b)] => blank (String.substring (program, 0, a)) andalso blank (String.extract (program, b, NONE))
    | _ => false

fun span_text (a, b) = Int.toString a ^ "-" ^ Int.toString b

(* The span of the one hole of PROGRAM, a step of its own, else the step's. *)
fun hole_span tactic_text start_pos end_pos program =
  case holes program of
      [_] =>
        (case holes (String.substring (tactic_text, start_pos, end_pos - start_pos)) of
             [(sa, sb)] => (start_pos + sa, start_pos + sb)
           | _ => (start_pos, end_pos))
    | _ => (start_pos, end_pos)

(* PROGRAM, the program of the leaf between START_POS and END_POS of the
   tactic text, with each hole replaced by the hole tactic of its span.  The
   program is made from the leaf's source text and has the same holes in the
   same order, whatever it adds around them; a program whose holes are not
   those of its text is left as it is. *)
fun mark_program tactic_text start_pos end_pos program =
  if not (enabled ()) then program
  else
    let
      val found = holes program
      val source =
        if start_pos < 0 orelse end_pos > size tactic_text orelse start_pos > end_pos then []
        else holes (String.substring (tactic_text, start_pos, end_pos - start_pos))
      fun piece (((a, b), (sa, sb)), (pos, acc)) =
        (b, "(HolbuildProbePoints.hole (" ^ Int.toString (start_pos + sa) ^ ", " ^
            Int.toString (start_pos + sb) ^ ") (op cheat))" :: String.substring (program, pos, a - pos) :: acc)
      val (pos, acc) = List.foldl piece (0, []) (ListPair.zip (found, source))
    in
      if null found orelse is_hole program orelse length found <> length source then program
      else String.concat (rev (String.extract (program, pos, NONE) :: acc))
    end

fun escape text =
  String.translate
    (fn #"\n" => "\\n" | #"\t" => "\\t" | #"\r" => "\\r" | #"\\" => "\\\\" | c => String.str c)
    text

type point =
  {kind : string, decl : string, decl_start : int, path : string, span : (int * int) option,
   goal_count : int, goal : string, note : string}

fun span_option (SOME span) = span_text span
  | span_option NONE = ""

fun identity ({deps_key, file_hash, runtime, ...} : config)
             ({kind, decl, decl_start, path, span, goal_count, goal, ...} : point) visit =
  HolbuildSha256.string_hex
    (String.concatWith "\n"
       [deps_key, file_hash, kind, decl, Int.toString decl_start, path, span_option span,
        Int.toString visit, Int.toString goal_count, HolbuildSha256.string_hex goal, runtime])

fun handle_line (config : config) (point : point) visit identity gen state =
  let
    val fields =
      [("theory", Theory.current_theory ()), ("decl", #decl point),
       ("decl_start", Int.toString (#decl_start point)), ("path", #path point),
       ("span", span_option (#span point)), ("visit", Int.toString visit),
       ("kind", #kind point), ("goals", Int.toString (#goal_count point)),
       ("goal", escape (#goal point)),
       ("file", #file_hash config), ("deps", #deps_key config), ("runtime", #runtime config),
       ("family", #family config), ("point", identity), ("gen", gen), ("state", state), ("note", #note point),
       ("action", #action config), ("attempt", #attempt config)]
  in
    "holbuild probe-point" ^ String.concat (map (fn (key, value) => "\t" ^ key ^ "=" ^ value) fields) ^ "\n"
  end

fun write_file path text =
  let val out = TextIO.openOut path
  in (HolbuildBoundedOutput.text (out, text); TextIO.closeOut out) end

fun append_file path text =
  let val out = TextIO.openAppend path
  in (HolbuildBoundedOutput.text (out, text); TextIO.closeOut out) end

(* Runs F in a forked copy of this process and waits for it.  A state saved
   in this process becomes the newest in Poly's hierarchy, the parent of every
   later save; the copy saves it and leaves this process's hierarchy as it was. *)
fun in_forked_process f =
  case Posix.Process.fork () of
      NONE => ((f (); Posix.Process.exit 0w0) handle _ => Posix.Process.exit 0w1)
    | SOME pid =>
        (case Posix.Process.waitpid (Posix.Process.W_CHILD pid, []) of
             (_, Posix.Process.W_EXITED) => ()
           | _ => raise Fail "the process saving a probe point's state failed")

fun record config (point : point) save =
  let
    val visit =
      next_visit (String.concatWith "\n"
                    [#decl point, Int.toString (#decl_start point), #path point,
                     span_option (#span point), #kind point])
    val identity = identity config point visit
    val gen = #generation config
    val base = identity ^ "." ^ gen
    val stored = OS.FileSys.access (OS.Path.concat (#generations_dir config, base ^ ".gen"), [])
    val path = OS.Path.concat (#points_dir config, base ^ ".save")
    val saved =
      case save of
          NONE => false
        | SOME save =>
            stored orelse
            (save (path, identity ^ "\n");
             HolbuildCheckpointSaveRuntime.file_exists (HolbuildCheckpointSaveRuntime.ok_path path) orelse
             raise Fail ("no state was saved at " ^ path))
    val line = handle_line config point visit identity gen (if saved then "saved" else "none")
  in
    if saved andalso not stored then write_file (OS.Path.concat (#points_dir config, base ^ ".point")) line else ();
    append_file (OS.Path.concat (#points_dir config, handles_file)) line
  end

fun end_run e =
  ((((case !config_ref of
          SOME {points_dir, ...} => TextIO.closeOut (TextIO.openOut (OS.Path.concat (points_dir, failed_file)))
        | NONE => ()) handle _ => ());
    (HolbuildBoundedOutput.text
       (TextIO.stdErr, "holbuild: could not record a probe point: " ^ General.exnMessage e ^ "\n") handle _ => ()));
   OS.Process.exit OS.Process.failure)

(* Reports POINT.  SAVE, when given, saves the state at the path it is
   given with the text of its .ok file.  The handle goes to the host's list,
   which prints it once the state is stored.  A proof's combinators swallow
   the failure of a step they run, so a point that cannot be recorded, and a
   state that cannot be saved, end the run. *)
fun report point save =
  case !config_ref of
      NONE => ()
    | SOME config =>
        record config point save
        handle Interrupt => raise Interrupt
             | e => end_run e

datatype execution_end = Finished | Failed of bool ref | Retried
type execution = {span : int * int, began : Time.time, ended : Time.time, outcome : execution_end}
val executions : execution list ref = ref []
val failed_execution : bool ref option ref = ref NONE

fun execution_span decl relative =
  Option.map (fn (first, last) =>
    case relative of
        SOME (start, stop) => (first + start, first + stop)
      | NONE => (first, last))
    (Option.mapPartial (fn {tactic_spans, ...} => Binarymap.peek (tactic_spans, decl)) (!config_ref))

fun record_execution span began ended outcome =
  (executions := {span = span, began = began, ended = ended, outcome = outcome} :: !executions;
   failed_execution := (case outcome of Failed reported => SOME reported | _ => NONE))

fun flush_executions () =
  case (!config_ref, !executions) of
      (SOME {points_dir, ...}, steps as _ :: _) =>
        let
          fun line {span = (first, last), began, ended, outcome} =
            String.concatWith "\t"
              ["holbuild proof-execution", Int.toString first, Int.toString last,
               LargeInt.toString (Time.toMicroseconds began),
               LargeInt.toString (Time.toMicroseconds ended),
               case outcome of Finished => "finished" | Retried => "retried"
                             | Failed reported => if !reported then "reported-failure" else "failed"] ^ "\n"
          val _ = executions := []
        in
          append_file (OS.Path.concat (points_dir, executions_file))
            (String.concat (List.foldl (fn (step, lines) => line step :: lines) [] steps))
          handle Interrupt => raise Interrupt | e => end_run e
        end
    | _ => ()

(* What a state saved at a point holds for a call that loads it: the
   theorem's statement as a goal, the proof path it stands at, the open goals
   with how many of them (the first ones) the step applies to, and the tactic
   application it stands before. *)
type saved = {statement : Abbrev.goal, path : string, goals : Abbrev.goal list, focus : int, application : string}

val saved_ref : saved option ref = ref NONE

fun saved_point () = !saved_ref

(* Set by the proof runtime: reports the point of a hole inside an unsplit
   tactic, given its span and the goal the tactic was applied to. The hole
   then runs the `cheat` in scope at its place, which the script may have
   rebound outside the leaf. *)
val hole_hook : ((int * int) * Abbrev.goal -> unit) ref = ref (fn _ => ())

fun hole span (tactic : Tactical.tactic) : Tactical.tactic = fn g => (!hole_hook (span, g); tactic g)

end

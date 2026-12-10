(* Probe points: what a build marked "probes may follow" reports about a
   checked proof, and the states it saves there.

   A point is a failing step or a hole.  A hole is an unqualified `cheat` in
   the script's text.  A `cheat` that is a step of the proof plan is a hole
   with a state, saved just before the step; one inside a tactic the plan does
   not split is compiled as a tactic that reports its point and then cheats,
   wherever the proof applies it, and has no state.

   Each point is reported as a handle line on stderr, which is the build's
   log, and a point with a state also leaves `GEN.save`, `GEN.ok` and
   `GEN.point` (the handle line) in the points directory, for the host to
   store.  Nothing here runs unless a marked build's config file was loaded. *)
structure HolbuildProbePoints =
struct

type config = {points_dir : string, generations_dir : string, family : string, file_hash : string,
               deps_key : string, runtime : string, generation : string, action : string, attempt : string}

val config_ref : config option ref = ref NONE
fun enabled () = Option.isSome (!config_ref)

(* The host of a marked build writes this file in the script's stage
   directory; any other build has none. *)
val config_file = ".holbuild/probe-points"

(* The file of the points dir that holds the handles of the run, one per
   line, for the host to print. *)
val handles_file = "handles"

(* What the script can read of its run: the action's declared extra inputs
   and the process environment but for the variables of the build's own
   plumbing.  Poly stamps every save, so equal runs never give equal bytes;
   a point is one generation for as long as this is the same. *)
fun generation inputs =
  let
    val plumbing = ["HOLBUILD_", "TMPDIR=", "TMP=", "TEMP=", "PWD=", "OLDPWD=", "_="]
    fun read entry = not (List.exists (fn prefix => String.isPrefix prefix entry) plumbing)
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
      in
        SOME {points_dir = field "points_dir", generations_dir = field "generations_dir", family = field "family",
              file_hash = field "file", deps_key = field "deps", runtime = field "runtime",
              generation = generation (field "inputs"), action = field "action", attempt = field "attempt"}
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

(* The spans, in TEXT, of the unqualified `cheat` identifiers outside
   comments, strings and quotations.  A text that binds the name `cheat`
   (after `val`, `fun`, `fn`, `and`, `rec`, `as` or `of`, or in a pattern,
   brackets included, ahead of `=>`, `=` or `as`), or opens a structure, has
   none: its `cheat` is not the tactic. *)
fun cheat_spans text =
  let
    val n = size text
    fun at i = String.sub (text, i)
    fun has i s = i + size s <= n andalso String.substring (text, i, size s) = s
    fun ident c = Char.isAlphaNum c orelse c = #"_" orelse c = #"'"
    fun comment i depth =
      if i >= n then n
      else if has i "(*" then comment (i + 2) (depth + 1)
      else if has i "*)" then (if depth = 1 then i + 2 else comment (i + 2) (depth - 1))
      else comment (i + 1) depth
    fun string i =
      if i >= n then n
      else case at i of #"\\" => string (i + 2) | #"\"" => i + 1 | _ => string (i + 1)
    fun until s i = if i >= n then n else if has i s then i + size s else until s (i + 1)
    fun stop ok j = if j < n andalso ok (at j) then stop ok (j + 1) else j
    fun scan i acc =
      if i >= n then rev acc
      else if has i "(*" then scan (comment (i + 2) 1) acc
      else if has i "``" then scan (until "``" (i + 2)) acc
      else if has i "`" then scan (until "`" (i + 1)) acc
      else if has i "\226\128\152" then scan (until "\226\128\153" (i + 3)) acc
      else
        case at i of
            #"\"" => scan (string (i + 1)) acc
          | c =>
              if Char.isAlpha c orelse c = #"_" then
                let
                  val j = stop ident i
                  val qualified = i > 0 andalso (at (i - 1) = #"." orelse at (i - 1) = #"#")
                  val qualifier = j + 1 < n andalso at j = #"." andalso ident (at (j + 1))
                  val hole = String.substring (text, i, j - i) = "cheat" andalso
                             not qualified andalso not qualifier
                in scan j (if hole then (i, j) :: acc else acc) end
              else if Char.isDigit c then scan (stop Char.isAlphaNum i) acc
              else scan (i + 1) acc
  in scan 0 [] end

fun binds_cheat text spans =
  let
    val n = size text
    fun ident c = Char.isAlphaNum c orelse c = #"_" orelse c = #"'"
    val stops = ["val", "fun", "in", "end", "let", "and", "of", "then", "else", "fn", "case",
                 "handle", "local", "open", "if", "while", "do", "orelse", "andalso", "rec"]
    fun word_before i =
      let
        fun skip j = if j > 0 andalso Char.isSpace (String.sub (text, j - 1)) then skip (j - 1) else j
        fun start j = if j > 0 andalso (Char.isAlphaNum (String.sub (text, j - 1)) orelse String.sub (text, j - 1) = #"_") then start (j - 1) else j
        val e = skip i
      in String.substring (text, start e, e - start e) end
    fun after j =
      let
        fun pattern_char c = Char.isSpace c orelse Char.contains "(),{}[]_:" c
        fun word k = if k < n andalso ident (String.sub (text, k)) then word (k + 1) else k
        fun scan k =
          if k >= n then false
          else if pattern_char (String.sub (text, k)) then scan (k + 1)
          else if ident (String.sub (text, k)) then
            let
              val e = word k
              val w = String.substring (text, k, e - k)
            in
              if w = "as" then true
              else if List.exists (fn kw => kw = w) stops then false
              else scan e
            end
          else
            let fun has s = k + size s <= n andalso String.substring (text, k, size s) = s
            in has "=>" orelse (has "=" andalso not (has "==")) end
      in scan j end
    fun binder (a, b) =
      List.exists (fn w => w = word_before a) ["val", "fun", "fn", "and", "rec", "as", "of"] orelse after b
  in List.exists binder spans end

(* TEXT with the characters of its comments blanked, offsets kept. *)
fun blank_comments text =
  let
    val n = size text
    fun has i s = i + size s <= n andalso String.substring (text, i, size s) = s
    fun go i depth acc =
      if i >= n then String.implode (rev acc)
      else if has i "(*" then go (i + 2) (depth + 1) (#" " :: #" " :: acc)
      else if depth > 0 andalso has i "*)" then go (i + 2) (depth - 1) (#" " :: #" " :: acc)
      else go (i + 1) depth ((if depth > 0 andalso not (Char.isSpace (String.sub (text, i))) then #" " else String.sub (text, i)) :: acc)
  in go 0 0 [] end

(* A text that opens a structure may bring a `cheat` of its own into scope. *)
fun opens text =
  List.exists (fn word => word = "open")
    (String.tokens (fn c => not (Char.isAlphaNum c orelse c = #"_" orelse c = #"'")) (blank_comments text))

fun holes text =
  let
    val spans = cheat_spans text
    val code = blank_comments text
  in if binds_cheat code spans orelse opens text then [] else spans end

(* Whether PROGRAM is just one `cheat`, possibly in parentheses. *)
fun is_hole program =
  case holes program of
      [(a, b)] =>
        CharVector.all (fn c => Char.isSpace c orelse c = #"(" orelse c = #")")
          (String.substring (program, 0, a) ^ String.extract (program, b, NONE))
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
  let
    val found = holes program
    val source =
      if start_pos < 0 orelse end_pos > size tactic_text orelse start_pos > end_pos then []
      else holes (String.substring (tactic_text, start_pos, end_pos - start_pos))
    fun piece (((a, b), (sa, sb)), (pos, acc)) =
      (b, "(HolbuildProbePoints.hole (" ^ Int.toString (start_pos + sa) ^ ", " ^
          Int.toString (start_pos + sb) ^ "))" :: String.substring (program, pos, a - pos) :: acc)
    val (pos, acc) = List.foldl piece (0, []) (ListPair.zip (found, source))
  in
    if not (enabled ()) orelse null found orelse is_hole program orelse length found <> length source then program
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
             ({decl, decl_start, path, span, goal_count, goal, ...} : point) visit =
  HolbuildSha256.string_hex
    (String.concatWith "\n"
       [deps_key, file_hash, decl, Int.toString decl_start, path, span_option span,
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

(* Reports POINT.  SAVE, when given, saves the state at the path it is
   given with the text of its .ok file; a save that left no state fails the
   build.  The handle goes to the host's list, which prints it once the
   state is stored. *)
fun report (point : point) save =
  case !config_ref of
      NONE => ()
    | SOME config =>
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
                   raise Fail ("could not save the state at a probe point: " ^ path))
          val line = handle_line config point visit identity gen (if saved then "saved" else "none")
        in
          if saved andalso not stored then write_file (OS.Path.concat (#points_dir config, base ^ ".point")) line else ();
          append_file (OS.Path.concat (#points_dir config, handles_file)) line
        end

(* What a state saved at a point holds for a call that loads it: the
   theorem's statement as a goal, the proof path it stands at, the open goals
   with how many of them (the first ones) the step applies to, and the tactic
   application it stands before. *)
type saved = {statement : Abbrev.goal, path : string, goals : Abbrev.goal list, focus : int, application : string}

val saved_ref : saved option ref = ref NONE

fun saved_point () = !saved_ref

(* Set by the proof runtime: reports the point of a hole inside an unsplit
   tactic, given its span and the goal the tactic was applied to. *)
val hole_hook : ((int * int) * Abbrev.goal -> unit) ref = ref (fn _ => ())

fun hole span : Tactical.tactic = fn g => (!hole_hook (span, g); Tactical.cheat g)

end

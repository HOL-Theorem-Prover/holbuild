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
               deps_key : string, runtime : string, run_state : string, action : string, attempt : string}

val config_ref : config option ref = ref NONE
fun enabled () = Option.isSome (!config_ref)

(* The host of a marked build writes this file in the script's stage
   directory; any other build has none. *)
val config_file = "holbuild-probe-points"

(* What the script can read of its run: the process environment but for the
   variables of the build's own plumbing.  Saved states of equal points that
   differ in bytes alone (Poly stamps each save) are one generation when
   this is the same. *)
fun run_state () =
  let
    val plumbing = ["HOLBUILD_", "TMPDIR=", "TMP=", "TEMP=", "PWD=", "OLDPWD=", "_="]
    fun read entry = not (List.exists (fn prefix => String.isPrefix prefix entry) plumbing)
  in
    HolbuildSha256.string_hex
      (String.concatWith "\n" (Listsort.sort String.compare (List.filter read (Posix.ProcEnv.environ ()))))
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
              run_state = run_state (), action = field "action", attempt = field "attempt"}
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
   comments, strings and quotations. *)
fun holes text =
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
                  val qualified = i > 0 andalso at (i - 1) = #"."
                  val qualifier = j + 1 < n andalso at j = #"." andalso ident (at (j + 1))
                  val hole = String.substring (text, i, j - i) = "cheat" andalso
                             not qualified andalso not qualifier
                in scan j (if hole then (i, j) :: acc else acc) end
              else if Char.isDigit c then scan (stop Char.isAlphaNum i) acc
              else scan (i + 1) acc
  in scan 0 [] end

fun trim text =
  let
    val n = size text
    fun left i = if i < n andalso Char.isSpace (String.sub (text, i)) then left (i + 1) else i
    fun right i = if i > 0 andalso Char.isSpace (String.sub (text, i - 1)) then right (i - 1) else i
    val l = left 0
  in {text = String.substring (text, l, Int.max (0, right n - l)), skipped = l} end

(* Whether PROGRAM is just one `cheat`, possibly in parentheses. *)
fun is_hole program =
  case holes program of
      [(a, b)] =>
        CharVector.all (fn c => Char.isSpace c orelse c = #"(" orelse c = #")")
          (String.substring (program, 0, a) ^ String.extract (program, b, NONE))
    | _ => false

(* Where PROGRAM starts in the proof's tactic text, when it is exactly the
   text between START_POS and END_POS there: only then do the offsets of its
   holes name the tactic text.  A hole's span is its offsets in that text. *)
fun program_base tactic_text start_pos end_pos program =
  if start_pos < 0 orelse end_pos > size tactic_text orelse start_pos > end_pos then NONE
  else
    let val {text, skipped} = trim (String.substring (tactic_text, start_pos, end_pos - start_pos))
    in if text = program then SOME (start_pos + skipped) else NONE end

fun span_text (a, b) = Int.toString a ^ "-" ^ Int.toString b

(* The span of the one hole of PROGRAM, a step of its own, else the step's. *)
fun hole_span tactic_text start_pos end_pos program =
  case (holes program, program_base tactic_text start_pos end_pos program) of
      ([(a, b)], SOME base) => (base + a, base + b)
    | _ => (start_pos, end_pos)

(* PROGRAM with each hole replaced by the hole tactic of its span in the
   tactic text; a program that isn't the leaf's source text is left as it is. *)
fun mark_program tactic_text start_pos end_pos program =
  let
    val found = holes program
    fun mark base =
      let
        val file_start = base
        fun piece ((a, b), (pos, acc)) =
          (b, "(HolbuildProbePoints.hole (" ^ Int.toString (file_start + a) ^ ", " ^
              Int.toString (file_start + b) ^ "))" ::
              String.substring (program, pos, a - pos) :: acc)
        val (pos, acc) = List.foldl piece (0, []) found
      in String.concat (rev (String.extract (program, pos, NONE) :: acc)) end
  in
    if not (enabled ()) orelse null found orelse is_hole program then program
    else Option.getOpt (Option.map mark (program_base tactic_text start_pos end_pos program), program)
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
             ({decl, decl_start, path, span, ...} : point) visit =
  HolbuildSha256.string_hex
    (String.concatWith "\n"
       [deps_key, file_hash, decl, Int.toString decl_start, path, span_option span,
        Int.toString visit, runtime])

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

(* Reports POINT.  SAVE, when given, saves the state at the path it is
   given with the text of its .ok file; the handle says state=saved only if
   that left the state. *)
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
          val gen = #run_state config
          val base = identity ^ "." ^ gen
          val stored = OS.FileSys.access (OS.Path.concat (#generations_dir config, base ^ ".gen"), [])
          val path = OS.Path.concat (#points_dir config, base ^ ".save")
          val saved =
            case save of
                NONE => false
              | SOME save =>
                  stored orelse
                  (save (path, identity ^ "\n");
                   HolbuildCheckpointSaveRuntime.file_exists (HolbuildCheckpointSaveRuntime.ok_path path))
          val line = handle_line config point visit identity gen (if saved then "saved" else "none")
        in
          if saved andalso not stored then write_file (OS.Path.concat (#points_dir config, base ^ ".point")) line else ();
          HolbuildBoundedOutput.text (TextIO.stdErr, line)
        end

(* Set by the proof runtime: reports the point of a hole inside an unsplit
   tactic, given its span and the goal the tactic was applied to. *)
val hole_hook : ((int * int) * Abbrev.goal -> unit) ref = ref (fn _ => ())

fun hole span : Tactical.tactic = fn g => (!hole_hook (span, g); Tactical.cheat g)

end

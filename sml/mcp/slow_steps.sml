(* Slow proof steps for the MCP slow tool: the timings holbuild already
   records for proof steps in .holbuild/logs/current/<pkg>/<Theory>/
   (proof-trace.log and build.log), resolved to the script's source lines. *)

structure HolbuildMcpSlowSteps =
struct

type slow_step =
  {theory : string, theorem : string, step : int, line : int, ms : int, text : string}

fun is_dir path = HolbuildFileUtil.is_dir path handle _ => false
fun exists path = HolbuildFileUtil.path_exists path handle _ => false
fun read_text path = HolbuildFileUtil.read_text path handle _ => ""

fun entries dir =
  let
    val stream = OS.FileSys.openDir dir
    fun loop acc =
      case OS.FileSys.readDir stream of
          NONE => rev acc
        | SOME name => loop (name :: acc)
  in
    (loop [] before OS.FileSys.closeDir stream)
    handle e => (OS.FileSys.closeDir stream handle _ => (); raise e)
  end

fun find_root () =
  let
    val start =
      (OS.Path.mkCanonical (OS.FileSys.getDir ())) handle _ => OS.FileSys.getDir ()
    fun up dir =
      if exists (OS.Path.concat (dir, ".holbuild")) then dir
      else
        let val parent = OS.Path.dir dir
        in if parent = dir then dir else up parent end
  in up start end

fun walk_sml dir =
  if not (is_dir dir) then []
  else
    let
      val names = entries dir handle _ => []
    in
      List.concat
        (List.map (fn name =>
           if name = "." orelse name = ".." orelse
              (name <> "" andalso String.sub (name, 0) = #".")
           then []
           else
             let val path = OS.Path.concat (dir, name) in
               if is_dir path then walk_sml path
               else if String.isSuffix ".sml" name then [path]
               else []
             end) names)
    end

fun split_at_sub s sub =
  let
    val n = size s
    val m = size sub
    fun go i =
      if i + m > n then NONE
      else if String.substring (s, i, m) = sub
      then SOME (String.substring (s, 0, i), String.extract (s, i + m, NONE))
      else go (i + 1)
  in if m = 0 then SOME ("", s) else go 0 end

fun find_in_range s start stop needle =
  let
    val n = size s
    val m = size needle
    val lo = Int.max (0, Int.min (n, start))
    val hi = Int.max (lo, Int.min (n, stop))
    fun go i =
      if i + m > hi then NONE
      else if String.substring (s, i, m) = needle then SOME i
      else go (i + 1)
  in
    if m = 0 orelse hi - lo < m then NONE else go lo
  end

fun skip_space s i stop =
  if i >= stop then i
  else if Char.isSpace (String.sub (s, i)) then skip_space s (i + 1) stop
  else i

fun line_number s offset =
  let
    val limit = Int.max (0, Int.min (size s, offset))
    fun go i acc =
      if i >= limit then acc
      else if String.sub (s, i) = #"\n" then go (i + 1) (acc + 1)
      else go (i + 1) acc
  in go 0 1 end

fun trim_right s =
  let
    fun drop i =
      if i > 0 andalso Char.isSpace (String.sub (s, i - 1)) then drop (i - 1) else i
    val n = drop (size s)
  in String.substring (s, 0, n) end

fun trim_cr s =
  if size s > 0 andalso String.sub (s, size s - 1) = #"\r"
  then String.substring (s, 0, size s - 1) else s

fun theory_of_text text =
  let
    val key = "new_theory"
    val n = size text
    val m = size key
    fun find i =
      if i + m > n then NONE
      else if String.substring (text, i, m) = key then SOME (i + m)
      else find (i + 1)
    fun quoted i =
      if i >= n then NONE
      else
        let val c = String.sub (text, i) in
          if c = #"\"" then
            let
              fun take j acc =
                if j >= n then NONE
                else
                  let val d = String.sub (text, j) in
                    if d = #"\"" then SOME (implode (rev acc))
                    else take (j + 1) (d :: acc)
                  end
            in take (i + 1) [] end
          else quoted (i + 1)
        end
  in
    case find 0 of NONE => NONE | SOME i => quoted i
  end

fun base_theory path =
  let
    val base = OS.Path.base path
  in
    if String.isSuffix ".sml" base
    then String.substring (base, 0, size base - 4) ^ "Theory"
    else base ^ "Theory"
  end

type script_info = {path : string, text : string, theory : string, theorems : string list}

fun scripts_under root =
  List.map
    (fn path =>
       let
         val text = read_text path
         val th =
           case theory_of_text text of
               SOME name => name ^ "Theory"
             | NONE => base_theory path
         val theorems =
           List.map (fn (d : HolbuildMcpScript.declaration) => #name d)
             (List.filter (fn (d : HolbuildMcpScript.declaration) =>
                             #kind d = "Theorem" orelse #kind d = "Triviality")
                          (HolbuildMcpScript.outline text handle _ => []))
       in {path = path, text = text, theory = th, theorems = theorems} end)
    (walk_sml root)

fun lookup_field key fields =
  case List.find (fn (k, _) => k = key) fields of
      SOME (_, v) => SOME v
    | NONE => NONE

fun split_first_eq s =
  case split_at_sub s "=" of
      SOME (k, v) => (k, v)
    | NONE => ("", s)

fun unescape s =
  let
    val n = size s
    fun go i acc =
      if i >= n then implode (rev acc)
      else if String.sub (s, i) = #"\\" andalso i + 1 < n then
        (case String.sub (s, i + 1) of
             #"n" => go (i + 2) (#"\n" :: acc)
           | #"t" => go (i + 2) (#"\t" :: acc)
           | c => go (i + 2) (c :: acc))
      else go (i + 1) (String.sub (s, i) :: acc)
  in go 0 [] end

fun parse_trace_line line =
  if not (String.isPrefix "holbuild proof-ir after " line) then NONE
  else
    case split_at_sub line " label=" of
        NONE => NONE
      | SOME (head, label_raw) =>
          let
            val rest = String.extract (head, size "holbuild proof-ir after ", NONE)
            val fields = List.map split_first_eq
                           (String.fields (fn c => c = #" " orelse c = #"\t") rest)
            val theorem = lookup_field "theorem" fields
            val step_s = lookup_field "step" fields
            val ms_s = lookup_field "elapsed_ms" fields
          in
            case (theorem, step_s, ms_s) of
                (SOME thm, SOME st_s, SOME ms_raw) =>
                  (case (Int.fromString st_s, Real.fromString ms_raw) of
                       (SOME st, SOME msr) =>
                         let val ms = Real.round msr handle _ => 0
                         in SOME {theorem = thm, step = st, ms = ms,
                                  text = unescape label_raw} end
                     | _ => NONE)
              | _ => NONE
          end

fun line_for scripts theory theorem text =
  case List.find (fn (s : script_info) => #theory s = theory) scripts of
      NONE => 0
    | SOME {text = source, ...} =>
        let
          val decls = HolbuildMcpScript.outline source handle _ => []
          val body =
            case List.find (fn (d : HolbuildMcpScript.declaration) => #name d = theorem) decls of
                SOME {body = SOME b, ...} => SOME b
              | _ => NONE
        in
          case body of
              NONE => 0
            | SOME ({start, stop, ...} : HolbuildMcpScript.body) =>
                let
                  val needle =
                    if size text > 48 then String.substring (text, 0, 48) else text
                  val found = find_in_range source start stop needle
                  val offset = case found of
                                   SOME offset => offset
                                 | NONE => skip_space source (Int.max (0, start)) stop
                in
                  line_number source offset
                end
        end

fun log_files root =
  let
    val current = OS.Path.concat (OS.Path.concat (root, ".holbuild"), "logs/current")
  in
    if not (exists current) then []
    else
      List.concat
        (List.map (fn pkg =>
           let val pkgdir = OS.Path.concat (current, pkg) in
             if not (is_dir pkgdir) then []
             else
               List.concat
                 (List.map (fn theory =>
                    let
                      val dir = OS.Path.concat (pkgdir, theory)
                    in
                      if not (is_dir dir) then []
                      else
                        List.mapPartial
                          (fn name =>
                             let val path = OS.Path.concat (dir, name) in
                               if exists path then SOME (theory, path) else NONE end)
                          ["proof-trace.log", "build.log"]
                    end) (entries pkgdir handle _ => []))
           end) (entries current handle _ => []))
  end

fun resolve_scope root scope =
  let
    val cwd_path =
      if OS.Path.isAbsolute scope then scope else OS.Path.concat (OS.FileSys.getDir (), scope)
    val root_path =
      if OS.Path.isAbsolute scope then scope else OS.Path.concat (root, scope)
    val file_path =
      if exists cwd_path then SOME cwd_path
      else if exists root_path then SOME root_path
      else NONE
  in
    if scope = "project" then (fn (_ : slow_step) => true)
    else
      case file_path of
          SOME path =>
            let
              val text = read_text path
              val th =
                case theory_of_text text of
                    SOME name => name ^ "Theory"
                  | NONE => base_theory path
              val names =
                List.map (fn (d : HolbuildMcpScript.declaration) => #name d)
                  (List.filter (fn (d : HolbuildMcpScript.declaration) =>
                                  #kind d = "Theorem" orelse #kind d = "Triviality")
                               (HolbuildMcpScript.outline text handle _ => []))
            in
              fn (s : slow_step) =>
                #theory s = th andalso
                (null names orelse List.exists (fn n => n = #theorem s) names)
            end
        | NONE =>
            let
              val th =
                if String.isSuffix "Theory" scope then scope else scope ^ "Theory"
            in fn (s : slow_step) => #theory s = th end
  end

fun list {scope : string, min_ms : int, limit : int} =
  let
    val root = find_root ()
    val scripts = scripts_under root
    val scope_pred = resolve_scope root scope
    val trace_entries =
      List.concat
        (List.map
           (fn (theory, path) =>
              let
                val lines = String.fields (fn c => c = #"\n")
                              (String.translate (fn #"\r" => "" | c => String.str c)
                                 (read_text path))
              in
                List.mapPartial
                  (fn line =>
                     case parse_trace_line line of
                         NONE => NONE
                       | SOME {theorem, step, ms, text} =>
                           SOME (theory, theorem, step, ms, text)) lines
              end)
           (log_files root))
    val seen : (string * string * int) list ref = ref []
    fun add (theory, theorem, step, ms, text) =
      let val key = (theory, theorem, step) in
        if List.exists (fn k => k = key) (!seen) then NONE
        else
          (seen := key :: !seen;
           SOME {theory = theory, theorem = theorem, step = step,
                 line = line_for scripts theory theorem text, ms = ms, text = text}) : slow_step option
      end
    val entries = List.mapPartial add trace_entries
    val scoped =
      List.filter (fn (s : slow_step) => #ms s >= min_ms andalso scope_pred s) entries
    fun sort [] = []
      | sort (x :: xs) =
          let val (hi, lo) = List.partition (fn y => #ms y >= #ms x) xs
          in sort hi @ [x] @ sort lo end
    val sorted = sort scoped
    val cap = if limit <= 0 then 50 else limit
  in List.take (sorted, Int.min (cap, length sorted)) end
end

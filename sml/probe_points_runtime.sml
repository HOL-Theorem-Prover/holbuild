(* Probe points: what a build marked "probes may follow" reports about a
   checked proof, and the states it saves there.

   A point is a failing step or a hole.  A hole is an unqualified `cheat` in
   the script's text.  A `cheat` that is a step of the proof plan is a hole
   with a state, saved just before the step; one inside a tactic the plan does
   not split is compiled as a tactic that reports its point and then runs the
   `cheat` in scope, wherever the proof applies it, and has no state.

   Each point is reported as a handle line in the points directory's list,
   which the host prints. A saved point leaves `GEN.save`, `GEN.ok` and
   `GEN.point` in the points directory. `GEN.point` binds the saved state to
   its source, timeouts, parent hashes and optional continuation binding, ending in
   `complete`. Unmarked sessions configure only declaration evidence and
   private failed-prefix continuations. *)
(* Bind the typed snapshot function when HOL exposes it. Older HOLs keep
   reading the parents at every observation. The compiler must run before the
   probe runtime is defined, so that the adapter has no static Context type. *)
structure HolbuildProbeContextInit =
struct
  local
    nonfix holbuild_slot holbuild_snapshot holbuild_ctxt
    fun holbuild_slot () = ()
    fun holbuild_snapshot () = ()
    fun holbuild_ctxt () = ()
    val holbuild_slot : (unit -> unit -> bool) option ref = ref Option.NONE
  in
    nonfix holbuild_install holbuild_take
    fun holbuild_install (holbuild_snapshot : unit -> 'a) =
      holbuild_slot := Option.SOME (fn () =>
        let val holbuild_ctxt = holbuild_snapshot ()
        in fn () => PolyML.pointerEq (holbuild_ctxt, holbuild_snapshot ()) end)
    fun holbuild_take () = !holbuild_slot before holbuild_slot := Option.NONE
  end
end;

val _ =
  if Option.isSome (HolbuildRuntime.lookup_value ["Kernel", "Context"] "snapshot") then
    (let
       nonfix holbuild_input holbuild_result holbuild_code
       fun holbuild_input () = ()
       fun holbuild_code () = ()
       val holbuild_input = TextIO.openString
         "val _ = let val _ : Kernel.Context.t -> unit = Kernel.Context.restore \
         \in HolbuildProbeContextInit.holbuild_install (Kernel.Context.snapshot : unit -> Kernel.Context.t) end;"
       fun holbuild_result (_, Option.NONE) () = ()
         | holbuild_result (_, Option.SOME holbuild_code) () = ignore (holbuild_code ())
     in
       PolyML.compiler (fn () => TextIO.input1 holbuild_input,
         [PolyML.Compiler.CPOutStream (fn _ => ()), PolyML.Compiler.CPCompilerResultFun holbuild_result]) ()
     end handle _ => ())
  else ();

structure HolbuildProbeContext =
struct
  val guard : unit -> unit -> bool =
    Option.getOpt (HolbuildProbeContextInit.holbuild_take (), fn () => fn () => false)
end;

structure HolbuildProbeContextInit = struct end;

(* A functor since a loaded Poly/ML module may hold no mutable state: see
   exec/proof_runtime_module.sml. *)
functor HolbuildProbePointsOf
  (structure HolbuildCheckpointSaveRuntime : sig
     val file_exists : string -> bool
     val ok_path : string -> string
     val write_text_atomically : string -> string -> unit
     val save_checkpoint : {label : string, default_share : bool, path : string, ok_text : string, depth : int} -> unit
     val discard_checkpoint : string -> unit
     val remove_file : string -> unit
   end) =
struct

type config = {points_dir : string, generations_dir : string, family : string, scan_family : string, scan_started : string,
               file_hash : string, source_name_key : string,
               capture_probes : bool, declaration_cpu : bool,
               deps_key : string, runtime : string, generation : string, action : string, attempt : string, lease : string,
               proof_timeout : string, heavy_tactic_timeout : string, declaration_limit : int, replay_until : int option,
               standalone_failed_prefix_depth : int option, tactic_spans : (int, int * int) Binarymap.dict}

(* What a state saved at a point holds for a call that loads it: the
   theorem's statement as a goal, the proof path it stands at, the open goals
   with how many of them (the first ones) the step applies to, and the tactic
   application it stands before. *)
type saved = {statement : Abbrev.goal, path : string, goals : Abbrev.goal list, focus : int, application : string}

val saved_ref : saved option ref = ref NONE

fun saved_point () = !saved_ref

datatype address = ExactPath of string * string | SourceSpan of int * int
datatype replay_location = Visit of int * address * int * string | Before of int | End
type replay =
  {locations : replay_location list ref, placeholders : bool, save_points : bool, serving_visit : bool ref,
   covered : string option ref, solve : replay_location -> saved option -> unit, finish : unit -> unit,
   unavailable : unit -> unit, refuse : string -> unit}
val replay : replay option ref = ref NONE

fun replaying () = isSome (!replay)
fun skips_proofs () = Option.getOpt (Option.map #placeholders (!replay), false)
fun saves_points () =
  Option.getOpt (Option.map (fn {placeholders, save_points, ...} => save_points andalso not placeholders) (!replay), true)
fun serving_visit () = Option.getOpt (Option.map (fn state => !(#serving_visit state)) (!replay), false)

fun install_replay {locations, placeholders, save_points} solve finish unavailable refuse =
  replay := SOME {locations = ref locations, placeholders = placeholders, save_points = save_points,
                  serving_visit = ref false, solve = solve,
                  covered = ref NONE, finish = finish, unavailable = unavailable, refuse = refuse}

fun replay_at location state =
  case !replay of
      NONE => ()
    | SOME {locations, covered, solve, finish, ...} =>
        (case !locations of
             next :: rest =>
               if next = location then
                 (locations := rest;
                  covered := NONE;
                  solve location state;
                  if null rest then finish () else ())
               else ()
           | [] => ())

fun replay_proof_failed name =
  Option.app (fn {refuse, ...} => refuse name) (!replay)

fun replay_finished_declaration start =
  Option.app (fn {locations, unavailable, ...} =>
    case !locations of
        Visit (target, _, _, _) :: _ => if target = start then unavailable () else ()
      | _ => ()) (!replay)

fun replay_ended () = replay_at End NONE

val config_ref : config option ref = ref NONE
fun recording () = Option.isSome (!config_ref)
fun enabled () = case !config_ref of SOME {capture_probes, ...} => capture_probes | NONE => false
fun standalone_failed_prefix_depth () = Option.mapPartial #standalone_failed_prefix_depth (!config_ref)

(* Marked builds and session checks write this file in the script's stage. *)
val config_file = ".holbuild/probe-points"

(* The file of the points dir that says the run could not record a point (the
   host fails the build then, as a worker's internal failure). *)
val failed_file = "failed"

(* The file of the points dir that holds the handles of the run, one per
   line, for the host to print. *)
val handles_file = "handles"
val executions_file = "executions"
val declarations_file = "declarations"
val continuations_file = "continuations"
local
  nonfix holbuild_parent_rows holbuild_current holbuild_captured
  fun holbuild_parent_rows () = ()
  fun holbuild_current () = ()
  fun holbuild_captured () = ()
  val context_guard = HolbuildProbeContext.guard
  val abort_parents : (string list * (unit -> bool)) option ref = ref NONE

  fun clear_abort_after f =
    (f () before abort_parents := NONE)
    handle e => (abort_parents := NONE; raise e)
in
val declaration = ref (NONE : {start : int, boundary : int, began : Time.time, cpu : Timer.cpu_timer option} option)
val declaration_evidence_closed = ref false
val declaration_evidence_bytes = ref 0
val edit_replay = ref (NONE : int option, 0 : LargeInt.int)
val saving_time = ref Time.zeroTime
val visits_ref : (string, int) Binarymap.dict ref = ref (Binarymap.mkDict String.compare)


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

fun matches_generation_inputs inputs plumbing =
  case !config_ref of
      SOME config => #generation config = generation inputs plumbing
    | NONE => false

fun require_generation_inputs inputs plumbing message =
  if matches_generation_inputs inputs plumbing then () else raise Fail message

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
              capture_probes = valOf (Bool.fromString (field "capture_probes")),
              declaration_cpu = List.exists (fn line => line = "declaration_cpu=true") lines,
              scan_family = field "scan_family", scan_started = field "scan_started",
              file_hash = field "file", deps_key = field "deps", runtime = field "runtime", source_name_key = field "source_name_key",
              generation = generation (field "inputs") (String.fields (fn c => c = #",") (field "plumbing")),
              action = field "action", attempt = field "attempt", lease = field "lease",
              proof_timeout = field "proof_timeout",
              heavy_tactic_timeout = field "heavy_tactic_timeout",
              declaration_limit = valOf (Int.fromString (field "declaration_limit")),
              replay_until = Int.fromString (field "replay_until"),
              standalone_failed_prefix_depth = Int.fromString (field "standalone_failed_prefix_depth"),
              tactic_spans = List.foldl add_span (Binarymap.mkDict Int.compare)
                (String.tokens (fn c => c = #",") (field "tactic_spans"))}
      end
  in
    abort_parents := NONE;
    declaration := NONE;
    declaration_evidence_closed := false;
    declaration_evidence_bytes := 0;
    edit_replay := (NONE, 0);
    visits_ref := Binarymap.mkDict String.compare;
    config_ref :=
      (case path of
           SOME path => if OS.FileSys.access (path, []) then configure (read path) else NONE
         | NONE => NONE);
    Option.app PolyML.use (OS.Process.getEnv "HOLBUILD_CALL_SETUP")
  end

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

(* The spans, in TEXT, of the unqualified `cheat` identifiers, an `op cheat`
   whole.  A text that opens a structure has none: its `cheat` may not be the
   tactic. *)
fun holes text =
  let
    val toks = tokens text
    fun found previous ((word, a, b) :: rest) =
          (if word = "cheat" then [(case previous of SOME ("op", start) => start | _ => a, b)] else []) @
          found (SOME (word, a)) rest
      | found _ [] = []
  in
    if List.exists (fn (word, _, _) => word = "open") toks then [] else found NONE toks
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
  {kind : string, decl : string, decl_start : int, path : string, each : int list, span : (int * int) option,
   goal_count : int, goal : string, note : string}

fun span_option (SOME span) = span_text span
  | span_option NONE = ""

fun identity ({deps_key, file_hash, runtime, ...} : config)
             ({kind, decl, decl_start, path, span, goal_count, goal, ...} : point) visit =
  HolbuildSha256.string_hex
    (String.concatWith "\n"
       [deps_key, file_hash, kind, decl, Int.toString decl_start, path, span_option span,
        Int.toString visit, Int.toString goal_count, HolbuildSha256.string_hex goal, runtime])

fun handle_line (config : config) family (point : point) visit identity gen state =
  let
    val fields =
      [("theory", Theory.current_theory ()), ("decl", #decl point),
       ("decl_start", Int.toString (#decl_start point)), ("path", #path point),
       ("span", span_option (#span point)), ("visit", Int.toString visit),
       ("kind", #kind point), ("goals", Int.toString (#goal_count point)),
       ("goal", escape (#goal point)),
       ("file", #file_hash config), ("deps", #deps_key config), ("runtime", #runtime config),
       ("family", family), ("point", identity), ("gen", gen), ("state", state), ("note", #note point),
       ("action", #action config), ("attempt", #attempt config)] @
      (if #lease config = "" then [] else [("lease", #lease config)]) @
      (if null (#each point) then []
       else [("each", String.concatWith "," (map Int.toString (#each point)))])
  in
    "holbuild probe-point" ^ String.concat (map (fn (key, value) => "\t" ^ key ^ "=" ^ value) fields) ^ "\n"
  end

fun write_file path text =
  let val out = TextIO.openOut path
  in (HolbuildBoundedOutput.text (out, text); TextIO.closeOut out) end

fun append_file path text =
  let val out = TextIO.openAppend path
  in
    (HolbuildBoundedOutput.text (out, text)
     handle e => ((TextIO.closeOut out handle IO.Io _ => ()); raise e));
    TextIO.closeOut out
  end

fun declaration_row fields =
  if !declaration_evidence_closed then ()
  else
    (Option.app (fn ({points_dir, declaration_limit, ...} : config) =>
       let
         val text = String.concatWith "\t" (fields ()) ^ "\n"
         val bytes = !declaration_evidence_bytes + size text
       in
         if bytes > declaration_limit then declaration_evidence_closed := true
         else (append_file (OS.Path.concat (points_dir, declarations_file)) text;
               declaration_evidence_bytes := bytes)
       end)
       (!config_ref)
     handle IO.Io _ => declaration_evidence_closed := true
          | OS.SysErr _ => declaration_evidence_closed := true)

fun parents () =
  map (fn name => name ^ " " ^ Theory.hash name) (Theory.parents "-")

(* The declaration and failure callbacks run on the script thread. Check
   context identity on either side of the read and again at every use. *)
fun failure_parents () =
  case !abort_parents of
      NONE => parents ()
    | SOME (holbuild_parent_rows, holbuild_current) =>
        if holbuild_current () then holbuild_parent_rows else (abort_parents := NONE; parents ())

fun add_edit_replay start elapsed =
  let val (first, total) = !edit_replay
  in edit_replay := (if isSome first then first else start, total + elapsed) end

fun write_edit_replay () =
  case (!config_ref, !edit_replay) of
      (_, (NONE, 0)) => ()
    | (SOME {points_dir, ...}, (first, elapsed)) =>
        (HolbuildCheckpointSaveRuntime.write_text_atomically (OS.Path.concat (points_dir, "edit-replay-timing"))
           (Int.toString (Option.getOpt (first, ~1)) ^ "\t" ^ LargeInt.toString elapsed ^ "\n")
         handle IO.Io _ => () | OS.SysErr _ => ())
    | _ => ()

fun begin_declaration start boundary =
  let
    val cpu =
      case !config_ref of
          SOME {declaration_cpu = true, ...} => SOME (Timer.startCPUTimer ())
        | _ => NONE
  in
    abort_parents := NONE;
    declaration := SOME {start = start, boundary = boundary, began = Time.now (), cpu = cpu};
    saving_time := Time.zeroTime;
    replay_at (Before start) NONE
  end

fun declaration_cpu_fields NONE = []
  | declaration_cpu_fields (SOME timer) =
      let
        val {nongc, gc} = Timer.checkCPUTimes timer
        val gc_us = Time.toMicroseconds (Time.+ (#usr gc, #sys gc))
        val cpu_us = Time.toMicroseconds (Time.+ (#usr nongc, #sys nongc)) + gc_us
      in
        if 0 <= gc_us andalso gc_us <= cpu_us then
          [LargeInt.toString cpu_us, LargeInt.toString gc_us]
        else []
      end
      handle Time.Time => []

fun finish_declaration finished =
  case !declaration of
      NONE => ()
    | SOME {start, boundary, began, cpu} =>
        let
          val elapsed = LargeInt.max (0, Time.toMicroseconds (Time.now ()) -
            Time.toMicroseconds began - Time.toMicroseconds (!saving_time))
        in
          declaration := NONE;
          (case Option.mapPartial #replay_until (!config_ref) of
               SOME stop =>
                 if boundary <= stop then
                   add_edit_replay (SOME start) elapsed
                 else ()
             | NONE => ());
          declaration_row (fn () => ["declaration", Int.toString start, Int.toString boundary,
                                     LargeInt.toString elapsed, Bool.toString finished] @ declaration_cpu_fields cpu);
          abort_parents := NONE;
          if finished then
            (declaration_row (fn () => "parents" :: Int.toString start :: parents ());
             replay_finished_declaration start)
          else
            let
              val holbuild_captured = ref NONE
              fun read () =
                let
                  val holbuild_current = context_guard ()
                  val holbuild_parent_rows = parents ()
                in
                  if holbuild_current () then holbuild_captured := SOME (holbuild_parent_rows, holbuild_current) else ();
                  "parents" :: Int.toString start :: holbuild_parent_rows
                end
            in
              declaration_row read;
              if !declaration_evidence_closed then () else abort_parents := !holbuild_captured
            end
        end

fun end_declaration () = (abort_parents := NONE; finish_declaration true)
fun abort_declaration () = finish_declaration false

fun finish_declarations_with holbuild_read_parents =
  clear_abort_after (fn () =>
    if not (recording ()) then ()
    else
      (abort_declaration ();
       if !declaration_evidence_closed then ()
       else (declaration_row (fn () => "final-parents" :: holbuild_read_parents ());
             declaration_row (fn () => ["complete"]);
             declaration_evidence_closed := true);
       write_edit_replay ()))

fun finish_declarations () = finish_declarations_with failure_parents

fun load_declarations stage_dir =
  (load stage_dir; OS.Process.atExit finish_declarations)

fun finish_edit_declarations holbuild_write_parents holbuild_mark_script_end =
  (abort_parents := NONE;
   clear_abort_after (fn () =>
     let
       val holbuild_parent_snapshot = parents ()
       val holbuild_read_parents =
         if isSome (!declaration) then parents else fn () => holbuild_parent_snapshot
     in
       holbuild_write_parents holbuild_parent_snapshot;
       holbuild_mark_script_end ();
       finish_declarations_with holbuild_read_parents
     end))
end

fun record_save f =
  if not (Option.isSome (!declaration)) then f ()
  else
    let val t0 = Time.now ()
        fun count () =
          let val took = LargeInt.max (0, Time.toMicroseconds (Time.now ()) - Time.toMicroseconds t0)
          in
            saving_time := Time.+ (!saving_time, Time.fromMicroseconds took)
          end
    in
      (f () before count ()) handle e => (count (); raise e)
    end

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

fun prepare_generation _ _ _ _ _ NONE = (NONE, fn () => ())
  | prepare_generation (config : config) points_dir identity continuation_ok provenance (SOME save) =
  let
    val metadata =
      ["continuation=" ^ Bool.toString (isSome continuation_ok), "proof_timeout=" ^ #proof_timeout config,
       "source_name_key=" ^ #source_name_key config, "heavy_tactic_timeout=" ^ #heavy_tactic_timeout config] @
      (case continuation_ok of SOME ok => ["continuation_ok=" ^ String.toString ok] | NONE => []) @
      map (fn parent => "parent " ^ parent) (Listsort.sort String.compare (parents ())) @ provenance
    val gen = HolbuildSha256.string_hex (String.concatWith "\n" (#generation config :: metadata))
    val base = identity ^ "." ^ gen
    fun persist () =
      if OS.FileSys.access (OS.Path.concat (#generations_dir config, base ^ ".gen"), []) then ()
      else
        let
          val path = OS.Path.concat (points_dir, base ^ ".save")
          val _ = record_save (fn () => save (path, identity ^ "\n"))
          val _ = if HolbuildCheckpointSaveRuntime.file_exists (HolbuildCheckpointSaveRuntime.ok_path path)
                  then () else raise Fail ("no state was saved at " ^ path)
        in
          write_file (OS.Path.concat (points_dir, base ^ ".point"))
            (String.concatWith "\n" metadata ^ "\ncomplete\n")
        end
  in (SOME gen, persist) end

fun record_continuation start prefix_ok metadata save =
  Option.app (fn (config : config) =>
    let val identity = HolbuildSha256.string_hex (String.concatWith "\n"
          ["continuation", #file_hash config, #deps_key config, #runtime config,
           Int.toString start, metadata])
    in
      let val (generation, persist) =
            prepare_generation config (#points_dir config) identity (SOME prefix_ok) [] (SOME save)
      in
        persist ();
        Option.app (fn gen => append_file (OS.Path.concat (#points_dir config, continuations_file))
          (Int.toString start ^ "\t" ^ identity ^ "." ^ gen ^ "\n")) generation
      end
    end) (!config_ref)

val deferred_points = ref (NONE : (string * (unit -> unit)) list ref option)
val first_failure_ready = ref (fn (_ : string) => ())
val scan_capture = ref (NONE : config option)

fun enter_scan () =
  (scan_capture := (if enabled () then !config_ref else NONE); load NONE)

fun scan_points_enabled () = isSome (!scan_capture)

fun record_scan_failure (point : point) {dir, assumed, skipped, save, ready} =
  Option.app (fn (config : config) =>
    let
      val identity = identity config point 1
      val provenance = ["scan=" ^ #attempt config ^ " " ^ #action config ^ " " ^ #file_hash config ^
                        " " ^ #deps_key config ^ " " ^ #runtime config ^ " " ^ #scan_started config] @
        map (fn name => "assumed=" ^ String.toString name) assumed @
        map (fn name => "skipped=" ^ String.toString name) skipped
      val (gen, persist) = prepare_generation config dir identity NONE provenance (SOME save)
    in
      persist ();
      ready (handle_line config (#scan_family config) point 1 identity (valOf gen) "saved")
    end) (!scan_capture)

fun prepare_failure_points capture =
  let
    val points = ref []
    val _ = deferred_points := SOME points
    val _ = (capture () before deferred_points := NONE) handle e => (deferred_points := NONE; raise e)
    val prepared = rev (!points)
  in (String.concat (map #1 prepared), fn () => List.app (fn (_, persist) => persist ()) prepared) end

fun record_point config (point : point) visit selected {save, continuation_ok, state} =
  let
    val save = if not (saves_points ()) orelse (#note point = "nested" andalso not (isSome selected)) then NONE else save
    val identity = identity config point visit
    val (gen, save_state) = prepare_generation config (#points_dir config) identity continuation_ok [] save
    val line = handle_line config (#family config) point visit identity (getOpt (gen, "")) (if isSome gen then "saved" else "none")
    fun persist () =
      (save_state ();
       append_file (OS.Path.concat (#points_dir config, handles_file)) line;
       if isSome gen andalso #kind point = "failed"
       then !first_failure_ready line else ();
       Option.app (fn target => replay_at target (Option.map (fn value => value ()) state)) selected)
  in
    case !deferred_points of
        NONE => persist ()
      | SOME points => points := (line, persist) :: !points
  end

(* The writer inherits the goal before the solver loads any modules. *)
fun save_before start statement_hash ticket =
  let
    val config = valOf (!config_ref)
    val {goals, ...} = valOf (!saved_ref)
    val point = {kind = "before", decl = "", decl_start = start, path = "", each = [], span = NONE,
                 goal_count = length goals, goal = "", note = ""}
    val id = identity config point 1
    val bound = case statement_hash of NONE => id
              | SOME hash => HolbuildSha256.string_hex (id ^ hash)
    fun save (path, ok_text) = HolbuildCheckpointSaveRuntime.save_checkpoint
      {label = "probe_point", default_share = false, path = path, ok_text = ok_text,
       depth = HolbuildRuntime.save_hierarchy_depth ()}
    val points = #points_dir config
    fun failed () = HolbuildCheckpointSaveRuntime.write_text_atomically ticket "" handle _ => ()
    fun save_point persist gen =
      let
        val base = OS.Path.concat (points, bound ^ "." ^ gen)
        fun discard () =
          (HolbuildCheckpointSaveRuntime.discard_checkpoint (base ^ ".save");
           HolbuildCheckpointSaveRuntime.remove_file (base ^ ".point"))
      in
        (persist ();
         HolbuildCheckpointSaveRuntime.write_text_atomically ticket
           (LargeInt.toString (Time.toMicroseconds (Time.now ())) ^ "\n" ^
            handle_line config (#family config) point 1 bound gen "saved"))
        handle Thread.Interrupt => raise Thread.Interrupt
             | _ => (discard (); failed ())
      end
  in
    let val (generation, persist) = prepare_generation config points bound NONE [] (SOME save)
    in Option.app (save_point persist) generation end
    handle Thread.Interrupt => raise Thread.Interrupt | _ => failed ()
  end

fun visit_at decl path span kind =
  case !replay of
      SOME {locations, covered, ...} =>
        (case !locations of
             (target as Visit (start, address, _, wanted)) :: _ =>
               let
                 fun matches (ExactPath (route, expected)) =
                       path = route andalso (expected = "-" orelse expected = span_option span)
                   | matches (SourceSpan (first, last)) =
                       (case span of
                            SOME (a, b) => a = first andalso b <= last andalso
                              not (Option.getOpt (Option.map (fn prefix => String.isPrefix prefix path) (!covered), false))
                          | NONE => false)
               in if start = decl andalso wanted = kind andalso matches address
                  then SOME target else NONE end
           | _ => NONE)
    | NONE => NONE

fun wants_point decl path span kind = isSome (visit_at decl path span kind)

fun replaying_span () =
  case !replay of
      SOME {locations, ...} => (case !locations of Visit (_, SourceSpan _, _, _) :: _ => true | _ => false)
    | NONE => false

fun record live_failure config (point : point) data =
  let
    val span = span_option (#span point)
    val kind = if live_failure then "live failure" else #kind point
    val decl = Int.toString (#decl_start point)
    val visit = next_visit (String.concatWith "\n" [#decl point, decl, #path point, span, kind])
    val selected =
      if #kind point = "failed" andalso not live_failure then NONE
      else
        case (visit_at (#decl_start point) (#path point) (#span point) (#kind point), !replay) of
            (SOME (target as Visit (_, address, n, _)), SOME {serving_visit, covered, ...}) =>
              let
                val seen =
                  case address of
                      ExactPath _ => visit
                    | SourceSpan expected =>
                        if #note point = "nested" then 0
                        else
                          ((* A compound step and its first child can start at the same byte. *)
                           if kind = "step" then covered := SOME (#path point ^ "/") else ();
                           next_visit (String.concatWith "\n" [decl, span_text expected, kind]))
              in if seen = n then (serving_visit := true; SOME target) else NONE end
          | _ => NONE
  in
    if (live_failure orelse #kind point = "step") andalso not (isSome selected) then ()
    else record_point config point visit selected data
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
fun report live_failure point state =
  case !config_ref of
      NONE => ()
    | SOME config =>
        if not (#capture_probes config) then () else
        record live_failure config point state
        handle Interrupt => raise Interrupt
             | e => end_run e

datatype execution_end = Finished | Failed | Retried
val execution_count = ref 0
val failed_execution : int option ref = ref NONE

fun measuring_executions () =
  case !config_ref of SOME {tactic_spans, ...} => Binarymap.numItems tactic_spans > 0 | NONE => false

fun execution_span decl relative =
  Option.map (fn (first, last) =>
    case relative of
        SOME (start, stop) => (first + start, first + stop)
      | NONE => (first, last))
    (Option.mapPartial (fn {tactic_spans, ...} => Binarymap.peek (tactic_spans, decl)) (!config_ref))

fun append_execution text =
  let val {points_dir, ...} = valOf (!config_ref)
  in
    append_file (OS.Path.concat (points_dir, executions_file)) (text ^ "\n")
    handle Interrupt => raise Interrupt | e => end_run e
  end

fun record_execution (first, last) began ended excluded outcome =
  let val index = !execution_count
  in
    (case (Option.mapPartial #replay_until (!config_ref), !declaration) of
         (SOME stop, SOME {boundary, ...}) =>
           (* Whole declarations are counted by finish_declaration. *)
           if last <= stop andalso stop < boundary then
             add_edit_replay NONE (LargeInt.max (0, Time.toMicroseconds ended -
               Time.toMicroseconds began - Time.toMicroseconds excluded))
           else ()
       | _ => ());
    append_execution (String.concatWith "\t"
      ["holbuild proof-execution", Int.toString first, Int.toString last,
       LargeInt.toString (Time.toMicroseconds began),
       LargeInt.toString (Time.toMicroseconds ended),
       LargeInt.toString (Time.toMicroseconds excluded),
       case outcome of Finished => "finished" | Retried => "retried" | Failed => "failed"]);
    execution_count := index + 1;
    failed_execution := (case outcome of Failed => SOME index | _ => NONE)
  end

fun report_failed_execution index =
  append_execution ("holbuild proof-report\t" ^ Int.toString index)

fun discard_executions_since first =
  if first < !execution_count then
    append_execution ("holbuild proof-rollback\t" ^ Int.toString first)
  else ()

(* Set by the proof runtime: reports the point of a hole inside an unsplit
   tactic, given its span and the goal the tactic was applied to. The hole
   then runs the `cheat` in scope at its place, which the script may have
   rebound outside the leaf. *)
val hole_hook : ((int * int) * Abbrev.goal -> unit) ref = ref (fn _ => ())

fun hole span (tactic : Tactical.tactic) : Tactical.tactic = fn g => (!hole_hook (span, g); tactic g)

end;

(* holbuild mcp repair: find the gaps and failing steps of a project's theory
   scripts, search each with the configured background stages, and with
   --write put each found tactic into its script and keep only what a build
   accepts.  The script text stays the source of truth: an edit changes only
   one proof body or one step's span and a rejected write restores it. *)

structure HolbuildMcpRepair =
struct

structure Sup = HolbuildMcpSupervisor
structure Bg = HolbuildMcpBackground
structure Process = HolbuildMcpProcess

exception Error of string

type options =
  {write : bool, closers : string list option, holyhammer : bool,
   attempt_ms : int option, total_ms : int option}

type source_file = {path : string, logical : string, theory : string}

type edit = {file : string, start : int, stop : int, replacement : string}

type result =
  {theory : string, theorem : string, path : string, kind : string,
   status : string, tactic : string option, stage : int option, ms : int,
   file : string, edit : edit option}

fun update_background (bg : HolbuildMcpConfig.background) (opts : options) =
  let
    val closers = case #closers opts of SOME xs => xs | NONE => #closers bg
    val holyhammer = #holyhammer bg orelse #holyhammer opts
    val attempt_ms = case #attempt_ms opts of SOME n => n | NONE => #attempt_ms bg
    val total_ms = case #total_ms opts of SOME n => n | NONE => #total_ms bg
  in
    {enabled = #enabled bg, when_ = #when_ bg, closers = closers,
     project_closers = #project_closers bg, applicable_top = #applicable_top bg,
     holyhammer = holyhammer, provers = #provers bg,
     attempt_ms = attempt_ms, gap_ms = #gap_ms bg, total_ms = total_ms,
     max_workers = #max_workers bg}
  end

fun with_options (c : HolbuildMcpConfig.config) (opts : options) : HolbuildMcpConfig.config =
  {max_workers = #max_workers c, max_total_mb = #max_total_mb c,
   max_heap_mb = #max_heap_mb c, max_rss_mb = #max_rss_mb c,
   max_wall_ms = #max_wall_ms c, max_cpu_ms = #max_cpu_ms c,
   idle_minutes = #idle_minutes c, cgroup_root = #cgroup_root c,
   enabled = #enabled c, tools = #tools c, start_from = #start_from c,
   prefix_cheat_failed = #prefix_cheat_failed c,
   max_output_chars = #max_output_chars c,
   background = update_background (#background c) opts,
   slow = #slow c, sources = #sources c}

fun say line =
  (TextIO.output (TextIO.stdOut, line ^ "\n"); TextIO.flushOut TextIO.stdOut)

fun read_text path =
  let val input = TextIO.openIn path
  in TextIO.inputAll input before TextIO.closeIn input end

fun ms_between t0 t1 =
  Real.round (Time.toReal (Time.- (t1, t0)) * 1000.0)

fun ensure_newline text =
  if text = "" orelse String.isSuffix "\n" text then text else text ^ "\n"

fun indent_of (text, start, stop) =
  let
    val n = size text
    fun count i =
      if i < stop andalso i < n andalso
         let val c = String.sub (text, i) in c = #" " orelse c = #"\t" end
      then count (i + 1) else i - start
  in
    if start < 0 orelse start > stop orelse stop > n then ""
    else String.substring (text, start, count start)
  end

fun theory_of_script (path, text) =
  case HolbuildMcpSessionStart.theory_of_text text of
      SOME name => name
    | NONE =>
        let val base = OS.Path.base path
        in if String.isSuffix ".sml" base
           then String.substring (base, 0, size base - 4)
           else base end

(* The project's source index and roots, without acquiring a toolchain: the
   scripts to repair are the declared theory scripts the build targets name. *)
fun project_index () =
  let
    val project = HolbuildProject.discover ()
    val resolution = HolbuildProject.standard_resolution
    val graph = HolbuildProjectGraph.resolve {project = project, resolution = resolution}
    val scans = HolbuildSourceIndex.prevalidate_graph graph
    val preparation = HolbuildPackagePrepare.prepare graph
    val discovery =
      HolbuildSourceIndex.discover_prepared_with_inventories scans preparation
    val components =
      HolbuildComponentProvider.load HolbuildComponentProvider.LiveProvider
        {preparation = preparation, discovery = discovery}
    val index = HolbuildComponentProvider.sources components
  in
    {project = project, resolution = resolution, index = index}
  end

fun sources_for_targets {project, resolution, index} requested =
  let
    val graph = HolbuildProjectGraph.resolve {project = project, resolution = resolution}
    val has_defaults =
      List.exists HolbuildSourceIndex.package_has_default_targets
        (HolbuildProjectGraph.packages graph)
    val target_names =
      if null requested then
        if has_defaults then HolbuildSourceIndex.default_targets_with resolution index project
        else HolbuildSourceIndex.root_package_targets index project
      else
        HolbuildSourceIndex.expand_group_tokens index
          (HolbuildProject.project_package project)
          (HolbuildSourceIndex.resolve_path_targets index requested)
    fun sources_named logical =
      List.filter
        (fn (s : HolbuildSourceIndex.source) =>
            #logical_name s = logical andalso #kind s = HolbuildSourceIndex.TheoryScript)
        index
    val found = List.concat (map sources_named target_names)
    fun dedup acc [] = rev acc
      | dedup acc (s :: rest) =
          if List.exists (fn (x : HolbuildSourceIndex.source) =>
                            #source_path x = #source_path s) acc
          then dedup acc rest
          else dedup (s :: acc) rest
    val unique = dedup [] found
  in
    if not (null requested) andalso null unique then
      raise Error ("no theory script for target(s): " ^ String.concatWith " " requested)
    else unique
  end

(* --- edits --------------------------------------------------------------- *)

fun leaf_span (file, theorem, path) =
  case (Sup.plan_for {file = file, theorem = theorem} handle _ => NONE) of
      SOME ({tactic_start, steps, ...} : Sup.plan) =>
        let
          val leaves = HolbuildMcpFileStates.flatten {tactic_start = tactic_start, steps = steps}
        in
          case List.find (fn (l : HolbuildMcpFileStates.leaf) => #path l = path) leaves of
              SOME l => SOME (#start l, #stop l)
            | NONE =>
                (case HolbuildMcpFileStates.node_span {tactic_start = tactic_start, steps = steps} path of
                    SOME span => SOME (#start span, #stop span)
                  | NONE => NONE)
        end
    | NONE => NONE

fun valid_span (text, start, stop) =
  start >= 0 andalso stop >= start andalso stop <= size text

fun make_edit (file, text, theorem, path, tactic) =
  let
    val declarations = HolbuildMcpScript.outline text handle _ => []
  in
    case List.find
           (fn ({name, ...} : HolbuildMcpScript.declaration) => name = theorem)
           declarations of
        NONE => NONE
      | SOME ({body = SOME {start, stop, cheat = true}, ...}) =>
          if not (valid_span (text, start, stop)) then NONE
          else
            let
              val indent = indent_of (text, start, stop)
              val replacement = indent ^ ensure_newline tactic
            in
              SOME {file = file, start = start, stop = stop, replacement = replacement}
            end
      | SOME _ =>
          (case leaf_span (file, theorem, path) of
               SOME (start, stop) =>
                 if not (valid_span (text, start, stop)) then NONE
                 else SOME {file = file, start = start, stop = stop, replacement = tactic}
             | NONE => NONE)
  end

fun apply_edits (original, edits) =
  let
    fun insert (x, []) = [x]
      | insert (x, y :: ys) =
          if #start x >= #start y then x :: y :: ys
          else y :: insert (x, ys)
    fun sort_desc [] = []
      | sort_desc (x :: xs) = insert (x, sort_desc xs)
    val sorted = sort_desc edits
    fun overlaps (a, b) =
      #start a < #stop b andalso #start b < #stop a
    fun check [] = ()
      | check [_] = ()
      | check (a :: (rest as (b :: _))) =
          if overlaps (a, b) then raise Error ("overlapping edits in " ^ #file a)
          else check rest
    val _ = check sorted
    fun apply (text, e) =
      if not (valid_span (original, #start e, #stop e)) then
        raise Error ("edit range outside " ^ #file e)
      else
        String.substring (text, 0, #start e) ^ #replacement e ^
        String.substring (text, #stop e, size text - #stop e)
  in
    List.foldl (fn (e, text) => apply (text, e)) original sorted
  end

fun write_file (path, text) =
  let
    val temporary = path ^ ".holrepair-new"
    val out = TextIO.openOut temporary
  in
    ((TextIO.output (out, text); TextIO.closeOut out;
      OS.FileSys.rename {old = temporary, new = path})
     handle e =>
       ((TextIO.closeOut out handle _ => ());
        (OS.FileSys.remove temporary handle _ => ());
        raise e))
  end

(* --- searching ----------------------------------------------------------- *)

fun nth_opt [] _ = NONE
  | nth_opt (x :: xs) i = if i <= 0 then SOME x else nth_opt xs (i - 1)

fun start_of_gap (entry : {theory : string, file : string, text : string,
                           hash : string, gap : Bg.gap}) =
  let
    val gap = #gap entry
    val started = Time.now ()
    fun elapsed () = ms_between started (Time.now ())
    fun open_result ms =
      {theory = #theory entry, theorem = #theorem gap, path = #path gap,
       kind = #kind gap, status = "open", tactic = NONE, stage = NONE, ms = ms,
       file = #file entry, edit = NONE} : result
    fun remaining_ms deadline =
      let val now = Time.now ()
      in if Time.>= (now, deadline) then 0
         else Real.round (Time.toReal (Time.- (deadline, now)) * 1000.0) end
  in
    fn (config, deadline) =>
      let
        val bg = #background config
        val remaining = remaining_ms deadline
      in
        if remaining <= 0 then open_result 0
        else
          let
            val gap_ms = Int.max (1, Int.min (#gap_ms bg, remaining))
            val limits = Bg.worker_limits config
            val (launched, _) =
              (#launch gap) () handle e =>
                let val m = General.exnMessage e
                in (NONE, if m = "" then General.exnName e else m) end
          in
            case launched of
              NONE => open_result (elapsed ())
            | SOME (child, channel) =>
                let
                  fun cleanup () =
                    ((Process.close_channel channel handle _ => ());
                     (Process.stop (child, 1000) handle _ => ()))
                  fun search () =
                    let
                      val plan_request =
                        JSON.OBJECT
                          [("id", JSON.STRING "plan"),
                           ("op", JSON.STRING "run_proof"),
                           ("theorem", JSON.STRING (#theorem gap)),
                           ("statement", JSON.STRING (#statement gap)),
                           ("plan", #plan_json gap)]
                      val plan_answer = Bg.ask_worker (channel, plan_request, limits)
                      val state_ids =
                        if #ok plan_answer
                        then Bg.json_string_list_field "state_ids" (#value plan_answer)
                        else []
                    in
                      case nth_opt state_ids (#state_index gap) of
                          NONE => open_result (elapsed ())
                        | SOME state_id =>
                            let
                              val request =
                                JSON.OBJECT
                                  [("id", JSON.STRING "gap"),
                                   ("op", JSON.STRING "search_gap"),
                                   ("state", JSON.STRING state_id),
                                   ("stages", Bg.stages_json bg),
                                   ("attempt_ms", JSON.INT (IntInf.fromInt (#attempt_ms bg))),
                                   ("gap_ms", JSON.INT (IntInf.fromInt gap_ms))]
                              val answer = Bg.ask_worker (channel, request, limits)
                              val elapsed_ms = elapsed ()
                              val open_ms =
                                case Bg.lookup_json "ms" (#value answer) of
                                    SOME (JSON.INT n) =>
                                      (IntInf.toInt n handle Overflow => elapsed_ms)
                                  | _ => elapsed_ms
                            in
                              if #ok answer then
                                case Bg.lookup_json "found" (#value answer) of
                                    SOME found =>
                                      let val tactic = Bg.json_string_field "tactic" found in
                                        if tactic = "" then open_result open_ms
                                        else
                                          let
                                            val stage_n = Bg.json_int_field "stage" found
                                            val ms_n = Bg.json_int_field "ms" found
                                            val stage =
                                              if stage_n >= 0 then SOME stage_n else NONE
                                            val ms = if ms_n >= 0 then ms_n else elapsed_ms
                                            val edit =
                                              make_edit (#file entry, #text entry,
                                                         #theorem gap, #path gap, tactic)
                                          in
                                            {theory = #theory entry, theorem = #theorem gap,
                                             path = #path gap, kind = #kind gap,
                                             status = "closed", tactic = SOME tactic,
                                             stage = stage, ms = ms, file = #file entry,
                                             edit = edit} : result
                                          end
                                      end
                                  | _ => open_result open_ms
                              else open_result open_ms
                            end
                    end
                in
                  ((search () handle _ => open_result (elapsed ())))
                    before cleanup ()
                end
          end
      end
  end

fun result_line (r : result) =
  let
    fun text NONE = "-"
      | text (SOME s) = s
    fun number NONE = "-"
      | number (SOME n) = Int.toString n
  in
    "repair theory=" ^ #theory r ^ " theorem=" ^ #theorem r ^
    " path=" ^ #path r ^ " status=" ^ #status r ^
    " tactic=" ^ text (#tactic r) ^ " stage=" ^ number (#stage r) ^
    " ms=" ^ Int.toString (#ms r)
  end

(* --- writing and the build verdict -------------------------------------- *)

fun build_passes (root, config, targets) =
  let
    val limits = Bg.worker_limits config
    val job = HolbuildMcpJobs.start
                {project = root, targets = targets, mode = "build",
                 limits = limits, cheat_failures = false}
  in
    case HolbuildMcpJobs.wait (job, #max_wall_ms config) of
        NONE => false
      | SOME _ => HolbuildMcpJobs.state_of job = "proved"
  end

fun write_selection (originals, edits) =
  List.app
    (fn (file, original) =>
       let
         val mine = List.filter (fn (e : edit) => #file e = file) edits
         val text = apply_edits (original, mine)
       in
         write_file (file, text)
       end)
    originals

fun finish_write (root, config, targets, originals, results) =
  let
    val found = List.filter (fn (r : result) => #status r = "closed") results
    val written = length found
    fun edit_of r =
      case #edit r of
          SOME e => e
        | NONE => raise Error ("cannot locate the proof text to replace in " ^ #file r)
    val edits = List.map edit_of found
    val _ =
      if null edits then ()
      else write_selection (originals, edits)
    val (kept, reverted) =
      if null edits then (0, 0)
      else if build_passes (root, config, targets) then (written, 0)
      else
        let
          (* The build rejected the combined writes: check each write alone
             against the build, keeping the ones it accepts and restoring the
             original bytes of every one it rejects. *)
          val _ = write_selection (originals, [])
          val kept_edits = ref ([] : edit list)
          val kept_count = ref 0
          val reverted_count = ref 0
          fun one ({edit = edit_opt, ...} : result) =
            let
              val e = valOf edit_opt
              val trial = (!kept_edits) @ [e]
              val _ = write_selection (originals, trial)
            in
              if build_passes (root, config, targets) then
                (kept_edits := trial; kept_count := !kept_count + 1)
              else
                (reverted_count := !reverted_count + 1;
                 write_selection (originals, !kept_edits))
            end
          val _ = List.app one found
          val _ = write_selection (originals, !kept_edits)
        in
          (!kept_count, !reverted_count)
        end
  in
    say ("repair written=" ^ Int.toString written ^ " kept=" ^
         Int.toString kept ^ " reverted=" ^ Int.toString reverted)
  end

(* --- command ------------------------------------------------------------- *)

fun session_ids () =
  List.map (fn (s : Sup.session) => #id s) (!(Sup.sessions))

fun stop_sessions_not ids =
  let
    val keep = fn (s : Sup.session) =>
      List.exists (fn id => id = #id s) ids
    val doomed = List.filter (fn s => not (keep s)) (!(Sup.sessions))
  in
    List.app Sup.stop_session doomed
  end

fun discover_entries {project, resolution, index} requested =
  let
    val sources =
      sources_for_targets {project = project, resolution = resolution, index = index} requested
    fun entry_for (source : HolbuildSourceIndex.source) =
      let
        val path = Sup.canonical_path (#source_path source)
        val text = read_text path
        val hash = HolbuildHash.string_sha256 text
        val theory = theory_of_script (path, text)
        val previous = session_ids ()
        val gaps =
          Sup.collect_gaps {path = path, text = text, hash = hash, theorems = NONE}
          handle e =>
            let val m = General.exnMessage e
            in raise Error (if m = "" then General.exnName e else m) end
        val _ = stop_sessions_not previous
      in
        List.map (fn gap =>
          {theory = theory, file = path, text = text, hash = hash, gap = gap})
          gaps
      end
  in
    List.concat (map entry_for sources)
  end

fun run {config : HolbuildMcpConfig.config, write : bool, targets : string list} =
  let
    val indexed = project_index ()
    val entries = discover_entries indexed targets
    val total = #total_ms (#background config)
    val deadline = Time.+ (Time.now (), Time.fromMilliseconds (IntInf.fromInt total))
    val results = List.map (fn entry => start_of_gap entry (config, deadline)) entries
    val _ = List.app (fn r => say (result_line r)) results
    val project = #project indexed
  in
    if write then
      let
        val originals =
          List.foldl
            (fn (entry, acc) =>
               if List.exists (fn (p, _) => p = #file entry) acc then acc
               else (#file entry, #text entry) :: acc)
            [] entries
      in
        finish_write (#root project, config, targets, originals, results)
      end
    else ();
    OS.Process.success
  end
  handle Thread.Interrupt => raise Thread.Interrupt
       | e =>
           let val m = General.exnMessage e
           in raise Error (if m = "" then General.exnName e else m) end

end

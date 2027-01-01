structure HolbuildTheoryFailureScan :> sig
  type t
  type source = {source_file : string, source_text : string,
                 boundaries : HolbuildTheoryCheckpoints.boundary list,
                 termination_diagnostics : HolbuildTheoryCheckpoints.termination list,
                 detailed : bool}
  type log_observer = {row_limit : (Position.int -> Position.int -> int) option,
                       ready : {primary_end : Position.int, trailer_start : Position.int} option -> unit}
  val first_scan_failure_log : string -> string
  val reset : string -> unit
  val prepare_points : string -> string
  val create : {stage : string, build_log : string, source : source, seconds : real,
                report_failure : string list -> unit, report_point : string list -> unit,
                install_point : ({index : int, handle_line : string} -> (unit -> unit) -> bool) option,
                retained_log : log_observer option} -> t
  val with_notes : (int -> string -> HolbuildMismatchNotes.note list) -> int ->
    HolbuildStatus.proof_failure -> HolbuildStatus.proof_failure
  val read_proof_failure : source -> string -> HolbuildStatus.proof_failure * LargeInt.int
  val expired : t -> unit -> bool
  val poll : t -> {child_done : bool} -> unit
  val reported : t -> bool
  val failed : t -> bool
  val primary : t -> HolbuildStatus.proof_failure option
  val primary_log : t -> string option
  val clear_points : t -> unit
  val finish_log : t -> {interrupted : unit -> bool, reserved_bytes : unit -> Position.int,
                        refresh : unit -> unit, after_trailer : unit -> unit} -> unit
  val summary : t -> HolbuildStatus.scan_summary option
end =
struct

structure Base = HolbuildBuildExecBase
structure Storage = HolbuildBuildExecCheckpointStorage
structure Path = OS.Path

type source = {source_file : string, source_text : string,
               boundaries : HolbuildTheoryCheckpoints.boundary list,
               termination_diagnostics : HolbuildTheoryCheckpoints.termination list,
               detailed : bool}
type log_observer = {row_limit : (Position.int -> Position.int -> int) option,
                     ready : {primary_end : Position.int, trailer_start : Position.int} option -> unit}
type install = {index : int, handle_line : string} -> (unit -> unit) -> bool
type t = {dir : string, build_log : string, source : source, seconds : real,
          report_failure : string list -> unit, report_point : string list -> unit,
          install_point : install option, retained_log : log_observer option,
          index : int ref, point_index : int ref, rows : HolbuildStatus.proof_failure list ref,
          first : HolbuildStatus.proof_failure option ref, timed_out : bool ref,
          summary : HolbuildStatus.scan_summary option ref}

fun directory stage = Path.concat (stage, "holbuild-failure-scan")
fun first_log dir = Path.concat (dir, "first.log")
fun first_scan_failure_log stage = first_log (directory stage)

fun reset stage =
  let val dir = directory stage
  in Base.remove_tree dir; Base.ensure_dir dir end

fun prepare_points stage =
  let val path = Path.concat (directory stage, "points")
  in Base.ensure_dir path; path end

fun create {stage, build_log, source, seconds, report_failure, report_point, install_point, retained_log} : t =
  {dir = directory stage, build_log = build_log, source = source, seconds = seconds,
   report_failure = report_failure, report_point = report_point,
   install_point = install_point, retained_log = retained_log, index = ref 0,
   point_index = ref 0, rows = ref [], first = ref NONE, timed_out = ref false, summary = ref NONE}

fun running dir = Path.concat (dir, "running")
fun deadline dir = Path.concat (dir, "deadline")
fun stop dir = Path.concat (dir, "stop")

fun expired ({dir, timed_out, ...} : t) () =
  if not (Storage.file_exists (running dir)) then false
  else
    let val at = valOf (LargeInt.fromString (Base.read_text (deadline dir)))
    in
      if Time.toMicroseconds (Time.now ()) < at then false
      else (timed_out := true; true)
    end

fun reported ({index, ...} : t) = !index > 0
fun failed ({dir, ...} : t) =
  Storage.file_exists (running dir) orelse Storage.file_exists (stop dir)
fun primary ({first, ...} : t) = !first
fun primary_log ({dir, ...} : t) =
  let val path = first_log dir
  in if Storage.file_exists path then SOME path else NONE end
fun summary ({summary, ...} : t) = !summary

fun clear_points ({dir, install_point, ...} : t) =
  if isSome install_point then Base.remove_tree (Path.concat (dir, "points")) else ()

fun read_proof_failure ({source_file, source_text, boundaries, termination_diagnostics, detailed} : source) path =
  let
    val lines = HolbuildKVCodec.lines (Base.read_text path)
    val row = hd lines
    val (decl, start, timestamp) =
      case String.fields (fn c => c = #"\t") row of
          _ :: decl :: left :: right :: tactic :: _ :: _ :: at :: _ =>
            let val offset = valOf (Int.fromString decl)
                val step = valOf (Int.fromString left)
                val start =
                  case List.find (fn (b : HolbuildTheoryCheckpoints.boundary) => #theorem_start b = offset) boundaries of
                      SOME b => #offset (HolbuildTheoryDiagnostics.theorem_failure_span source_text b
                                  (valOf (String.fromString tactic)) (step, valOf (Int.fromString right)))
                    | NONE =>
                        (case List.find (fn (t : HolbuildTheoryCheckpoints.termination) =>
                               #definition_start t = offset) termination_diagnostics of
                             SOME t => #tactic_start t + step
                             | NONE => offset)
            in (offset, start, valOf (LargeInt.fromString at)) end
        | _ => raise Base.Error "invalid proof failure report"
    val hol_exception =
      if detailed then
        (case tl lines of
             [] => NONE
           | [line] =>
               (case map (valOf o String.fromString) (String.fields (fn c => c = #"\t") line) of
                    [origin_structure, origin_function, message] =>
                      SOME {origin_structure = origin_structure, origin_function = origin_function, message = message}
                  | _ => raise Base.Error "invalid HOL exception report")
           | _ => raise Base.Error "invalid proof failure report")
      else NONE
    fun line_number offset = HolbuildTheoryDiagnostics.line_number_at source_text offset
    val location = String.concatWith "\t"
      [String.toString source_file, Int.toString (line_number start),
       Int.toString (HolbuildTheoryDiagnostics.column_number_at source_text start)]
  in
    ({row = location ^ "\t" ^ row, declaration_line = if detailed then SOME (line_number decl) else NONE,
      hol_exception = hol_exception, notes = []} : HolbuildStatus.proof_failure, timestamp)
  end

fun with_notes attach index ({row, declaration_line, hol_exception, ...} : HolbuildStatus.proof_failure) =
  {row = row, declaration_line = declaration_line, hol_exception = hol_exception, notes = attach index row}

fun poll_failure ({dir, index, source, seconds, first, build_log, rows, report_failure, ...} : t) child_done =
  let
    val event = Path.concat (dir, Int.toString (!index))
    val pending = event ^ ".pending"
    val path = if child_done andalso not (Storage.file_exists event) then pending else event
  in
    if not (Storage.file_exists path) then ()
    else
      let
        val (record, timestamp) = read_proof_failure source path
        val fields = HolbuildStatus.scan_failure_fields record
        val _ =
          if !index = 0 then
            let
              val {whole, frac} = Real.split seconds
              val budget = Real.toLargeInt IEEEReal.TO_ZERO whole * 1000000 +
                           Real.toLargeInt IEEEReal.TO_ZERO (frac * 1000000.0)
            in
              first := SOME record;
              Base.copy_binary build_log (first_log dir);
              HolbuildFileUtil.write_text_atomic (deadline dir) (LargeInt.toString (timestamp + budget))
            end
          else rows := record :: !rows
        val _ = report_failure fields
      in
        index := !index + 1;
        Base.remove_file pending;
        Base.remove_file event
      end
  end

exception ScanLimit

fun poll_points (scan as {dir, index, point_index, report_point, ...} : t) install child_done =
  let
    fun poll () =
      let
        val point = !point_index
        val marker = Path.concat (dir, Int.toString point ^ ".point")
        fun next () = (point_index := point + 1; poll ())
      in
        if point >= !index then ()
        else if not (Storage.file_exists marker) then
          if child_done orelse point + 1 < !index then next () else ()
        else
          let
            val handle_line = Base.drop_suffix "\n" (Base.read_text marker)
            fun budget () = if point > 0 andalso expired scan () then raise ScanLimit else ()
            val publish = install {index = point, handle_line = handle_line}
            val installed = publish budget
              handle ScanLimit => false | IO.Io _ => false | OS.SysErr _ => false | Base.Error _ => false
            val fields = [HolbuildStatus.json_string_field "handle" handle_line,
                          HolbuildStatus.json_int_field "failure_index" point]
            val _ = if installed then report_point fields else ()
          in Base.remove_file marker; next () end
      end
  in poll () end

fun poll (scan as {install_point, ...} : t) {child_done} =
  (poll_failure scan child_done; Option.app (fn install => poll_points scan install child_done) install_point)

fun finish_log (scan as {dir, first, timed_out, rows, summary, build_log, retained_log, ...} : t)
               {interrupted, reserved_bytes, refresh, after_trailer} =
  if not (failed scan orelse isSome (primary_log scan)) then ()
  else
    let
      val reason =
        if Storage.file_exists (stop dir) then Base.read_text (stop dir)
        else if !timed_out then "limit"
        else if interrupted () then "interrupted"
        else "ml_error"
      val trailer_start = Storage.file_size build_log
      val primary_bytes = Storage.file_size (first_log dir)
      fun diagnostic_bytes () =
        let
          val path = Path.concat (dir, "diagnostic-start")
          val start = if Storage.file_exists path then Position.fromString (Base.read_text path) else NONE
        in case start of
               SOME offset => if offset >= 0 andalso offset <= primary_bytes then primary_bytes - offset else primary_bytes
             | NONE => primary_bytes
        end
      val failures =
        if HolbuildStatus.collect_failure_notes () then
          let
            val attach = HolbuildMismatchNotes.read (Path.concat (dir, "scan-hints"))
            fun add (row, (index, acc)) = (index - 1, with_notes attach index row :: acc)
          in
            first := Option.map (with_notes attach 0) (!first);
            #2 (List.foldl add (length (!rows), []) (!rows))
          end
        else rev (!rows)
      val retained = if failed scan then
        let val report = {reason = reason, failures = failures, omitted = 0}
        in SOME (case Option.mapPartial #row_limit retained_log of
                     NONE => report
                   | SOME limit => HolbuildStatus.limit_scan_summary (limit (diagnostic_bytes ()) (reserved_bytes ())) report)
        end else NONE
      val out = TextIO.openAppend build_log
    in
      summary := retained;
      (HolbuildBoundedOutput.text (out, "\n" ^ HolbuildStatus.scan_log_text primary_bytes retained) before TextIO.closeOut out)
        handle e => (TextIO.closeOut out handle _ => (); raise e);
      Option.app (fn {ready, ...} => ready (SOME
        {primary_end = if isSome retained then primary_bytes else trailer_start, trailer_start = trailer_start})) retained_log;
      refresh ();
      after_trailer ()
    end

end

structure HolbuildBuildExecBase =
struct

structure Path = OS.Path
structure FS = OS.FileSys
structure KV = HolbuildKVCodec

exception Error of string
exception ErrorWithDebugArtifacts of string * HolbuildStatus.debug_artifacts
exception RetryInvalidCheckpoint

(* Run before a theory child starts from a fresh preload, not from a
   checkpoint: a worker's light action installs its dependencies then
   (exec_action, build_light). *)
val before_fresh_preload = ref (fn () => ())
(* Run with the child's build log once it passed, before its outputs are
   checked or installed in the root: a worker's light action reruns if HOL
   found no file it asked for, and installs its dependencies otherwise,
   which empties the action's own output stem (exec_action, build_light). *)
val after_child_passed = ref (fn (_ : string) => ())
(* Whether a theory child writes, on a line of its own, each load that found
   no file, a quiet one too: a worker's light action reruns on what its log
   names (exec_action, build_light; missing_loads_line). *)
val report_missing_loads = ref false
val report_missing_loads_env = "HOLBUILD_REPORT_MISSING_LOADS"

(* How HOL says a load or use found no file (tools-poly/poly/poly-init2.ML),
   before the path it was given. *)
val missing_file_messages = ["Cannot find file ", "Use: non-existent file "]

fun normalize_path path = Path.mkCanonical path handle Path.InvalidArc => path

fun warn msg = HolbuildStatus.message_stderr ("holbuild: warning: " ^ msg ^ "\n")

fun detail_time_phase name f =
  if HolbuildToolchain.timing_detail_at 1 then HolbuildToolchain.time_phase name f
  else f ()

val has_suffix = HolbuildFileUtil.has_suffix

val ensure_dir = HolbuildFileUtil.ensure_dir
val ensure_parent = HolbuildFileUtil.ensure_parent

fun temp_near path =
  HolbuildTempPath.near path ".tmp"

val remove_file = HolbuildFileUtil.remove_file
val rename_replace = HolbuildFileUtil.rename_replace

val remove_tree = HolbuildRemoveTree.remove

fun remove_trees paths = List.app remove_tree paths

fun copy_binary src dst =
  let
    val input = BinIO.openIn src
      handle e => raise Error ("could not read " ^ src ^ ": " ^ General.exnMessage e)
    val _ = ensure_parent dst
    val tmp = temp_near dst
    val output = BinIO.openOut tmp
      handle e => (BinIO.closeIn input; raise Error ("could not write " ^ dst ^ ": " ^ General.exnMessage e))
    fun close_input () = BinIO.closeIn input handle _ => ()
    fun close_output () = BinIO.closeOut output handle _ => ()
    fun loop () =
      let val chunk = BinIO.inputN(input, 65536)
      in
        if Word8Vector.length chunk = 0 then ()
        else (BinIO.output(output, chunk); loop ())
      end
  in
    (loop ();
     BinIO.closeIn input;
     BinIO.closeOut output;
     rename_replace {old = tmp, new = dst})
    handle e => (close_input (); close_output (); remove_file tmp; raise e)
  end

(* Shared cache blobs still cross the filesystem backend's copying boundary. *)
fun link_or_copy_file src dst =
  (ensure_parent dst;
   remove_file dst;
   if HolbuildActionSandbox.active () then copy_binary src dst
   else Posix.FileSys.link {old = src, new = dst}
   handle OS.SysErr _ => copy_binary src dst)

val read_text = HolbuildFileUtil.read_text

(* Doubling keeps the total copied prefix length linear. *)
fun read_prefix enough path =
  let
    val input = TextIO.openIn path
    fun loop text =
      case TextIO.inputN (input, Int.max (65536, size text)) of
          "" => text
        | chunk =>
            let val text = text ^ chunk
            in if enough text then text else loop text end
  in loop "" before TextIO.closeIn input
     handle e => (TextIO.closeIn input; raise e)
  end

fun write_text path text =
  (ensure_parent path; HolbuildFileUtil.write_text_atomic path text)
  handle e => raise Error ("could not write " ^ path ^ ": " ^ General.exnMessage e)

fun replace_all needle replacement text =
  let
    val needle_len = size needle
    fun loop rest pieces =
      let val (prefix, suffix) = Substring.position needle rest
      in
        if Substring.isEmpty suffix then
          if null pieces then text else Substring.concat (rev (rest :: pieces))
        else
          loop (Substring.triml needle_len suffix)
               (Substring.full replacement :: prefix :: pieces)
      end
  in
    if needle = "" then text else loop (Substring.full text) []
  end

fun rewrite_all replacements text =
  List.foldl (fn ((old_text, new_text), current) => replace_all old_text new_text current)
             text replacements

fun copy_rewriting_path {src, dst, replacements} =
  write_text dst (rewrite_all replacements (read_text src))

fun source_file node = #source_path (HolbuildBuildPlan.source_of node)
fun source_artifacts node = #artifacts (HolbuildBuildPlan.source_of node)
fun source_policy node = #policy (HolbuildBuildPlan.source_of node)
fun source_extra_output_declarations plan node = #extra_outputs (HolbuildBuildPlan.dependencies plan node)
fun source_extra_output_paths plan node =
  map (HolbuildBuildPlan.extra_output_path node) (source_extra_output_declarations plan node)
fun staged_extra_output_path stage declaration = normalize_path (Path.concat(stage, declaration))

fun existing_extra_output_hash path =
  if HolbuildCache.is_regular_entry path then
    (SOME (HolbuildHash.file_sha256 path) handle IO.Io _ => NONE | OS.SysErr _ => NONE)
  else NONE

fun logical_name node = HolbuildBuildPlan.logical_name node
fun package node = HolbuildBuildPlan.package node

fun status_identity node : HolbuildStatus.node_identity =
  {key = HolbuildBuildPlan.key node, label = logical_name node, source_path = source_file node}
fun cache_enabled node = HolbuildProject.action_cache_enabled (source_policy node)
fun always_reexecute node = HolbuildProject.action_always_reexecute (source_policy node)
fun impure node = HolbuildProject.action_impure (source_policy node)

fun one_with_suffix suffix paths =
  case List.filter (has_suffix suffix) paths of
      [path] => path
    | [] => raise Error ("missing expected " ^ suffix ^ " output")
    | _ => raise Error ("multiple " ^ suffix ^ " outputs")

val manifest_text = KV.render

fun write_manifest path lines = write_text path (manifest_text lines)

fun hfs_remapped_path path = Path.concat(Path.concat(Path.dir path, ".hol/objs"), Path.file path)

fun write_object_manifest path lines =
  (write_manifest path lines;
   write_manifest (hfs_remapped_path path) lines)

(* The .hol/objs copy of PATH, a file a hydrate installs in the action root.
   A theory action's child writes only its write dirs, so the copy can be a
   link; a run action's child may write the whole root, so it gets a copy. *)
fun place_root_object path =
  let val dst = hfs_remapped_path path
  in
    if Option.isSome (!HolbuildActionSandbox.action_write_dirs) then
      (ensure_parent dst;
       remove_file dst;
       Posix.FileSys.link {old = path, new = dst}
       handle OS.SysErr _ => copy_binary path dst)
    else link_or_copy_file path dst
  end

fun write_root_object_manifest path lines =
  (write_manifest path lines;
   place_root_object path)

val runtime_line = HolbuildToolchain.runtime_line

fun drop_suffix suffix path =
  if has_suffix suffix path then String.substring(path, 0, size path - size suffix)
  else raise Error ("expected suffix " ^ suffix ^ " in " ^ path)

fun source_load_stem ({kind, logical_name, artifacts, ...} : HolbuildSourceIndex.source) =
  let val objects = #objects artifacts
  in
    case kind of
        HolbuildSourceIndex.TheoryScript =>
          drop_suffix ".uo" (one_with_suffix (logical_name ^ ".uo") objects)
      | HolbuildSourceIndex.Sml => drop_suffix ".uo" (one_with_suffix ".uo" objects)
      | HolbuildSourceIndex.Sig => drop_suffix ".ui" (one_with_suffix ".ui" objects)
  end

val load_stem = source_load_stem o HolbuildBuildPlan.source_of

(* Keep the first occurrence in load order. *)
fun unique_by key values =
  let
    fun add (value, (seen, acc)) =
      let val k = key value
      in
        if Binaryset.member (seen, k) then (seen, acc)
        else (Binaryset.add (seen, k), value :: acc)
      end
  in
    rev (#2 (List.foldl add (Binaryset.empty String.compare, []) values))
  end

fun unique_strings values = unique_by (fn value => value) values

fun load_project_line dep = "HolbuildRuntime.load " ^ HolbuildToolchain.sml_string dep ^ ";"

datatype theory_load =
    LoadTheory of string   (* a HOL theory, by name *)
  | LoadLibrary of string  (* a HOL library, by name *)
  | LoadObject of string   (* a project theory or library: its object stem in the action root *)

(* Preload objects and outputs are relative to the action root. Inputs are
   staged at `path` relative to the stage root, from the file at `from`.
   Extra outputs are relative to `script_dir`, which is empty for an external
   script. Diagnostics name `source_file`. `inputs_key` keys checkpoints. *)
type theory_action =
  {input_key : string,
   deps_key : string,
   inputs_key : string option,
   package : string,
   logical : string,
   relative_path : string,
   source_file : string,
   source_name : string,
   script_dir : string,
   inputs : {path : string, from : string} list,
   loads : theory_load list,
   outputs : {sig_path : string, sml_path : string, data_path : string},
   extra_outputs : string list}

fun in_root root path = if Path.isAbsolute path then path else Path.concat(root, path)

fun root_relative root path =
  let
    val prefix = if has_suffix "/" root then root else root ^ "/"
    val rel = if String.isPrefix prefix path then String.extract(path, size prefix, NONE) else ""
  in
    if rel <> "" andalso in_root root rel = path then rel
    else raise Error ("internal error: " ^ path ^ " is not under the action root " ^ root)
  end

fun theory_load_line _ (LoadTheory name) = load_project_line name
  | theory_load_line _ (LoadLibrary name) = load_project_line name
  | theory_load_line root (LoadObject stem) = load_project_line (in_root root stem)

fun checkpoint_ok_path path = HolbuildCheckpointStore.ok_path path

(* The file a marked build's host writes in the script's stage directory, and
   the lines of a build log that are probe-point handles (both are
   probe_points_runtime.sml's). *)
val probe_config_file = ".holbuild/probe-points"
val probe_handles_file = "handles"
val probe_failed_file = "failed"
val probe_handle_prefix = "holbuild probe-point\t"

(* The most bytes of handles one theory's build may report: its log, which a
   worker cuts to the head and the last 48 MiB of it, ends with them. *)
val probe_handles_limit = 32 * 1024 * 1024

(* Whether this build prints the handles it finds in worker logs: a marked one. *)
val show_probe_handles = ref false

(* A required log of a marked target that could not be fetched. *)
exception MarkedLog of string

(* The attempt a worker's action runs as, which its handles name; a local
   build has none and gives each theory's build its own. *)
val probe_attempt = ref (NONE : string option)

(* Whether storing a marked action's states or handles failed: the host's
   failure, whatever the child's status. *)
val probe_storage_failed = ref false
fun probe_attempt_id () = getOpt (!probe_attempt, HolbuildTempPath.new_token ())

(* The device and inode of a regular file, from its status. *)
fun stat_identity st =
  if Posix.FileSys.ST.isReg st
  then SOME (SysWord.toString (Posix.FileSys.devToWord (Posix.FileSys.ST.dev st)) ^ "." ^
             SysWord.toString (Posix.FileSys.inoToWord (Posix.FileSys.ST.ino st)))
  else NONE

(* The device and inode of the regular file at PATH, none for a link or another entry. *)
fun file_identity path = stat_identity (Posix.FileSys.lstat path) handle OS.SysErr _ => NONE

(* PATH opened once, without waiting for a writer, and the device and inode of
   the opened file, which must be a regular file: a pipe or another file put
   at the path meanwhile is neither waited on nor read.  Raises Error with
   WHAT otherwise. *)
fun open_regular path what =
  let
    val fd =
      Posix.FileSys.openf (path, Posix.FileSys.O_RDONLY, Posix.FileSys.O.nonblock)
      handle OS.SysErr _ => raise Error what
    val identity =
      case stat_identity (Posix.FileSys.fstat fd) of
          SOME identity => identity
        | NONE => (Posix.IO.close fd; raise Error what)
  in
    (TextIO.mkInstream (TextIO.StreamIO.mkInstream (Posix.IO.mkTextReader {fd = fd, name = path, initBlkMode = true}, "")),
     identity)
  end

(* The handles file a script's build left at PATH, read only if it is a
   regular file and no larger than the limit, so that neither a pipe nor a
   huge file costs the host more than the limit. *)
fun read_probe_handles path =
  let
    val too_big = Error ("the probe points of a theory are over the limit of " ^
                         Int.toString probe_handles_limit ^ " bytes of handles")
    fun loop input pieces total =
      if total = probe_handles_limit
      then (case TextIO.inputN (input, 1) of "" => String.concat (rev pieces) | _ => raise too_big)
      else
        case TextIO.inputN (input, Int.min (65536, probe_handles_limit - total)) of
            "" => String.concat (rev pieces)
          | piece => loop input (piece :: pieces) (total + size piece)
    val what = "the probe handles file is not a regular file"
    val (input, opened) = open_regular path what
    val () = if file_identity path = SOME opened then () else (TextIO.closeIn input; raise Error what)
  in
    loop input [] 0 before TextIO.closeIn input
    handle e => ((TextIO.closeIn input handle _ => ()); raise e)
  end

fun probe_handles log =
  List.filter (String.isPrefix probe_handle_prefix) (String.fields (fn c => c = #"\n") log)

(* The handles file's lines: the runtime writes nothing else to it. *)
fun probe_handles_of_file text =
  let
    val lines = String.fields (fn c => c = #"\n") text
    val lines = if List.last lines = "" then List.take (lines, length lines - 1) else lines
  in
    if List.all (String.isPrefix probe_handle_prefix) lines then lines
    else raise Error "the probe handles file holds a line that is no handle"
  end

(* Whether anything, a dangling link included, is at PATH. *)
fun path_present path = (ignore (Posix.FileSys.lstat path); true) handle OS.SysErr _ => false

fun probe_handle_field name line =
  case List.find (String.isPrefix (name ^ "=")) (String.fields (fn c => c = #"\t") line) of
      SOME field => String.extract (field, size name + 1, NONE)
    | NONE => ""

(* The fields of a handle, in the order the runtime writes them
   (probe_points_runtime.sml's handle_line). *)
val probe_handle_names =
  ["theory", "decl", "decl_start", "path", "span", "visit", "kind", "goals", "goal", "file", "deps", "runtime",
   "family", "point", "gen", "state", "note", "action", "attempt"]

(* Whether two of HANDLES are the one point. *)
fun has_duplicate_points handles =
  let
    fun add (line, (seen, duplicate)) =
      let val point = probe_handle_field "point" line
      in (Redblackmap.insert (seen, point, ()), duplicate orelse Option.isSome (Redblackmap.peek (seen, point))) end
  in #2 (List.foldl add (Redblackmap.mkDict String.compare, false) handles) end

(* Whether LINE, a handle a script's build left, is one this build's runtime
   could have written: the runtime's fields in its order, those this attempt
   configured (EXPECTED: its family, file, dependencies, runtime, action and
   attempt) with their values, a declaration and span inside a source of SOURCE_SIZE bytes (a span inside the tactic text TACTIC_LENGTH gives for a theorem, by name and start), SHA-256 digests as point and generation names
   and a state that is saved or none. *)
fun valid_probe_handle expected source_size tactic_length line =
  let
    (* A number as Int.toString writes it. *)
    fun number text =
      case Int.fromString text handle Overflow => NONE of
          SOME n => if Int.toString n = text andalso n >= 0 then SOME n else NONE
        | NONE => NONE
    fun digits text = Option.isSome (number text)
    fun member name names = List.exists (fn n => n = name) names
    fun span text =
      text = "" orelse
      (case String.fields (fn c => c = #"-") text of
           [a, b] => (case (number a, number b) of (SOME a, SOME b) => a < b | _ => false)
         | _ => false)
    fun value name = probe_handle_field name line
    val fields = tl (String.fields (fn c => c = #"\t") line)
    (* The point's name is the digest of the fields that identify it, as the
       runtime makes it, the goal being the text its handle escapes. *)
    fun unescaped chars =
      case chars of
          #"\\" :: #"n" :: rest => #"\n" :: unescaped rest
        | #"\\" :: #"t" :: rest => #"\t" :: unescaped rest
        | #"\\" :: #"r" :: rest => #"\r" :: unescaped rest
        | #"\\" :: #"\\" :: rest => #"\\" :: unescaped rest
        | c :: rest => c :: unescaped rest
        | [] => []
    (* The goal as HolbuildProbePoints.escape writes it. *)
    fun well_escaped chars =
      case chars of
          [] => true
        | #"\\" :: c :: rest => List.exists (fn e => e = c) [#"n", #"t", #"r", #"\\"] andalso well_escaped rest
        | #"\\" :: [] => false
        | #"\r" :: _ => false
        | _ :: rest => well_escaped rest
    val point_identity =
      HolbuildSha256.string_hex
        (String.concatWith "\n"
           [value "deps", value "file", value "kind", value "decl", value "decl_start", value "path", value "span",
            value "visit", value "goals",
            HolbuildSha256.string_hex (String.implode (unescaped (String.explode (value "goal")))), value "runtime"])
    (* A proof path, as the proof walker makes it: a step, then alternately
       what a combinator adds (an each, case, alternative or repeat with its
       number, a select or a try) and a step in it, from the root, ending in
       a step. *)
    fun component text =
      case String.fields (fn c => c = #":") text of
          [name] => if member name ["select", "try"] then SOME false else NONE
        | [name, n] =>
            (case number n of
                 SOME n =>
                   if name = "step" then SOME true
                   else if member name ["each", "repeat"] orelse (member name ["case", "alternative"] andalso n >= 1)
                   then SOME false else NONE
               | NONE => NONE)
        | _ => NONE
    fun alternating step kinds =
      case kinds of
          [] => true
        | kind :: rest => kind = step andalso alternating (not step) rest
    fun proof_path path =
      let val kinds = map component (String.fields (fn c => c = #"/") path)
      in List.all Option.isSome kinds andalso alternating true (map valOf kinds) andalso length kinds mod 2 = 1 end
    val saved = value "state" = "saved"
    val spanned = value "span" <> ""
    (* The points the runtime reports, with the note, state and span each
       kind has: a failed step is always saved and has its span, a step-level hole is saved, a nested hole has one
       goal and no state; every hole has its span. *)
    val point_shape =
      case (value "kind", value "note") of
          ("failed", "") => saved andalso spanned
        | ("failed", "outer-combinator") => saved andalso spanned
        | ("failed", "after-failure") => saved andalso spanned
        | ("failed", "construction") => saved andalso spanned
        | ("hole", "") => saved andalso spanned andalso value "goals" <> "0"
        | ("hole", "nested") => not saved andalso spanned andalso value "goals" = "1"
        | _ => false
  in
    List.all (CharVector.exists (fn c => c = #"=")) fields andalso
    map (fn field => hd (String.fields (fn c => c = #"=") field)) fields = probe_handle_names andalso
    List.all (fn (name, expected) => value name = expected) expected andalso
    value "point" = point_identity andalso HolbuildHash.valid_sha256 (value "gen") andalso
    proof_path (value "path") andalso well_escaped (String.explode (value "goal")) andalso
    length (unescaped (String.explode (value "goal"))) <= 65536 andalso
    (saved orelse value "state" = "none") andalso point_shape andalso
    digits (value "decl_start") andalso digits (value "goals") andalso
    (case number (value "decl_start") of SOME start => start <= source_size | NONE => false) andalso
    (case String.fields (fn c => c = #"-") (value "span") of
         [_, b] => (case (number (value "decl_start"), number b) of
                        (SOME start, SOME stop) =>
                          (case tactic_length (value "decl") start of
                               SOME length => stop <= length
                             | NONE => start + stop <= source_size)
                      | _ => false)
       | _ => true) andalso
    (case number (value "visit") of SOME visit => visit >= 1 | NONE => false) andalso
    span (value "span")
  end

(* The block the host writes at the end of a marked action's log, always, even
   with no handle: the marker line, the handles it stored, the end line.  A
   client takes handles only from the last complete block. *)
val probe_block_marker = "holbuild probe-points:"
val probe_block_end = "holbuild probe-points-end"

fun probe_block handles =
  String.concat (map (fn line => "\n" ^ line) (probe_block_marker :: handles @ [probe_block_end]))

fun probe_handle_block log =
  let
    fun step (line, (open_block, done)) =
      if line = probe_block_marker then (SOME [], done)
      else if line = probe_block_end then (NONE, case open_block of SOME block => SOME (rev block) | NONE => done)
      else
        (case open_block of
             SOME block => if String.isPrefix probe_handle_prefix line then (SOME (line :: block), done) else (NONE, done)
           | NONE => (open_block, done))
  in
    #2 (List.foldl step (NONE, NONE) (String.fields (fn c => c = #"\n") log))
  end

(* Text from a script or a failure message, where no line may look like a
   marker or a handle. *)
fun neutralize_probe_lines text =
  String.concatWith "\n"
    (map (fn line => if String.isPrefix "holbuild probe-point" line then " " ^ line else line)
         (String.fields (fn c => c = #"\n") text))

(* A marked build prints its handles itself, so a log it echoes carries none
   of the host's marker, handle or end lines, and a child's output echoed
   while it runs no line that looks like one. *)
fun echoed_log text =
  if not (!show_probe_handles) then text
  else String.concatWith "\n"
    (List.filter (fn line => not (String.isPrefix "holbuild probe-point" line))
                 (String.fields (fn c => c = #"\n") text))

fun echoed_child_output text =
  if !show_probe_handles then neutralize_probe_lines text else text


(* The marked builds' logs, each with the identity of the file the host
   created for its child's output before the child started, which the
   child's output then went to.  A marked log with no such file is
   as wrong as one replaced. *)
val marked_logs : (string * string option) list ref = ref []
val marked_logs_lock = Mutex.mutex ()

fun with_marked_logs f =
  (Mutex.lock marked_logs_lock; (f () before Mutex.unlock marked_logs_lock)
   handle e => (Mutex.unlock marked_logs_lock; raise e))

(* The logs the host rejected, with the reason: a rejected log is never
   copied again, so that nothing is stored or printed for its run. *)
val rejected_logs : (string * string) list ref = ref []

(* The logs the host copied, with the size of the copy: a log copied again
   with that size is as it was left. *)
val neutralized_logs : (string * Position.int) list ref = ref []

fun set_marked_log path identity =
  with_marked_logs (fn () =>
    (rejected_logs := List.filter (fn (p, _) => p <> path) (!rejected_logs);
     neutralized_logs := List.filter (fn (p, _) => p <> path) (!neutralized_logs);
     marked_logs := (path, identity) :: List.filter (fn (p, _) => p <> path) (!marked_logs)))

fun mark_child_log path = set_marked_log path NONE

fun create_child_log path =
  (TextIO.closeOut (TextIO.openOut path);
   with_marked_logs (fn () =>
     marked_logs := map (fn (p, id) => if p = path then (p, file_identity path) else (p, id)) (!marked_logs)))

fun probe_log_rejected path =
  with_marked_logs (fn () => List.exists (fn (p, _) => p = path) (!rejected_logs))

(* DST holds a copy of the log at SRC: it is rejected when SRC is. *)
fun copy_probe_rejection src dst =
  with_marked_logs (fn () =>
    let val rest = List.filter (fn (p, _) => p <> dst) (!rejected_logs)
    in
      rejected_logs :=
        (case List.find (fn (p, _) => p = src) rest of
             SOME (_, reason) => (dst, reason) :: rest
           | NONE => rest)
    end)

(* Whether the child that writes the marked log at PATH was started. *)
fun child_log_created path =
  with_marked_logs (fn () => case List.find (fn (p, _) => p = path) (!marked_logs) of SOME (_, SOME _) => true | _ => false)

(* What replaces a log the host rejected, which may hold a script's own block
   of handles. *)
fun reject_probe_log path reason =
  (with_marked_logs (fn () => rejected_logs := (path, reason) :: List.filter (fn (p, _) => p <> path) (!rejected_logs));
   (let
      val dir = OS.Path.dir path
      val mode = Posix.FileSys.ST.mode (Posix.FileSys.stat dir)
    in Posix.FileSys.chmod (dir, Posix.FileSys.S.flags [mode, Posix.FileSys.S.irwxu]) end
    handle _ => ());
   HolbuildRemoveTree.remove path; write_text path ("holbuild: the build log was rejected: " ^ reason ^ "\n"))
  handle _ => ()

(* The marked log at PATH, replaced by the host's own copy made through a
   temporary file the script cannot name, so that the script's own lines can
   not be mistaken for the block the host writes after them.  It must be the
   regular file the host created for the child's output (a script that
   removed it, or replaced it with another file, fails the build): opened
   once, without waiting for a writer, and the opened file's device and
   inode compared, so that a pipe or another file put in its place is
   neither waited on nor copied.  An unmarked log is left alone. *)
fun neutralize_probe_log path =
  (case with_marked_logs (fn () => (List.find (fn (p, _) => p = path) (!rejected_logs), List.find (fn (p, _) => p = path) (!marked_logs))) of
      (SOME (_, reason), _) => raise Error reason
    | (NONE, NONE) => ()
    | (NONE, SOME (_, registered)) =>
        (let
          val (input, opened) = open_regular path "the build log is not the regular file of the build"
          val size = Posix.FileSys.ST.size (Posix.FileSys.stat path) handle _ => ~1
          val copied_before =
            with_marked_logs (fn () => List.exists (fn (p, s) => p = path andalso s = size) (!neutralized_logs))
          val () =
            (case registered of
                 NONE => raise Error "the build log was not created for the build"
               | SOME created =>
                   if opened = created then () else raise Error "the build log is not the file the build wrote to")
            handle e => (TextIO.closeIn input; raise e)
          val tmp = temp_near path
          fun copy output =
            case TextIO.inputLine input of
                NONE => ()
              | SOME line => (HolbuildBoundedOutput.text (output, neutralize_probe_lines line); copy output)
          fun copied () =
            let val output = TextIO.openOut tmp
            in
              (copy output handle e => (TextIO.closeOut output handle _ => (); raise e));
              TextIO.closeOut output;
              OS.FileSys.rename {old = tmp, new = path}
            end
        in
          if copied_before then TextIO.closeIn input
          else
          (((copied () before TextIO.closeIn input)
           handle e => ((TextIO.closeIn input handle _ => ()); (remove_file tmp handle _ => ()); raise e));
           set_marked_log path (file_identity path);
           with_marked_logs (fn () =>
             neutralized_logs := (path, Posix.FileSys.ST.size (Posix.FileSys.stat path)) :: !neutralized_logs))
        end
         handle Thread.Interrupt => raise Thread.Interrupt
              | e =>
                  let val reason = case e of Error reason => reason | _ => General.exnMessage e
                  in
                    probe_storage_failed := true;
                    reject_probe_log path reason;
                    raise Error reason
                  end))
  handle Error reason => raise Error reason
       | Thread.Interrupt => raise Thread.Interrupt
       | e => raise Error (General.exnMessage e)

fun remove_checkpoint path = HolbuildCheckpointStore.remove_checkpoint path

fun checkpoint_ok_text kind fields = HolbuildCheckpointStore.ok_text kind fields

fun checkpoint_save_runtime_line () =
  "HolbuildRuntime.use " ^
  HolbuildToolchain.sml_string
    (Path.concat(HolbuildRuntimePaths.runtime_root (), "sml/checkpoint_save_runtime.sml")) ^ ";"

(* PolyML.SaveState.showModuleDependencies, where holbuild's own Poly/ML
   has it, looked up by name so that holbuild builds on any Poly/ML.  A
   Poly/ML without it can't read a state saved with modules, not even its
   parent, so then the toolchain's, which may have it, saves none
   (save_deps_heap_expr). *)
val show_module_dependencies : (string -> (string * string) list) option =
  let
    fun contents s = PolyML.NameSpace.Structures.contents s
    val save_state =
      Option.mapPartial (fn polyml => #lookupStruct (contents polyml) "SaveState")
                        (#lookupStruct PolyML.globalNameSpace "PolyML")
  in
    Option.map RunCall.unsafeCast
      (Option.mapPartial (PolyML.CodeTree.evalue o PolyML.NameSpace.Values.code)
         (Option.mapPartial (fn s => #lookupVal (contents s) "showModuleDependencies") save_state))
  end

val module_heaps_read = Option.isSome show_module_dependencies

(* PolyML child heaps remember their parent-chain filenames. The shared runtime
   helper saves checkpoints directly to the final .save path and publishes .ok
   metadata last via an atomic .ok.tmp rename. *)
fun save_deps_heap_expr {label, output, ok_text} =
  String.concat
    ["HolbuildCheckpointSaveRuntime.save_deps_checkpoint {label = ",
     HolbuildToolchain.sml_string label,
     ", path = ", HolbuildToolchain.sml_string output,
     ", ok_text = ", HolbuildToolchain.sml_string ok_text,
     ", depth = HolbuildRuntime.save_hierarchy_depth ()",
     ", modules = ", Bool.toString module_heaps_read, "}"]

fun direct_external_loads plan node =
  unique_strings
    (HolbuildBuildPlan.direct_external_theories plan node @
     HolbuildBuildPlan.direct_external_libs plan node)

(* An action `deps` entry orders builds but must not itself be loaded into the
   HOL session: loading it causes HOL to export the dependency as a theory
   parent.  Only source-discovered loads/mentions and explicit action `loads`
   belong in the preload heap. *)
fun project_preload_deps plan node =
  let
    val source = HolbuildBuildPlan.source_of node
    val deps = HolbuildBuildPlan.dependencies plan node
    val load_names =
      unique_strings
        (#loads deps @ #holdep_mentions deps @
         HolbuildProject.action_loads (#policy source))
    fun signature_companion dep =
      #kind source = HolbuildSourceIndex.Sml andalso
      #kind (HolbuildBuildPlan.source_of dep) = HolbuildSourceIndex.Sig andalso
      HolbuildBuildPlan.package dep = HolbuildBuildPlan.package node andalso
      HolbuildBuildPlan.logical_name dep = HolbuildBuildPlan.logical_name node
    fun needed dep = List.exists (fn name => name = HolbuildBuildPlan.logical_name dep) load_names orelse
                     signature_companion dep
  in
    List.filter needed (HolbuildBuildPlan.direct_project_deps plan node)
  end

(* A node's HOL loads and those of DEPS, in Holmake's load order, each
   project object named by OBJECT. *)
fun ordered_loads plan node object deps =
  map #2
    (HolbuildBuildPlan.sort_by_load_order #1
       (map (fn name => (HolbuildBuildPlan.external_load_order name, LoadTheory name))
            (HolbuildBuildPlan.direct_external_theories plan node) @
        map (fn name => (HolbuildBuildPlan.external_load_order name, LoadLibrary name))
            (HolbuildBuildPlan.direct_external_libs plan node) @
        map (fn dep => (HolbuildBuildPlan.load_order plan dep, LoadObject (object dep)))
            (List.filter (fn dep => #kind (HolbuildBuildPlan.source_of dep) <> HolbuildSourceIndex.Sig) deps)))

fun preload_loads root plan node =
  ordered_loads plan node (fn dep => root_relative root (load_stem dep)) (project_preload_deps plan node)

fun load_name (LoadTheory name) = name
  | load_name (LoadLibrary name) = name
  | load_name (LoadObject stem) = stem

(* Where a preload asks the parent to take the deps heap it saved, and waits
   until the parent removes the request (with_deps_heap_capture). *)
fun deps_heap_capture_request deps_loaded = deps_loaded ^ ".capture"

fun deps_heap_refused_modules deps_loaded = deps_loaded ^ ".refused"

(* Compiles [code] when HOL's module helper, once loaded, has the [values].
   It restates some of the helper's functions; a helper they don't match
   fails to compile them and keeps its own. *)
fun if_theory_modules_has values code =
  "val _ = case #lookupStruct PolyML.globalNameSpace \"TheoryModules\" of " ^
  "NONE => () | SOME modules => " ^
  "if List.all (Option.isSome o #lookupVal (PolyML.NameSpace.Structures.contents modules)) " ^
  HolbuildToolchain.sml_list values ^ " then " ^
  "(CompilerSpecific.quietbind " ^ HolbuildToolchain.sml_string code ^ " handle _ => ()) else ();"

(* A preload's line after its loads (and after the deps heap's save, so
   that the heap holds what it did without it): how many theories its
   process loaded from their modules (hits), from their .dat files
   (misses) and how many modules it wrote, as HOL's theory module cache
   counts them, printed as holmodhitn, holmodmissn and holmodwriten phases
   (hol_log_phases).  Without HOL's module cache it prints nothing. *)
val module_statistics_line =
  if_theory_modules_has ["statistics"]
    ("val _ = let val {hits, misses, writes} = TheoryModules.statistics () in " ^
     "TextIO.output (TextIO.stdErr, \"holbuild hol-phases holmodhitn=\" ^ Int.toString hits ^ " ^
     "\" holmodmissn=\" ^ Int.toString misses ^ \" holmodwriten=\" ^ Int.toString writes ^ \"\\n\") end;")

(* The deps heap keeps only the toolchain's load path, not the project's
   directories HOL put there: other trees of the project resume from it.
   The save's time is printed as a holsave phase (hol_log_phases); the
   timing binds nothing, so the heap holds what it did without it.  With
   CAPTURE, the child then waits for the parent to hash the heap before it
   runs any script code.  The wait comes after the save, so it isn't in the
   heap and needs no key of its own. *)
fun write_preload capture load_lines deps_loaded deps_ok path =
  let
    val save = save_deps_heap_expr {label = "deps_loaded", output = deps_loaded, ok_text = deps_ok}
    val request = HolbuildToolchain.sml_string (deps_heap_capture_request deps_loaded)
    val refused = HolbuildToolchain.sml_string (deps_heap_refused_modules deps_loaded)
    (* A list left by an earlier run goes, even where the loader's lines
       didn't compile. *)
    val list_refused =
      "val _ = OS.FileSys.remove " ^ refused ^ " handle OS.SysErr _ => ();\n" ^
      "val _ = if Option.isSome (#lookupVal PolyML.globalNameSpace \"holbuild_unreleased_modules\") then " ^
      "CompilerSpecific.quietbind " ^
      HolbuildToolchain.sml_string
        ("val _ = case !holbuild_unreleased_modules of [] => () | ids => " ^
         "let val out = TextIO.openOut " ^ refused ^ " in " ^
         "List.app (fn id => TextIO.output (out, id ^ \"\\n\")) ids; TextIO.closeOut out end;") ^
      " else ();"
    val wait =
      "val _ = (TextIO.closeOut (TextIO.openOut " ^ request ^ "); " ^
      "while OS.FileSys.access (" ^ request ^ ", []) do OS.Process.sleep (Time.fromMilliseconds 5));"
    val lines = runtime_line () ::
                (load_lines @
                 [checkpoint_save_runtime_line (),
                  "val _ = let val start = Time.now () in " ^
                  "HolbuildCheckpointSaveRuntime.with_toolchain_load_path (fn () => " ^ save ^ "); " ^
                  "TextIO.output (TextIO.stdErr, \"holbuild hol-phases holsave=\" ^ " ^
                  "LargeInt.toString (LargeInt.max (0, Time.toMilliseconds (Time.- (Time.now (), start)))) ^ \"\\n\") end;",
                  module_statistics_line] @
                 (if capture then [list_refused, wait] else []))
  in
    write_text path (String.concatWith "\n" lines ^ "\n")
  end

fun write_plain_preload load_lines path =
  write_text path (String.concatWith "\n" (runtime_line () :: load_lines @ [module_statistics_line]) ^ "\n")

(* Where a promoting preload saves its transient heap: in the stage, which
   the parent clears of it once the child has ended (run_theory_action). *)
fun promote_scratch_path preload = preload ^ ".promote.save"

fun promote_preload_threshold () =
  case Option.mapPartial Int.fromString (OS.Process.getEnv "HOLBUILD_PROMOTE_PRELOAD_BYTES") of
      SOME bytes => bytes
    | NONE => 1073741824

(* A theory without checkpoints keeps its preloaded ancestors in Poly/ML's
   local heap, which --maxheap limits, and which a large preload can leave
   too little of for the script: a build's deps heap save moves them out of
   it (save_deps_checkpoint), as any saveChild promotes what it saves to
   permanent space.  So once the loads hold the threshold or more, this
   preload saves a transient child heap the same way, with or without
   modules, and removes it at once: the promoted data stays in memory,
   nothing reads the file.  Poly/ML promotes once it has opened the file,
   before writing it, so a failed write leaves the data promoted if the
   file exists, and a failed open leaves the preload as it was.  The
   child's log says what was in use, whether it was promoted, and which
   step (write, fileSize, remove) failed.  A later saveChild here would
   name the removed file as its parent, so only a theory that saves no
   checkpoint promotes. *)
fun write_promoting_preload load_lines path =
  let
    val scratch = HolbuildToolchain.sml_string (promote_scratch_path path)
    val promote =
      String.concat
        ["val _ = let\n",
         "  val {sizeHeap, sizeHeapFreeLastGC, ...} = PolyML.Statistics.getLocalStats ()\n",
         "  val in_use = sizeHeap - sizeHeapFreeLastGC\n",
         "  val threshold : LargeInt.int = ", Int.toString (promote_preload_threshold ()), "\n",
         "  fun report text = TextIO.output (TextIO.stdErr, \"holbuild preload in_use=\" ^ LargeInt.toString in_use ^ \" threshold=\" ^ LargeInt.toString threshold ^ \" \" ^ text ^ \"\\n\")\n",
         "  fun seconds (a, b) = Real.fmt (StringCvt.FIX (SOME 3)) (Time.toReal (Time.- (b, a)))\n",
         "  val step = ref \"write\"\n",
         "  fun promote () =\n",
         "    let\n",
         "      val share = HolbuildRuntime.deps_save_shares true\n",
         "      val save = case HolbuildRuntime.save_child_with_modules of\n",
         "                     SOME save => if share then PolyML.SaveState.saveChild else save\n",
         "                   | NONE => PolyML.SaveState.saveChild\n",
         "      val t0 = Time.now ()\n",
         "      val _ = if share then PolyML.shareCommonData PolyML.rootFunction else ()\n",
         "      val t1 = Time.now ()\n",
         "      val _ = OS.FileSys.remove ", scratch, " handle OS.SysErr _ => ()\n",
         "      val _ = save (", scratch, ", HolbuildRuntime.save_hierarchy_depth ())\n",
         "      val _ = step := \"fileSize\"\n",
         "      val size = OS.FileSys.fileSize ", scratch, "\n",
         "      val _ = step := \"remove\"\n",
         "      val _ = OS.FileSys.remove ", scratch, "\n",
         "    in\n",
         "      report (\"promoted share=\" ^ Bool.toString share ^ \" share_s=\" ^ seconds (t0, t1) ^\n",
         "              \" save_s=\" ^ seconds (t1, Time.now ()) ^ \" size=\" ^ Position.toString size)\n",
         "    end\n",
         "    handle OS.SysErr (msg, SOME err) =>\n",
         "      if List.exists (fn e => e = err)\n",
         "           ([Posix.Error.nospc, Posix.Error.fbig, Posix.Error.acces, Posix.Error.perm, Posix.Error.rofs, Posix.Error.io] @\n",
         "            List.mapPartial Posix.Error.syserror [\"EDQUOT\"])\n",
         "      then let\n",
         "             val promoted = !step <> \"write\" orelse (OS.FileSys.access (", scratch, ", []) handle OS.SysErr _ => false)\n",
         "           in\n",
         "             OS.FileSys.remove ", scratch, " handle OS.SysErr _ => ();\n",
         "             report ((if promoted then \"promoted, then \" else \"not promoted: \") ^ !step ^ \" failed: \" ^ msg)\n",
         "           end\n",
         "      else raise OS.SysErr (msg, SOME err)\n",
         "in\n",
         "  if in_use < threshold then report \"not promoted\" else promote ()\n",
         "end;"]
  in
    write_text path (String.concatWith "\n" (runtime_line () :: load_lines @ [module_statistics_line, promote]) ^ "\n")
  end

(* HOL's theory exporter enables generated HTML documentation by default.  A
   holbuild child runs in a disposable stage and these files are not build
   artifacts, so generating them only adds pretty-printing and I/O to the
   critical export path.  Keep this policy in its own first-loaded file: unlike
   the regular preload, it must also run when a child resumes from any saved
   checkpoint.  The trace was renamed in HOL, so tolerate either spelling. *)
val child_policy_traces = ["TheoryPP.include_docs", "TheoryPP.include_html_docs"]

fun module_stores () =
  HolbuildCache.theory_modules_dir
    (Path.mkAbsolute {path = HolbuildCacheConfig.cache_root (), relativeTo = FS.getDir ()})

(* Each HOL toolchain keeps its modules in its own directory, named by its
   HOL directory.  A worker may trust any HOL repository, and a toolchain's
   module writer runs that toolchain's code, so it must not be able to put
   a module where another toolchain loads from.  On a worker the HOL
   directory is named by the toolchain's repository, commit and kernel. *)
fun module_store_id holdir =
  HolbuildHash.string_sha256 (Path.mkAbsolute {path = holdir, relativeTo = FS.getDir ()})

(* The action uses the same exact toolchain identity for its heap key,
   module store and base-state lookup. The toolchain is leased for use. *)
local
  val keys : ((string * HolbuildToolchain.kernel_variant) * string) list ref = ref []
  val mutex = Mutex.mutex ()
in
  fun exact_toolchain_key (tc : HolbuildToolchain.t) =
    let
      val identity = (#holdir tc, #kernel_variant tc)
      fun lookup () =
        case List.find (fn (t, _) => t = identity) (!keys) of
            SOME (_, key) => key
          | NONE =>
              let val key = HolbuildToolchain.toolchain_key tc
              in keys := (identity, key) :: !keys; key end
    in
      Mutex.lock mutex;
      (lookup () before Mutex.unlock mutex) handle e => (Mutex.unlock mutex; raise e)
    end
end

(* The exact toolchain key isolates modules when HOL is rebuilt in place. *)
fun module_store tc =
  Path.concat (module_stores (),
               "v5-" ^ HolbuildHash.string_sha256
                          (Path.mkAbsolute {path = #holdir tc, relativeTo = FS.getDir ()} ^ "\n" ^
                           exact_toolchain_key tc))

(* Held by the worker process whose writer is filling a store
   (write_missing_modules); the cache cap's sweep leaves that store alone. *)
val module_store_writer_lock = "writer.lock"

(* Older HOL installations lack some of what a child uses.  Compile [code]
   only after checking that [name] has the optional [values]. *)
fun if_structure_has name values code =
  "val _ = case #lookupStruct PolyML.globalNameSpace " ^ HolbuildToolchain.sml_string name ^ " of " ^
  "NONE => () | SOME found => " ^
  "if List.all (Option.isSome o #lookupVal (PolyML.NameSpace.Structures.contents found)) " ^
  "[" ^ String.concatWith ", " (map HolbuildToolchain.sml_string values) ^ "] then " ^
  "CompilerSpecific.quietbind " ^ HolbuildToolchain.sml_string code ^ " else ();"

(* The ids, in hex, of the modules HOL refused that the loader below
   couldn't release (unreleased_modules_line), which a deps heap saved
   with modules would require. *)
val unreleased_modules_line = "val holbuild_unreleased_modules = ref ([] : string list);"

(* HOL's theory loader, except for a module HOL refuses (one whose
   theory's .dat file, hence its file name, is unchanged, but whose
   parents' kernel entries differ here).  HOL keeps such a module loaded,
   so a deps heap saved with modules would require it, though nothing
   uses it; and it writes the theory's module again, under the same name,
   with another id, over the file other heaps require.  Here the module is
   released before HOL loads the theory (its data stays, copied into the
   process's heap), and HOL is told it found no module, so it loads the
   theory from its .dat and leaves the file alone.  A module Poly/ML can't
   release is recorded in holbuild_unreleased_modules.  RELEASE is the
   function releasing it. *)
fun module_loader_line release =
  if_theory_modules_has ["found", "usable", "report_refused"]
    ("val _ = let " ^
     "val loader = !Meta.moduleSourceLoader " ^
     "fun hex id = String.concat (map (fn b => StringCvt.padLeft #\"0\" 2 (Word8.toString b)) " ^
     "(Word8Vector.foldr op:: [] id)) " ^
     "fun release base = case List.find (fn (b, _) => b = base) (!TheoryModules.found) of " ^
     "SOME (_, f as {module = SOME m, ...}) => " ^
     "if TheoryModules.usable m then () " ^
     "else ((" ^ release ^ " (#id m) " ^
     "handle e as Interrupt => PolyML.Exception.reraise e " ^
     "| _ => holbuild_unreleased_modules := hex (#id m) :: !holbuild_unreleased_modules); " ^
     "TheoryModules.report_refused (#1 (#header f)); " ^
     "TheoryModules.found := map (fn (b, g) => if b = base then " ^
     "(b, {module = NONE, refused = false, header = #header f, dat_digest = #dat_digest f}) " ^
     "else (b, g)) (!TheoryModules.found)) " ^
     "| _ => () " ^
     "in Meta.moduleSourceLoader := (fn use => fn file => " ^
     "((if OS.Path.ext file <> SOME \"sig\" andalso String.isSuffix \"Theory.sml\" file " ^
     "then release (OS.Path.base file) else ()); loader use file)) end;")

(* The child policy's theory-module lines.  A remote action only reads the
   host's modules: the worker writes them (fill_module_store).  quietbind
   runs only the first declaration of its code, so each policy is one
   declaration; the loader's runs once the configuration has loaded HOL's
   module helper. *)
fun module_policy {remote, store, base_state} =
  let
    val configure =
      "Meta.configureTheoryModuleCache {directory = " ^
      HolbuildToolchain.sml_string store ^ ", base_state = " ^
      HolbuildToolchain.sml_string base_state ^ "}"
  in
    (if remote then
       if_structure_has "Meta" ["configureTheoryModuleCache", "theoryModuleWriteLimit"]
         ("val _ = (Meta.theoryModuleWriteLimit := 0; " ^ configure ^ ");")
     else if_structure_has "Meta" ["configureTheoryModuleCache"] ("val _ = " ^ configure ^ ";")) ^ "\n" ^
    unreleased_modules_line ^ "\n" ^
    module_loader_line
      (* Tests make it fail (HOLBUILD_TEST_RELEASE_MODULE_FAILS). *)
      (if OS.Process.getEnv "HOLBUILD_TEST_RELEASE_MODULE_FAILS" = SOME "1"
       then "(fn _ => raise Fail \"releaseModule\")"
       else "PolyML.SaveState.releaseModule")
  end

(* Runs [call] on HOL's trace structure, ignoring an unknown trace.  The
   traces moved from Feedback to HOLFlags; naming the structure at run time
   keeps either HOL from compiling a name it lacks. *)
fun trace_line call =
  "val _ = CompilerSpecific.quietbind (\"val _ = (\" ^ " ^
  "(if Option.isSome (#lookupStruct PolyML.globalNameSpace \"HOLFlags\") then \"HOLFlags\" else \"Feedback\") ^ " ^
  HolbuildToolchain.sml_string ("." ^ call ^ " handle _ => ());") ^ ");"

(* Spec option source-load-timing carries the client's HOLBUILD_TIMING_SOURCE_LOADS setting. *)
val source_load_timing_option = ref false
fun timing_source_loads () =
  !source_load_timing_option orelse OS.Process.getEnv "HOLBUILD_TIMING_SOURCE_LOADS" = SOME "1"

(* A timed child whose heap already holds the runtime (a resume) starts its
   source-load report here: it may compile no runtime and load nothing.  A
   fresh child has no runtime yet, and starts it when it compiles one. *)
val start_source_load_report_line =
  "val _ = if Option.isSome (#lookupStruct PolyML.globalNameSpace \"HolbuildRuntime\") " ^
  "then CompilerSpecific.quietbind \"val _ = HolbuildRuntime.timing_source_loads ();\" else ();\n"

(* Wraps load and qload, top-level and Meta's, so that one finding no file
   writes HOL's message on a line of its own, when the child's environment
   asks for it (report_missing_loads): HOL writes none for a quiet load, and
   a message after output left unterminated starts no line.  A heap the
   wrapped names were saved in keeps them, so they are wrapped once, and a
   child whose environment doesn't ask writes nothing more than HOL. *)
val missing_loads_line =
  let
    val messages = HolbuildToolchain.sml_list missing_file_messages
    val env = HolbuildToolchain.sml_string report_missing_loads_env
    val code =
      ["structure HolbuildMissingLoads = struct " ^
       "val load = Meta.load val qload = Meta.qload " ^
       "fun reporting f name = f name handle e as Fail msg => " ^
       "((if OS.Process.getEnv " ^ env ^ " = SOME \"1\" andalso " ^
       "List.exists (fn m => String.isPrefix m msg) " ^ messages ^ " " ^
       "then (TextIO.flushOut TextIO.stdOut; TextIO.output (TextIO.stdErr, \"\\n\" ^ msg ^ \"\\n\"); " ^
       "TextIO.flushOut TextIO.stdErr) else ()); PolyML.Exception.reraise e) end",
       "structure Meta = struct open Meta " ^
       "val load = HolbuildMissingLoads.reporting HolbuildMissingLoads.load " ^
       "val qload = HolbuildMissingLoads.reporting HolbuildMissingLoads.qload end",
       "val load = Meta.load",
       "val qload = Meta.qload"]
  in
    "val _ = if Option.isSome (#lookupStruct PolyML.globalNameSpace \"HolbuildMissingLoads\") then () else (" ^
    String.concatWith "; " (map (fn c => "CompilerSpecific.quietbind " ^ HolbuildToolchain.sml_string c) code) ^
    ");\n"
  end

val statement_error_env = "HOLBUILD_STATEMENT_ERROR"

val statement_error_line =
  let
    val sml_string = HolbuildToolchain.sml_string
    val renderer =
      "structure HolbuildLocatedStatementDiagnostics = struct " ^
      "fun wrap e = Feedback.wrap_exn \"Q\" \"store_thm_at\" e " ^
      "fun render loc binding e = let val wrapped = wrap e in " ^
      "if !Globals.interactive orelse OS.Process.getEnv " ^ sml_string statement_error_env ^
      " <> SOME \"1\" then Feedback.render_exn wrapped else " ^
      "let val text = Feedback.exn_to_string wrapped " ^
      "val _ = TextIO.flushOut TextIO.stdOut " ^
      "val _ = Feedback.output_ERR text " ^
      "in (case (loc, String.tokens (fn c => c = #\"\\n\") text) of " ^
      "(DB_dtype.Located {scriptpath, linenum, exact = true}, header :: origin :: _) => " ^
      "if !Feedback.emit_ERR andalso header = " ^
      sml_string HolbuildTheoryDiagnostics.statement_error_header ^ " then " ^
      "(let val name = Substring.string (Substring.takel (fn c => c <> #\"[\") (Substring.full binding)) " ^
      "val location = String.concatWith \"\\t\" " ^
      "[String.toString scriptpath, String.toString name, Int.toString linenum, String.toString origin] " ^
      "in TextIO.output (TextIO.stdErr, " ^
      sml_string ("\n" ^ HolbuildTheoryDiagnostics.statement_error_marker) ^
      " ^ location ^ \"\\n\"); TextIO.flushOut TextIO.stdErr end) else () | _ => ()); " ^
      "OS.Process.exit OS.Process.failure end end end "
    fun shim with_context =
      let val ctxt = if with_context then " ctxt" else ""
      in
        renderer ^ "structure Q = struct open Q " ^
        "fun store_thm_at loc (s,q,t)" ^ ctxt ^ " = let val term = (" ^
        (if with_context then "Parse.typedTerm_in ctxt" else "Parse.typedTerm") ^
        " q Type.bool handle e => HolbuildLocatedStatementDiagnostics.render loc s e) in " ^
        "boolLib.store_thm_at loc (s,term,t)" ^ ctxt ^
        " handle e => Feedback.render_exn (HolbuildLocatedStatementDiagnostics.wrap e) end end"
      end
  in
    "val _ = if Option.isSome (#lookupStruct PolyML.globalNameSpace \"HolbuildLocatedStatementDiagnostics\") " ^
    "then () else (case #lookupStruct PolyML.globalNameSpace \"Parse\" of " ^
    "SOME parse => if Option.isSome (#lookupVal (PolyML.NameSpace.Structures.contents parse) \"typedTerm_in\") " ^
    "then CompilerSpecific.quietbind " ^ sml_string (shim true) ^
    " else CompilerSpecific.quietbind " ^ sml_string (shim false) ^ " | NONE => ());\n"
  end

(* HOL with artifact layouts (HOL#2131) writes a directory's products where
   its layout maps that directory.  The layout a child would otherwise take
   from HOLOBJROOT, HOLSRCROOT or a project file could map the stage
   anywhere, so the child maps it to STAGE/.hol, where HOL without layouts
   writes them too: STAGE/.hol/objs holds the exported theory and
   dependencies outside the stage keep their .hol/objs.  A tracing kernel's
   child keeps HOL's legacy layout instead: under a layout, the path a proof
   trace records for a proof exported to its own file is absolute, so the
   theory's trace would differ with the action root.  The child configures
   it after HOL, which configures it at startup and again after loading a
   saved state. *)
fun artifact_layout_line tc stage =
  if_structure_has "HFS_NameMunge" ["configure"]
    ("val _ = HFS_NameMunge.configure " ^
     (if HolbuildToolchain.kernel_variant_tracing (#kernel_variant tc) then "NONE"
      else "(SOME {srcroot = " ^ HolbuildToolchain.sml_string stage ^
           ", objroot = " ^ HolbuildToolchain.sml_string (Path.concat(stage, ".hol")) ^ "})") ^ ";")

(* The policy file PATH of a child run in the stage holding it.  A
   speculative child (pipelined builds) configures no theory module cache,
   so nothing it compiles is published there; a remote one only reads
   it (module_policy). *)
fun write_child_policy_with {module_cache = use_module_cache} tc path =
  let
    val store = module_store tc
    val module_cache =
      module_policy {remote = HolbuildActionSandbox.active (), store = store,
                     base_state = HolbuildToolchain.base_state tc}
  in
    (* The cache sweeps evict the stores used least recently, and reading
       modules leaves a store's time alone. *)
    if use_module_cache then HolbuildCache.touch store else ();
    write_text path
      ("(* HOL discovers sibling stages at startup; they can disappear during a load. *)\n" ^
       "val _ = Meta.loadPath := List.filter (fn dir => not " ^
       "(String.isSubstring \"/.holbuild/stage/\" (dir ^ \"/\"))) (!Meta.loadPath);\n" ^
       artifact_layout_line tc (FS.fullPath (Path.dir path)) ^ "\n" ^
       String.concat
         (map (fn trace => trace_line ("set_trace " ^ HolbuildToolchain.sml_string trace ^ " 0") ^ "\n")
              child_policy_traces) ^ (if use_module_cache then module_cache else "") ^ "\n" ^
       statement_error_line ^ (if !report_missing_loads then missing_loads_line else "") ^
       (if timing_source_loads () then start_source_load_report_line else ""))
  end

(* Checkpoints are saved with the child policy in effect.  A `run --from`
   session loads these lines so it exports theories as a plain run does. *)
val child_policy_reset_lines =
  map (fn trace => trace_line ("reset_trace " ^ HolbuildToolchain.sml_string trace))
      child_policy_traces

fun generated_metadata_report_lines {parents_report, mldeps_report} =
  let
    val parent_lines =
      case parents_report of
          NONE => []
        | SOME report_path =>
            ["val _ = HolbuildRuntime.write_parent_report " ^ HolbuildToolchain.sml_string report_path ^ ";"]
    val mldep_lines =
      case mldeps_report of
          NONE => []
        | SOME report_path =>
            ["val _ = HolbuildRuntime.write_mldeps_report " ^ HolbuildToolchain.sml_string report_path ^ ";"]
  in
    parent_lines @ mldep_lines
  end

(* Export now seals a theory in current HOL versions, so the source child
   captures metadata and exports, but never loads the generated theory module. *)
(* The exporter is the child's last file, so the child's peak resident set
   size is known there: it records /proc/self/status's VmHWM line beside
   itself, where it can, for a remote worker's result record. *)
val peak_rss_report_name = "holbuild-peak-rss.txt"

fun peak_rss_report_line path =
  String.concat
    ["val _ = let fun find s = case TextIO.inputLine s of NONE => \"\" ",
     "| SOME l => if String.isPrefix \"VmHWM:\" l then l else find s; ",
     "val s = TextIO.openIn \"/proc/self/status\"; val l = find s before TextIO.closeIn s; ",
     "val out = TextIO.openOut ", HolbuildToolchain.sml_string path, " ",
     "in TextIO.output (out, l); TextIO.closeOut out end handle _ => ();"]

fun stage_outline_dir stage = Path.concat(stage, "holbuild-outline")

(* The file a pipelined theory child in STAGE writes once it has rewritten
   its theory data with its deferred proofs' dependencies
   (HolbuildDeferred.finalize).  Until then the stage holds the outline's
   data, which no commit may take. *)
fun stage_finalized_marker stage = Path.concat(stage_outline_dir stage, "finalized")

fun withheld_outline stage =
  let val path = Path.concat(stage_outline_dir stage, "withheld")
  in
    if FS.access (path, []) handle OS.SysErr _ => false
    then SOME (String.translate (fn #"\n" => "" | c => String.str c) (read_text path))
    else NONE
  end

(* The build sets this from HOLBUILD_PROOF_THREADS or uses up to four of its jobs. *)
val pipeline_proof_threads = ref 1

(* Bind no names and start a fresh log line even after unterminated script output. *)
fun phase_mark_line name =
  "val _ = (TextIO.output (TextIO.stdErr, \"\\nholbuild hol-phases " ^ name ^ "=\" ^ " ^
  "LargeInt.toString (Time.toMilliseconds (Time.now ())) ^ \"\\n\"); TextIO.flushOut TextIO.stdErr);"

(* This stage file runs after the preload, including on checkpoint resume. *)
val script_start_file = "holbuild-script-start.sml"
val generated_script_file = ".hol/holbuild-script.sml"
val script_active_file = ".hol/holbuild-script-active"

fun write_theory_script_start path source_file =
  (* QUse checks for parse errors after evaluating the translated declaration.
     A recovered proof can run indefinitely before that check. *)
  write_text path (String.concatWith "\n"
    [phase_mark_line "holscriptstart",
     "val HolbuildQUseFailOnError = ref false;",
     if_structure_has "QUse" ["failOnError"] "val HolbuildQUseFailOnError = QUse.failOnError;",
     "val _ = let",
     "  val file = " ^ HolbuildToolchain.sml_string (Path.file source_file),
     "  val active = " ^ HolbuildToolchain.sml_string script_active_file,
     "  val marked = OS.FileSys.access (" ^ HolbuildToolchain.sml_string probe_config_file ^ ", [])",
     "  fun parse_error msg = (TextIO.print msg; OS.Process.exit OS.Process.failure)",
     "  val input = HOLFileSys.openIn " ^ HolbuildToolchain.sml_string generated_script_file,
     "  val _ = if marked then TextIO.closeOut (TextIO.openOut active) else ()",
     "  val {read, fileline, eof} = HOLSource.streamToReader {quietOpen = false, print = parse_error} file input",
     "  fun line () = #line (fileline ()) + 1",
     "in",
     "  while not (eof ()) do (",
     "    PolyML.compiler (read, [PolyML.Compiler.CPFileName file, PolyML.Compiler.CPLineNo line]) ();",
     "    if !HolbuildQUseFailOnError andalso QUse.hadError () then OS.Process.exit OS.Process.failure else ());",
     "  if marked then OS.FileSys.remove active else ();",
     "  HOLFileSys.closeIn input",
     "end;", ""])

(* The exporter marks when the script ended (holscriptend) and, unless
   CHECK_ONLY, when the theory was exported (holexportend).
   PIPELINED: whether the child defers its proofs (deferred_source), so it
   publishes its outline after the export and then proves them.  CHECK_ONLY:
   the child exports nothing, and only reports its peak memory. *)
fun write_theory_exporter {sig_path, path, parents_report, mldeps_report, pipelined, check_only} =
  let
    val peak_rss = peak_rss_report_line (Path.concat(Path.dir path, peak_rss_report_name))
    val lines =
      phase_mark_line "holscriptend" ::
      (if check_only then [peak_rss] else
      generated_metadata_report_lines {parents_report = parents_report,
                                       mldeps_report = mldeps_report} @
      ["val _ = HolbuildRuntime.export_theory_if_needed " ^ HolbuildToolchain.sml_string sig_path ^ ";"] @
      (if pipelined then
         [phase_mark_line "holexportend",
          "val _ = HolbuildDeferred.publish_outline {sig_path = " ^ HolbuildToolchain.sml_string sig_path ^
          ", outline_dir = " ^ HolbuildToolchain.sml_string (stage_outline_dir (Path.dir path)) ^ "};",
          "val _ = HolbuildDeferred.prove_all " ^ Int.toString (!pipeline_proof_threads) ^ ";",
          "val _ = HolbuildDeferred.finalize " ^ HolbuildToolchain.sml_string sig_path ^ ";",
          "val _ = HolbuildRuntime.write_text " ^
            HolbuildToolchain.sml_string (stage_finalized_marker (Path.dir path)) ^ " \"\";"]
       else
         ["val _ = HolbuildRuntime.normalize_theory_export " ^ HolbuildToolchain.sml_string sig_path ^ ";",
          phase_mark_line "holexportend"]) @
      [peak_rss])
  in
    write_text path (String.concatWith "\n" lines ^ "\n")
  end

fun generated_outputs node =
  let val generated = #generated (source_artifacts node)
  in {sig_path = one_with_suffix ".sig" generated,
      sml_path = one_with_suffix ".sml" generated}
  end

fun theory_outputs node =
  let
    val {sig_path, sml_path, ...} = generated_outputs node
    val data_path = one_with_suffix ".dat" (#theory_data (source_artifacts node))
    val objects = #objects (source_artifacts node)
    val script_base = HolbuildSourceIndex.drop_suffix ".sml" (Path.file (source_file node))
  in
    {sig_path = sig_path, sml_path = sml_path, data_path = data_path,
     script_uo = one_with_suffix (script_base ^ ".uo") objects,
     theory_ui = one_with_suffix ".ui" objects,
     theory_uo = one_with_suffix (logical_name node ^ ".uo") objects}
  end

fun project_artifact_root project = HolbuildProject.artifact_root project

datatype extra_output_owner = ExtraOutputOwner of
  {package : string, source : string, logical : string}

fun extra_output_owner node =
  ExtraOutputOwner
    {package = package node,
     source = HolbuildBuildPlan.relative_path node,
     logical = logical_name node}

fun same_extra_output_owner
      (ExtraOutputOwner {package = left_package, source = left_source, ...},
       ExtraOutputOwner {package = right_package, source = right_source, ...}) =
  left_package = right_package andalso left_source = right_source

fun extra_output_owner_text (ExtraOutputOwner {package, source, logical}) =
  package ^ ":" ^ logical ^ " (" ^ source ^ ")"

fun extra_output_registry_path_exists path =
  FS.access(path, []) handle OS.SysErr _ => false

fun extra_output_registry_root project =
  Path.concat(project_artifact_root project, ".holbuild/extra-outputs")

fun extra_output_claim_path project output =
  Path.concat(Path.concat(extra_output_registry_root project, "owners"),
              HolbuildHash.string_sha256 output ^ ".owner")

fun extra_output_action_path project node =
  let
    val ExtraOutputOwner {package, source, ...} = extra_output_owner node
    val identity = package ^ "\000" ^ source
  in
    Path.concat(Path.concat(extra_output_registry_root project, "actions"),
                HolbuildHash.string_sha256 identity ^ ".outputs")
  end

fun extra_output_owner_fields (ExtraOutputOwner {package, source, logical}) =
  [package, source, logical]

fun extra_output_claim_text owner output =
  KV.render
    ["holbuild-extra-output-owner-v1",
     HolbuildAnalysisProtocol.join ("owner" :: extra_output_owner_fields owner),
     HolbuildAnalysisProtocol.join ["path", output]]

fun parse_extra_output_claim path text =
  case KV.lines text of
      [version, owner_line, path_line] =>
        (case (version, HolbuildAnalysisProtocol.split owner_line,
                HolbuildAnalysisProtocol.split path_line) of
             ("holbuild-extra-output-owner-v1", ["owner", package, source, logical],
              ["path", output]) =>
               (ExtraOutputOwner {package = package, source = source, logical = logical}, output)
           | _ => raise Error ("invalid extra-output ownership record: " ^ path))
    | _ => raise Error ("invalid extra-output ownership record: " ^ path)

fun read_extra_output_claim project output =
  let val path = extra_output_claim_path project output
  in
    if extra_output_registry_path_exists path then
      let val (owner, recorded_output) = parse_extra_output_claim path (read_text path)
      in
        if recorded_output = output then SOME owner
        else raise Error ("extra-output ownership record path mismatch: " ^ path)
      end
    else NONE
  end

fun extra_output_action_text owner outputs =
  KV.render
    (["holbuild-extra-output-action-v1",
      HolbuildAnalysisProtocol.join ("owner" :: extra_output_owner_fields owner)] @
     map (fn output => HolbuildAnalysisProtocol.join ["path", output]) outputs)

fun parse_extra_output_action path expected_owner text =
  case KV.lines text of
      version :: owner_line :: output_lines =>
        (case (version, HolbuildAnalysisProtocol.split owner_line) of
             ("holbuild-extra-output-action-v1", ["owner", package, source, logical]) =>
               let
                 val owner = ExtraOutputOwner {package = package, source = source, logical = logical}
                 fun output line =
                   case HolbuildAnalysisProtocol.split line of
                       ["path", value] => value
                     | _ => raise Error ("invalid extra-output action record: " ^ path)
               in
                 if same_extra_output_owner (owner, expected_owner) then map output output_lines
                 else raise Error ("extra-output action record owner mismatch: " ^ path)
               end
           | _ => raise Error ("invalid extra-output action record: " ^ path))
    | _ => raise Error ("invalid extra-output action record: " ^ path)

fun recorded_extra_outputs project node =
  let val path = extra_output_action_path project node
  in
    if not (extra_output_registry_path_exists path) then []
    else
      let val outputs = parse_extra_output_action path (extra_output_owner node) (read_text path)
      in
        if package node = HolbuildProject.root_package_name project then outputs
        else
          List.filter (String.isPrefix (HolbuildBuildPlan.extra_output_path node "." ^ "/") o normalize_path)
            outputs
      end
  end

fun member_string value values = List.exists (fn existing => existing = value) values

(* A declared output with no claim is taken over, even if the file exists:
   only this theory declares the path (validate_extra_output_ownership), and
   a file there with no record is one the project's .holbuild no longer
   knows, as after deleting .holbuild or copying the project. *)
fun claim_extra_outputs project node outputs =
  let
    val owner = extra_output_owner node
    val created = ref ([] : string list)
    fun claim output =
      let val path = extra_output_claim_path project output
      in
        case read_extra_output_claim project output of
            NONE => (write_text path (extra_output_claim_text owner output);
                     created := path :: !created)
          | SOME existing =>
              if same_extra_output_owner (owner, existing) then ()
              else raise Error ("extra output is already owned: " ^ output ^ " by " ^
                                extra_output_owner_text existing)
      end
  in
    (List.app claim outputs)
    handle e => (List.app remove_file (!created); raise e)
  end

fun release_extra_output project owner strict output =
  let val claim_path = extra_output_claim_path project output
  in
    case read_extra_output_claim project output of
        SOME existing =>
          if same_extra_output_owner (owner, existing) then
            (remove_file output;
             remove_file claim_path)
          else if strict then
            raise Error ("refusing to remove extra output owned by " ^
                         extra_output_owner_text existing ^ ": " ^ output)
          else ()
      | NONE =>
          if strict andalso extra_output_registry_path_exists output then
            raise Error ("extra output has no ownership record; refusing to remove: " ^ output)
          else ()
  end

fun record_materialized_extra_outputs project node outputs =
  let
    val owner = extra_output_owner node
    val previous = recorded_extra_outputs project node
    val obsolete = List.filter (fn output => not (member_string output outputs)) previous
    val _ = List.app (release_extra_output project owner true) obsolete
    val action_path = extra_output_action_path project node
  in
    if null outputs then remove_file action_path
    else write_text action_path (extra_output_action_text owner outputs)
  end

(* Drops the ownership claims and action records of the theories of
   PACKAGES, whose extra-output roots were just emptied
   (reset_extra_output_roots): they are about files from another source of
   the package. *)
fun drop_extra_output_records project packages =
  let
    fun record_package path =
      case KV.lines (read_text path) of
          _ :: owner_line :: _ =>
            (case HolbuildAnalysisProtocol.split owner_line of
                 "owner" :: package :: _ => SOME package
               | _ => NONE)
        | _ => NONE
    (* A directory that can't be read, or a record, fails the reset, which
       the next locked command then redoes. *)
    fun drop_in dir =
      if not (extra_output_registry_path_exists dir) then ()
      else
        let
          val stream = FS.openDir dir
          fun names acc =
            case FS.readDir stream of
                NONE => acc
              | SOME name => names (Path.concat(dir, name) :: acc)
          val paths = (names [] before FS.closeDir stream)
                      handle e => (FS.closeDir stream handle _ => (); raise e)
          fun drop path =
            case record_package path of
                SOME package =>
                  if member_string package packages then FS.remove path else ()
              | NONE => ()
        in
          List.app drop paths
        end
        handle OS.SysErr (msg, _) => raise Error ("could not drop the extra-output records in " ^ dir ^ ": " ^ msg)
             | IO.Io {name, cause, ...} =>
                 raise Error ("could not read " ^ name ^ ": " ^ General.exnMessage cause)
    val root = extra_output_registry_root project
  in
    drop_in (Path.concat(root, "owners"));
    drop_in (Path.concat(root, "actions"))
  end

(* Under the project lock, before planning: empties each dependency's
   extra-output root that isn't current (HolbuildSourceIndex.extra_output_root_current)
   and drops its theories' ownership records, then records the identity of
   its source, last, so a reset cut short is redone.  The names of the
   packages whose roots it emptied. *)
fun reset_extra_output_roots project graph =
  List.mapPartial
    (fn package =>
       case HolbuildProject.package_extra_output_root package of
           NONE => NONE
         | SOME root =>
             if HolbuildSourceIndex.extra_output_root_current package root then NONE
             else
               let val name = HolbuildProject.package_name package
               in
                 HolbuildRemoveTree.remove root;
                 if extra_output_registry_path_exists root then
                   raise Error ("could not empty the extra-output directory " ^ root)
                 else ();
                 drop_extra_output_records project [name];
                 ensure_dir root;
                 write_text (HolbuildSourceIndex.extra_output_root_marker root)
                   (HolbuildSourceIndex.extra_output_root_identity package);
                 SOME name
               end)
    (HolbuildProjectGraph.packages graph)

fun clean_registered_extra_outputs project plan node =
  let
    val owner = extra_output_owner node
    val recorded = recorded_extra_outputs project node
    val current = source_extra_output_paths plan node
    val unrecorded = List.filter (fn output => not (member_string output recorded)) current
    val _ = List.app (release_extra_output project owner true) recorded
    val _ = List.app (release_extra_output project owner false) unrecorded
  in
    remove_file (extra_output_action_path project node)
  end

end

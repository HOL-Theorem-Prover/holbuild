structure HolbuildBuildExecBase =
struct

structure Path = OS.Path
structure FS = OS.FileSys
structure KV = HolbuildKVCodec

exception Error of string
exception BuildFailure of HolbuildStatus.failure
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
datatype missing_load_wrappers = DefaultWrappers | InstallWrappers | RequireWrappers
val checked_load_wrappers = ref DefaultWrappers

val tool_cache_dir : string option ref = ref NONE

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

fun link_or_copy_file src dst =
  (ensure_parent dst;
   remove_file dst;
   if HolbuildActionSandbox.active () then copy_binary src dst
   else Posix.FileSys.link {old = src, new = dst}
   handle OS.SysErr _ => copy_binary src dst)

val read_text = HolbuildFileUtil.read_text

(* Doubling keeps the total copied prefix length linear. *)
fun read_prefix parse path =
  let
    val input = TextIO.openIn path
    fun loop text =
      case TextIO.inputN (input, Int.max (65536, size text)) of
          "" => NONE
        | chunk =>
            let val text = text ^ chunk
            in case parse text of NONE => loop text | result => result end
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

local
  (* The generated files to keep, each with the input key it was written under. *)
  val kept = ref (NONE : {path : string, input_key : string} list option)
  fun is_kept file =
    case !kept of
        SOME files => List.exists (fn other => other = file) files
      | NONE => HolbuildSourceIndex.takes_generated_inputs ()
in
(* Without a list, --generated-inputs keeps every generated file. *)
fun keep_generated_files files = kept := SOME files

(* Whether the file at PATH stays when a generator whose input key is INPUT_KEY
   would install its own. *)
fun extra_output_in_place input_key path new_hash =
  HolbuildFileUtil.readable path andalso is_kept {path = path, input_key = input_key} orelse
  (case existing_extra_output_hash path of
       SOME hash => new_hash () = hash
     | NONE => false)

(* Whether NODE's extra outputs can stand without running or restoring it: not
   when one was to be kept only under another input key. *)
fun extra_outputs_stand plan input_key node =
  let
    fun is_expired path =
      case !kept of
          SOME files => List.exists (fn {path = other, ...} => other = path) files andalso
                        not (is_kept {path = path, input_key = input_key})
        | NONE => false
  in
    List.all (fn path => HolbuildFileUtil.readable path andalso not (is_expired path)) (source_extra_output_paths plan node)
  end
end

fun install_staged_extra_output input_key staged destination =
  if extra_output_in_place input_key destination (fn () => HolbuildHash.file_sha256 staged) then ()
  else copy_binary staged destination

fun logical_name node = HolbuildBuildPlan.logical_name node
fun package node = HolbuildBuildPlan.package node

fun status_identity node : HolbuildStatus.node_identity =
  {key = HolbuildBuildPlan.key node, label = logical_name node, source_path = source_file node}
fun cache_enabled node = HolbuildProject.action_cache_enabled (source_policy node)
fun always_reexecute node = HolbuildProject.action_always_reexecute (source_policy node)

fun cache_only_restriction node =
  if always_reexecute node then SOME "always_reexecute"
  else if not (cache_enabled node) then SOME "cache = false"
  else NONE
fun impure node = HolbuildProject.action_impure (source_policy node)

fun one_with_suffix suffix paths =
  case List.filter (has_suffix suffix) paths of
      [path] => path
    | [] => raise Error ("missing expected " ^ suffix ^ " output")
    | _ => raise Error ("multiple " ^ suffix ^ " outputs")

val manifest_text = KV.render

fun load_manifest_hash root owner text =
  let
    val prefix = if has_suffix "/" root then root else root ^ "/"
    val lines = String.fields (fn c => c = #"\n") text
    val (manifest_prefix, source_owner) =
      case owner of
          NONE => (prefix, NONE)
        | SOME {path, package_relative, loads} =>
            let
              val artifact_owner = KV.strip_prefix prefix path
              val body = Substring.dropr (fn c => c = #"\n") (Substring.full text)
              val source = Substring.taker (fn c => c <> #"\n") body
              fun recorded_prefix line relative =
                if Substring.isPrefix "/" line andalso Substring.isSuffix ("/" ^ relative) line
                then SOME (Substring.trimr (size relative) line)
                else NONE
              fun prefix_from_loads () =
                Option.map Substring.string
                  (ListPair.foldl
                     (fn (load, line, found) =>
                       if Option.isSome found then found
                       else Option.mapPartial (recorded_prefix (Substring.full line)) (KV.strip_prefix prefix load))
                     NONE (loads (), lines))
              val source_prefix = Option.map Substring.string (Option.mapPartial (recorded_prefix source) artifact_owner)
              (* Sources can stay put when their separate artifact tree moves next to them. *)
              fun loads_outside old =
                let val artifact_prefix = old ^ ".holbuild/"
                in
                  List.exists (fn line => String.isPrefix "/" line andalso
                                           not (String.isPrefix artifact_prefix line) andalso
                                           String.isSubstring "/.holbuild/" line) lines
                end
              val manifest_prefix =
                case source_prefix of
                    SOME old =>
                      if Option.isSome package_relative andalso loads_outside old then
                        Option.getOpt (prefix_from_loads (), old)
                      else old
                  | NONE => Option.getOpt (prefix_from_loads (), prefix)
              val source_owner =
                Option.mapPartial
                  (fn relative => Option.map (fn _ => (Substring.string source, relative)) (recorded_prefix source relative))
                  package_relative
            in
              (manifest_prefix, source_owner)
            end
    fun artifact_relative line = Option.getOpt (KV.strip_prefix manifest_prefix line, line)
    fun relative line =
      case source_owner of
          SOME (source, path) => if line = source then path else artifact_relative line
        | NONE => artifact_relative line
  in
    HolbuildHash.string_sha256 (KV.join (map relative lines))
  end

fun dependency_file_hash root path =
  if HolbuildToolchain.loadable_object_file path then load_manifest_hash root NONE (read_text path)
  else HolbuildHash.file_sha256 path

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

fun theory_load_key_line (LoadTheory name) = "theory " ^ name
  | theory_load_key_line (LoadLibrary name) = "library " ^ name
  | theory_load_key_line (LoadObject stem) = "object " ^ stem

fun checkpoint_ok_path path = HolbuildCheckpointStore.ok_path path

(* The file a marked build's host writes in the script's stage directory, and
   the lines of a build log that are probe-point handles (both are
   probe_points_runtime.sml's). *)
val probe_config_file = ".holbuild/probe-points"
val probe_handles_file = "handles"
val proof_executions_file = "executions"
val probe_failed_file = "failed"
val probe_metadata_limit = 16 * 1024 * 1024

(* Worker uploads reserve space for this entire footer, including after a scan. *)
val proof_log_footer_limit = 47 * 1024 * 1024

(* Whole scan summary rows must leave room for the primary diagnostic and
   for a marked action's proof footer even when the scan produces many failures. *)
fun fleet_scan_row_limit marked primary_bytes footer_bytes =
  let
    val cap = (if marked then 8 else 47) * 1024 * 1024
    (* Leave a MiB for the receipt's markers and other worker diagnostics. *)
    val room = Position.fromInt (63 * 1024 * 1024) - primary_bytes - footer_bytes
  in Position.toInt (Position.max (0, Position.min (Position.fromInt cap, room))) end

val proof_log_footer_overflow = "the proof timing and probe points exceed the retained log tail"

fun read_probe_sidecar_if_present path limit overflow =
  let
    val invalid = Error ("not a regular probe file: " ^ OS.Path.file path)
    fun regular status = if Posix.FileSys.ST.isReg status then status else raise invalid
    fun identity status = (Posix.FileSys.ST.dev status, Posix.FileSys.ST.ino status)
    fun read expected =
      let
        val (input, opened) = HolbuildFileUtil.open_regular path
        fun chunks remaining parts =
          case TextIO.inputN (input, Int.min (65536, remaining + 1)) of
              "" => String.concat (rev parts)
            | part => if size part > remaining then raise Error overflow
                      else chunks (remaining - size part) (part :: parts)
      in
        HolbuildFileUtil.with_input_stream input (fn _ =>
          if identity expected = identity opened andalso identity opened = identity (regular (Posix.FileSys.lstat path))
          then chunks limit [] else raise invalid)
      end
    val status = SOME (regular (Posix.FileSys.lstat path))
      handle e as OS.SysErr (_, code) => if code = SOME Posix.Error.noent then NONE else raise e
  in
    Option.map read status
  end

fun read_probe_sidecar path limit overflow =
  Option.getOpt (read_probe_sidecar_if_present path limit overflow, "")

fun fold_sidecar_lines f initial text =
  let
    fun scan rest acc =
      if Substring.isEmpty rest then acc
      else
        let val (row, suffix) = Substring.position "\n" rest
        in scan (Substring.triml 1 suffix) (f (row, acc)) end
  in
    scan (Substring.full text) initial
  end

fun read_declaration_timings path parents =
  let
    val text = read_probe_sidecar path probe_metadata_limit "checked declaration evidence exceeds 16 MiB"
    val invalid = Error "invalid checked declaration evidence"
    fun number parse value = case parse value of SOME n => n | NONE => raise invalid
    fun add (line, rows : HolbuildStatus.declaration_timing list) =
      case String.fields (fn c => c = #"\t") (Substring.string line) of
          ["declaration", start, boundary, elapsed, finished] =>
            {start = number Int.fromString start, boundary = number Int.fromString boundary,
             elapsed_us = number LargeInt.fromString elapsed, finished = finished = "true"} :: rows
        | "parents" :: start :: fields => (parents (SOME (number Int.fromString start)) fields; rows)
        | "final-parents" :: fields => (parents NONE fields; rows)
        | ["complete"] => rows
        | _ => raise invalid
  in
    if String.isSuffix "complete\n" text then SOME (rev (fold_sidecar_lines add [] text)) else NONE
  end

fun read_proof_executions path =
  let
    val invalid = Error "invalid proof execution row"
    val report_prefix = "holbuild proof-report\t"
    val rollback_prefix = "holbuild proof-rollback\t"
    val edit_prefixes = [report_prefix, rollback_prefix]
    val max_digits = 20
    val max_row_size = size "holbuild proof-execution" + 6 + 5 * max_digits + size "finished"
    fun natural text =
      if size text > max_digits then raise invalid
      else
        case LargeInt.fromString text of
            SOME n => if n >= 0 andalso LargeInt.toString n = text then n else raise invalid
          | NONE => raise invalid
    fun status_of row =
      case String.fields (fn c => c = #"\t") row of
          ["holbuild proof-execution", first, last, began, ended, excluded, status] =>
            if natural first <= natural last andalso natural ended - natural began >= natural excluded andalso
               List.exists (fn state => status = state) ["finished", "failed", "retried"]
            then status else raise invalid
        | _ => raise invalid
    val text = read_probe_sidecar path proof_log_footer_limit proof_log_footer_overflow
    val _ = if text = "" orelse String.isSuffix "\n" text then () else raise invalid
    (* Edits follow the rows they refer to. Rollbacks end at the next row index. *)
    val no_reports = Redblackset.empty Int.compare
    fun edit_index prefix row index =
      let
        val number = Substring.triml (size prefix) row
        val _ = if Substring.size number <= max_digits then () else raise invalid
        val first = natural (Substring.string number)
      in if first < LargeInt.fromInt index then LargeInt.toInt first else raise invalid end
    fun add_rollback start stop [] = [(start, stop)]
      | add_rollback start stop (prior as (first, last) :: rest) =
          if start <= last then add_rollback (Int.min (start, first)) stop rest
          else (start, stop) :: prior
    fun collect_edits (row, (index, reports, rollbacks)) =
      if Substring.isPrefix report_prefix row then
        (index, Redblackset.add (reports, edit_index report_prefix row index), rollbacks)
      else if Substring.isPrefix rollback_prefix row then
        (index, reports, add_rollback (edit_index rollback_prefix row index) index rollbacks)
      else (index + 1, reports, rollbacks)
    val (reports, rollbacks) =
      if List.exists (fn prefix => String.isSubstring prefix text) edit_prefixes then
        let val (_, reports, rollbacks) = fold_sidecar_lines collect_edits (0, no_reports, []) text
        in (reports, rev rollbacks) end
      else (no_reports, [])
    fun check (row, (index, remaining, from, parts)) =
      let
        val (_, start, length) = Substring.base row
        fun before_edit position = Substring.substring (text, from, position - from) :: parts
      in
        if List.exists (fn prefix => Substring.isPrefix prefix row) edit_prefixes then
          (index, remaining, start + length + 1, before_edit start)
        else
          let
            val _ = if length <= max_row_size then () else raise invalid
            val status = status_of (Substring.string row)
            val (discarded, next_ranges) =
              case remaining of
                  [] => (false, [])
                | (first, last) :: rest => (first <= index, if index + 1 = last then rest else remaining)
            val replacement =
              if Redblackset.member (reports, index) then
                if status = "failed" then SOME "reported-failure" else raise invalid
              else if discarded andalso status = "finished" then SOME "discarded" else NONE
          in
            case replacement of
                NONE => (index + 1, next_ranges, from, parts)
              | SOME value =>
                  (index + 1, next_ranges, start + length,
                   Substring.full value :: before_edit (start + length - size status))
          end
      end
    val (_, _, from, parts) = fold_sidecar_lines check (0, rollbacks, 0, []) text
  in
    if null parts then text
    else Substring.concat (rev (Substring.extract (text, from, NONE) :: parts))
  end

val probe_handle_prefix = "holbuild probe-point\t"

fun probe_handles text =
  let
    fun keep (row, handles) =
      if Substring.isPrefix probe_handle_prefix row then Substring.string row :: handles
      else
        handles
  in
    rev (fold_sidecar_lines keep [] text)
  end

(* Whether this build prints the handles it finds in worker logs: a marked one. *)
val show_probe_handles = ref false

(* The attempt a worker's action runs as, which its handles name; a local
   build has none and gives each theory's build its own. *)
val probe_attempt = ref (NONE : string option)
local val local_attempt : string option Universal.tag = Universal.tag ()
in
fun with_local_probe_attempt NONE run = run ()
  | with_local_probe_attempt attempt run =
      (Thread.setLocal (local_attempt, attempt);
       (run () before Thread.setLocal (local_attempt, NONE))
       handle e => (Thread.setLocal (local_attempt, NONE); raise e))

fun probe_attempt_id () =
  case Option.join (Thread.getLocal local_attempt) of
      SOME attempt => attempt
    | NONE => (case !probe_attempt of SOME attempt => attempt | NONE => HolbuildTempPath.new_token ())
end

(* Whether storing a marked action's states or handles failed: the host's
   failure, whatever the child's status. *)
val probe_storage_failed = ref false
val proof_source = ref (NONE : (string * string) option)

(* The block the host writes at the end of a marked action's log, always, even
   with no handle: the marker line, the handles it stored, the end line.  A
   client takes handles only from the last complete block, which a truncated
   log's cut through the block is not. *)
val probe_block_marker = "holbuild probe-points:"
val probe_block_end = "holbuild probe-points-end"
val proof_execution_marker = "holbuild proof-executions-v1\t"
val proof_execution_end = "holbuild proof-executions-end"

fun probe_block handles =
  String.concat (map (fn line => "\n" ^ line) (probe_block_marker :: handles @ [probe_block_end]))

fun proof_execution_block run_id rows =
  String.concat ["\n", proof_execution_marker, run_id, "\n", rows, proof_execution_end, "\n"]

fun last_log_block opens close log =
  let
    fun step (line, (open_block, done)) =
      if opens line then (SOME (line, []), done)
      else if String.isPrefix "... [holbuild: truncated" line then (NONE, done)
      else if line = close then (NONE, case open_block of SOME (header, rows) => SOME (header, rev rows) | NONE => done)
      else
        (case open_block of
             SOME (header, rows) => (SOME (header, line :: rows), done)
           | NONE => (open_block, done))
  in
    #2 (List.foldl step (NONE, NONE) (String.fields (fn c => c = #"\n") log))
  end

fun probe_handle_block log =
  Option.map #2 (last_log_block (fn line => line = probe_block_marker) probe_block_end log)

fun proof_execution_run log =
  Option.map (fn (header, rows) => (String.extract (header, size proof_execution_marker, NONE), rows))
    (last_log_block (String.isPrefix proof_execution_marker) proof_execution_end log)

val proof_log_row_prefixes = [probe_handle_prefix, "holbuild proof-execution\t", proof_execution_marker]
val proof_log_delimiters = [probe_block_marker, probe_block_end, proof_execution_end]

fun may_have_proof_log_metadata text =
  List.exists (fn fragment => String.isSubstring fragment text) (proof_log_row_prefixes @ proof_log_delimiters)

fun echoed_log text =
  if not (may_have_proof_log_metadata text) then text
  else
    let fun is_metadata line =
          List.exists (fn prefix => String.isPrefix prefix line) proof_log_row_prefixes orelse
          List.exists (fn delimiter => line = delimiter) proof_log_delimiters
    in String.concatWith "\n" (List.filter (not o is_metadata) (String.fields (fn c => c = #"\n") text)) end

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

fun sml_like_manifest_lines plan node stem =
  map load_name (ordered_loads plan node (stem o load_stem) (HolbuildBuildPlan.direct_project_deps plan node)) @
  [source_file node]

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

local
  val directory = ref (NONE : string option)
in
  fun session_checkpoints () = !directory
  fun with_session_checkpoints path run =
    let
      val _ = ensure_dir path
      val saved = !directory
      val _ = directory := SOME (FS.fullPath path)
    in
      (run () before directory := saved) handle e => (directory := saved; raise e)
    end
end

fun checkpoint_cache_root () =
  case session_checkpoints () of SOME path => path | NONE => HolbuildCache.cache_root ()

fun module_stores () =
  let
    val cache = HolbuildCacheConfig.cache_root ()
    val _ = ensure_dir cache
    val stores = HolbuildCache.theory_modules_dir (FS.fullPath cache)
  in
    FS.fullPath stores handle e as OS.SysErr (_, error) =>
      if error = SOME Posix.Error.noent then stores else raise e
  end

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

(* Older HOL installations lack some of what a child uses.  Compile [code]
   only after checking that [name] has the optional [values]. *)
fun with_structure_values name values code fallback =
  "val _ = case #lookupStruct PolyML.globalNameSpace " ^ HolbuildToolchain.sml_string name ^ " of " ^
  "NONE => " ^ fallback ^ " | SOME found => " ^
  "if List.all (Option.isSome o #lookupVal (PolyML.NameSpace.Structures.contents found)) " ^
  HolbuildToolchain.sml_list values ^ " then " ^
  "CompilerSpecific.quietbind " ^ HolbuildToolchain.sml_string code ^ " else " ^ fallback ^ ";"

fun if_structure_has name values code =
  with_structure_values name values code "()"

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

(* HOL writes a module as tmp-PID-SERIAL in the shared store before giving it
   its name.  Children in different PID namespaces can have the same pid, so
   each starts the serial at random. *)
val module_serial_line =
  if_theory_modules_has ["serial"]
    ("val _ = TheoryModules.serial := (let val input = BinIO.openIn \"/dev/urandom\" " ^
     "in Word8Vector.foldl (fn (byte, n) => n * 256 + Word8.toInt byte) 0 (BinIO.inputN (input, 6)) " ^
     "before BinIO.closeIn input end);")

val write_no_modules =
  if_structure_has "Meta" ["theoryModuleWriteLimit"] "val _ = Meta.theoryModuleWriteLimit := 0;"

(* The child policy's theory-module lines.  A remote action or a run-theory
   child only reads the host's modules: a separate writer adds them
   (write_missing_modules).  quietbind
   runs only the first declaration of its code, so each policy is one
   declaration; the loader's runs once the configuration has loaded HOL's
   module helper. *)
fun module_policy {read_only, store, base_state} =
  let
    val configure =
      "Meta.configureTheoryModuleCache {directory = " ^
      HolbuildToolchain.sml_string store ^ ", base_state = " ^
      HolbuildToolchain.sml_string base_state ^ "}"
  in
    (if read_only then
       if_structure_has "Meta" ["configureTheoryModuleCache", "theoryModuleWriteLimit"]
         ("val _ = (Meta.theoryModuleWriteLimit := 0; " ^ configure ^ ");")
     else if_structure_has "Meta" ["configureTheoryModuleCache"] ("val _ = " ^ configure ^ ";")) ^ "\n" ^
    module_serial_line ^ "\n" ^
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
fun missing_loads_line after_install =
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
    String.concatWith "; "
      (map (fn c => "CompilerSpecific.quietbind " ^ HolbuildToolchain.sml_string c) (code @ after_install)) ^
    ");\n"
  end

val statement_error_env = "HOLBUILD_STATEMENT_ERROR"

fun missing_load_policy () =
  case !checked_load_wrappers of
      InstallWrappers => ""
    | DefaultWrappers => if !report_missing_loads then missing_loads_line [] else ""
    | RequireWrappers =>
        "val _ = if Option.isSome (#lookupStruct PolyML.globalNameSpace \"HolbuildCheckedLoadWrappers\") then () " ^
        "else raise Fail \"checked state lacks missing-load reporting\";\n"

fun prepare_checked_preload path =
  if !checked_load_wrappers = InstallWrappers then
    write_text path
      (missing_loads_line ["structure HolbuildCheckedLoadWrappers = struct end"] ^ read_text path)
  else ()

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
      (* The child policy installs this shim before the cold preload loads HolbuildRuntime. *)
      "CompilerSpecific.quietbind \"val _ = (!HolbuildRuntime.on_edit_script_failure) ();\"; " ^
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
   so nothing it compiles is published there, unless it only reads it
   (module_policy). *)
val read_only_module_store = ref false
fun reads_module_store () = !read_only_module_store orelse HolbuildActionSandbox.active ()

fun write_child_policy_with {module_cache = use_module_cache} tc path =
  let
    val store = module_store tc
    val module_cache =
      module_policy {read_only = reads_module_store (), store = store,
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
       statement_error_line ^ missing_load_policy () ^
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

fun phase_mark_expression name =
  "(TextIO.output (TextIO.stdErr, \"\\nholbuild hol-phases " ^ name ^ "=\" ^ " ^
  "LargeInt.toString (Time.toMilliseconds (Time.now ())) ^ \"\\n\"); TextIO.flushOut TextIO.stdErr)"

(* Bind no names and start a fresh log line even after unterminated script output. *)
fun phase_mark_line name = "val _ = " ^ phase_mark_expression name ^ ";"

(* This stage file runs after the preload, including on checkpoint resume. *)
val script_start_file = "holbuild-script-start.sml"
val script_build_log_file = "holbuild-build.log"
val generated_script_file = ".hol/holbuild-script.sml"
val script_map_suffix = ".lines"
val script_timing_code_file = ".hol/holbuild-script-timing.sml"

fun write_theory_source path source_file source (declarations : HolbuildTheoryCheckpoints.declaration_scan) fragments =
  let
    val pragmas = #line_pragmas declarations
    (* Most theories have no line pragmas. When the analysis omitted their
       events, look up real pragmas only for scripts that could have them. *)
    val pragmas =
      if null pragmas andalso String.isSubstring "LINE" source then
        (#line_pragmas (HolbuildTheorySpans.scan_declarations source_file source)
         handle HolbuildTheoryCheckpoints.Error _ => [])
      else pragmas
    val {text, ranges} = HolbuildTheoryCheckpoints.stage_source source pragmas fragments
    fun row (start, stop, line) =
      String.concatWith " " (map Int.toString [start, stop, line]) ^ "\n"
    val map_path = path ^ script_map_suffix
  in
    write_text path text;
    (write_text map_path (String.concat (map row ranges)) handle Error _ => remove_file map_path)
  end

val script_active_file = ".hol/holbuild-script-active"
val script_finished_file = ".hol/holbuild-script-finished"
val script_error_file = ".hol/holbuild-script-error"
val deps_loaded_marker = ".hol/holbuild-deps-loaded"
val mark_deps_loaded = ref false

fun edit_parent_writer path =
  "HolbuildRuntime.write_lines " ^ HolbuildToolchain.sml_string path

fun edit_parent_event path =
  edit_parent_writer path ^
  " (map (fn thy => thy ^ \" \" ^ Theory.hash thy) (Theory.parents \"-\"))"

fun edit_failure_parent_event path =
  "let " ^ with_structure_values "HolbuildProbePoints" ["failure_parents"]
    ("val _ = " ^ edit_parent_writer path ^ " (HolbuildProbePoints.failure_parents ());")
    (edit_parent_event path) ^ " in () end"

val edit_failure_event = "(!HolbuildRuntime.on_edit_script_failure) ()"

fun write_script_error_recorder stage_dir =
  let
    val stage = Path.mkAbsolute {path = stage_dir, relativeTo = FS.getDir ()}
    val error_path = Path.concat (stage, script_error_file)
    fun write_recorder owner =
      let val file = error_path ^ "-" ^ owner ^ ".sml"
      in
        write_text file (String.concatWith "\n"
          ["val _ = let",
           "  nonfix sink error_path log_path recorded clear_error log_offset previous text start first last",
           "  val sink = " ^ owner ^ ".ERR_outstream",
           "  val error_path = " ^ HolbuildToolchain.sml_string error_path,
           "  val log_path = " ^ HolbuildToolchain.sml_string (Path.concat (stage, script_build_log_file)),
           "  val recorded = ref false",
           "  fun clear_error () = if !recorded then",
           "    ((HOLFileSys.remove error_path; recorded := false)",
           "     handle e as Portable.Interrupt => PolyML.Exception.reraise e | _ => ()) else ()",
           (* A project can replace fileSize with an arbitrary SML function. *)
           "  fun log_offset () = (TextIO.flushOut TextIO.stdOut; TextIO.flushOut TextIO.stdErr;",
           "    SOME (LargeInt.toString (OS.FileSys.fileSize log_path)))",
           "    handle e as Portable.Interrupt => PolyML.Exception.reraise e | _ => NONE",
           "  val previous = !sink",
           "in",
           "  sink := (fn text => let",
           "    val _ = clear_error ()",
           "    val start = log_offset ()",
           (* The literal pattern constrains the sink independently of project bindings. *)
           "    val _ = case text of \"\" => () | _ => ()",
           "    val () = previous text",
           "  in",
           "    case (start, log_offset ()) of",
           "        (SOME first, SOME last) =>",
           "          ((recorded := true; HolbuildRuntime.write_text error_path (first ^ \" \" ^ last))",
           "           handle IO.Io _ => () | OS.SysErr _ => ())",
           "      | _ => ()",
           "  end);",
           "  HolbuildClearScriptError := clear_error",
           "end;", ""]);
        HolbuildToolchain.sml_string file
      end
    val _ = remove_file error_path
    val kernel_recorder = write_recorder "HolKernel"
    val feedback_recorder = write_recorder "Feedback"
  in
    (* Project libraries can rebind the sink or the recorder's Basis operations. *)
    ["val HolbuildClearScriptError = ref (fn () => ());",
     "val _ = let",
     "  nonfix install file input read installed run code",
     "  fun install file = let",
     "    val input = HOLFileSys.openIn file",
     "    val {read, ...} = HOLSource.streamToReader {quietOpen = true, print = fn _ => ()} file input",
     "    val installed = ref false",
     "    fun run (_, NONE) () = ()",
     "      | run (_, SOME code) () = let val _ = code () in installed := true end",
     "  in PolyML.compiler (read,",
     "       [PolyML.Compiler.CPOutStream (fn _ => ()), PolyML.Compiler.CPCompilerResultFun run]) ();",
     "     HOLFileSys.closeIn input; !installed",
     "  end",
     "in install " ^ kernel_recorder ^ " orelse install " ^ feedback_recorder,
     "end;"]
  end

(* Keep this separately compiled diagnostic out of the driver when a loaded
   library or restored prefix has shadowed the Basis bindings it needs. *)
fun script_gap_timing_lines sig_path =
  ["structure HolbuildScriptTiming = struct",
   "  type phrase = {first : int, last : int, ms : LargeInt.int}",
   "  type stretch = {first : int, last : int, ms : LargeInt.int, slow : phrase option}",
   "  type phrase_start = (LargeInt.int * LargeInt.int) option * LargeInt.int",
   "  val clock = ref (NONE : (LargeInt.int ref * (string * LargeInt.int) list ref) option)",
   "  val stretch = ref (NONE : stretch option)",
   "  val longest = ref ([] : stretch list)",
   "  val export = ref (NONE : LargeInt.int option)",
   (* Saved proof points must not retain the active reader and its source buffer. *)
   "  val pending_phrase = ref (NONE : phrase_start option)",
   "  val reported = ref false",
   "  val active_range = ref (NONE : (int * int) option)",
   "  val last_span = ref (NONE : (int * int) option)",
   "  fun observe action = SOME (action ())",
   "    handle e as SML90.Interrupt => PolyML.Exception.reraise e | _ => NONE",
   "  fun ms_now () = Time.toMilliseconds (Time.now ())",
   "  fun nonnegative n = LargeInt.max (0, n)",
   "  fun phase () = Option.map (fn (part, phases) =>",
   "      (!part, case List.find (fn (name, _) => name = \"holgap\") (!phases) of",
   "          NONE => 0 | SOME (_, ms) => ms)) (!clock)",
   "  fun combine (SOME (a, b), SOME (c, d)) = SOME (Int.min (a, c), Int.max (b, d))",
   "    | combine (NONE, range) = range",
   "    | combine (range, NONE) = range",
   "",
   "  (* Use the staged reader's line difference within each source slice. Its",
   "     starting line comes from the original script, including any pragmas. *)",
   "  fun source_extent ranges fileline (first, last) =",
   "    let",
   "      val count = Vector.length ranges",
   "      fun find low high =",
   "        if low = high then low else",
   "        let val mid = (low + high) div 2",
   "            val (_, stop, _) = Vector.sub (ranges, mid)",
   "        in if stop <= first then find (mid + 1) high else find low mid end",
   "      fun scan index extent =",
   "        if index = count then extent else",
   "        let val (start, stop, line) = Vector.sub (ranges, index)",
   "        in if start >= last then extent else",
   "           let",
   "             val base = #line ((fileline : int -> HOLSource.fileline) start)",
   "             fun line_at p = line + (#line (fileline p) - base)",
   "             val bounds = (line_at (Int.max (start, first)), line_at (Int.min (stop, last) - 1))",
   "           in scan (index + 1) (combine (extent, SOME bounds)) end",
   "        end",
   "    in",
   "      if first >= last then NONE else scan (find 0 count) NONE",
   "    end",
   "",
   "  (* Follow HOLSource's chunk look-ahead for the compiler's line callback.",
   "     Take timing locations from the top-level spans actually read. *)",
   "  fun mapped_reader ranges (options : HOLSource.args) filename input =",
   "    let",
   "      val queued = ref ([] : (int * (int * int) option * string) list)",
   "      val spans = ref ([] : (int * int) list)",
   "      val outer = ref (NONE : (int * int) option)",
   "      fun start_span span =",
   "        (if null (!spans) then outer := SOME span else (); spans := span :: !spans)",
   "      fun stop_span () =",
   "        (spans := tl (!spans); if null (!spans) then outer := NONE else ())",
   "      fun append text =",
   "        let val offset = case !spans of [] => 0 | (first, _) :: _ => first",
   "        in queued := (offset, !outer, text) :: !queued end",
   "      val {fileline, push} = HOLSource.ToSML.mkPushTranslator",
   "        {read = fn _ => HOLFileSys.input input, filename = filename,",
   "         quietOpen = #quietOpen options, parseError = HOLSourceParser.filelineParseError (#print options)}",
   "        {str = append, startSpan = start_span, stopSpan = stop_span}",
   "      val done = ref false",
   "      val current = ref 0",
   "      fun next () =",
   "        case !queued of",
   "            (offset, span, text) :: more => (queued := more; current := offset; (span, text))",
   "          | [] => if !done then (NONE, \"\")",
   "                  else (done := push (); queued := rev (!queued); next ())",
   "      val ahead = ref (next ())",
   "      val text = ref \"\"",
   "      val index = ref 0",
   "      val ended = ref false",
   "      val extent = source_extent ranges fileline",
   "      fun note_span span =",
   "        if SOME span = !last_span then ()",
   "        else",
   "          (last_span := SOME span;",
   "           case observe (fn () => extent span) of",
   "               SOME range => active_range := combine (!active_range, range)",
   "             | NONE => ())",
   "      fun read () =",
   "        if !ended then NONE",
   "        else if !index < size (!text) then SOME (String.sub (!text, !index)) before index := !index + 1",
   "        else",
   "          let val (span, chunk) = !ahead",
   "          in",
   "            if chunk = \"\" then (ended := true; NONE)",
   "            else",
   "              (ahead := next (); text := chunk; index := 0;",
   "               if chunk = \";\" orelse Char.isSpace (String.sub (chunk, 0)) then ()",
   "               else Option.app note_span span;",
   "               read ())",
   "          end",
   "    in {read = read, fileline = fn () => fileline (!current), eof = fn () => !ended} end",
   "",
   "  fun open_reader options filename input =",
   "    let",
   "      fun load_ranges () =",
   "        let",
   "          val stream = TextIO.openIn (filename ^ " ^ HolbuildToolchain.sml_string script_map_suffix ^ ")",
   "          val text = (TextIO.inputAll stream before TextIO.closeIn stream)",
   "                     handle e => (TextIO.closeIn stream; PolyML.Exception.reraise e)",
   "          fun row line =",
   "            case map (valOf o Int.fromString) (String.tokens Char.isSpace line) of",
   "                [start, stop, line] => (start, stop, line)",
   "              | _ => raise Fail \"invalid script source range\"",
   "        in Vector.fromList (map row (String.tokens (fn c => c = #\"\\n\") text)) end",
   "    in",
   "      case observe load_ranges of",
   "          SOME ranges => mapped_reader ranges options filename input",
   "        | NONE => HOLSource.streamToReader options filename input",
   "    end",
   "  fun add first last ms phrase =",
   "    if ms <= 0 then ()",
   "    else stretch := SOME (case !stretch of",
   "        NONE => {first = first, last = last, ms = ms, slow = phrase}",
   "      | SOME old =>",
   "          {first = Int.min (first, #first old), last = Int.max (last, #last old),",
   "           ms = ms + #ms old,",
   "           slow = case (phrase, #slow old) of",
   "               (SOME p, SOME q) => if #ms p > #ms q then phrase else #slow old",
   "             | (NONE, keep) => keep | (candidate, NONE) => candidate})",
   "  fun close () =",
   "    let",
   "      fun insert 0 _ rows = rows",
   "        | insert _ (row : stretch) [] = [row]",
   "        | insert budget row (head :: rest) =",
   "            if #ms row > #ms head then row :: head :: rest",
   "            else head :: insert (budget - 1) row rest",
   "      fun retain row =",
   "        let val rows = insert 4 row (!longest)",
   "        in longest := List.take (rows, Int.min (List.length rows, 4)) end",
   "    in (case !stretch of SOME row => retain row | NONE => ()); stretch := NONE end",
   "  fun record completed (before_phase, started) (after_phase, ended) =",
   "    let",
   "      val exporting = completed andalso (case !export of SOME _ => false | NONE =>",
   "        (HolbuildRuntime.readable " ^ HolbuildToolchain.sml_string sig_path ^ " handle OS.SysErr _ => false))",
   "      val elapsed = nonnegative (ended - started)",
   "      val range = !active_range",
   "      fun source_time ms identify =",
   "        case range of",
   "            SOME (first, last) => if exporting then () else",
   "              add first last ms (if identify then SOME {first = first, last = last, ms = ms} else NONE)",
   "          | NONE => ()",
   "      fun whole_phrase () = if completed then source_time elapsed true else ()",
   "    in",
   "      if exporting then export := SOME elapsed else ();",
   "      case (before_phase, after_phase) of",
   "          (NONE, NONE) => whole_phrase ()",
   "        | (SOME (previous, old_gap), SOME (latest, new_gap)) =>",
   "            if previous = latest then whole_phrase ()",
   "            else (source_time (nonnegative (new_gap - old_gap - nonnegative (started - previous))) false;",
   "                  close (); if completed then source_time (nonnegative (ended - latest)) false else ())",
   "        | _ => stretch := NONE",
   "    end",
   "  fun sample completed initial = General.ignore (observe (fn () =>",
   "    let val ended = ms_now ()",
   "    in record completed initial (phase (), ended) end))",
   "  fun timed compile =",
   "    case observe (fn () => (phase (), ms_now ())) of",
   "        NONE => compile ()",
   "      | SOME initial =>",
   "          let",
   "            val _ = (pending_phrase := SOME initial; active_range := NONE; last_span := NONE)",
   "            val () = compile ()",
   "          in pending_phrase := NONE; sample true initial end",
   "  fun report completed = if !reported then () else",
   "    let",
   "      val _ = reported := true",
   "      val _ = case (completed, !pending_phrase) of",
   "          (false, SOME initial) => sample false initial | _ => ()",
   "      fun range first last = Int.toString first ^ \"-\" ^ Int.toString last",
   "      fun seconds ms = Time.fmt 3 (Time.fromMilliseconds ms)",
   "      fun row kind ({first, last, ms, slow} : stretch) =",
   "        String.concat [\"holbuild script-timing kind=\", kind, \" seconds=\", seconds ms,",
   "          \" lines=\", range first last,",
   "          case slow of NONE => \"\" | SOME p =>",
   "            \" longest-phrase=\" ^ range (#first p) (#last p) ^ \" phrase-seconds=\" ^ seconds (#ms p), \"\\n\"]",
   "      val rows = map (row \"gap\") (!longest) @",
   "        (case (completed, !stretch) of (true, SOME tail) => [row \"tail\" tail] | _ => []) @",
   "        (case !export of NONE => [] | SOME ms => [\"holbuild script-timing kind=export seconds=\" ^ seconds ms ^ \"\\n\"])",
   "    in",
   "      if null rows then () else HolbuildBoundedOutput.text (TextIO.stdErr, \"\\n\" ^ String.concat rows)",
   "    end",
   "  fun finish completed = General.ignore (observe (fn () => report completed))",
   "  val _ = observe (fn () => (OS.Process.atExit (fn () => finish false);",
   "    HolbuildScriptInstrumentation := {open_reader = open_reader, phrase = timed, finish = fn () => finish true}))",
   "end;"]

fun write_theory_script_start scan edit_parents time_declarations record_script_error path source_file sig_path =
  (* QUse checks for parse errors after evaluating the translated declaration.
     A recovered proof can run indefinitely before that check. *)
  let
    val abort = if time_declarations then "(!HolbuildAbortDeclaration) (); " else ""
    val failure_report = Option.map (fn path => edit_failure_parent_event path ^ "; " ^ phase_mark_expression "holscriptend") edit_parents
    val failure_event = if isSome edit_parents then edit_failure_event ^ "; " else ""
    val pending_failure = if isSome edit_parents then "(!HolbuildRuntime.on_edit_exception) e; " else ""
    val scan_interrupt =
      if scan then "(case e of Interrupt => (!HolbuildRuntime.on_scan_interrupt) () | _ => ()); "
      else ""
    val compile = "PolyML.compiler (read, [PolyML.Compiler.CPFileName file, PolyML.Compiler.CPLineNo line]) ()"
    val compile_one =
      if time_declarations orelse scan then
        "(" ^ compile ^ " handle e => (" ^ abort ^
        (if scan then "if (!HolbuildRuntime.is_scan_export_rejection) e then () else " else "") ^
        "PolyML.Exception.reraise e))"
      else compile
    (* A batch HOL error exits inside the sink caller. Ordinary returns and
       exceptions escaping the declaration must discard any earlier record. *)
    val clear_error = if record_script_error then "(!HolbuildClearScriptError) (); " else ""
    val recorder = if record_script_error then write_script_error_recorder (Path.dir path) else []
    val stage = Path.dir path
    val _ = write_text (Path.concat (stage, script_timing_code_file))
              (String.concatWith "\n" (script_gap_timing_lines sig_path) ^ "\n")
    val _ = write_text (Path.concat (stage, HolbuildTheoryCheckpoints.script_clock_file))
              "val _ = HolbuildScriptTiming.clock := SOME (HolbuildProofRuntime.hol_part_end_ref, HolbuildProofRuntime.hol_phases_ref);\n"
  in
  write_text path (String.concatWith "\n" (
    [phase_mark_line "holscriptstart",
     "val HolbuildBindScriptDiagnostic = let",
     "  nonfix holbuild_bind holbuild_path holbuild_input holbuild_read holbuild_result holbuild_code holbuild_structure",
     "  fun holbuild_bind holbuild_path = let",
     "    val holbuild_input = HOLFileSys.openIn holbuild_path",
     "    val {read = holbuild_read, ...} = HOLSource.streamToReader {quietOpen = true, print = fn _ => ()} holbuild_path holbuild_input",
     "    fun holbuild_result (_, NONE) () = ()",
     "      | holbuild_result (_, SOME holbuild_code) () =",
     "          (case #structures (holbuild_code ()) of",
     "               [holbuild_structure] => #enterStruct PolyML.globalNameSpace holbuild_structure",
     "             | _ => ())",
     "  in",
     "    PolyML.compiler (holbuild_read, [PolyML.Compiler.CPOutStream (fn _ => ()),",
     "       PolyML.Compiler.CPCompilerResultFun holbuild_result]) ();",
     "    HOLFileSys.closeIn holbuild_input",
     "  end in holbuild_bind end;",
     "val _ = HolbuildRuntime.on_edit_script_failure := (fn () => (" ^ getOpt (failure_report, "()") ^ "));",
     "val HolbuildScriptInstrumentation = ref",
     "  {open_reader = HOLSource.streamToReader,",
     "   phrase = fn holbuild_compile => case holbuild_compile () of () => (),",
     "   finish = fn () => ()};",
     "val _ = HolbuildBindScriptDiagnostic " ^ HolbuildToolchain.sml_string script_timing_code_file ^ ";",
     "val HolbuildQUseFailOnError = ref false;"] @
    ["val _ = Listener.remove_listener Theory.delta_hook \"holbuild verdict\";"] @
    (if !mark_deps_loaded then
       ["val _ = TextIO.closeOut (TextIO.openOut " ^ HolbuildToolchain.sml_string deps_loaded_marker ^ ");"]
     else []) @
    (if time_declarations then ["val HolbuildAbortDeclaration = ref (fn () => ());"] else []) @
    [if_structure_has "QUse" ["failOnError"] "val HolbuildQUseFailOnError = QUse.failOnError;"] @
    recorder @
    ["val _ = let",
     "  val file = " ^ HolbuildToolchain.sml_string (Path.file source_file),
     "  val active = " ^ HolbuildToolchain.sml_string script_active_file,
     "  val marked = OS.FileSys.access (" ^ HolbuildToolchain.sml_string probe_config_file ^ ", [])",
     "  fun parse_error msg = (" ^ clear_error ^ abort ^ failure_event ^ "TextIO.print msg; OS.Process.exit OS.Process.failure)",
     "  val holbuild_generated = " ^ HolbuildToolchain.sml_string generated_script_file,
     "  val input = HOLFileSys.openIn holbuild_generated",
     "  val _ = if marked then TextIO.closeOut (TextIO.openOut active) else ()",
     (* The staged source restores the original name at its FILE pragma. *)
     "  val {open_reader = holbuild_open_reader, phrase = holbuild_time_phrase, finish = holbuild_finish_script} = !HolbuildScriptInstrumentation",
     "  val {read, fileline, eof} = holbuild_open_reader {quietOpen = false, print = parse_error} holbuild_generated input",
     "  fun line () = #line (fileline ()) + 1",
     "in",
     (* HOL's uncaught exception can otherwise share the last line of script output. *)
     "  (while not (eof ()) do (",
     "    holbuild_time_phrase (fn () => " ^ compile_one ^ ");",
     "    " ^ clear_error ^ "if !HolbuildQUseFailOnError andalso QUse.hadError () then " ^
       (if time_declarations then "(" ^ abort ^ failure_event ^ "OS.Process.exit OS.Process.failure)" else "OS.Process.exit OS.Process.failure") ^
       " else ())",
     "   handle e => (",
     "     ((TextIO.flushOut TextIO.stdOut; TextIO.output (TextIO.stdErr, \"\\n\");",
     "       TextIO.flushOut TextIO.stdErr) handle IO.Io _ => () | OS.SysErr _ => ());",
     "     " ^ clear_error ^ scan_interrupt ^ pending_failure ^ failure_event ^ "PolyML.Exception.reraise e));",
     "  if marked then OS.FileSys.rename {old = active, new = " ^ HolbuildToolchain.sml_string script_finished_file ^ "} else ();",
     "  HOLFileSys.closeIn input;",
     "  holbuild_finish_script ()",
     "end;", ""]))
  end

(* The exporter marks when the script ended (holscriptend) and, unless
   CHECK_ONLY, when the theory was exported (holexportend).
   PIPELINED: whether the child defers its proofs (deferred_source), so it
   publishes its outline after the export and then proves them.  CHECK_ONLY:
   the child exports nothing, and only reports its peak memory. *)
fun write_theory_exporter {sig_path, path, parents_report, mldeps_report, pipelined, check_only,
                           verdict_ready, edit_parents, scan} =
  let
    val script_end = phase_mark_line "holscriptend"
    val finish_declarations = if_structure_has "HolbuildProbePoints" ["finish_declarations"]
      "val _ = HolbuildProbePoints.finish_declarations ();"
    fun finish_edit path =
      [if_structure_has "HolbuildProofRuntime" ["discard_edit_failure"]
         "val _ = HolbuildProofRuntime.discard_edit_failure ();",
       with_structure_values "HolbuildProbePoints" ["finish_edit_declarations"]
         ("val _ = HolbuildProbePoints.finish_edit_declarations (" ^
          edit_parent_writer path ^ ") (fn () => " ^ phase_mark_expression "holscriptend" ^ ");")
         ("let val _ = " ^ edit_parent_event path ^ ";\n" ^ script_end ^ "\n" ^
          finish_declarations ^ "\nin () end")]
    val barrier =
      case verdict_ready of
          NONE => [script_end]
        | SOME ready =>
            (case edit_parents of SOME file => finish_edit file | NONE => [script_end, finish_declarations]) @
            [if_structure_has "HolbuildProofRuntime" ["print_hol_phases"]
               "val _ = (HolbuildProofRuntime.print_hol_phases true; TextIO.flushOut TextIO.stdErr);",
             "val _ = let val ready = " ^ HolbuildToolchain.sml_string ready ^
             " in TextIO.closeOut (TextIO.openOut ready); " ^
             "while OS.FileSys.access (ready, []) do OS.Process.sleep (Time.fromMilliseconds 1) end;"]
    val peak_rss = peak_rss_report_line (Path.concat(Path.dir path, peak_rss_report_name))
    val export = "HolbuildRuntime.export_theory_if_needed " ^ HolbuildToolchain.sml_string sig_path
    val lines =
      (if scan then [if_structure_has "HolbuildProofRuntime" ["finish_scan"]
                       "val _ = HolbuildProofRuntime.finish_scan ();"] else []) @
      barrier @
      (if check_only then [peak_rss] else
      (if isSome edit_parents then [phase_mark_line "holexportstart"] else []) @
      generated_metadata_report_lines {parents_report = parents_report,
                                       mldeps_report = mldeps_report} @
      ["val _ = " ^ export ^ ";"] @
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

fun build_metadata_root_at root = Path.concat(root, ".holbuild/dep")

fun build_metadata_path_at root {package, source} =
  Path.concat(Path.concat(build_metadata_root_at root, package), source ^ ".key")

val build_metadata_path = build_metadata_path_at o project_artifact_root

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

fun extra_output_registry_root root = Path.concat(root, ".holbuild/extra-outputs")

fun extra_output_claim_path root output =
  Path.concat(Path.concat(extra_output_registry_root root, "owners"),
              HolbuildHash.string_sha256 output ^ ".owner")

fun extra_output_owner_key (ExtraOutputOwner {package, source, ...}) =
  HolbuildHash.string_sha256 (package ^ "\000" ^ source)

fun extra_output_action_path root owner =
  Path.concat(Path.concat(extra_output_registry_root root, "actions"),
              extra_output_owner_key owner ^ ".outputs")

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

fun read_extra_output_claim path output =
  case (SOME (read_text path) handle e => if HolbuildCache.missing_file e then NONE else raise e) of
      NONE => NONE
    | SOME text =>
      let val (owner, recorded_output) = parse_extra_output_claim path text
      in
        if recorded_output = output then SOME owner
        else raise Error ("extra-output ownership record path mismatch: " ^ path)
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

fun recorded_extra_outputs_at root owner =
  let val path = extra_output_action_path root owner
  in
    if not (extra_output_registry_path_exists path) then []
    else parse_extra_output_action path owner (read_text path)
  end

fun scoped_extra_outputs scope outputs =
  if null outputs then []
  else case scope () of
      NONE => outputs
    | SOME dir => List.filter (String.isPrefix (dir ^ "/") o normalize_path) outputs

fun extra_output_scope project node () =
  if package node = HolbuildProject.root_package_name project then NONE
  else SOME (HolbuildBuildPlan.extra_output_path node ".")

fun recorded_extra_outputs project node =
  scoped_extra_outputs (extra_output_scope project node)
    (recorded_extra_outputs_at (project_artifact_root project) (extra_output_owner node))

fun member_string value values = List.exists (fn existing => existing = value) values

local
  val claim_mutex = Mutex.mutex ()

  fun with_claim_lock root f =
    (Mutex.lock claim_mutex;
     (HolbuildFileLock.with_exclusive_path_wait
        {path = Path.concat (extra_output_registry_root root, "registry.lock")} f
      handle e => (Mutex.unlock claim_mutex; raise e))
     before Mutex.unlock claim_mutex)

  fun owner_declares plan (owner as ExtraOutputOwner {logical, ...}) output =
    List.exists
      (fn node =>
         same_extra_output_owner (owner, extra_output_owner node) andalso
         #kind (HolbuildBuildPlan.source_of node) = HolbuildSourceIndex.TheoryScript andalso
         List.exists (fn declaration => HolbuildBuildPlan.extra_output_path node declaration = output)
           (HolbuildSourceIndex.extra_output_declarations (source_file node)))
      (HolbuildBuildPlan.lookup plan logical)

  (* Once another theory can replace these bytes, the old theory must restore
     its outputs if it returns with the same input key. *)
  fun invalidate_owner_metadata root (ExtraOutputOwner {package, source, ...}) =
    let
      val path = normalize_path (build_metadata_path_at root {package = package, source = source})
      val root = normalize_path (build_metadata_root_at root)
    in
      if String.isPrefix (root ^ "/") path then
        (FS.remove path handle e => if HolbuildFileUtil.missing_entry e then () else raise e)
      else raise Error ("extra-output owner has an invalid metadata path: " ^ path)
    end
in

fun claim_extra_outputs_at root owner still_declares outputs =
  let
    fun change output =
      let val path = extra_output_claim_path root output
      in
        case read_extra_output_claim path output of
            NONE => SOME (path, output, NONE)
          | SOME existing =>
              if same_extra_output_owner (owner, existing) then NONE
              else if still_declares existing output then
                raise Error ("extra output is already owned: " ^ output ^ " by " ^
                             extra_output_owner_text existing)
              else SOME (path, output, SOME existing)
      end
    fun update remaining =
      let
        val changes = List.mapPartial change remaining
        val applied = ref []
        fun apply (entry as (path, output, previous)) =
          (Option.app (invalidate_owner_metadata root) previous;
           write_text path (extra_output_claim_text owner output);
           applied := entry :: !applied)
        fun undo (path, _, NONE) = remove_file path
          | undo (path, output, SOME previous) =
              write_text path (extra_output_claim_text previous output)
      in
        List.app apply changes
        handle e => (List.app (fn entry => undo entry handle Error _ => ()) (!applied);
                     raise e)
      end
    fun scan [] = ()
      | scan (remaining as output :: rest) =
          let
            val already_owned =
              case read_extra_output_claim (extra_output_claim_path root output) output of
                  SOME existing => same_extra_output_owner (owner, existing)
                | NONE => false
          in
            if already_owned then scan rest
            else with_claim_lock root (fn () => update remaining)
          end
  in
    scan outputs
  end

fun claim_extra_outputs project plan node =
  claim_extra_outputs_at (project_artifact_root project) (extra_output_owner node) (owner_declares plan)

local
  fun release root owner strict output =
    let val claim_path = extra_output_claim_path root output
    in
      case read_extra_output_claim claim_path output of
          SOME existing =>
            if same_extra_output_owner (owner, existing) then
              (remove_file output; remove_file claim_path)
            else ()
        | NONE =>
            if strict andalso extra_output_registry_path_exists output then
              raise Error ("extra output has no ownership record; refusing to remove: " ^ output)
            else ()
    end

  fun require_claims root owner outputs =
    let
      fun require output =
        case read_extra_output_claim (extra_output_claim_path root output) output of
            SOME existing =>
              if same_extra_output_owner (owner, existing) then ()
              else raise Error ("extra-output ownership changed before install: " ^ output)
          | NONE => raise Error ("extra-output claim disappeared before install: " ^ output)
    in List.app require outputs end
in

fun release_extra_output root owner strict output =
  with_claim_lock root (fn () => release root owner strict output)

fun with_owned_extra_outputs project plan node f =
  let
    val outputs = source_extra_output_paths plan node
    val root = project_artifact_root project
  in
    if null outputs then f ()
    else with_claim_lock root (fn () => (require_claims root (extra_output_owner node) outputs; f ()))
  end

fun materialize_extra_outputs_at root owner scope outputs install =
  let
    val recorded = recorded_extra_outputs_at root owner
    val previous = scoped_extra_outputs scope recorded
  in
    if null recorded andalso null outputs then install ()
    else with_claim_lock root (fn () =>
      let
        val _ = require_claims root owner outputs
        val _ = install ()
        val obsolete = List.filter (fn output => not (member_string output outputs)) previous
        val _ = List.app (release root owner true) obsolete
        val action_path = extra_output_action_path root owner
      in
        if null outputs then remove_file action_path
        else write_text action_path (extra_output_action_text owner outputs)
      end)
  end

end
end

fun materialize_extra_outputs project node =
  materialize_extra_outputs_at (project_artifact_root project) (extra_output_owner node)
    (extra_output_scope project node)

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
    val root = extra_output_registry_root (project_artifact_root project)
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
    val root = project_artifact_root project
    val owner = extra_output_owner node
    val recorded = recorded_extra_outputs project node
    val current = source_extra_output_paths plan node
    val unrecorded = List.filter (fn output => not (member_string output recorded)) current
    val _ = List.app (release_extra_output root owner true) recorded
    val _ = List.app (release_extra_output root owner false) unrecorded
  in
    remove_file (extra_output_action_path root owner)
  end

end

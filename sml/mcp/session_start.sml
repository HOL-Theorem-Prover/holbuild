(* Where a file-tool session starts a script's theorem: from a saved probe
   point, from the script's prefix up to the theorem, or from the finished
   theory.  Point chains are read from the generation file a probe-point
   handle names; the theory-built check is installed by commands.sml through
   theory_built_hook so this module stays free of toolchain loading. *)

structure HolbuildMcpSessionStart =
struct

datatype start =
    Point of {chain : string list, path : string}
  | Prefix of {theory : string, upto : int}
  | Theory of string
  | NoStart of string

(* Asked whether THEORY (the bare name of a `new_theory` line) is built for
   its current source. *)
val theory_built_hook : (string * string -> bool) ref = ref (fn _ => false)

fun resolve_path file =
  let
    val abs = if OS.Path.isAbsolute file then file
              else OS.Path.concat (OS.FileSys.getDir (), file)
  in
    (OS.FileSys.realPath abs handle _ => OS.Path.mkCanonical abs handle _ => abs)
  end

fun read_text path = HolbuildFileUtil.read_text (resolve_path path)

(* The bare theory name a script declares with `new_theory "X"`. *)
fun theory_of_text text =
  let
    fun quoted [] = NONE
      | quoted (#"\"" :: rest) =
          let
            fun take [] acc = implode (rev acc)
              | take (#"\"" :: _) acc = implode (rev acc)
              | take (c :: more) acc = take more (c :: acc)
          in SOME (take rest []) end
      | quoted (_ :: rest) = quoted rest
    fun after_word [] = NONE
      | after_word (chars as (c :: rest)) =
          if String.isPrefix "new_theory" (implode (List.take (chars, Int.min (10, length chars))))
          then quoted rest
          else after_word rest
    fun header [] = NONE
      | header (line :: rest) =
          (case String.tokens Char.isSpace line of
               ["Theory", name] => SOME name
             | _ => header rest)
  in
    case header (String.fields (fn c => c = #"\n") text) of
        SOME name => SOME name
      | NONE => after_word (String.explode text)
  end

fun theory_of_file file =
  (case theory_of_text (read_text file) of
       SOME name => SOME name
     | NONE =>
         let val base = OS.Path.base file
         in SOME (if String.isSuffix ".sml" base
                  then String.substring (base, 0, size base - 4) ^ "Theory"
                  else base ^ "Theory") end)
  handle _ => NONE

fun theory_target theory =
  if String.isSuffix "Theory" theory then theory else theory ^ "Theory"

(* A declaration line of the same shape outline recognizes, with its byte
   offset. *)
fun declarations text =
  let
    fun is_kind w = List.exists (fn k => k = w) HolbuildMcpScript.kinds
    fun scan acc [] = rev acc
      | scan acc ((offset, line) :: rest) =
          let
            val trimmed = HolbuildMcpScript.trim_left line
            val kind = HolbuildMcpScript.word trimmed
          in
            if is_kind kind then
              let
                val after = HolbuildMcpScript.trim_left
                              (String.substring (trimmed, size kind, size trimmed - size kind))
                val name = HolbuildMcpScript.word after
              in
                scan ({kind = kind, name = name, offset = offset} :: acc) rest
              end
            else scan acc rest
          end
  in
    scan [] (HolbuildMcpScript.lines text)
  end

fun is_theorem_kind ({kind, ...} : {kind : string, name : string, offset : int}) =
  kind = "Theorem" orelse kind = "Triviality"

type target = {decls : {kind : string, name : string, offset : int} list,
               index : int, name : string, offset : int, text : string, file_hash : string}

fun target_of (text, theorem) =
  let
    val decls = declarations text
    fun loop i [] = NONE
      | loop i (d :: rest) =
          if #name d = theorem andalso is_theorem_kind d then SOME (i, d) else loop (i + 1) rest
  in
    case loop 0 decls of
        SOME (index, {offset, ...}) =>
          SOME ({decls = decls, index = index, name = theorem, offset = offset, text = text,
                 file_hash = HolbuildHash.string_sha256 text} : target)
      | NONE => NONE
  end

(* The script text before THEOREM's declaration line, with the names of the
   Theorem/Triviality declarations it precedes, in order. *)
fun prefix_of {file, theorem} =
  let
    val text = read_text file
  in
    case target_of (text, theorem) of
        SOME ({decls, index, offset, ...} : target) =>
          let
            val earlier = List.take (decls, index)
            val names = List.map #name (List.filter is_theorem_kind earlier)
          in
            SOME {text = String.substring (text, 0, offset), theorems_before = names, upto = offset}
          end
      | NONE => NONE
  end
  handle _ => NONE

(* --- probe-point discovery ---------------------------------------------- *)

fun split_eq token =
  case String.fields (fn c => c = #"=") token of
      [] => NONE
    | key :: rest =>
        SOME (key, if null rest then "" else String.concatWith "=" rest)

fun parse_handle line =
  let
    val fields = String.fields (fn c => c = #"\t") line
    fun loop acc [] = SOME (rev acc)
      | loop acc (token :: rest) =
          (case split_eq token of
               SOME kv => loop (kv :: acc) rest
             | NONE => NONE)
  in
    if List.exists (fn f => String.isPrefix "holbuild probe-point" f) (List.take (fields, Int.min (1, length fields)))
    then loop [] (List.tl fields) else NONE
  end
  handle _ => NONE

fun field key pairs =
  case List.find (fn (k, _) => k = key) pairs of
      SOME (_, v) => SOME v
    | NONE => NONE

fun same_theory theory htheory =
  htheory = theory orelse htheory = theory_target theory orelse theory_target htheory = theory

fun is_saved_theory theory pairs =
  (case (field "state" pairs, field "theory" pairs, field "file" pairs) of
       (SOME "saved", SOME htheory, SOME _) => same_theory theory htheory
     | _ => false)

(* The chains a generation file names, oldest first, as probe-points' loader
   takes them. *)
fun chain_of_generation genfile =
  let
    val text = HolbuildFileUtil.read_text genfile
    fun shas () =
      List.mapPartial
        (fn line =>
           case String.tokens Char.isSpace line of
               "state" :: sha :: _ => SOME sha
             | _ => NONE)
        (String.fields (fn c => c = #"\n") text)
    val dir = OS.Path.dir (OS.Path.mkCanonical genfile)
  in
    SOME (List.map (fn sha => OS.Path.concat (dir, sha)) (rev (shas ())))
  end
  handle _ => NONE

fun resolve_handle theory ({file_hash, decls, index, offset, name, ...} : {file_hash : string,
                     decls : {kind : string, name : string, offset : int} list,
                     index : int, offset : int, name : string, text : string}, seq, pairs) =
  let
    fun int_field key = case field key pairs of
                            SOME s => Int.fromString s
                          | NONE => NONE
    fun decl_index decl =
      let
        fun loop i [] = NONE
          | loop i (d :: rest) = if #name d = decl then SOME i else loop (i + 1) rest
      in loop 0 decls end
  in
    case (field "theory" pairs, field "file" pairs, field "state" pairs,
          field "family" pairs, field "point" pairs, field "gen" pairs,
          field "decl" pairs, int_field "decl_start") of
        (SOME htheory, SOME hfile, SOME "saved", SOME family, SOME point, SOME gen,
         SOME hdecl, SOME hdecl_start) =>
          if not (same_theory theory htheory) then NONE
          else if hfile <> file_hash then NONE
          else
            let
              val allowed =
                case decl_index hdecl of
                    SOME i => i <= index
                  | NONE => hdecl_start >= 0 andalso hdecl_start <= offset
              val is_target = hdecl = name
            in
              if not allowed then NONE
              else
                let
                  val genfile = OS.Path.concat (OS.Path.concat
                                  (HolbuildBuildExecCheckpointStorage.share_store (HolbuildCache.cache_root ()), family),
                                  point ^ "." ^ gen ^ ".gen")
                  val rank = (if is_target then 1 else 0, hdecl_start, seq)
                in
                  case chain_of_generation genfile of
                      SOME chain => SOME (rank, (chain, genfile))
                    | NONE => NONE
                end
            end
      | _ => NONE
  end

fun find_point theory (t as {file_hash, text, ...} : target) =
  let
    fun dirs dir =
      if not (HolbuildFileUtil.is_dir dir) then []
      else
        let
          val stream = OS.FileSys.openDir dir
          fun loop acc =
            case OS.FileSys.readDir stream of
                NONE => rev acc
              | SOME name =>
                  if name = "." orelse name = ".." then loop acc
                  else loop (OS.Path.concat (dir, name) :: acc)
          val result = loop [] handle e => (OS.FileSys.closeDir stream; raise e)
        in
          OS.FileSys.closeDir stream;
          result
        end
    fun root_from cwd =
      let
        fun up dir =
          if HolbuildFileUtil.path_exists (OS.Path.concat (dir, ".holbuild")) then dir
          else let val parent = OS.Path.dir dir
               in if parent = dir then cwd else up parent end
      in up (OS.Path.mkCanonical cwd) handle _ => cwd end
    val root = root_from (OS.FileSys.getDir ())
    val current = OS.Path.concat (OS.Path.concat (root, ".holbuild"), "logs/current")
    val logs =
      List.concat
        (map (fn pkg =>
                let val log = OS.Path.concat (OS.Path.concat (pkg, theory_target theory), "build.log")
                in if HolbuildFileUtil.path_exists log then [log] else [] end)
             (dirs current))
    val seq = ref 0
    fun candidates log =
      let
        val text_log = HolbuildFileUtil.read_text log handle _ => ""
        val block = case HolbuildBuildExecBase.probe_handle_block text_log of
                        SOME lines => lines
                      | NONE => []
      in
        List.mapPartial
          (fn line =>
             let val n = !seq in seq := n + 1;
               case parse_handle line of
                   NONE => NONE
                 | SOME pairs =>
                     if is_saved_theory theory pairs
                     then resolve_handle theory (t, n, pairs) else NONE
             end)
          block
      end
    val all = List.concat (map candidates logs)
    fun better ((r1, _), (r2, _)) =
      case r1 of (t1, s1, q1) =>
      (case r2 of (t2, s2, q2) =>
         t1 > t2 orelse (t1 = t2 andalso (s1 > s2 orelse (s1 = s2 andalso q1 > q2))))
  in
    case all of
        [] => NONE
      | first :: rest =>
          SOME (#2 (List.foldl (fn (c, best) => if better (c, best) then c else best) first rest))
  end

fun point_env chain = String.concatWith "\n" chain

(* --- choose -------------------------------------------------------------- *)

fun choose (config : HolbuildMcpConfig.config) {file, theorem} =
  let
    val start_from = #start_from config
    fun allowed name = List.exists (fn s => s = name) start_from
    val text = read_text file
    val theory = case theory_of_text text of
                     SOME name => name
                   | NONE => OS.Path.base (resolve_path file)
    val target_opt = target_of (text, theorem)
  in
    case target_opt of
        NONE => NoStart ("no_start: " ^ theorem ^ " is not declared in " ^ file)
      | SOME (t as {offset, ...} : target) =>
          let
            fun point () = find_point theory t handle _ => NONE
            val built = fn () => (!theory_built_hook (theory, file)) handle _ => false
            val point_opt = if allowed "checkpoint" then point () else NONE
          in
            if Option.isSome point_opt then
              let val (chain, path) = valOf point_opt
              in Point {chain = chain, path = path} end
            else if allowed "theory" andalso built () then
              Theory theory
            else if allowed "prefix" then
              Prefix {theory = theory, upto = offset}
            else if allowed "theory" then
              NoStart ("no_start: theory " ^ theory ^ " is not built")
            else
              NoStart ("no_start: no allowed start for " ^ theorem ^
                       " (start_from: " ^ String.concatWith ", " start_from ^ ")")
          end
  end
  handle e => NoStart ("no_start: " ^ General.exnMessage e)

end

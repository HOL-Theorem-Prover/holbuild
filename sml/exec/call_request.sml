structure HolbuildCallRequest : sig
  exception Error of string

  type point = {family : string, reference : string, saved : bool, file : string, deps : string, runtime : string,
                scan : {action : string, attempt : string} option}
  datatype visit_kind = Step | Hole | FailedVisit
  datatype address = ExactPath of string * string | SourceSpan of int * int
  datatype location = Visit of {declaration : int, address : address, visit : int, kind : visit_kind}
                    | Before of int
                    | End
  type replay = {file : string, deps : string, locations : location list,
                 placeholders : bool, statement : string option,
                 origin : {action : string, attempt : string} option}
  (* The replay, if any, reaches the same state where the saved one is gone. *)
  datatype target = Saved of point * replay option | Replay of replay
  type blob = {input : HolbuildRunInputs.t, name : string}
  type t =
    {target : target, entry : string, arguments : string, modules : blob list,
     read_only : blob list, data : blob list, cores : int, limits : string, wall : Time.time option,
     invocation : string}

  val probe_point : string -> point
  (* What a call needs of a saved state's handle, short enough for one write to any pipe. *)
  val short_handle : string -> string
  (* The point line HOL wrote at a location, as a handle that finds the location again. *)
  val reached_line : location -> string -> string
  val family : target -> string
  val parse : string -> t
end =
struct

exception Error of string

structure KV = HolbuildKVCodec

type point = {family : string, reference : string, saved : bool, file : string, deps : string, runtime : string,
              scan : {action : string, attempt : string} option}
datatype visit_kind = Step | Hole | FailedVisit
datatype address = ExactPath of string * string | SourceSpan of int * int
datatype location = Visit of {declaration : int, address : address, visit : int, kind : visit_kind}
                  | Before of int
                  | End
type replay = {file : string, deps : string, locations : location list,
               placeholders : bool, statement : string option,
               origin : {action : string, attempt : string} option}
datatype target = Saved of point * replay option | Replay of replay
type blob = {input : HolbuildRunInputs.t, name : string}
type t =
  {target : target, entry : string, arguments : string, modules : blob list,
   read_only : blob list, data : blob list, cores : int, limits : string, wall : Time.time option,
   invocation : string}

fun parse_fields what repeatable lines =
  let
    fun field line =
      case KV.split_field line of
          SOME pair => pair
        | NONE => raise Error ("expected a " ^ what ^ " field as KEY=VALUE: " ^ line)
    val fields = map field lines
    val scalars = List.filter (not o repeatable) (map #1 fields)
  in
    if length scalars = length (HolbuildBuildExecBase.unique_strings scalars)
    then fields else raise Error ("duplicate " ^ what ^ " field")
  end

fun optional fields key =
  Option.map #2 (List.find (fn (name, _) => name = key) fields)

fun required fields key =
  case optional fields key of
      SOME value => value
    | NONE => raise Error ("missing call field: " ^ key)

fun hash value =
  if HolbuildHash.valid_sha256 value then value
  else raise Error ("expected a SHA-256 digest, got: " ^ value)

fun parse_point line expected =
  let
    val fields =
      case String.fields (fn c => c = #"\t") line of
          "holbuild probe-point" :: fields => parse_fields "probe-point" (fn _ => false) fields
        | _ => raise Error "expected a holbuild probe-point handle"
    val field = required fields
    val file = hash (field "file")
    val deps = hash (field "deps")
    val runtime = hash (field "runtime")
    val scan =
      if optional fields "kind" = SOME "scan-failed"
      then SOME {action = hash (field "action"), attempt = field "attempt"}
      else NONE
    val family =
      if isSome scan then
        let val prefix = HolbuildBuildExecTheoryActions.scan_family_prefix
            val family = field "family"
        in
          if String.isPrefix prefix family then prefix ^ hash (String.extract (family, size prefix, NONE))
          else raise Error "expected a scan point family"
        end
      else HolbuildBuildExecTheoryActions.probe_family_for_runtime runtime deps file
    val _ =
      if Option.getOpt (Option.map (fn pair => pair = (file, deps)) expected, true) andalso
         Option.getOpt (optional fields "family", family) = family then ()
      else raise Error "the checked file or dependency identity does not match the saved point"
    val saved =
      case field "state" of
          "saved" => true
        | "none" => false
        | value => raise Error ("invalid probe-point state: " ^ value)
    val _ = if isSome scan andalso not saved then raise Error "a scan point requires a saved generation" else ()
  in
    ({family = family, reference = if saved then hash (field "point") ^ "." ^ hash (field "gen") else "", saved = saved,
      file = file, deps = deps, runtime = runtime, scan = scan}, fields)
  end

fun probe_point line = #1 (parse_point line NONE)

fun short_handle line =
  let
    val kept = ["holbuild probe-point", "kind", "decl_start", "file", "deps", "runtime", "point", "gen", "state"]
    fun name field = Substring.string (Substring.takel (fn c => c <> #"=") (Substring.full field))
  in
    String.concatWith "\t"
      (List.filter (fn field => List.exists (fn key => key = name field) kept) (String.fields (fn c => c = #"\t") line))
  end

fun blob producer text =
  let
    fun named name input =
      if OS.Path.file name = name andalso name <> "." andalso name <> ".." then
        {input = input, name = name}
      else raise Error ("invalid call file name: " ^ name)
  in
    case (producer, String.tokens Char.isSpace text) of
        (false, [sha, name]) => named name (HolbuildRunInputs.Blob (hash sha))
      | (true, [key, output, name]) => named name (HolbuildRunInputs.parse (key ^ ":" ^ output))
      | _ => raise Error ("invalid call file input: " ^ text)
  end
  handle HolbuildRunInputs.Error msg => raise Error msg

fun integer minimum what text =
  case (Int.fromString text handle Overflow => NONE) of
      SOME n =>
        if n >= minimum andalso CharVector.all Char.isDigit text then n
        else raise Error (what ^ " is out of range: " ^ text)
    | NONE => raise Error (what ^ " is out of range: " ^ text)

val natural = integer 1
val offset = integer 0 "source byte offset"

fun address "-" span =
      (case if span = "-" then [] else String.fields (fn c => c = #"-") span of
           [first, last] =>
             let val start = offset first
                 val finish = offset last
             in if start < finish then SourceSpan (start, finish)
                else raise Error ("invalid source span: " ^ span) end
         | _ => raise Error ("a wildcard proof path requires a source span: " ^ span))
  | address path span = ExactPath (path, span)

fun family (Saved ({family, ...}, _)) = family
  | family (Replay {file, deps, ...}) = HolbuildBuildExecTheoryActions.probe_family deps file

fun location "end" = End
  | location text =
      case String.tokens Char.isSpace text of
          ["before", byte] => Before (offset byte)
        | [kind, decl, path, span, visit] =>
            Visit {declaration = offset decl, address = address path span, visit = natural "visit" visit,
                   kind = case kind of "step" => Step | "hole" => Hole
                                    | _ => raise Error ("invalid proof point kind: " ^ kind)}
        | _ => raise Error ("invalid replay location: " ^ text)

(* A replay to a step's path can see another span than one to its bytes, and also gives the solver
   the goals that the step doesn't work on. *)
fun reached_line (Visit {address = SourceSpan (first, last), visit, ...}) line =
      line ^ "\tasked_span=" ^ Int.toString first ^ "-" ^ Int.toString last ^ "\tasked_visit=" ^ Int.toString visit
  | reached_line _ line = line

fun parse_target fields =
  let
    val file = hash (required fields "file")
    val deps = hash (required fields "deps")
    val locations = List.mapPartial
      (fn ("location", text) => SOME (location text) | _ => NONE) fields
    val statement = Option.map hash (optional fields "statement")
    val placeholders =
      case optional fields "placeholders" of
          NONE => false
        | SOME "false" => false
        | SOME "true" => true
        | SOME text => raise Error ("invalid placeholders value: " ^ text)
    fun origin source attempt =
      case (optional source "action", attempt) of
          (SOME action, SOME attempt) => SOME {action = hash action, attempt = attempt}
        | _ => NONE
    fun replay origin places =
      let
        fun before_locations prev [] = true
          | before_locations prev (Before next :: rest) = next > prev andalso before_locations next rest
          | before_locations _ _ = false
        val boundaries = before_locations ~1 places
        val _ = if boundaries orelse (length places = 1 andalso not (isSome statement) andalso not placeholders)
                then () else raise Error "statements, placeholders and batches require ordered before-declaration locations"
      in Replay {file = file, deps = deps, locations = places, placeholders = placeholders,
                  statement = statement, origin = origin} end
  in
    case (optional fields "handle", locations) of
        (SOME line, []) =>
          let
            val (point, handle_fields) = parse_point line (SOME (file, deps))
            val field = required handle_fields
            val _ = if optional handle_fields "kind" = SOME "continuation" then raise Error "a continuation is not a call point" else ()
          in
            if #saved point orelse Option.getOpt (optional handle_fields "gen", "") <> "" then
              if isSome statement orelse placeholders then raise Error "saved handles do not accept statements or placeholders"
              else
                Saved (point, Option.map (fn boundary =>
                  {file = file, deps = deps, locations = [Before (offset (field "decl_start"))], placeholders = false,
                   statement = if boundary = "-" then NONE else SOME (hash boundary), origin = NONE})
                  (optional handle_fields "replay"))
            else
              let
                val kind = case field "kind" of
                    "hole" => Hole
                  | "failed" => FailedVisit
                  | "step" => Step
                  | other => raise Error ("invalid replay handle kind: " ^ other)
                val (address, visit) =
                  case optional handle_fields "asked_span" of
                      SOME span => (address "-" span, field "asked_visit")
                    | NONE => (address (field "path") (field "span"), field "visit")
              in
                replay (origin handle_fields (optional handle_fields "attempt")) [Visit {declaration = offset (field "decl_start"), address = address,
                               visit = natural "visit" visit, kind = kind}]
              end
          end
      | (NONE, _ :: _) =>
          if hash (required fields "checked-file") = file andalso hash (required fields "checked-deps") = deps
          then replay (origin fields (optional fields "attempt")) locations else raise Error "the checked replay location is stale"
      | _ => raise Error "a call requires a handle or replay locations"
  end

fun entry text =
  let
    fun identifier s =
      size s > 0 andalso Char.isAlpha (String.sub (s, 0)) andalso
      CharVector.all (fn c => Char.isAlphaNum c orelse c = #"_" orelse c = #"'") s
    val parts = String.fields (fn c => c = #".") text
  in
    if length parts >= 2 andalso List.all identifier parts then text
    else raise Error ("expected a qualified SML function name, got: " ^ text)
  end

fun parse text =
  case KV.lines text of
      "holbuild-call-request-v1" :: lines =>
        let
          val file_kinds = ["module", "read-only", "data"]
          val file_fields = file_kinds @ map (fn kind => "producer-" ^ kind) file_kinds
          val fields = parse_fields "scalar call"
            (fn key => key = "location" orelse List.exists (fn x => x = key) file_fields) lines
          val field_names = ["handle", "file", "deps", "entry", "arguments",
                             "cores", "limits", "wall", "invocation", "location", "action", "attempt",
                             "checked-file", "checked-deps", "placeholders", "statement", "checkout"] @ file_fields
          val _ = Option.app (fn (key, _) => raise Error ("unknown call field: " ^ key))
            (List.find (fn (key, _) => not (List.exists (fn name => key = name) field_names)) fields)
          val field = required fields
          val _ = Option.app (ignore o hash) (optional fields "checkout")
          fun entries key = List.mapPartial
            (fn (name, value) =>
              if key = name then SOME (blob false value)
              else if "producer-" ^ key = name then SOME (blob true value) else NONE) fields
          val modules = entries "module"
          val read_only = entries "read-only"
          val data = entries "data"
          val names = map #name (modules @ read_only @ data)
          val _ =
            if length names = length (HolbuildBuildExecBase.unique_strings names)
            then () else raise Error "call files must have distinct names"
          val invocation = field "invocation"
          val _ = if invocation = "" then raise Error "call invocation must be nonempty" else ()
        in
          {target = parse_target fields,
           entry = entry (field "entry"), arguments = hash (field "arguments"),
           modules = modules, read_only = read_only, data = data,
           cores = natural "cores" (Option.getOpt (optional fields "cores", "1")),
           limits = Option.getOpt (optional fields "limits", ""),
           wall = Option.map (Time.fromSeconds o LargeInt.fromInt o natural "wall") (optional fields "wall"),
           invocation = invocation}
        end
    | _ => raise Error "expected a holbuild-call-request-v1 file"

end

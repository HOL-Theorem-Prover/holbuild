structure HolbuildCallRequest : sig
  exception Error of string

  type point = {family : string, reference : string, saved : bool, file : string, deps : string, runtime : string}
  type blob = {sha : string, name : string}
  type t =
    {point : point, entry : string, arguments : string, modules : blob list,
     data : blob list, cores : int, limits : string, wall : Time.time option,
     invocation : string}

  val parse_point : string -> point
  val parse : string -> t
end =
struct

exception Error of string

structure KV = HolbuildKVCodec

type point = {family : string, reference : string, saved : bool, file : string, deps : string, runtime : string}
type blob = {sha : string, name : string}
type t =
  {point : point, entry : string, arguments : string, modules : blob list,
   data : blob list, cores : int, limits : string, wall : Time.time option,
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

fun parse_point line =
  let
    val fields =
      case String.fields (fn c => c = #"\t") line of
          "holbuild probe-point" :: fields => parse_fields "probe-point" (fn _ => false) fields
        | _ => raise Error "expected a holbuild probe-point handle"
    val field = required fields
    val file = hash (field "file")
    val deps = hash (field "deps")
    val runtime = hash (field "runtime")
    val family = HolbuildBuildExecTheoryActions.probe_family_for_runtime runtime deps file
    val _ = if field "family" = family then () else raise Error "invalid probe-point family"
    val saved =
      case field "state" of
          "saved" => true
        | "none" => false
        | value => raise Error ("invalid probe-point state: " ^ value)
  in
    {family = family, reference = hash (field "point") ^ "." ^ hash (field "gen"), saved = saved,
     file = file, deps = deps, runtime = runtime}
  end

fun blob text =
  case String.tokens Char.isSpace text of
      [sha, name] =>
        if OS.Path.file name = name andalso name <> "." andalso name <> ".." then
          {sha = hash sha, name = name}
        else raise Error ("invalid call file name: " ^ name)
    | _ => raise Error ("expected a SHA256 NAME pair, got: " ^ text)

fun natural what text =
  case (Int.fromString text handle Overflow => NONE) of
      SOME n =>
        if n > 0 andalso CharVector.all Char.isDigit text then n
        else raise Error (what ^ " must be a positive integer: " ^ text)
    | NONE => raise Error (what ^ " must be a positive integer: " ^ text)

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
          val fields = parse_fields "scalar call" (fn key => key = "module" orelse key = "data") lines
          val field_names = ["handle", "file", "deps", "entry", "arguments", "module", "data",
                             "cores", "limits", "wall", "invocation"]
          val _ = Option.app (fn (key, _) => raise Error ("unknown call field: " ^ key))
            (List.find (fn (key, _) => not (List.exists (fn name => key = name) field_names)) fields)
          val field = required fields
          fun entries key = List.mapPartial
            (fn (name, value) => if key = name then SOME (blob value) else NONE) fields
          val modules = entries "module"
          val data = entries "data"
          val names = map #name (modules @ data)
          val _ =
            if length names = length (HolbuildBuildExecBase.unique_strings names)
            then () else raise Error "call files must have distinct names"
          val point = parse_point (field "handle")
          val _ =
            if #file point = hash (field "file") andalso #deps point = hash (field "deps") then ()
            else raise Error "the checked file or dependency identity does not match the saved point"
          val invocation = field "invocation"
          val _ = if invocation = "" then raise Error "call invocation must be nonempty" else ()
        in
          {point = point,
           entry = entry (field "entry"), arguments = hash (field "arguments"),
           modules = modules, data = data,
           cores = natural "cores" (Option.getOpt (optional fields "cores", "1")),
           limits = Option.getOpt (optional fields "limits", ""),
           wall = Option.map (Time.fromSeconds o LargeInt.fromInt o natural "wall") (optional fields "wall"),
           invocation = invocation}
        end
    | _ => raise Error "expected a holbuild-call-request-v1 file"

end

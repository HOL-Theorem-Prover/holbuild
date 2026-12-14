structure HolbuildCallRequest : sig
  exception Error of string

  type point = {family : string, reference : string, saved : bool}
  type blob = {sha : string, name : string}
  type t =
    {point : point, entry : string, arguments : string, modules : blob list,
     data : blob list, cores : int, limits : string, wall : Time.time option,
     invocation : string}

  val parse : string -> t
end =
struct

exception Error of string

structure KV = HolbuildKVCodec

type point = {family : string, reference : string, saved : bool}
type blob = {sha : string, name : string}
type t =
  {point : point, entry : string, arguments : string, modules : blob list,
   data : blob list, cores : int, limits : string, wall : Time.time option,
   invocation : string}

fun required fields key =
  case KV.find key fields of
      SOME value => value
    | NONE => raise Error ("missing call field: " ^ key)

fun hash value =
  if HolbuildHash.valid_sha256 value then value
  else raise Error ("expected a SHA-256 digest, got: " ^ value)

fun parse_point line file deps =
  let
    val fields =
      case String.fields (fn c => c = #"\t") line of
          "holbuild probe-point" :: fields => fields
        | _ => raise Error "expected a holbuild probe-point handle"
    val field = required fields
    val family = HolbuildBuildExecTheoryActions.probe_family_for_runtime (hash (field "runtime")) deps file
    val _ =
      if field "file" = file andalso field "deps" = deps andalso field "family" = family then ()
      else raise Error "the checked file or dependency identity does not match the saved point"
    val saved =
      case field "state" of
          "saved" => true
        | "none" => false
        | value => raise Error ("invalid probe-point state: " ^ value)
  in
    {family = family, reference = hash (field "point") ^ "." ^ hash (field "gen"), saved = saved}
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
          val field_names = ["handle", "file", "deps", "entry", "arguments", "module", "data",
                             "cores", "limits", "wall", "invocation"]
          fun field_name line =
            case KV.split_field line of
                SOME (key, _) =>
                  if List.exists (fn name => key = name) field_names then key
                  else raise Error ("unknown call field: " ^ key)
              | NONE => raise Error ("expected a call field as KEY=VALUE: " ^ line)
          val scalars = List.filter (fn key => key <> "module" andalso key <> "data")
            (map field_name lines)
          val _ =
            if length scalars = length (HolbuildBuildExecBase.unique_strings scalars)
            then () else raise Error "duplicate scalar call field"
          val field = required lines
          val modules = map blob (KV.values "module" lines)
          val data = map blob (KV.values "data" lines)
          val names = map #name (modules @ data)
          val _ =
            if length names = length (HolbuildBuildExecBase.unique_strings names)
            then () else raise Error "call files must have distinct names"
        in
          {point = parse_point (field "handle") (hash (field "file")) (hash (field "deps")),
           entry = entry (field "entry"), arguments = hash (field "arguments"),
           modules = modules, data = data,
           cores = natural "cores" (Option.getOpt (KV.find "cores" lines, "1")),
           limits = Option.getOpt (KV.find "limits" lines, ""),
           wall = Option.map (Time.fromSeconds o LargeInt.fromInt o natural "wall") (KV.find "wall" lines),
           invocation = field "invocation"}
        end
    | _ => raise Error "expected a holbuild-call-request-v1 file"

end

structure HolbuildRunInputs : sig
  exception Error of string

  datatype t = Blob of string | Output of {key : string, name : string}

  val parse : string -> t
  val text : t -> string
  val with_lock : (unit -> unit) -> string -> (unit -> 'a) -> 'a
  val find_outputs : (unit -> unit) -> HolbuildRemoteCache.t option ->
    string -> ((string * string) list -> 'a option) -> 'a option
  val resolve_outputs : (unit -> unit) -> HolbuildRemoteCache.t option ->
    string -> (string * string) list
end =
struct

exception Error of string
datatype t = Blob of string | Output of {key : string, name : string}

fun parse input =
  let
    fun key value = if HolbuildHash.valid_sha256 value then String.map Char.toLower value
                    else raise Error ("expected a SHA-256 digest: " ^ value)
  in
    case String.fields (fn c => c = #":") input of
        [sha] => Blob (key sha)
      | [run, name] =>
          if size name > 0 andalso String.sub (name, 0) <> #"." andalso
             CharVector.all (fn c => Char.isAlphaNum c orelse c = #"." orelse c = #"_" orelse c = #"-") name
          then Output {key = key run, name = name}
          else raise Error ("invalid producer output name: " ^ name)
      | _ => raise Error ("expected SHA256 or RUN_KEY:OUTPUT, got: " ^ input)
  end

fun text (Blob sha) = sha
  | text (Output {key, name}) = key ^ ":" ^ name

fun with_lock check key f =
  let val path = OS.Path.concat (HolbuildCache.cache_root (), "run-locks/" ^ key)
  in
    HolbuildBuildExecBase.ensure_parent path;
    HolbuildFileLock.with_exclusive_path_wait_checked check {path = path} f
  end

fun find_outputs check remote key use =
  case remote of
      NONE =>
        Option.mapPartial use (with_lock check key (fn () =>
          (check ();
           Option.map (HolbuildTheoryCacheManifest.run_manifest_outputs key)
             (HolbuildCache.get_action (HolbuildCache.cache_root ()) key))))
    | SOME cache => HolbuildRemoteCache.required (fn () =>
        HolbuildRemoteCache.revalidating (fn () =>
          (check (); HolbuildRemoteCache.find_run_entry cache key NONE (use o #outputs))))

fun resolve_outputs check remote key =
  case find_outputs check remote key SOME of
      NONE => raise Error ("no cached producer entry " ^ key)
    | SOME outputs => outputs

end

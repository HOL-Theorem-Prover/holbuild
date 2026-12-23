structure HolbuildRunInputs : sig
  exception Error of string

  datatype t = Blob of string | Output of {key : string, name : string}

  val parse : string -> t
  val text : t -> string
  val with_lock : (unit -> unit) -> string -> (unit -> 'a) -> 'a
  val resolve : (unit -> unit) -> HolbuildRemoteCache.t option -> t -> string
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

fun resolve _ _ (Blob sha) = sha
  | resolve check remote (Output {key, name}) =
      let
        fun missing () = raise Error ("no cached producer output " ^ key ^ ":" ^ name)
        fun find manifest =
          case List.find (fn (output, _) => output = name)
                 (HolbuildTheoryCacheManifest.run_manifest_outputs key manifest) of
              SOME (_, sha) => sha
            | NONE => missing ()
        fun fetch get =
          (check (); case get key of NONE => missing () | SOME manifest => find manifest)
      in
        case remote of
            NONE => with_lock check key (fn () => fetch (HolbuildCache.get_action (HolbuildCache.cache_root ())))
          | SOME cache => HolbuildRemoteCache.required (fn () => fetch (HolbuildRemoteCache.get_action cache))
      end

end

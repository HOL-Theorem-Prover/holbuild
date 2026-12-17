structure HolbuildRemoteCacheConfig : sig
  exception Error of string
  val curl_config : unit -> string option
  val node_identity : string -> string
  val parse_curl_config : string -> (string * string) list
  val preferred_identities : unit -> string list
  val prefetch_concurrency : int option ref
  val replace_userinfo : string -> string -> string
  val set_local_curl_config : string option -> unit
  val set_local_url : string option -> unit
  val set_prefetch_concurrency : int -> unit
  val set_url : string -> unit
  val setup_client : unit -> unit
  val url : unit -> string option
  val urls : string -> string list
  val uses_libcurl : unit -> bool
end =
struct

exception Error of string

val override_url : string option ref = ref NONE
val local_url : string option ref = ref NONE
val local_curl_config : string option ref = ref NONE
(* How many threads copy remote theory entries ahead of the build; NONE
   means max(50, 2 * jobs). *)
val prefetch_concurrency : int option ref = ref NONE

fun nonempty label text =
  if text = "" then raise Error (label ^ " must not be empty") else text

(* Change only authority userinfo; preserve the spelling of the host and path. *)
fun replace_userinfo replacement url =
  let
    val (scheme, rest) = Substring.position "://" (Substring.full url)
  in
    if Substring.isEmpty rest then url
    else
      let
        val start = Substring.size scheme + 3
        val authority = Substring.takel (fn c => c <> #"/" andalso c <> #"?" andalso c <> #"#")
          (Substring.triml 3 rest)
        fun last_at i =
          if i < start then NONE
          else if String.sub (url, i) = #"@" then SOME i else last_at (i - 1)
      in
        case last_at (start + Substring.size authority - 1) of
            NONE => url
          | SOME at => String.substring (url, 0, start) ^ replacement ^ String.extract (url, at + 1, NONE)
      end
  end

val node_identity = replace_userinfo ""

(* Commas and whitespace separate nodes; their normalized spelling is the ring identity. *)
fun urls text =
  let
    fun normalize url = Substring.string (Substring.dropr (fn c => c = #"/") (Substring.full url))
    fun add (url, acc) =
      if List.exists (fn old => node_identity old = node_identity url) acc then acc else acc @ [url]
    val nodes = List.foldl add []
      (map normalize (String.tokens (fn c => c = #"," orelse Char.isSpace c) text))
  in
    if null nodes orelse List.exists (fn url => url = "") nodes then
      raise Error "remote cache URL must not be empty"
    else nodes
  end

fun normalize_url url = String.concatWith "," (urls url)
fun normalize_curl_config path = nonempty "remote cache curl config" path

fun set_url url = override_url := SOME (normalize_url url)
fun set_local_url NONE = local_url := NONE
  | set_local_url (SOME url) = if HolbuildOffline.enabled () then () else local_url := SOME (normalize_url url)
fun set_local_curl_config NONE = local_curl_config := NONE
  | set_local_curl_config (SOME path) = if HolbuildOffline.enabled () then () else local_curl_config := SOME (normalize_curl_config path)

fun set_prefetch_concurrency n = prefetch_concurrency := SOME n

fun env_url () =
  case OS.Process.getEnv "HOLBUILD_REMOTE_CACHE_URL" of
      SOME "" => NONE
    | SOME url => SOME (normalize_url url)
    | NONE => NONE

(* Nodes this client reaches most cheaply, such as replicas in its own data
   center; requests try them before the rest of the ring. *)
fun preferred_identities () =
  case OS.Process.getEnv "HOLBUILD_REMOTE_CACHE_PREFERRED_URLS" of
      SOME "" => []
    | SOME text => map node_identity (urls text)
    | NONE => []

fun configured_url () =
  if HolbuildOffline.enabled () then NONE else
  case !override_url of
      SOME url => SOME url
    | NONE =>
        case env_url () of
            SOME url => SOME url
          | NONE => !local_url

fun curl_config () =
  if HolbuildOffline.enabled () then NONE else
  case OS.Process.getEnv "HOLBUILD_REMOTE_CACHE_CURL_CONFIG" of
      SOME path => SOME (normalize_curl_config path)
    | NONE => !local_curl_config

(* The options of a curl config file, in order, as (name, value) pairs, a
   name without its leading `--`.  Follows curl's syntax: `#` comment lines,
   a name and its value separated by any run of spaces, `=` and `:` (only
   spaces after `--name`), values in double quotes with backslash escapes.
   `--name = value` or `--name: value`, which curl reads differently (the
   value then starts with `=` or `:`), raises Error. *)
fun parse_curl_config text =
  let
    fun is_separator c = Char.isSpace c orelse c = #"=" orelse c = #":"
    val drop_spaces = Substring.dropl Char.isSpace
    fun unescape c =
      case c of #"t" => #"\t" | #"n" => #"\n" | #"r" => #"\r" | #"v" => #"\v" | c => c
    fun quoted chars acc =
      case chars of
          [] => raise Error "unterminated quoted value"
        | #"\"" :: _ => String.implode (rev acc)
        | #"\\" :: c :: rest => quoted rest (unescape c :: acc)
        | c :: rest => quoted rest (c :: acc)
    fun value s =
      let
        val s = Substring.dropl is_separator s
      in
        case Substring.getc s of
            SOME (#"\"", rest) => quoted (Substring.explode rest) []
          | _ => Substring.string (Substring.takel (not o Char.isSpace) s)
      end
    fun option line =
      let
        val s = drop_spaces (Substring.full line)
        val (name, rest) = Substring.splitl (not o is_separator) s
        val name = Substring.string name
        val dashed = String.isPrefix "--" name
        val after = drop_spaces rest
      in
        if Substring.isEmpty s orelse Substring.isPrefix "#" s then NONE
        else if dashed andalso (Substring.isPrefix "=" after orelse Substring.isPrefix ":" after) then
          raise Error ("unsupported separator after " ^ name ^ " (curl reads it as part of the value)")
        else SOME (if dashed then String.extract (name, 2, NONE) else name, value rest)
      end
  in
    List.mapPartial option (String.fields (fn c => c = #"\n") text)
  end

(* The `user` value of a curl config file, the only option holbuild's
   libcurl client reads from it.  Any other option raises Error naming it. *)
fun parse_curl_config_user text =
  List.foldl
    (fn ((name, value), user) =>
       if name = "user" then SOME value
       else raise Error ("unsupported option " ^ name ^ " (holbuild's libcurl client reads only user)"))
    NONE (parse_curl_config text)

fun curl_config_user () =
  case curl_config () of
      NONE => NONE
    | SOME path =>
        parse_curl_config_user (HolbuildHash.read_all path)
        handle Error message => raise Error ("curl config " ^ path ^ ": " ^ message)
             | IO.Io {cause, ...} =>
                 raise Error ("could not read curl config " ^ path ^ ": " ^ General.exnMessage cause)

(* Whether requests go through libcurl: SOME once setup_client has decided,
   when a URL is configured.  Otherwise they go through the curl command,
   which reads the whole curl config file itself. *)
val libcurl_ready : bool option ref = ref NONE

fun fall_back reason =
  (HolbuildBoundedOutput.text (TextIO.stdErr, "holbuild: remote cache: using the curl command, since " ^ reason ^ "\n");
   false)

fun setup_libcurl () =
  (HolbuildHttp.setup {user = curl_config_user ()}; true)
  handle Error message => fall_back message
       | HolbuildHttp.Error message => fall_back message
       | Foreign.Foreign message => fall_back ("libcurl could not be loaded: " ^ message)

(* Chooses the HTTP client once the URL and curl config are final.  Must run
   on the main thread before any other thread starts, since
   HolbuildHttp.setup must. *)
fun setup_client () =
  case (!libcurl_ready, configured_url ()) of
      (NONE, SOME _) => libcurl_ready := SOME (setup_libcurl ())
    | _ => ()

fun uses_libcurl () = !libcurl_ready = SOME true

(* The remote cache URL, or NONE when none is configured. *)
val url = configured_url

fun enabled () = Option.isSome (url ())

end

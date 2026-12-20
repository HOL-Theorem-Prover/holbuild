structure HolbuildManifestUtil : sig
  datatype checkout_observations = ConflictingRead of string | ReadFacts of (string, string option) Binarymap.dict | Untracked
  exception Error of string
  val bool_at: TOML.table -> string list -> bool option
  val build_exclusions: string -> TOML.table option -> string list * string list
  val canonical_package_relative_path: string -> string -> string
  val checkout_read: string -> string option -> unit
  val checkout_reads: unit -> checkout_observations
  val concrete_package_relative_path: string -> string -> string
  val die: string -> 'a
  val fingerprint_manifest: string -> string option
  val forget_checkout_absence: string -> unit
  val glob_like: string -> bool
  val glob_match: string -> string -> bool
  val int_at: TOML.table -> string list -> IntInf.int option
  val lookup: TOML.table -> TOML.key -> TOMLvalue_dtype.value option
  val manifest_filenames: string list
  val manifest_filenames_text: string
  val member: ''a -> ''a list -> bool
  val named_table_entries: TOML.table -> string list -> (string * TOMLvalue_dtype.table) list
  val package_relative_path: string -> string -> string
  val package_relative_paths: string -> string list -> string list
  val path_env_names: string Binaryset.set ref
  val observed_path_env_names: unit -> string list
  val path_matches: string list -> string list -> string -> bool
  val path_string_field: string -> TOML.table -> string -> string option
  val positive_int_field: string -> IntInf.int -> int
  val read_observed_table: string -> TOML.table
  val read_table: string -> TOML.table
  val require_known_fields: string -> string list -> (string * 'a) list -> unit
  val require_safe_materialized_dependency_name: string -> string -> unit
  val required_string_array_field: string -> TOML.table -> string -> string list
  val select_checkout_manifest_in: string -> string option
  val select_manifest_in: string -> string option
  val string_array_field: TOML.table -> string -> string list
  val string_array_field_opt: TOML.table -> string -> string list option
  val string_at: TOML.table -> string list -> string option
  val string_field: TOML.table -> string -> string option
  val table_field: TOML.table -> string list -> TOMLvalue_dtype.table option
  val tactic_timeout_at: string -> TOML.table -> TOML.key -> real option option
  val tactic_timeout_value: string -> TOMLvalue_dtype.value -> real option
  val track_checkout_reads: unit -> unit
end =
struct

exception Error of string
fun die msg = raise Error msg
fun warn msg = HolbuildBoundedOutput.text (TextIO.stdErr, "holbuild: warning: " ^ msg ^ "\n")

structure Path = OS.Path
structure FS = OS.FileSys

(* Manifest filenames in order of preference within one directory.
   `holbuild.toml` lets a project also carry a `holproject.toml` written for
   another tool (Holmake's schema differs); only the selected file is parsed. *)
val manifest_filenames = ["holbuild.toml", "holproject.toml"]
val manifest_filenames_text = String.concatWith " or " manifest_filenames

(* Existence, not readability: an unreadable or dangling holbuild.toml must
   be selected and fail loudly, not silently yield to its neighbour. *)
fun exists path =
  (FS.access(path, []) orelse FS.isLink path) handle OS.SysErr _ => false

(* The manifest to use for the project rooted at dir, if it has one. *)
fun select_manifest_in_with absent dir =
  List.find (fn path => exists path orelse (absent path; false))
    (map (fn name => Path.concat(dir, name)) manifest_filenames)

fun select_manifest_in dir = select_manifest_in_with (fn _ => ()) dir

fun lookup table key = TOML.lookupInTable table key
fun key_text key = String.concatWith "." key
fun table_keys table = map (fn (name, _) => name) table
fun member value values = List.exists (fn existing => existing = value) values

val deprecated_exclude_warnings : string list ref = ref []
fun warn_deprecated_exclude context path =
  if member context (!deprecated_exclude_warnings) then ()
  else
    (deprecated_exclude_warnings := context :: !deprecated_exclude_warnings;
     warn (context ^ " glob pattern \"" ^ path ^ "\" is deprecated; use " ^
           context ^ "_globs instead"))

fun require_known_fields context allowed table =
  case List.filter (fn name => not (member name allowed)) (table_keys table) of
      [] => ()
    | name :: _ => die ("unknown field in " ^ context ^ ": " ^ name)

fun string_at table key =
  case lookup table key of
      NONE => NONE
    | SOME (TOML.STRING s) => SOME s
    | SOME _ => die (key_text key ^ " must be a string")

fun int_at table key =
  case lookup table key of
      NONE => NONE
    | SOME (TOML.INTEGER n) => SOME n
    | SOME _ => die (key_text key ^ " must be an integer")

fun bool_at table key =
  case lookup table key of
      NONE => NONE
    | SOME (TOML.BOOL b) => SOME b
    | SOME _ => die (key_text key ^ " must be a boolean")

fun real_value context value =
  case value of
      TOML.FLOAT r => r
    | TOML.INTEGER n =>
        (case Real.fromString (IntInf.toString n) of
             SOME r => r
           | NONE => die (context ^ " is too large"))
    | _ => die (context ^ " must be a non-negative number")

fun tactic_timeout_value context value =
  let val seconds = real_value context value
  in
    if seconds < 0.0 then die (context ^ " must be a non-negative number")
    else if seconds <= 0.0 then NONE
    else SOME seconds
  end

fun tactic_timeout_at context table key =
  case lookup table key of
      NONE => NONE
    | SOME value => SOME (tactic_timeout_value context value)

fun positive_int_field context n =
  if n >= IntInf.fromInt 1 then
    IntInf.toInt n handle Overflow => die (context ^ " is too large")
  else die (context ^ " must be a positive integer")

fun string_value (TOML.STRING s) = SOME s
  | string_value _ = NONE

fun string_array_value (TOML.ARRAY values) =
      let val strings = List.mapPartial string_value values
      in if length strings = length values then SOME strings else NONE end
  | string_array_value _ = NONE

fun string_array_at table key =
  case lookup table key of
      NONE => []
    | SOME value =>
        (case string_array_value value of
             SOME xs => xs
           | NONE => die (key_text key ^ " must be a string array"))

fun table_field table key =
  case lookup table key of
      SOME (TOML.TABLE t) => SOME t
    | SOME _ => die (key_text key ^ " must be a table")
    | NONE => NONE

fun string_field table name = string_at table [name]
fun string_array_field table name = string_array_at table [name]

fun string_array_field_opt table name =
  case lookup table [name] of
      NONE => NONE
    | SOME value =>
        (case string_array_value value of
             SOME xs => SOME xs
           | NONE => die (name ^ " must be a string array"))

fun required_string_array_field context table name =
  case lookup table [name] of
      NONE => die (context ^ " requires " ^ name)
    | SOME value =>
        (case string_array_value value of
             SOME xs => xs
           | NONE => die (context ^ "." ^ name ^ " must be a string array"))

datatype checkout_observations =
    Untracked
  | ReadFacts of (string, string option) Binarymap.dict
  | ConflictingRead of string

val checkout_state = ref Untracked
fun checkout_reads () = !checkout_state
val path_env_names = ref (Binaryset.empty String.compare)
fun observed_path_env_names () = Binaryset.listItems (!path_env_names)

fun track_checkout_reads () =
  (checkout_state := ReadFacts (Binarymap.mkDict String.compare);
   path_env_names := Binaryset.empty String.compare)

fun checkout_read path text =
  case !checkout_state of
      ReadFacts reads =>
        (case Binarymap.peek (reads, path) of
             NONE => checkout_state := ReadFacts (Binarymap.insert (reads, path, text))
           | SOME prior => if prior = text then () else checkout_state := ConflictingRead path)
    | _ => ()

fun forget_checkout_absence path =
  case !checkout_state of
      ReadFacts reads =>
        (case Binarymap.peek (reads, path) of
             SOME NONE => checkout_state := ReadFacts (#1 (Binarymap.remove (reads, path)))
           | _ => ())
    | _ => ()

fun select_checkout_manifest_in dir = select_manifest_in_with (fn path => checkout_read path NONE) dir

fun observed_table path text =
  (checkout_read path (SOME text); TOML.fromString text)

fun read_observed_table path =
  case !checkout_state of
      Untracked => TOML.fromString (HolbuildFileUtil.read_text path)
    | _ => observed_table path (HolbuildFileUtil.read_regular_text path)

fun read_table path =
  case !checkout_state of
      Untracked => TOML.fromFile path
    | _ => read_observed_table path

fun fingerprint_manifest path =
  let fun optional read = SOME (read path) handle IO.Io _ => NONE
  in
    case !checkout_state of
        Untracked => optional HolbuildFileUtil.read_text
      | ConflictingRead _ => optional HolbuildFileUtil.read_regular_text
      | ReadFacts reads =>
          case Binarymap.peek (reads, path) of
              SOME text => text
            | NONE => optional HolbuildFileUtil.read_regular_text
  end

fun env_name_char c = Char.isAlphaNum c orelse c = #"_"
fun env_value context name =
  if name = "" then die (context ^ " contains empty environment variable reference")
  else case OS.Process.getEnv name of
           SOME value =>
             (path_env_names := Binaryset.add (!path_env_names, name); value)
         | NONE => die (context ^ " references unset environment variable " ^ name)

fun expand_env context text =
  let
    val n = size text
    fun braced start acc =
      let
        fun find j =
          if j >= n then die (context ^ " contains unterminated ${...} reference")
          else if String.sub(text, j) = #"}" then j else find (j + 1)
        val close = find start
        val name = String.substring(text, start, close - start)
      in loop (close + 1) (env_value context name :: acc) end
    and unbraced start acc =
      let
        fun take j = if j < n andalso env_name_char (String.sub(text, j)) then take (j + 1) else j
        val stop = take start
      in
        if stop = start then loop start ("$" :: acc)
        else loop stop (env_value context (String.substring(text, start, stop - start)) :: acc)
      end
    and loop i acc =
      if i >= n then String.concat (rev acc)
      else if String.sub(text, i) = #"$" then
        if i + 1 < n andalso String.sub(text, i + 1) = #"{" then braced (i + 2) acc
        else unbraced (i + 1) acc
      else
        let
          fun plain j = if j < n andalso String.sub(text, j) <> #"$" then plain (j + 1) else j
          val j = plain i
        in loop j (String.substring(text, i, j - i) :: acc) end
  in loop 0 [] end

fun path_string_field context table name =
  Option.map (expand_env (context ^ "." ^ name)) (string_field table name)

fun path_components path = String.tokens (fn c => c = #"/" orelse c = #"\\") path
fun package_relative_path field path =
  if Path.isAbsolute path orelse List.exists (fn component => component = "..") (path_components path)
  then die (field ^ " must be package-root-relative: " ^ path)
  else path
fun package_relative_paths field paths = map (package_relative_path field) paths

(* Package-relative path spelled in its canonical form ("./gen/F" is "gen/F"),
   for paths compared by string equality against discovered sources. *)
fun canonical_package_relative_path field path =
  let
    val path = package_relative_path field path
    val canonical = Path.mkCanonical path handle Path.InvalidArc => path
  in
    if canonical = "" orelse canonical = "." then die (field ^ " must name a file: " ^ path)
    else canonical
  end

val has_suffix = HolbuildFileUtil.has_suffix

fun concrete_package_relative_path field path =
  let val components = path_components path val path = package_relative_path field path
  in
    if path = "" then die (field ^ " must not be empty")
    else if has_suffix "/" path orelse has_suffix "\\" path then
      die (field ^ " must not have a trailing slash: " ^ path)
    else if List.exists (fn component => component = ".") components then
      die (field ^ " must not contain . components: " ^ path)
    else path
  end

fun glob_like path = CharVector.exists (fn c => c = #"*" orelse c = #"?") path

fun glob_match pattern text =
  let
    val pn = size pattern
    val tn = size text
    fun match p t =
      if p = pn then t = tn
      else
        case String.sub(pattern, p) of
            #"*" => match (p + 1) t orelse (t < tn andalso match p (t + 1))
          | #"?" => t < tn andalso match (p + 1) (t + 1)
          | c => t < tn andalso c = String.sub(text, t) andalso match (p + 1) (t + 1)
  in
    match 0 0
  end

fun path_matches paths globs rel =
  List.exists (fn path => rel = path orelse String.isPrefix (path ^ "/") rel) paths orelse
  List.exists (fn pattern => glob_match pattern rel) globs

fun build_exclusions context NONE = ([], [])
  | build_exclusions context (SOME build) =
      let
        fun one (path, (excludes, globs)) =
          if glob_like path then
            let val path = package_relative_path context path
            in
              warn_deprecated_exclude context path;
              (excludes, path :: globs)
            end
          else (concrete_package_relative_path context path :: excludes, globs)
        val (excludes, deprecated_globs) =
          List.foldl one ([], []) (string_array_field build "exclude")
        val globs = package_relative_paths (context ^ "_globs")
                      (string_array_field build "exclude_globs")
      in
        (rev excludes, List.revAppend (deprecated_globs, globs))
      end

fun safe_materialized_dependency_name name =
  size name > 0 andalso name <> "." andalso name <> ".." andalso
  List.all (fn c => Char.isAlphaNum c orelse c = #"_" orelse c = #"." orelse c = #"-")
           (String.explode name)
fun require_safe_materialized_dependency_name context name =
  if safe_materialized_dependency_name name then ()
  else die (context ^ " must be a safe dependency name: " ^ name)

fun named_table_entries table key =
  case lookup table key of
      NONE => []
    | SOME (TOML.TABLE entries) =>
        map (fn (name, TOML.TABLE value) => (name, value)
              | (name, _) => die (key_text (key @ [name]) ^ " must be a table")) entries
    | SOME _ => die (key_text key ^ " must be a table")

end

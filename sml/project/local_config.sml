structure HolbuildLocalConfig : sig
  datatype override =
      OverridePath of {name : string, path : string}
    | OverrideGit of {name : string, git : string}
  type gc_config = {auto : bool, cache_gb : int, project_builds : int}
  datatype t =
    LocalConfig of
      { overrides : override list,
        build_excludes : string list,
        build_exclude_globs : string list,
        build_jobs : int option,
        build_tactic_timeout : real option option,
        checkpoint_limit_gb : int option,
        remote_cache_url : string option,
        remote_cache_curl_config : string option,
        gc : gc_config }

  val default_gc: gc_config
  val for_dependency: t -> t
  val gc: t -> gc_config
  val parse: string -> t
end =
struct

structure Path = OS.Path
open HolbuildManifestUtil

(* Local configuration is invocation/graph configuration, not committed package
   semantics. It is parsed once for each command (and each watch iteration) and
   must not be merged into dependency package definitions. *)

datatype override =
    OverridePath of {name : string, path : string}
  | OverrideGit of {name : string, git : string}

(* Automatic GC after commands that build or import: a project GC once
   project_builds theories were built, restored or exported since the last
   one, a cache GC once cache_gb GiB were written into the cache. *)
type gc_config = {auto : bool, cache_gb : int, project_builds : int}

val default_gc : gc_config = {auto = true, cache_gb = 10, project_builds = 1000}

datatype t =
  LocalConfig of
    { overrides : override list,
      build_excludes : string list,
      build_exclude_globs : string list,
      build_jobs : int option,
      build_tactic_timeout : real option option,
      checkpoint_limit_gb : int option,
      remote_cache_url : string option,
      remote_cache_curl_config : string option,
      gc : gc_config }

fun make fields = LocalConfig fields
val empty = make {overrides = [], build_excludes = [], build_exclude_globs = [],
                  build_jobs = NONE, build_tactic_timeout = NONE,
                  checkpoint_limit_gb = NONE, remote_cache_url = NONE,
                  remote_cache_curl_config = NONE, gc = default_gc}

fun override_abs root path =
  let val raw = if Path.isAbsolute path then path else Path.concat(root, path)
  in Path.mkCanonical raw handle Path.InvalidArc => raw end
fun starts_with prefix s =
  let val n = size prefix in size s >= n andalso String.substring(s, 0, n) = prefix end
fun contains c s = CharVector.exists (fn c' => c' = c) s
fun remote_git_like git = contains #":" git andalso not (starts_with "." git) andalso not (starts_with "/" git)
fun local_git_abs root git =
  if Path.isAbsolute git then override_abs root git
  else if starts_with "http://" git orelse starts_with "https://" git orelse
          starts_with "ssh://" git orelse starts_with "git://" git orelse
          starts_with "file://" git orelse remote_git_like git then git
  else override_abs root git

fun validate_override_table (name, table) =
  (require_safe_materialized_dependency_name ("overrides." ^ name) name;
   if name = "hol" then die "dependencies.hol cannot be overridden; point dependencies.hol.git at a local repository (an absolute path or file:// URL) instead" else ();
   require_known_fields ("overrides." ^ name) ["path", "git"] table;
   case (string_field table "path", string_field table "git") of
       (SOME _, NONE) => () | (NONE, SOME _) => ()
     | (SOME _, SOME _) => die ("overrides." ^ name ^ " must specify only one of path or git")
     | (NONE, NONE) => die ("overrides." ^ name ^ " requires path or git"))

fun validate table =
  (require_known_fields ".holconfig.toml" ["overrides", "build", "remote_cache", "gc"] table;
   Option.app (require_known_fields ".holconfig.toml build"
     ["exclude", "exclude_globs", "jobs", "tactic_timeout", "checkpoint_limit_gb"])
     (table_field table ["build"]);
   Option.app (require_known_fields ".holconfig.toml remote_cache" ["url", "curl_config"])
     (table_field table ["remote_cache"]);
   Option.app (require_known_fields ".holconfig.toml gc" ["auto", "cache_gb", "project_builds"])
     (table_field table ["gc"]);
   List.app validate_override_table (named_table_entries table ["overrides"]))

fun parse_override root (name, table) =
  case (path_string_field ("overrides." ^ name) table "path",
        path_string_field ("overrides." ^ name) table "git") of
      (SOME path, NONE) => OverridePath {name = name, path = override_abs root path}
    | (NONE, SOME git) => OverrideGit {name = name, git = local_git_abs root git}
    | _ => die ("[overrides." ^ name ^ "] requires path or git")

fun positive_build_int table name =
  case table_field table ["build"] of
      NONE => NONE
    | SOME build => Option.map (positive_int_field (".holconfig.toml build." ^ name)) (int_at build [name])

fun gc_config table =
  case table_field table ["gc"] of
      NONE => default_gc
    | SOME gc =>
        let
          fun positive name default =
            Option.getOpt (Option.map (positive_int_field (".holconfig.toml gc." ^ name)) (int_at gc [name]),
                           default)
        in
          {auto = Option.getOpt (bool_at gc ["auto"], #auto default_gc),
           cache_gb = positive "cache_gb" (#cache_gb default_gc),
           project_builds = positive "project_builds" (#project_builds default_gc)}
        end

fun parse root =
  let val path = Path.concat(root, ".holconfig.toml")
  in
    if not (HolbuildFileUtil.readable path) then (HolbuildManifestUtil.checkout_read path NONE; empty)
    else
      let
        val table = HolbuildManifestUtil.read_table path
        val _ = validate table
        val build = table_field table ["build"]
        val (excludes, globs) = build_exclusions ".holconfig.toml build.exclude" build
        val remote = table_field table ["remote_cache"]
      in
        make
          {overrides = map (parse_override root) (named_table_entries table ["overrides"]),
           build_excludes = excludes, build_exclude_globs = globs,
           build_jobs = positive_build_int table "jobs",
           build_tactic_timeout =
             (case build of NONE => NONE | SOME value => tactic_timeout_at ".holconfig.toml build.tactic_timeout" value ["tactic_timeout"]),
           checkpoint_limit_gb = positive_build_int table "checkpoint_limit_gb",
           remote_cache_url = (case remote of NONE => NONE | SOME value => string_at value ["url"]),
           remote_cache_curl_config = (case remote of NONE => NONE | SOME value => string_at value ["curl_config"]),
           gc = gc_config table}
      end
  end

fun for_dependency
      (LocalConfig {overrides, build_jobs, build_tactic_timeout,
                    checkpoint_limit_gb, remote_cache_url,
                    remote_cache_curl_config, gc, ...}) =
  LocalConfig
    {overrides = overrides,
     build_excludes = [],
     build_exclude_globs = [],
     build_jobs = build_jobs,
     build_tactic_timeout = build_tactic_timeout,
     checkpoint_limit_gb = checkpoint_limit_gb,
     remote_cache_url = remote_cache_url,
     remote_cache_curl_config = remote_cache_curl_config,
     gc = gc}

fun overrides (LocalConfig {overrides, ...}) = overrides
fun build_excludes (LocalConfig {build_excludes, ...}) = build_excludes
fun build_exclude_globs (LocalConfig {build_exclude_globs, ...}) = build_exclude_globs
fun build_jobs (LocalConfig {build_jobs, ...}) = build_jobs
fun build_tactic_timeout (LocalConfig {build_tactic_timeout, ...}) = build_tactic_timeout
fun checkpoint_limit_gb (LocalConfig {checkpoint_limit_gb, ...}) = checkpoint_limit_gb
fun remote_cache_url (LocalConfig {remote_cache_url, ...}) = remote_cache_url
fun remote_cache_curl_config (LocalConfig {remote_cache_curl_config, ...}) = remote_cache_curl_config
fun gc (LocalConfig {gc, ...}) = gc

end

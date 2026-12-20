structure HolbuildTheorySources : sig
  exception Invalid of string
  type roots = {root : string, holdir : string}
  type git_dep = {name : string, git : string, rev : string}
  datatype package = Local | Git of git_dep | Unsupported
  val portable : string -> bool
  val encode : roots -> string -> string
  val resolve : roots -> string -> string
  val package : HolbuildProject.package -> package
  val git_fields : git_dep -> string list
  val git_dep : string list -> git_dep
  val materialize : string -> git_dep list -> unit
end =
struct
  structure Path = OS.Path
  structure Record = HolbuildPlanRecord
  structure Provenance = HolbuildPackageProvenance

  exception Invalid of string
  type roots = {root : string, holdir : string}
  type git_dep = {name : string, git : string, rev : string}
  datatype package = Local | Git of git_dep | Unsupported

  val tag = "$HOLDIR/"
  fun portable path =
    path <> "" andalso Path.mkCanonical path = path andalso not (Path.isAbsolute path) andalso
    not (List.exists (fn arc => arc = "..") (#arcs (Path.fromString path)))

  fun encode ({root, holdir} : roots) path =
    let
      val abs = Path.mkCanonical (Path.mkAbsolute {path = path, relativeTo = root})
      val prefix = Path.mkCanonical holdir ^ "/"
      val relative =
        if holdir <> "" andalso String.isPrefix prefix abs
        then tag ^ String.extract (abs, size prefix, NONE)
        else if holdir <> "" andalso abs = Path.mkCanonical holdir then tag ^ "."
        else Path.mkRelative {path = abs, relativeTo = root}
    in
      if relative = tag ^ "." orelse portable relative then relative
      else raise Invalid "source path is outside the run root and HOL installation"
    end

  fun resolve ({root, holdir} : roots) path =
    let
      val (base, rel) =
        if String.isPrefix tag path then
          if holdir <> "" then (holdir, String.extract (path, size tag, NONE))
          else raise Invalid "a toolchain-relative path requires --holdir"
        else (root, path)
    in
      if portable rel then Path.mkCanonical (Path.concat (base, rel))
      else raise Invalid "invalid portable theory path"
    end

  fun uncredentialed url = HolbuildRemoteCacheConfig.node_identity url = url

  fun package pkg =
    let
      val provenance = HolbuildProject.package_provenance pkg
      val name = case Provenance.origin provenance of
                     Provenance.ShimOrigin {from, ...} => from
                   | _ => HolbuildProject.package_name pkg
      fun git declared retrieval rev =
        if uncredentialed declared andalso uncredentialed retrieval
        then Git {name = name, git = retrieval, rev = rev}
        else Unsupported
    in
      if not (null (HolbuildProject.package_generators pkg)) then Unsupported
      else case Provenance.snapshot provenance of
          Provenance.GitSnapshot {git = declared, rev} =>
            (case Provenance.retrieval provenance of
                 Provenance.DeclaredGitRetrieval {git = retrieval} => git declared retrieval rev
               | Provenance.AlternateGitRetrieval {retrieval_git, ...} => git declared retrieval_git rev
               | _ => if uncredentialed declared then Local else Unsupported)
        | Provenance.ToolchainSnapshot {git, ...} => if uncredentialed git then Local else Unsupported
        | Provenance.WorkingTreeSnapshot => Local
    end

  fun git_fields ({name, git, rev} : git_dep) = map Record.check_text [name, git, rev]

  fun git_dep [name, git, rev] =
        if portable name andalso name <> "." andalso Path.file name = name andalso
           git <> "" andalso uncredentialed git andalso rev <> ""
        then {name = name, git = git, rev = rev}
        else raise Invalid "invalid resolved git dependency"
    | git_dep _ = raise Invalid "invalid resolved git dependency"

  fun materialize root deps =
    List.app (fn {name, git, rev} => ignore (HolbuildGitCache.materialize
      {name = name, git = git, rev = rev, artifact_root = root, shared = true})) deps
    handle HolbuildGitCache.Error _ => raise Invalid "cannot materialize pinned theory source"
end

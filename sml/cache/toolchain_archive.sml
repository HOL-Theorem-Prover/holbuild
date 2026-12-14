structure HolbuildToolchainArchive =
struct

structure Path = OS.Path
structure FS = OS.FileSys

exception Error of string
(* The remote's archive is itself bad: its blob is missing, or it does not
   extract to a valid entry for this identity.  Failing to fetch it is not a
   rejection. *)
exception Rejected of string

val archive_format = "holbuild-toolchain-archive-v1"
val base_loaded_dir = "base-loaded"
val internal_manifest_path = ".holbuild-toolchain-archive-manifest"
val manifest_marker = "identity-text-v1\n"
val max_manifest_size = 65536

fun die msg = raise Error msg
fun reject msg = raise Rejected msg
val path_exists = HolbuildFileUtil.path_exists
val is_dir = HolbuildFileUtil.is_dir

val remove_file = HolbuildFileUtil.remove_file
(* Extracted archives are untrusted: a directory may lack owner access. *)
fun remove_tree path = HolbuildRemoveTree.remove_untrusted path handle HolbuildRemoveTree.Error msg => raise Error msg

fun tar_operation operation =
  operation () handle HolbuildTar.Error msg => die msg

fun manifest_text identity =
  archive_format ^ "\n" ^ manifest_marker ^ identity

fun require_manifest identity text =
  if text = manifest_text identity then ()
  else die "toolchain archive identity does not match this installation"

fun validate_extracted_manifest {staging_dir, identity} =
  let val path = Path.concat(staging_dir, internal_manifest_path)
  in
    (* Only a regular file: opening a FIFO from the archive would block. *)
    if not (path_exists path) orelse
       not (Posix.FileSys.ST.isReg (Posix.FileSys.lstat path) handle OS.SysErr _ => false) then
      die "extracted toolchain archive manifest is missing"
    else if FS.fileSize path > Position.fromInt max_manifest_size then
      die "toolchain archive manifest is too large"
    else
      (require_manifest identity (HolbuildFileUtil.read_text path);
       remove_file path)
  end

fun fresh_temp_name () = HolbuildTempPath.temporary "archive"

fun temp_path label =
  let val unique = fresh_temp_name ()
  in
    Path.concat(Path.dir unique,
                "holbuild-toolchain-" ^ label ^ "-" ^ Path.file unique)
  end

fun stage_prefix final_dir = "." ^ Path.file final_dir ^ ".restore-"

fun staging_path final_dir =
  Path.concat(Path.dir final_dir,
              stage_prefix final_dir ^ HolbuildFileLock.current_pid_text () ^
              "-" ^ Path.file (fresh_temp_name ()))

fun restore_scratch_path final_dir = staging_path final_dir ^ ".scratch"

fun children dir =
  let
    val stream = FS.openDir dir
    fun close () = FS.closeDir stream handle _ => ()
    fun loop paths =
      case FS.readDir stream of
          NONE => rev paths before close ()
        | SOME name => loop (Path.concat(dir, name) :: paths)
  in
    loop [] handle e => (close (); raise e)
  end

fun cleanup_staging final_dir =
  let
    val parent = Path.dir final_dir
    val prefix = stage_prefix final_dir
    fun stale path = String.isPrefix prefix (Path.file path)
  in
    if is_dir parent then List.app remove_tree (List.filter stale (children parent)) else ()
  end

val git_config_path = "hol/.git/config"

(* Reconstruct the checkout config without transport settings that can hold
   credentials in subsection names as well as values. *)
fun stage_git_config entry_dir stage_dir =
  let
    val source = Path.concat(entry_dir, git_config_path)
    val dest = Path.concat(stage_dir, git_config_path)
    fun config path args =
      HolbuildSpawn.run
        {program = "/usr/bin/env", stderr = HolbuildSpawn.Discard,
         args = ["-i", "PATH=" ^ Option.getOpt (OS.Process.getEnv "PATH", "/usr/bin:/bin"),
                 "git", "config", "--no-includes", "--file", path] @ args}
    val config_keys = String.concatWith "|"
      ["^core\\.(autocrlf|bare|eol|filemode|ignorecase|logallrefupdates|precomposeunicode|repositoryformatversion|symlinks)$",
       "^extensions\\.(compatobjectformat|objectformat|refstorage|worktreeconfig)$",
       "^remote\\..*\\.(fetch|pushurl|url)$",
       "^include\\.path$", "^includeif\\..*\\.path$"]
    fun setting record =
      let val (name, value) = Substring.position "\n" (Substring.full record)
      in
        (Substring.string name,
         if Substring.isEmpty value then "true"
         else Substring.string (Substring.triml 1 value))
      end
    fun checkout_settings () =
      let
        val {status, output} = config source ["--null", "--get-regexp", config_keys]
      in
        case status of
            Posix.Process.W_EXITED => map setting (String.tokens (fn c => c = #"\000") output)
          | Posix.Process.W_EXITSTATUS 0w1 => []
          | _ => die "could not read toolchain Git config"
      end
    fun include_path (name, _) = name = "include.path" orelse String.isPrefix "includeif." name
    fun write_setting (name, value) =
      let val value =
        if String.isPrefix "remote." name andalso
           (String.isSuffix ".url" name orelse String.isSuffix ".pushurl" name)
        then HolbuildRemoteCacheConfig.node_identity value
        else value
      in
        if HolbuildSpawn.succeeded (config dest ["--add", "--", name, value]) then ()
        else die "could not write toolchain archive Git config"
      end
    val stat = SOME (Posix.FileSys.lstat source)
      handle e as OS.SysErr (_, SOME code) => if code = Posix.Error.noent then NONE else raise e
    val config_mode = Posix.FileSys.S.flags
      [Posix.FileSys.S.irusr, Posix.FileSys.S.iwusr, Posix.FileSys.S.irgrp, Posix.FileSys.S.iroth]
  in
    case stat of
        NONE => []
      | SOME info =>
          if not (Posix.FileSys.ST.isReg info) then die "toolchain Git config is not a regular file"
          else
            let val settings = checkout_settings ()
            in
              (* The included file can itself be inside the archive tree. *)
              if List.exists include_path settings then die "cannot archive toolchain Git config with includes"
              else if List.exists (fn (name, _) => name = "extensions.worktreeconfig") settings then
                die "cannot archive a toolchain with per-worktree Git config"
              else
                (FS.mkDir (Path.concat(stage_dir, "hol"));
                 FS.mkDir (Path.dir dest);
                 HolbuildFileUtil.write_text dest "";
                 List.app write_setting settings;
                 Posix.FileSys.chmod (dest, config_mode);
                 [(stage_dir, [git_config_path])])
            end
  end

fun create_archive {entry_dir, identity, archive_path} =
  let
    val manifest_dir = temp_path "manifest"
    val manifest_path = Path.concat(manifest_dir, internal_manifest_path)
    val collision = Path.concat(entry_dir, internal_manifest_path)
    fun cleanup () = (remove_file archive_path; remove_tree manifest_dir handle _ => ())
    val _ = if path_exists collision then die ("toolchain entry contains reserved archive path: " ^ collision) else ()
  in
    (FS.mkDir manifest_dir;
     HolbuildFileUtil.write_text manifest_path (manifest_text identity);
     let val git_sources = stage_git_config entry_dir manifest_dir
     in
       tar_operation
         (fn () => HolbuildTar.create
           {archive_path = archive_path,
            sources = [(manifest_dir, [internal_manifest_path]), (entry_dir, ["."])] @ git_sources,
            (* The staged config is added by its name without the "./" prefix.
               Reflogs and fetch state can also record the original URL. *)
            excludes = ["./build.ok", "./last-used", "./archive-blob", "./analysers",
                        "./" ^ base_loaded_dir,
                        "*/.hol/locks", "*/.hol/locks/*", "./" ^ git_config_path,
                        "./hol/.git/config.lock", "./hol/.git/config.worktree",
                        "./hol/.git/config.worktree.lock", "./hol/.git/logs", "./hol/.git/FETCH_HEAD"],
            hard_dereference = true})
     end;
     remove_tree manifest_dir)
    handle e => (cleanup (); raise e)
  end

fun remote_record hash = "blob=" ^ hash ^ "\n"

fun parse_remote_record text =
  case HolbuildCacheTransfer.unique_blobs text of
      [hash] =>
        if HolbuildHash.valid_sha256 hash then hash
        else reject "remote toolchain action has invalid SHA256"
    | _ => reject "remote toolchain action must reference exactly one blob"

fun extract_archive {archive_path, staging_dir} =
  tar_operation
    (fn () => HolbuildTar.extract
      {archive_path = archive_path, destination = staging_dir})

(* Extracts and checks the archive in a new staging directory beside
   FINAL_DIR, which it returns. *)
fun stage_archive {archive_path, identity, final_dir} =
  let
    val staging_dir = staging_path final_dir
    (* lstat, so a member that is a link counts whatever it points at. *)
    fun member name = (ignore (Posix.FileSys.lstat (Path.concat(staging_dir, name))); true)
                      handle OS.SysErr _ => false
  in
    (FS.mkDir staging_dir;
     (extract_archive {archive_path = archive_path, staging_dir = staging_dir};
      List.app (fn name => if member name then die ("archive contains " ^ name) else ())
        ["build.ok", "last-used", "archive-blob", "analysers", base_loaded_dir];
      validate_extracted_manifest {staging_dir = staging_dir, identity = identity})
     handle Error message => reject message;
     staging_dir)
    handle e => (remove_tree staging_dir handle _ => (); raise e)
  end

(* Moves a staged archive to FINAL_DIR, which must not exist. *)
fun install_staged {staging_dir, final_dir} =
  (if path_exists final_dir then die ("toolchain install path already exists: " ^ final_dir) else ();
   FS.rename {old = staging_dir, new = final_dir})
  handle e => (remove_tree staging_dir handle _ => (); raise e)

(* Where an entry replaced by a staged archive waits until the new one is
   complete; cleanup_staging removes it with the staging directories. *)
fun replaced_path final_dir = Path.concat(Path.dir final_dir, stage_prefix final_dir ^ "replaced")

(* The record a cache in front of the store holds may be one the store has
   since replaced, so toolchain records are read from the store. *)
fun published_record remote identity =
  HolbuildRemoteCache.revalidating (fn () => HolbuildRemoteCache.get_action remote identity)

(* Fetches the remote's archive for IDENTITY and stages it beside FINAL_DIR
   (stage_archive); NONE when the remote has no record. *)
fun stage {remote, identity, final_dir} =
  case published_record remote identity of
      NONE => NONE
    | SOME text =>
        let
          val hash = parse_remote_record text
          val scratch_dir = restore_scratch_path final_dir
          val archive_path = Path.concat(scratch_dir, "archive.tar")
          fun cleanup () = remove_tree scratch_dir handle _ => ()
          (* The record names the archive, so it must be there. *)
          fun fetch () =
            case HolbuildRemoteCache.required (fn () =>
                   HolbuildRemoteCache.fetch_blob remote {hash = hash, dst = archive_path}) of
                HolbuildCacheBackend.Hit => ()
              | HolbuildCacheBackend.Miss => reject "remote toolchain archive blob is missing"
              | HolbuildCacheBackend.Corrupt detail => die ("could not fetch remote toolchain archive blob: " ^ detail)
        in
          ((FS.mkDir scratch_dir;
            fetch ();
            SOME {hash = hash,
                  staging_dir = stage_archive {archive_path = archive_path, identity = identity,
                                               final_dir = final_dir}}
            before cleanup ())
           handle e => (cleanup (); raise e))
        end

(* Installs the remote's archive at FINAL_DIR and returns its blob hash;
   NONE when the remote has no record. *)
fun restore {remote, identity, final_dir} =
  case stage {remote = remote, identity = identity, final_dir = final_dir} of
      NONE => NONE
    | SOME {hash, staging_dir} =>
        (install_staged {staging_dir = staging_dir, final_dir = final_dir}; SOME hash)

(* Another builder may have published since this one's restore missed, so
   look for the action before creating and uploading the archive.  replace
   overwrites an action whose archive this builder rejected (see Rejected).
   Returns the archive's blob hash when the remote's record names it. *)
fun publish {remote, identity, entry_dir, replace} =
  let
    val archive_path = temp_path "publish"
    fun cleanup () = remove_file archive_path
    fun upload hash =
      case HolbuildRemoteCache.publish_blob remote {hash = hash, src = archive_path} of
          result as HolbuildCacheBackend.Published => result
        | result as HolbuildCacheBackend.AlreadyPresent => result
        | HolbuildCacheBackend.Skipped => die "remote cache skipped toolchain archive publication"
        | HolbuildCacheBackend.Conflict detail => die ("remote cache rejected toolchain archive: " ^ detail)
    fun put_action request =
      if replace then HolbuildRemoteCache.replace_action_unconditionally remote request
      else HolbuildRemoteCache.put_action remote HolbuildCacheBackend.PutIfAbsentOrSame request
  in
    if HolbuildRemoteCache.disabled () then NONE
    else if not replace andalso Option.isSome (published_record remote identity) then NONE
    else
      ((create_archive {entry_dir = entry_dir, identity = identity, archive_path = archive_path};
        let
          val hash = HolbuildHash.file_sha256 archive_path
          val _ = upload hash
        in
          case put_action {key = identity, text = remote_record hash} of
              HolbuildCacheBackend.Published =>
                (* HTTP has no compare-and-swap: two builders can both see no
                   record and both put one, so only a record that still names
                   this archive counts as ours. *)
                (case HolbuildRemoteCache.required (fn () => published_record remote identity) of
                     SOME text => if (parse_remote_record text = hash handle _ => false) then SOME hash else NONE
                   | NONE => NONE)
            (* A record equal to this one names this archive. *)
            | HolbuildCacheBackend.AlreadyPresent => SOME hash
            | HolbuildCacheBackend.Skipped => die "remote cache skipped toolchain action publication"
            | HolbuildCacheBackend.Conflict detail => die ("remote cache rejected toolchain action: " ^ detail)
        end before cleanup ())
       handle e => (cleanup (); raise e))
  end

end

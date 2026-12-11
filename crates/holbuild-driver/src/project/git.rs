use std::collections::{BTreeMap, btree_map::Entry};
use std::env;
use std::ffi::OsStr;
use std::fs;
use std::io;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

use anyhow::{Context, Result, bail};
use holbuild_core::{RecordLock, sha1_hex};

use super::dependency::GitDependency;

pub(super) struct GitCache {
    cache: PathBuf,
    project: PathBuf,
    leases: BTreeMap<PathBuf, RecordLock>,
}

impl GitCache {
    pub(super) fn new(cache_root: &Path, project_dir: &Path) -> Self {
        Self {
            cache: cache_root.join("git"),
            project: project_dir.to_owned(),
            leases: BTreeMap::new(),
        }
    }

    pub(super) fn materialize(
        &mut self,
        name: &str,
        dependency: &GitDependency,
        shared: bool,
    ) -> Result<PathBuf> {
        let source_root = self.project.join("src");
        let locks = self.project.join("locks/src");
        fs::create_dir_all(&source_root)?;
        fs::create_dir_all(&locks)?;
        let dest = source_root.join(name);
        let lease = locks.join(format!("{name}.lease"));
        let target = if shared && !private_clone_at(&dest, &dependency.rev) {
            match self.checkout(name, dependency) {
                Ok(target) => Some(target),
                Err(error) => {
                    eprintln!(
                        "holbuild: cannot use a shared dependency checkout, cloning instead: {error:#}"
                    );
                    None
                }
            }
        } else {
            None
        };
        self.hold(&lease)?;
        if pinned(&dest, &dependency.rev, target.as_deref()) {
            return Ok(dest);
        }
        self.leases.remove(&lease);
        let _lock = exclusive(&locks.join(format!("{name}.lock")))?;
        if !pinned(&dest, &dependency.rev, target.as_deref()) {
            self.publish(name, dependency, target.as_deref(), &dest, &lease)?;
        }
        self.hold(&lease)?;
        Ok(dest)
    }

    fn hold(&mut self, path: &Path) -> Result<()> {
        if let Entry::Vacant(entry) = self.leases.entry(path.to_owned()) {
            entry.insert(RecordLock::shared(path)?);
        }
        Ok(())
    }

    fn publish(
        &self,
        name: &str,
        dependency: &GitDependency,
        target: Option<&Path>,
        dest: &Path,
        lease: &Path,
    ) -> Result<()> {
        let parent = self.project.join("src");
        let prefix = format!(".tmp-{name}-");
        cleanup_interrupted(&parent, &prefix)?;
        let stage = tempfile::Builder::new()
            .prefix(&format!("{prefix}rust-"))
            .tempdir_in(&parent)?;
        let path = stage.path().join("checkout");
        match target {
            Some(target) => symlink(target, &path)?,
            None => self.clone_private(name, dependency, &path)?,
        }
        match fs::symlink_metadata(dest) {
            Ok(_) => {
                let Some(_lease) = RecordLock::try_exclusive(lease)? else {
                    bail!(
                        "cannot replace dependency checkout {}: another holbuild process is using it{}",
                        dest.display(),
                        holder(lease)
                    );
                };
                let old = stage.path().join("old");
                fs::rename(dest, &old)?;
                if let Err(error) = fs::rename(&path, dest) {
                    fs::rename(old, dest)?;
                    return Err(error.into());
                }
            }
            Err(error) if error.kind() == io::ErrorKind::NotFound => fs::rename(path, dest)?,
            Err(error) => return Err(error.into()),
        }
        Ok(())
    }

    fn clone_private(&self, name: &str, dependency: &GitDependency, target: &Path) -> Result<()> {
        require_online(&format!(
            "materialize dependency {name} at {}",
            dependency.rev
        ))?;
        let mirror = self.mirror(dependency)?;
        checked(git().args(["clone", "--"]).arg(mirror).arg(target), None)?;
        checked(
            in_repo(target).args(["checkout", "--detach", &dependency.rev]),
            None,
        )?;
        Ok(())
    }

    fn checkout(&mut self, name: &str, dependency: &GitDependency) -> Result<PathBuf> {
        let checkouts = self.cache.join("checkouts");
        let locks = checkouts.join(".locks");
        fs::create_dir_all(&locks)?;
        let key = format!("{}-{}-v2", sha1_hex(&dependency.git), dependency.rev);
        let target = checkouts.join(&key);
        self.hold(&locks.join(format!("{key}.usage")))?;
        if !target.is_dir() {
            let _create = exclusive(&locks.join(format!("{key}.lock")))?;
            if !target.is_dir() {
                require_online(&format!(
                    "materialize dependency {name} at {}",
                    dependency.rev
                ))?;
                let prefix = format!("{key}.tmp-");
                cleanup_interrupted(&checkouts, &prefix)?;
                let stage = tempfile::Builder::new()
                    .prefix(&format!("{prefix}rust-"))
                    .tempdir_in(&checkouts)?;
                self.write_checkout(dependency, stage.path(), &target)?;
            }
        }
        fs::write(checkouts.join(format!("{key}.last-used")), "").ok();
        Ok(target)
    }

    fn write_checkout(
        &self,
        dependency: &GitDependency,
        stage: &Path,
        target: &Path,
    ) -> Result<()> {
        let mirror = self.mirror(dependency)?;
        let tree = stage.join("tree");
        fs::create_dir(&tree)?;
        let command = || new_checkout_command(stage, &tree, &mirror);
        checked(command().args(["read-tree", &dependency.rev]), None)?;
        checked(command().args(["checkout-index", "--all"]), None)?;
        freeze_files(&tree)?;
        fs::rename(tree, target)?;
        Ok(())
    }

    fn mirror_path(&self, dependency: &GitDependency) -> PathBuf {
        self.cache
            .join("remotes")
            .join(format!("{}.git", sha1_hex(&dependency.git)))
    }

    fn mirror(&self, dependency: &GitDependency) -> Result<PathBuf> {
        let remote = self.mirror_path(dependency);
        let path = remote.as_path();
        if path.is_dir() && has_commit(path, &dependency.rev) {
            return Ok(remote);
        }
        let parent = self.cache.join("remotes");
        fs::create_dir_all(&parent)?;
        let hash = sha1_hex(&dependency.git);
        let _lock = exclusive(&parent.join(format!("{hash}.git.lock")))?;
        if path.is_dir() && has_commit(path, &dependency.rev) {
            return Ok(remote);
        }
        require_online(&format!("fetch dependency revision {}", dependency.rev))?;
        if !path.is_dir() {
            let prefix = format!("{hash}.git.tmp-");
            cleanup_interrupted(&parent, &prefix)?;
            let stage = tempfile::Builder::new()
                .prefix(&format!("{prefix}rust-"))
                .tempdir_in(&parent)?;
            let clone = stage.path().join("repo.git");
            checked(
                git()
                    .args(["clone", "--bare", "--"])
                    .arg(&dependency.git)
                    .arg(&clone),
                Some(&dependency.git),
            )?;
            fs::write(
                parent.join(format!("{hash}.git.holbuild-url")),
                format!("{}\n", display_git(&dependency.git)),
            )?;
            fs::rename(clone, path)?;
        }
        if !has_commit(path, &dependency.rev) {
            checked(
                in_repo(path).args(["fetch", "origin", &dependency.rev]),
                Some(&dependency.git),
            )?;
        }
        checked(
            in_repo(path).args(["cat-file", "-e", &format!("{}^{{commit}}", dependency.rev)]),
            Some(&dependency.git),
        )?;
        Ok(remote)
    }
}

fn new_checkout_command(stage: &Path, tree: &Path, mirror: &Path) -> Command {
    let mut command = git();
    command
        .arg("--git-dir")
        .arg(mirror)
        .arg("--work-tree")
        .arg(tree)
        .env("GIT_INDEX_FILE", stage.join("index"));
    command
}

pub(crate) fn display_git(url: &str) -> String {
    let Some((scheme, rest)) = url.split_once("://") else {
        return url.to_owned();
    };
    let end = rest.find(['/', '?', '#']).unwrap_or(rest.len());
    rest[..end].rfind('@').map_or_else(
        || url.to_owned(),
        |at| format!("{scheme}://{}", &rest[at + 1..]),
    )
}

fn git() -> Command {
    let mut command = Command::new("git");
    if offline() {
        command.env("GIT_ALLOW_PROTOCOL", "");
    }
    command
}

fn in_repo(path: &Path) -> Command {
    let mut command = git();
    command.arg("-C").arg(path);
    command
}

static OFFLINE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

pub(crate) fn configure_offline(value: bool) {
    OFFLINE.store(value, std::sync::atomic::Ordering::Relaxed);
}

pub(crate) fn offline() -> bool {
    OFFLINE.load(std::sync::atomic::Ordering::Relaxed)
        || env::var_os("HOLBUILD_OFFLINE").is_some_and(|value| value == OsStr::new("1"))
}

pub(crate) fn require_online(operation: &str) -> Result<()> {
    if offline() {
        bail!(
            "offline: cannot {operation}; run once without --offline (and unset HOLBUILD_OFFLINE) to prepare it"
        );
    }
    Ok(())
}

fn checked(command: &mut Command, remote: Option<&str>) -> Result<Output> {
    let output = command.output().context("could not run git")?;
    if output.status.success() {
        return Ok(output);
    }
    let args = command
        .get_args()
        .map(|arg| {
            let arg = arg.to_string_lossy();
            match arg.as_ref() {
                "clone" | "fetch" | "origin" | "checkout" | "cat-file" | "read-tree"
                | "checkout-index" | "rev-parse" | "-C" | "--bare" | "--detach" | "--all"
                | "-e" | "--" => arg.into_owned(),
                _ => quote(&arg),
            }
        })
        .collect::<Vec<_>>()
        .join(" ");
    if let Some(remote) = remote {
        let display = display_git(remote);
        if display != remote {
            let args = args.replace(&quote(remote), &quote(&display));
            bail!("command failed: git {args} (remote {})", quote(&display));
        }
    }
    bail!(
        "command failed: git {args}\n{}{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    )
}

fn quote(word: &str) -> String {
    format!("'{}'", word.replace('\'', "'\\''"))
}

fn has_commit(mirror: &Path, rev: &str) -> bool {
    in_repo(mirror)
        .args(["cat-file", "-e", &format!("{rev}^{{commit}}")])
        .output()
        .is_ok_and(|output| output.status.success())
}

fn private_clone_at(path: &Path, rev: &str) -> bool {
    path.join(".git").exists()
        && in_repo(path)
            .args(["rev-parse", "HEAD"])
            .output()
            .is_ok_and(|result| {
                result.status.success() && String::from_utf8_lossy(&result.stdout).trim() == rev
            })
}

fn pinned(path: &Path, rev: &str, target: Option<&Path>) -> bool {
    match fs::read_link(path) {
        Ok(link) => target == Some(link.as_path()),
        Err(_) => private_clone_at(path, rev),
    }
}

fn cleanup_interrupted(dir: &Path, prefix: &str) -> io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let file = entry.file_name();
        let stale = file
            .to_str()
            .and_then(|name| name.strip_prefix(prefix))
            .is_some_and(|tail| {
                tail.strip_prefix("rust-").map_or_else(
                    || !tail.is_empty() && tail.bytes().all(|byte| byte.is_ascii_digit()),
                    |nonce| {
                        nonce.len() == 6 && nonce.bytes().all(|byte| byte.is_ascii_alphanumeric())
                    },
                )
            });
        if stale {
            if entry.file_type()?.is_dir() {
                fs::remove_dir_all(entry.path())?;
            } else {
                fs::remove_file(entry.path())?;
            }
        }
    }
    Ok(())
}

fn freeze_files(dir: &Path) -> io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let kind = entry.file_type()?;
        if kind.is_dir() {
            freeze_files(&entry.path())?;
        } else if kind.is_file() {
            let mode = entry.metadata()?.permissions().mode();
            fs::set_permissions(entry.path(), fs::Permissions::from_mode(mode & !0o222))?;
        }
    }
    Ok(())
}

fn exclusive(path: &Path) -> Result<RecordLock> {
    if let Some(lock) = RecordLock::try_exclusive(path)? {
        return Ok(lock);
    }
    eprintln!(
        "holbuild: waiting for another holbuild process{} to release {}",
        holder(path),
        path.display()
    );
    Ok(RecordLock::exclusive(path)?)
}

fn holder(path: &Path) -> String {
    let pid = (|| {
        let meta = fs::metadata(path).ok()?;
        let major = rustix::fs::major(meta.dev());
        let minor = rustix::fs::minor(meta.dev());
        let key = format!("{major:02x}:{minor:02x}:{}", meta.ino());
        let locks = fs::read_to_string("/proc/locks").ok()?;
        locks.lines().find_map(|line| {
            let mut fields = line.split_whitespace();
            let pid = fields.nth(4)?;
            (fields.next()? == key).then(|| pid.to_owned())
        })
    })();
    pid.map_or_else(String::new, |pid| format!(" (pid {pid})"))
}

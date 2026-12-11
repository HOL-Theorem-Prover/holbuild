mod pax;

use std::env;
use std::fs::{self, File};
use std::io;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::Command;

use anyhow::{Context, Result, bail};
use holbuild_core::{CacheBlob, CacheClient, CacheRead, RemoteAction, file_sha256};

use crate::archive::{self, TOOLCHAIN_MANIFEST as MANIFEST};
use crate::fs_cache::blob_refs;
use pax::ToolchainTar;

const FORMAT: &str = "holbuild-toolchain-archive-v1";
const GIT_CONFIG: &str = "hol/.git/config";
const GIT_KEYS: &str = concat!(
    "^core\\.(autocrlf|bare|eol|filemode|ignorecase|logallrefupdates|precomposeunicode|repositoryformatversion|symlinks)$",
    "|^extensions\\.(compatobjectformat|objectformat|refstorage|worktreeconfig)$",
    "|^remote\\..*\\.(fetch|pushurl|url)$",
    "|^include\\.path$|^includeif\\..*\\.path$",
);

pub(crate) struct ToolchainArchive<'a> {
    remote: &'a CacheClient,
    identity: String,
}

pub(crate) struct StagedArchive {
    stage: tempfile::TempDir,
    digest: String,
}

impl StagedArchive {
    pub(crate) fn digest(&self) -> &str {
        &self.digest
    }

    pub(crate) fn install(&self, destination: &Path) -> io::Result<()> {
        fs::rename(self.stage.path().join("entry"), destination)
    }
}

impl<'a> ToolchainArchive<'a> {
    pub(crate) fn new(remote: &'a CacheClient, final_dir: &Path, key: &str) -> Result<Self> {
        let identity = Self::identity(final_dir, key)?;
        Ok(Self { remote, identity })
    }

    pub(crate) fn identity(final_dir: &Path, key: &str) -> Result<String> {
        let holdir = physical_holdir(final_dir)?;
        let os = platform_value("uname", "-s");
        let arch = platform_value("uname", "-m");
        let libc = platform_value("getconf", "GNU_LIBC_VERSION");
        Ok(format!(
            "{FORMAT}\ntoolchain-key={key}\nholdir={}\nplatform-os={os}\nplatform-arch={arch}\nplatform-libc={libc}",
            holdir.display(),
        ))
    }

    pub(crate) fn remote_key(&self) -> String {
        holbuild_core::remote_action_key(&self.identity)
    }

    pub(crate) fn prepare<T>(
        &self,
        entry: &Path,
        finish_restore: impl Fn(&str) -> Result<T>,
        build: impl FnOnce() -> Result<T>,
        adopt_published: bool,
    ) -> Result<T> {
        archive::sweep_toolchain_staging(entry)?;
        let mut replace = false;
        match self.restore(entry) {
            Ok(Some(digest)) => match finish_restore(&digest) {
                Ok(toolchain) => return Ok(toolchain),
                Err(error) => {
                    fs::remove_dir_all(entry)?;
                    eprintln!(
                        "holbuild: warning: remote HOL toolchain restore failed; building locally: {error:#}"
                    );
                    replace = true;
                }
            },
            Ok(None) => {}
            Err(error) => {
                eprintln!(
                    "holbuild: warning: remote HOL toolchain restore failed; building locally: {error:#}"
                );
                replace = error.downcast_ref::<BadArchive>().is_some();
            }
        }
        let toolchain = build()?;
        match self.publish(entry, replace) {
            Ok(Some(digest)) => {
                crate::files::write_atomic(&entry.join("archive-blob"), &format!("{digest}\n"))?;
            }
            Ok(None) if adopt_published => {
                fs::remove_dir_all(entry)?;
                let digest = self
                    .restore(entry)?
                    .context("could not restore the published HOL toolchain archive")?;
                return finish_restore(&digest);
            }
            Ok(None) => {}
            Err(error) if adopt_published => {
                fs::remove_dir_all(entry)?;
                return Err(error);
            }
            Err(error) => {
                eprintln!(
                    "holbuild: warning: could not publish HOL toolchain to remote cache: {error:#}"
                );
            }
        }
        Ok(toolchain)
    }

    pub(crate) fn restore_required<T>(
        &self,
        entry: &Path,
        finish: impl FnOnce(&str) -> Result<T>,
    ) -> Result<Option<T>> {
        archive::sweep_toolchain_staging(entry)?;
        let Some(digest) = self.restore(entry)? else {
            return Ok(None);
        };
        match finish(&digest) {
            Ok(restored) => Ok(Some(restored)),
            Err(error) => {
                fs::remove_dir_all(entry)?;
                Err(error)
            }
        }
    }

    fn restore(&self, final_dir: &Path) -> Result<Option<String>> {
        let Some(record) = self.record(false)? else {
            return Ok(None);
        };
        let stage = self.stage(final_dir, &record)?;
        if fs::symlink_metadata(final_dir).is_ok() {
            bail!(
                "toolchain install path already exists: {}",
                final_dir.display()
            );
        }
        stage.install(final_dir)?;
        Ok(Some(stage.digest))
    }

    pub(crate) fn record_digest(record: &RemoteAction) -> Result<&str> {
        let mut hashes = blob_refs(&record.manifest);
        let hash = hashes
            .next()
            .filter(|_| hashes.next().is_none())
            .ok_or_else(|| {
                BadArchive("remote toolchain action must reference exactly one blob".to_owned())
            })?;
        if crate::fs_cache::require_digest(hash).is_err() {
            return Err(BadArchive("remote toolchain action has invalid SHA256".to_owned()).into());
        }
        Ok(hash)
    }

    pub(crate) fn stage(&self, final_dir: &Path, record: &RemoteAction) -> Result<StagedArchive> {
        let hash = Self::record_digest(record)?;
        let size = record
            .blobs
            .iter()
            .find(|blob| blob.digest() == hash)
            .map(holbuild_core::CacheBlob::size);
        let stage = archive::staged_tar(final_dir, |dir| {
            let tar = dir.join("archive.tar");
            if !self
                .remote
                .fetch_blob(hash, size, &tar)
                .context("could not fetch remote toolchain archive blob")?
            {
                return Err(
                    BadArchive("remote toolchain archive blob is missing".to_owned()).into(),
                );
            }
            let tree = dir.join("entry");
            fs::create_dir(&tree)?;
            archive::unpack_toolchain(&tar, &tree, final_dir)
                .and_then(|()| self.validate(&tree))
                .map_err(|error| BadArchive(format!("{error:#}")).into())
        })?;
        Ok(StagedArchive {
            stage,
            digest: hash.to_owned(),
        })
    }

    pub(crate) fn publish(&self, entry: &Path, replace: bool) -> Result<Option<String>> {
        if !replace && self.record(false)?.is_some() {
            return Ok(None);
        }
        let stage = archive::staged_tar(entry, |stage| self.create(entry, stage))?;
        let path = stage.path().join("archive.tar");
        let digest = file_sha256(&path)?;
        if !self.remote.put_blob(&digest, &path)? {
            bail!("remote cache skipped toolchain archive publication");
        }
        if !replace && self.record(false)?.is_some() {
            return Ok(None);
        }
        let record = RemoteAction {
            manifest: format!("blob={digest}\n"),
            blobs: vec![CacheBlob::new(digest.clone(), fs::metadata(path)?.len())?],
        };
        if !self.remote.put_action(&self.identity, &record)? {
            bail!("remote cache skipped toolchain action publication");
        }
        Ok(self
            .record(true)?
            .filter(|record| blob_refs(&record.manifest).eq([digest.as_str()]))
            .map(|_| digest))
    }

    pub(crate) fn record(&self, required: bool) -> io::Result<Option<RemoteAction>> {
        self.remote.get_action(
            &self.identity,
            CacheRead {
                revalidate: true,
                required,
            },
            |_| true,
        )
    }

    fn create(&self, entry: &Path, stage: &Path) -> Result<()> {
        let manifest = stage.join(MANIFEST);
        if fs::symlink_metadata(entry.join(MANIFEST)).is_ok() {
            bail!(
                "toolchain entry contains reserved archive path: {}",
                entry.join(MANIFEST).display()
            );
        }
        fs::write(&manifest, self.manifest())?;
        let config = stage.join("sanitized-config");
        let has_config = sanitize_git_config(&entry.join(GIT_CONFIG), &config)?;
        let mut tar = ToolchainTar::new(File::create(stage.join("archive.tar"))?);
        tar.append(&manifest, Path::new(MANIFEST))?;
        tar.append(entry, Path::new("."))?;
        pack(&mut tar, entry, Path::new(""))?;
        if has_config {
            tar.append(&config, Path::new(GIT_CONFIG))?;
        }
        tar.finish()?;
        Ok(())
    }

    fn manifest(&self) -> String {
        format!("{FORMAT}\nidentity-text-v1\n{}", self.identity)
    }

    fn validate(&self, tree: &Path) -> Result<()> {
        let manifest = tree.join(MANIFEST);
        let meta = fs::symlink_metadata(&manifest)
            .context("extracted toolchain archive manifest is missing")?;
        if !meta.is_file() {
            bail!("extracted toolchain archive manifest is missing");
        }
        if meta.len() > 65536 {
            bail!("toolchain archive manifest is too large");
        }
        let text = fs::read_to_string(&manifest)?;
        if text != self.manifest() {
            bail!("toolchain archive identity does not match this installation");
        }
        fs::remove_file(manifest)?;
        Ok(())
    }
}

#[derive(Debug)]
struct BadArchive(String);

impl std::fmt::Display for BadArchive {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        out.write_str(&self.0)
    }
}

impl std::error::Error for BadArchive {}

fn pack(tar: &mut ToolchainTar, entry: &Path, parent: &Path) -> Result<()> {
    let mut children = fs::read_dir(entry.join(parent))?.collect::<io::Result<Vec<_>>>()?;
    children.sort_by_cached_key(fs::DirEntry::file_name);
    for child in children {
        let source = child.path();
        let name = source.strip_prefix(entry)?;
        if omitted(name) {
            continue;
        }
        tar.append(&source, &Path::new(".").join(name))?;
        if child.file_type()?.is_dir() {
            pack(tar, entry, name)?;
        }
    }
    Ok(())
}

fn omitted(path: &Path) -> bool {
    let path = path.to_string_lossy();
    matches!(
        path.as_ref(),
        "build.ok"
            | "last-used"
            | "archive-blob"
            | "analysers"
            | GIT_CONFIG
            | "hol/.git/config.lock"
            | "hol/.git/config.worktree"
            | "hol/.git/config.worktree.lock"
            | "hol/.git/logs"
            | "hol/.git/FETCH_HEAD"
    ) || path.ends_with("/.hol/locks")
}

fn sanitize_git_config(source: &Path, dest: &Path) -> Result<bool> {
    match fs::symlink_metadata(source) {
        Ok(meta) if meta.is_file() => {}
        Ok(_) => bail!("toolchain Git config is not a regular file"),
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(false),
        Err(error) => return Err(error.into()),
    }
    let raw = git_config(source)
        .args(["--null", "--get-regexp", GIT_KEYS])
        .output()?;
    if !raw.status.success() && raw.status.code() != Some(1) {
        bail!("could not read toolchain Git config");
    }
    fs::write(dest, "")?;
    for setting in std::str::from_utf8(&raw.stdout)?
        .split('\0')
        .filter(|setting| !setting.is_empty())
    {
        let (key, value) = setting.split_once('\n').unwrap_or((setting, "true"));
        if key == "include.path" || key.starts_with("includeif.") {
            bail!("cannot archive toolchain Git config with includes");
        }
        if key == "extensions.worktreeconfig" {
            bail!("cannot archive a toolchain with per-worktree Git config");
        }
        let field = key.rsplit_once('.').map(|(_, field)| field);
        let value = if key.starts_with("remote.") && matches!(field, Some("url" | "pushurl")) {
            crate::project::display_git(value)
        } else {
            value.to_owned()
        };
        if !git_config(dest)
            .args(["--add", "--", key, &value])
            .status()?
            .success()
        {
            bail!("could not write toolchain archive Git config");
        }
    }
    fs::set_permissions(dest, fs::Permissions::from_mode(0o644))?;
    Ok(true)
}

fn git_config(path: &Path) -> Command {
    let mut command = Command::new("git");
    command
        .env_clear()
        .env(
            "PATH",
            env::var_os("PATH").unwrap_or_else(|| "/usr/bin:/bin".into()),
        )
        .args(["config", "--no-includes", "--file"])
        .arg(path)
        .stderr(std::process::Stdio::null());
    command
}

fn physical_holdir(final_dir: &Path) -> Result<PathBuf> {
    let parent = final_dir
        .parent()
        .context("missing toolchain cache directory")?;
    fs::create_dir_all(parent)?;
    Ok(fs::canonicalize(parent)?
        .join(final_dir.file_name().unwrap_or_default())
        .join("hol"))
}

pub(crate) fn platform_value(program: &str, arg: &str) -> String {
    let output = Command::new(program).arg(arg).output();
    parse_libc_version(
        output
            .as_ref()
            .ok()
            .filter(|output| output.status.success())
            .map(|output| output.stdout.as_slice()),
    )
}

fn parse_libc_version(response: Option<&[u8]>) -> String {
    response.map_or_else(
        || "unavailable".to_owned(),
        |text| String::from_utf8_lossy(text).trim().to_owned(),
    )
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::os::unix::fs::PermissionsExt;

    use holbuild_core::{CacheClient, CacheNode, CacheRing};

    use super::{GIT_CONFIG, ToolchainArchive, archive, git_config, parse_libc_version};

    const CONFIG: &str = "[core]\nfilemode = false\n[remote \"mirror\"]\nurl = https://builder@example.invalid/HOL\nurl = https://example.invalid/backup\npushurl = https://builder@example.invalid/push\n[url \"https://builder@example.invalid/\"]\ninsteadOf = https://example.invalid/\n";

    #[test]
    fn archive_preserves_checkout_config_without_credentials_or_local_state() {
        let scratch = tempfile::tempdir().unwrap();
        let entry = scratch.path().join("entry");
        let config = entry.join(GIT_CONFIG);
        fs::create_dir_all(config.parent().unwrap().join("logs")).unwrap();
        fs::write(&config, CONFIG).unwrap();
        fs::set_permissions(&config, fs::Permissions::from_mode(0o444)).unwrap();
        fs::write(
            config.with_file_name("FETCH_HEAD"),
            "builder@example.invalid",
        )
        .unwrap();
        fs::write(config.with_file_name("config.lock"), CONFIG).unwrap();
        fs::write(config.with_file_name("logs").join("HEAD"), CONFIG).unwrap();
        let ring = CacheRing::new(
            CacheNode::parse_list("http://localhost").unwrap(),
            Vec::new(),
        );
        let remote = CacheClient::new(ring, None, None);
        let archive = ToolchainArchive::new(&remote, &entry, "key").unwrap();
        let first = tempfile::tempdir_in(scratch.path()).unwrap();
        archive.create(&entry, first.path()).unwrap();
        let original = first.path().join("archive.tar");
        let restored = tempfile::tempdir_in(scratch.path()).unwrap();
        archive::unpack_toolchain(&original, restored.path(), &entry).unwrap();
        archive.validate(restored.path()).unwrap();
        let installed = restored.path().join(GIT_CONFIG);
        for (key, value) in [
            (
                "remote.mirror.url",
                "https://example.invalid/HOL\nhttps://example.invalid/backup\n",
            ),
            ("remote.mirror.pushurl", "https://example.invalid/push\n"),
            ("core.filemode", "false\n"),
        ] {
            let result = git_config(&installed)
                .args(["--get-all", key])
                .output()
                .unwrap();
            assert!(result.status.success());
            assert_eq!(result.stdout, value.as_bytes());
        }
        for name in ["logs", "FETCH_HEAD", "config.lock"] {
            assert!(!installed.with_file_name(name).exists());
        }
        assert_eq!(fs::read_to_string(&config).unwrap(), CONFIG);
        let second = tempfile::tempdir_in(scratch.path()).unwrap();
        archive.create(restored.path(), second.path()).unwrap();
        assert_eq!(
            fs::read(original).unwrap(),
            fs::read(second.path().join("archive.tar")).unwrap()
        );
        fs::set_permissions(&config, fs::Permissions::from_mode(0o644)).unwrap();
        fs::write(
            &config,
            format!("{CONFIG}[include]\npath = fixture-include\n"),
        )
        .unwrap();
        let rejected = tempfile::tempdir_in(scratch.path()).unwrap();
        let error = archive.create(&entry, rejected.path()).unwrap_err();
        assert_eq!(
            error.to_string(),
            "cannot archive toolchain Git config with includes"
        );
        assert!(!rejected.path().join("archive.tar").exists());
    }

    #[test]
    fn archive_identity_uses_smls_libc_value_when_getconf_fails() {
        assert_eq!(parse_libc_version(None), "unavailable");
        assert_eq!(parse_libc_version(Some(b"glibc 2.39\n")), "glibc 2.39");
    }
}

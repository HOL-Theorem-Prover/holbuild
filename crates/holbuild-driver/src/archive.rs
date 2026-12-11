use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};

use anyhow::{Context, Result, bail};
use tempfile::{NamedTempFile, TempDir};

use crate::fs_cache::{CacheEntry, FileCache, require_digest};

pub(crate) const CACHE_PART: &str = "holbuild-cache";
pub(crate) const PACKAGE_PART: &str = "holbuild-package";
pub(crate) const CACHE_FORMAT: &str = "holbuild-hbx-v2";
pub(crate) const CAPSULE_FORMAT: &str = "holbuild-hbx-capsule-v1";

pub(crate) fn import(path: &Path, root: &Path) -> Result<()> {
    let tmp = root.join("tmp");
    for dir in [&tmp, &root.join("actions"), &root.join("blobs")] {
        fs::create_dir_all(dir)?;
    }
    let stage = tempfile::tempdir_in(&tmp)?;
    unpack(path, stage.path(), member_in_cache)?;
    let cache_dir = stage.path().join(CACHE_PART);
    let count = if cache_dir.exists() {
        import_entries(&FileCache { root: &cache_dir }, &FileCache { root })?
    } else {
        let capsule = fs::read_to_string(stage.path().join(PACKAGE_PART).join("manifest"));
        if !capsule.is_ok_and(|text| text.starts_with(&format!("{CAPSULE_FORMAT}\n"))) {
            bail!("could not read cache archive manifest: No such file or directory");
        }
        0
    };
    println!("imported {count} cache action(s) from {}", path.display());
    Ok(())
}

fn member_in_cache(path: &Path) -> bool {
    path.starts_with(CACHE_PART) || path == Path::new(PACKAGE_PART).join("manifest")
}

fn import_entries(source: &FileCache<'_>, destination: &FileCache<'_>) -> Result<usize> {
    let manifest = source.root.join("manifest");
    let text = fs::read_to_string(&manifest).context("could not read cache archive manifest")?;
    if !text.starts_with(&format!("{CACHE_FORMAT}\n")) {
        bail!("unsupported cache archive format in {}", manifest.display());
    }
    let entries = text
        .lines()
        .filter_map(|line| line.strip_prefix("action "))
        .map(|key| {
            require_digest(key)?;
            let text = fs::read_to_string(source.action(key).join("manifest"))
                .with_context(|| format!("archive action missing: {key}"))?;
            CacheEntry::theory(key.to_owned(), text)
        })
        .collect::<Result<Vec<_>>>()?;
    let mut copied = BTreeSet::new();
    for entry in &entries {
        for digest in &entry.blobs {
            if copied.insert(digest) {
                destination.publish_blob(digest, &source.blob(digest))?;
            }
        }
        destination.put(entry)?;
    }
    Ok(entries.len())
}

pub(crate) fn unpack(path: &Path, root: &Path, include: impl Fn(&Path) -> bool) -> Result<()> {
    let file = File::open(path)
        .with_context(|| format!("could not list tar archive: {}", path.display()))?;
    let mut archive = tar::Archive::new(file);
    for entry in archive.entries()? {
        let mut entry = entry?;
        let member = entry.path()?.into_owned();
        let kind = entry.header().entry_type();
        let normalized = checked_path(path, &member)?;
        if !kind.is_dir() && !kind.is_file() {
            let reason = if kind.is_symlink() {
                "symbolic link"
            } else if kind.is_hard_link() {
                "hard link"
            } else if kind.is_character_special() || kind.is_block_special() {
                "device"
            } else if kind.is_fifo() {
                "FIFO"
            } else {
                "not a regular file or directory"
            };
            bail!(
                "unsafe tar member in {}: {} ({reason})",
                path.display(),
                member.display()
            );
        }
        if !include(&normalized) {
            continue;
        }
        if kind.is_dir() && entry.header().mode()? & 0o500 != 0o500 {
            return Err(io::Error::from(io::ErrorKind::PermissionDenied))
                .context("could not read cache archive manifest");
        }
        if !entry.unpack_in(root)? {
            bail!("could not extract tar archive: {}", path.display());
        }
    }
    Ok(())
}

fn checked_path(archive: &Path, path: &Path) -> Result<PathBuf> {
    let mut clean = PathBuf::new();
    for part in path.components() {
        match part {
            Component::Normal(name) => clean.push(name),
            Component::CurDir => {}
            Component::ParentDir => bail!(
                "unsafe tar member in {}: {} (contains ..)",
                archive.display(),
                path.display()
            ),
            _ => bail!(
                "unsafe tar member in {}: {} (absolute path)",
                archive.display(),
                path.display()
            ),
        }
    }
    Ok(clean)
}

enum Member {
    Path { file: PathBuf, mode: u32 },
    Text(String),
    Directory,
}

#[derive(Default)]
pub(crate) struct TarContents {
    members: BTreeMap<PathBuf, Member>,
}

impl TarContents {
    pub(crate) fn directory(&mut self, path: &Path) {
        for ancestor in path.ancestors().filter(|path| !path.as_os_str().is_empty()) {
            self.members
                .entry(ancestor.to_path_buf())
                .or_insert(Member::Directory);
        }
    }

    pub(crate) fn file(&mut self, path: PathBuf, source: PathBuf, mode: u32) {
        self.add(path, Member::Path { file: source, mode });
    }

    pub(crate) fn text(&mut self, path: PathBuf, text: String) {
        self.add(path, Member::Text(text));
    }

    fn add(&mut self, path: PathBuf, member: Member) {
        if let Some(parent) = path.parent() {
            self.directory(parent);
        }
        self.members.insert(path, member);
    }

    pub(crate) fn write(self, path: &Path) -> Result<()> {
        let dir = path
            .parent()
            .filter(|dir| !dir.as_os_str().is_empty())
            .unwrap_or(Path::new("."));
        let mut file = NamedTempFile::new_in(dir)?;
        {
            let mut tar = tar::Builder::new(file.as_file_mut());
            for (name, member) in self.members {
                match member {
                    Member::Path { file, mode } => {
                        let input = File::open(file)?;
                        let size = input.metadata()?.len();
                        append(&mut tar, &name, tar::EntryType::Regular, mode, size, input)?;
                    }
                    Member::Text(text) => append(
                        &mut tar,
                        &name,
                        tar::EntryType::Regular,
                        0o644,
                        text.len() as u64,
                        text.as_bytes(),
                    )?,
                    Member::Directory => append(
                        &mut tar,
                        &name,
                        tar::EntryType::Directory,
                        0o755,
                        0,
                        io::empty(),
                    )?,
                }
            }
            tar.finish()?;
        }
        match file.persist_noclobber(path) {
            Ok(_) => Ok(()),
            Err(error) if error.error.kind() == io::ErrorKind::AlreadyExists => {
                bail!("cache archive already exists: {}", path.display())
            }
            Err(error) => Err(error.into()),
        }
    }
}

fn append(
    tar: &mut tar::Builder<&mut File>,
    name: &Path,
    kind: tar::EntryType,
    mode: u32,
    size: u64,
    body: impl Read,
) -> io::Result<()> {
    let mut header = tar::Header::new_ustar();
    header.set_entry_type(kind);
    header.set_mode(mode);
    header.set_uid(0);
    header.set_gid(0);
    header.set_mtime(0);
    header.set_size(size);
    tar.append_data(&mut header, name, body)
}

pub(crate) fn staged_tar(
    path: &Path,
    contents: impl FnOnce(&Path) -> Result<()>,
) -> Result<TempDir> {
    let dir = path
        .parent()
        .filter(|dir| !dir.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    fs::create_dir_all(dir)?;
    let stage = tempfile::Builder::new()
        .prefix(&toolchain_stage_prefix(path))
        .tempdir_in(dir)?;
    contents(stage.path())?;
    Ok(stage)
}

pub(crate) fn sweep_toolchain_staging(path: &Path) -> Result<()> {
    let Some(parent) = path.parent() else {
        return Ok(());
    };
    let prefix = toolchain_stage_prefix(path);
    for child in crate::files::children(parent)? {
        if child
            .file_name()
            .and_then(std::ffi::OsStr::to_str)
            .is_some_and(|name| name.starts_with(&prefix))
        {
            fs::remove_dir_all(child)?;
        }
    }
    Ok(())
}

pub(crate) fn toolchain_replaced(path: &Path) -> PathBuf {
    path.with_file_name(format!("{}replaced", toolchain_stage_prefix(path)))
}

fn toolchain_stage_prefix(path: &Path) -> String {
    format!(
        ".{}.restore-",
        path.file_name().unwrap_or_default().to_string_lossy()
    )
}

pub(crate) const TOOLCHAIN_MANIFEST: &str = ".holbuild-toolchain-archive-manifest";

pub(crate) fn unpack_toolchain(path: &Path, root: &Path, destination: &Path) -> Result<()> {
    let process_path = destination
        .parent()
        .context("missing toolchain archive parent")?;
    let destination = process_path
        .canonicalize()?
        .join(destination.file_name().unwrap_or_default());
    let mut tar = tar::Archive::new(File::open(path)?);
    for entry in tar.entries()? {
        let mut entry = entry?;
        let name = entry.path()?.into_owned();
        let relative = checked_path(path, &name).context("could not extract tar archive")?;
        if let Some(top) = relative
            .components()
            .next()
            .and_then(|part| part.as_os_str().to_str())
            && matches!(top, "build.ok" | "last-used" | "archive-blob" | "analysers")
        {
            bail!("archive contains {top}");
        }
        let kind = entry.header().entry_type();
        if relative == Path::new(TOOLCHAIN_MANIFEST) && !kind.is_file() {
            bail!("extracted toolchain archive manifest is missing");
        }
        if kind.is_symlink() {
            let link = entry
                .link_name()?
                .context("toolchain archive link without a target")?;
            check_toolchain_link(&destination, &relative, &link)?;
        } else if !kind.is_file() && !kind.is_dir() {
            bail!(
                "unsafe tar member in {}: {}",
                path.display(),
                name.display()
            );
        }
        if !entry.unpack_in(root)? {
            bail!("could not extract tar archive: {}", path.display());
        }
        if relative == Path::new(TOOLCHAIN_MANIFEST) {
            crate::files::test_signal("HOLBUILD_TEST_TOOLCHAIN_UNPACKING")?;
        }
    }
    Ok(())
}

fn check_toolchain_link(destination: &Path, name: &Path, link: &Path) -> Result<()> {
    let mut target = if link.is_absolute() {
        PathBuf::new()
    } else {
        destination.join(name.parent().unwrap_or(Path::new("")))
    };
    for part in link.components() {
        match part {
            Component::CurDir => {}
            Component::ParentDir => {
                target.pop();
            }
            other => target.push(other),
        }
    }
    if !target.starts_with(destination) {
        bail!(
            "toolchain archive link escapes the installation: {}",
            name.display()
        );
    }
    Ok(())
}

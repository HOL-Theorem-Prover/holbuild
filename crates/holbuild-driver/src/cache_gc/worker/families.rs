use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use anyhow::Result;
use holbuild_core::RecordLock;

use crate::files::{children, read_optional};
use crate::fs_cache::{FileCache, blob_refs};

use super::super::{Collection, Retired, checkpoints, modified, name, remove};
use super::stamp::tree_bytes;

pub(super) struct Inventory<'a> {
    root: &'a Path,
    cutoff: SystemTime,
    blob_users: BTreeMap<String, usize>,
    entries: Vec<Entry>,
}

struct Entry {
    family: Family,
    path: PathBuf,
    time: SystemTime,
    bytes: u64,
    young: bool,
}

enum Family {
    Action(BTreeSet<String>),
    Orphan,
    Toolchain,
    ToolchainTrash,
    Module,
    Private,
    Store,
}

impl<'a> Inventory<'a> {
    pub(super) fn read(root: &'a Path, private: Option<&Path>) -> Result<Self> {
        let started = SystemTime::now();
        let mut inventory = Self {
            root,
            cutoff: started,
            blob_users: BTreeMap::new(),
            entries: Vec::new(),
        };
        let store = root.join("checkpoint-store");
        let modules = root.join("theory-modules");
        for path in shared_children(&store)? {
            if path.is_dir() && !path.is_symlink() {
                inventory.push(path, Family::Store, None)?;
            }
        }
        for path in shared_children(&modules)? {
            inventory.push(path, Family::Module, None)?;
        }
        inventory.read_toolchains(&root.join("hol-toolchains"))?;
        if let Some(private) = private {
            inventory
                .entries
                .extend(
                    checkpoints::families(private)?
                        .into_iter()
                        .map(|(path, family)| Entry {
                            family: Family::Private,
                            path,
                            time: family.mtime,
                            bytes: family.bytes,
                            young: false,
                        }),
                );
        }
        let first_action = inventory.entries.len();
        if let Err(error) = inventory.read_actions(started) {
            inventory.entries.truncate(first_action);
            eprintln!("holbuild: warning: could not inventory actions for eviction: {error:#}");
        }
        inventory
            .entries
            .sort_unstable_by_key(|entry| (entry.young, entry.time));
        Ok(inventory)
    }

    fn read_toolchains(&mut self, root: &Path) -> Result<()> {
        if root.is_symlink() {
            return Ok(());
        }
        for path in children(root)? {
            if path.ends_with(".trash") {
                for retired in children(&path)? {
                    self.push(
                        retired,
                        Family::ToolchainTrash,
                        Some(SystemTime::UNIX_EPOCH),
                    )?;
                }
            } else if path.is_dir()
                && !path.is_symlink()
                && name(&path).is_some_and(|entry| !entry.starts_with('.'))
            {
                let time =
                    modified(&path.join("last-used")).or_else(|| modified(&path.join("build.ok")));
                self.push(path, Family::Toolchain, time)?;
            }
        }
        Ok(())
    }

    fn read_actions(&mut self, started: SystemTime) -> Result<()> {
        let cache = FileCache { root: self.root };
        self.cutoff = cache.blob_inventory_time()?;
        for dir in shared_children(&self.root.join("actions"))? {
            let time = action_time(&dir);
            let text = read_optional(&dir.join("manifest"))?;
            let blobs: BTreeSet<String> = text
                .as_deref()
                .into_iter()
                .flat_map(blob_refs)
                .filter(|blob| {
                    Path::new(blob)
                        .file_name()
                        .is_some_and(|name| name == *blob)
                })
                .map(str::to_owned)
                .collect();
            for digest in &blobs {
                *self.blob_users.entry(digest.clone()).or_default() += 1;
            }
            if time.is_some_and(|time| {
                started
                    .duration_since(time)
                    .is_ok_and(|age| age >= Duration::from_secs(1))
            }) {
                self.push(dir, Family::Action(blobs), time)?;
            }
        }
        for path in shared_children(&self.root.join("blobs"))? {
            if name(&path).is_some_and(|digest| !self.blob_users.contains_key(digest)) {
                self.push(path, Family::Orphan, None)?;
            }
        }
        Ok(())
    }

    fn push(&mut self, path: PathBuf, family: Family, time: Option<SystemTime>) -> Result<()> {
        let time = time
            .or_else(|| modified(&path))
            .unwrap_or(SystemTime::UNIX_EPOCH);
        let young = matches!(family, Family::Orphan)
            && time
                .elapsed()
                .map_or(true, |age| age < Duration::from_secs(300));
        self.entries.push(Entry {
            family,
            bytes: tree_bytes(&path)?,
            path,
            time,
            young,
        });
        Ok(())
    }

    pub(super) fn evict(mut self, mut total: u64, more: impl Fn(u64) -> bool) -> u64 {
        for entry in std::mem::take(&mut self.entries) {
            if !more(total) {
                break;
            }
            match self.remove(&entry) {
                Ok(freed) => total = total.saturating_sub(freed),
                Err(error) => {
                    eprintln!("holbuild: warning: worker cache eviction failed: {error:#}");
                }
            }
        }
        total
    }

    fn remove(&mut self, entry: &Entry) -> Result<u64> {
        let path = &entry.path;
        if matches!(entry.family, Family::Toolchain | Family::ToolchainTrash)
            && self.root.join("hol-toolchains").is_symlink()
        {
            return Ok(0);
        }
        let removed = match &entry.family {
            Family::Action(blobs) => return self.remove_action(entry, blobs),
            Family::Orphan => self.remove_blob(path)?,
            Family::Module => remove_module(path)?,
            Family::Private => {
                checkpoints::evict_private(path)?;
                true
            }
            Family::Store => checkpoints::evict_store(path, |_| true)?,
            Family::Toolchain => {
                let cutoff = entry.time + Duration::from_nanos(1);
                let collection = Collection {
                    cutoff,
                    ..Collection::new(0, true)
                };
                let trash = path.with_file_name(".trash");
                collection.retire(path, &trash, "hol-toolchain-")? == Retired::Removed
            }
            Family::ToolchainTrash => remove(path)?,
        };
        Ok(if removed { entry.bytes } else { 0 })
    }

    fn remove_action(&mut self, entry: &Entry, blobs: &BTreeSet<String>) -> Result<u64> {
        let Some(key) = name(&entry.path) else {
            return Ok(0);
        };
        let shard: String = key.chars().take(2).collect();
        let lock = self
            .root
            .join("action-locks")
            .join(shard)
            .join(format!("{key}.lock"));
        fs::create_dir_all(lock.parent().expect("action lock shard"))?;
        let cache = FileCache { root: self.root };
        {
            let Some(action) = RecordLock::try_exclusive(&lock)? else {
                return Ok(0);
            };
            if !action.at_path(&lock) {
                return Ok(0);
            }
            let removed = cache.mutate(|| {
                if action_time(&entry.path) != Some(entry.time) {
                    return Ok(false);
                }
                cache.bump_generation()?;
                remove(&entry.path)
            })?;
            if !removed {
                return Ok(0);
            }
        }
        super::super::remove_unheld(&lock)?;
        let mut freed = entry.bytes;
        for digest in blobs {
            let users = self.blob_users.entry(digest.clone()).or_default();
            *users = users.saturating_sub(1);
            if *users == 0 {
                let path = cache.blob(digest);
                let bytes = tree_bytes(&path)?;
                if self.remove_blob(&path)? {
                    freed = freed.saturating_add(bytes);
                }
            }
        }
        Ok(freed)
    }

    fn remove_blob(&self, path: &Path) -> Result<bool> {
        let cache = FileCache { root: self.root };
        cache.evict_blob(|| {
            if modified(path).is_some_and(|time| time < self.cutoff) {
                remove(path)
            } else {
                Ok(false)
            }
        })
    }
}

fn action_time(path: &Path) -> Option<SystemTime> {
    modified(&path.join("manifest")).or_else(|| modified(path))
}

fn shared_children(path: &Path) -> io::Result<Vec<PathBuf>> {
    match fs::canonicalize(path) {
        Ok(directory) => children(&directory),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(error) => Err(error),
    }
}

fn remove_module(path: &Path) -> Result<bool> {
    if !fs::symlink_metadata(path).is_ok_and(|metadata| metadata.is_dir()) {
        return remove(path);
    }
    let Some(_writer) = RecordLock::try_exclusive(&path.join("writer.lock"))? else {
        return Ok(false);
    };
    let trash = tempfile::tempdir_in(path.parent().expect("module has a parent"))?;
    let retired = trash.path().join("module");
    fs::rename(path, &retired)?;
    remove(&retired)
}

use std::fs;
use std::io;
use std::os::unix::fs::{MetadataExt as _, symlink};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, SystemTime};

use anyhow::Result;
use holbuild_core::{FamilyLease, sha256_hex};

use crate::deps_checkpoint::DepsCheckpoint;
use crate::files::{copy_atomic, remove_if_present};
use crate::kv;
use crate::outputs::{TheoryPaths, load_stem};
use crate::plan::{Load, Node};
use crate::saved_state::{MissingModule, resume_parent};
use crate::sources::Kind;
use crate::theory_keys::{TheoryKeys, dat_hash};
use crate::toolchain::Toolchain;

const MAX_UNLINKED_BYTES: u64 = 5 * 1024 * 1024 * 1024;
const MAX_AGE: Duration = Duration::from_hours(24);

pub(crate) struct LocalHeap {
    family: PathBuf,
    stored: PathBuf,
}

pub(crate) struct StateFamily {
    path: PathBuf,
    _lease: FamilyLease,
}

impl StateFamily {
    pub(crate) fn open(store: &Path, key: &str) -> io::Result<Self> {
        fs::create_dir_all(store)?;
        let lease = FamilyLease::shared(&store.join(format!("{key}.lease")))?;
        let path = store.join(key);
        fs::create_dir_all(&path)?;
        Ok(Self {
            path,
            _lease: lease,
        })
    }

    pub(crate) fn blob(&self, digest: &str) -> PathBuf {
        self.path.join(digest)
    }

    pub(crate) fn place(&self, digest: &str, destination: &Path) -> io::Result<()> {
        static NOTED_STORE_MOUNT: AtomicBool = AtomicBool::new(false);

        let source = self.blob(digest);
        fs::create_dir_all(destination.parent().expect("checkpoint directory"))?;
        remove_if_present(destination)?;
        match fs::hard_link(&source, destination) {
            Ok(()) => Ok(()),
            Err(error) if error.kind() == io::ErrorKind::CrossesDevices => {
                symlink(source.canonicalize()?, destination)?;
                if !NOTED_STORE_MOUNT.swap(true, Ordering::Relaxed) {
                    eprintln!(
                        "holbuild: the checkpoint store is on another file system; linking its states symbolically"
                    );
                }
                Ok(())
            }
            Err(_) => copy_atomic(&source, destination),
        }
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) struct FileStamp {
    device: u64,
    inode: u64,
    time: SystemTime,
}

impl FileStamp {
    pub(crate) fn read(path: &Path) -> Option<Self> {
        let metadata = path.metadata().ok()?;
        Some(Self {
            device: metadata.dev(),
            inode: metadata.ino(),
            time: metadata.modified().ok()?,
        })
    }

    fn matches(self, metadata: &fs::Metadata) -> bool {
        (self.device, self.inode) == (metadata.dev(), metadata.ino())
    }

    fn same_file(self, other: Self) -> bool {
        (self.device, self.inode) == (other.device, other.inode)
    }
}

impl LocalHeap {
    pub(crate) fn for_node(
        cache_root: &Path,
        root: &Path,
        node: &Node<'_>,
        keys: &[String],
        context: &TheoryKeys<'_>,
        toolchain: &Toolchain,
    ) -> Result<Self> {
        let plan = context.plan;
        let mut inputs = vec![format!(
            "inputs {}",
            plan.dependency_key(node, keys, context.toolchain, context.heap_runtime),
        )];
        for index in plan.dependency_order(node) {
            let dep = &plan.nodes[index];
            if dep.source.kind == Kind::TheoryScript {
                let paths = TheoryPaths::new(dep);
                inputs.push(format!(
                    "{} {} {}",
                    dep.source.key(),
                    dat_hash(&paths.dat)?,
                    dat_hash(&paths.sml)?
                ));
            }
        }
        let loads: Vec<_> = node
            .loads
            .iter()
            .map(|load| match load {
                Load::Theory(name) => format!("theory {name}"),
                Load::Library(name) => format!("library {name}"),
                Load::Node(index) => {
                    let stem = load_stem(plan.nodes[*index].source);
                    let path = stem.strip_prefix(root).unwrap_or(&stem);
                    format!("object {}", path.display())
                }
            })
            .collect();
        let key = sha256_hex(kv::render(&[
            "holbuild-local-heap-v1".to_owned(),
            format!("deps={}", sha256_hex(inputs.join("\n"))),
            format!("loads={}", sha256_hex(kv::render(&loads))),
            format!("toolchain-exact={}", toolchain.exact_key()?),
            format!("holdir={}", fs::canonicalize(&toolchain.holdir)?.display()),
            format!("runtime={}", context.heap_runtime),
        ]));
        let family = cache_root.join("checkpoint-store").join(key);
        let stored = family.join("deps_loaded.save");
        Ok(Self { family, stored })
    }

    pub(crate) fn restore(
        &self,
        checkpoint: &DepsCheckpoint,
        base: &Path,
    ) -> Result<Option<FileStamp>> {
        if checkpoint.marked() || checkpoint.has_failed_prefix() || !self.stored.is_file() {
            return Ok(None);
        }
        let lease = FamilyLease::shared(&self.family.with_extension("lease"))?;
        let Some(stored) = FileStamp::read(&self.stored) else {
            return Ok(None);
        };
        match resume_parent(&self.stored) {
            Ok(Some(parent)) if same_path(&parent, base) => {
                checkpoint.remove_descendants()?;
                checkpoint.place(&self.stored)?;
                drop(
                    fs::File::open(&self.family)
                        .and_then(|dir| dir.set_modified(SystemTime::now())),
                );
                Ok(Some(stored))
            }
            Err(error)
                if error
                    .get_ref()
                    .and_then(<dyn std::error::Error + Send + Sync>::downcast_ref::<MissingModule>)
                    .is_some() =>
            {
                eprintln!(
                    "holbuild: warning: the host store's deps heap needs a missing or changed theory module: {error}"
                );
                drop(lease);
                evict_heap(&self.family, |file| {
                    file.nlink() == 1 && stored.matches(file)
                })?;
                Ok(None)
            }
            _ => Ok(None),
        }
    }

    pub(crate) fn publish(
        &self,
        checkpoint: &DepsCheckpoint,
        base: &Path,
        prior: Option<FileStamp>,
        placed: Option<FileStamp>,
    ) -> Result<()> {
        let now = FileStamp::read(&checkpoint.path);
        if now == prior {
            return Ok(());
        }
        if checkpoint.usable(base) {
            fs::create_dir_all(self.family.parent().unwrap_or(Path::new(".")))?;
            let _lease = FamilyLease::shared(&self.family.with_extension("lease"))?;
            if !now
                .zip(FileStamp::read(&self.stored))
                .is_some_and(|(current, stored)| current.same_file(stored))
            {
                place_heap(&checkpoint.path, &self.stored)?;
            }
        } else if self.stored.is_file() {
            evict_heap(&self.family, |file| {
                [prior, placed]
                    .into_iter()
                    .flatten()
                    .any(|stamp| stamp.matches(file))
            })?;
        }
        Ok(())
    }

    pub(crate) fn sweep(cache_root: &Path) -> Result<()> {
        let store = cache_root.join("checkpoint-store");
        let entries = match fs::read_dir(store) {
            Ok(entries) => entries,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(()),
            Err(error) => return Err(error.into()),
        };
        let mut candidates: Vec<_> = entries
            .flatten()
            .filter_map(|entry| {
                let path = entry.path();
                let file = path.join("deps_loaded.save").metadata().ok()?;
                let age = path.metadata().ok()?.modified().ok()?;
                (file.nlink() == 1).then_some((age, file.len(), path))
            })
            .collect();
        candidates.sort_unstable();
        let mut bytes: u64 = candidates.iter().map(|(_, size, _)| size).sum();
        for (used, size, path) in candidates {
            let expired = used.elapsed().is_ok_and(|age| age > MAX_AGE);
            if (expired || bytes > MAX_UNLINKED_BYTES)
                && evict_heap(&path, |file| file.nlink() == 1)?
            {
                bytes = bytes.saturating_sub(size);
            }
        }
        Ok(())
    }
}

pub(crate) fn place_heap(source: &Path, destination: &Path) -> io::Result<()> {
    let parent = destination.parent().unwrap_or(Path::new("."));
    fs::create_dir_all(parent)?;
    let directory = tempfile::tempdir_in(parent)?;
    let temporary = directory.path().join("deps_loaded.save");
    match fs::hard_link(source, &temporary) {
        Ok(()) => (),
        Err(error) if error.kind() == io::ErrorKind::CrossesDevices => {
            fs::copy(source, &temporary)?;
        }
        Err(error) => return Err(error),
    }
    fs::rename(temporary, destination)
}

fn evict_heap(path: &Path, eligible: impl FnOnce(&fs::Metadata) -> bool) -> io::Result<bool> {
    let lease = path.with_extension("lease");
    let Some(_held) = FamilyLease::try_exclusive(&lease)? else {
        return Ok(false);
    };
    if !path
        .join("deps_loaded.save")
        .metadata()
        .is_ok_and(|file| eligible(&file))
    {
        return Ok(false);
    }
    fs::remove_dir_all(path)?;
    Ok(true)
}

pub(crate) fn same_path(first: &Path, second: &Path) -> bool {
    first == second
        || (first
            .canonicalize()
            .ok()
            .zip(second.canonicalize().ok())
            .is_some_and(|(first, second)| first == second))
}

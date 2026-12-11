use std::fmt::Write as _;
use std::fs;
use std::io;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use crate::files::write_atomic;

const HEADER: &str = "holbuild-worker-cache-cap-v3";
const SHARED: [&str; 5] = [
    "checkpoint-store",
    "hol-toolchains",
    "actions",
    "blobs",
    "theory-modules",
];

pub(super) struct Roots {
    paths: [PathBuf; SHARED.len()],
    pub(super) private: PathBuf,
    pub(super) stamp: PathBuf,
}

impl Roots {
    pub(super) fn new(root: &Path) -> Self {
        Self {
            paths: SHARED.map(|name| root.join(name)),
            private: root.join("checkpoints"),
            stamp: root.join("locks/worker-cache-cap-v3.state"),
        }
    }

    pub(super) fn measure(&self) -> io::Result<Stamp> {
        let mut entries = Vec::new();
        for path in &self.paths {
            entries.push(Entry {
                id: root_id(path),
                bytes: root_bytes(path)?,
            });
        }
        Ok(Stamp {
            measured: nanos(),
            floor_handled: false,
            entries,
        })
    }
}

struct Entry {
    id: String,
    bytes: u64,
}

pub(super) struct Stamp {
    measured: u128,
    pub(super) floor_handled: bool,
    entries: Vec<Entry>,
}

impl Stamp {
    pub(super) fn read(path: &Path) -> Option<Self> {
        let text = fs::read_to_string(path).ok()?;
        let mut fields = text.split_ascii_whitespace();
        if fields.next()? != HEADER {
            return None;
        }
        let measured = fields.next()?.parse().ok()?;
        let floor_handled = match fields.next()? {
            "floor-ok" => false,
            "floor-handled" => true,
            _ => return None,
        };
        let mut entries = Vec::new();
        for _ in SHARED {
            entries.push(Entry {
                id: fields.next()?.to_owned(),
                bytes: fields.next()?.parse().ok()?,
            });
        }
        fields.next().is_none().then_some(Self {
            measured,
            floor_handled,
            entries,
        })
    }

    pub(super) fn age(&self) -> Option<Duration> {
        let age = u64::try_from(nanos().checked_sub(self.measured)?).ok()?;
        Some(Duration::from_nanos(age))
    }

    pub(super) fn total(&self, roots: &Roots) -> io::Result<u64> {
        let mut total = 0u64;
        for (entry, path) in self.entries.iter().zip(&roots.paths) {
            let bytes = if entry.id == root_id(path) {
                entry.bytes
            } else {
                root_bytes(path)?
            };
            total = total.saturating_add(bytes);
        }
        Ok(total)
    }

    pub(super) fn shared(&self) -> u64 {
        self.entries
            .iter()
            .map(|entry| entry.bytes)
            .fold(0, u64::saturating_add)
    }

    pub(super) fn write(&self, roots: &Roots, floor_handled: bool) -> io::Result<()> {
        if self
            .entries
            .iter()
            .zip(&roots.paths)
            .any(|(entry, path)| entry.id != root_id(path))
        {
            return crate::files::remove_if_present(&roots.stamp);
        }
        let floor = if floor_handled {
            "floor-handled"
        } else {
            "floor-ok"
        };
        let mut text = format!("{HEADER}\n{}\n{floor}\n", self.measured);
        for entry in &self.entries {
            writeln!(text, "{} {}", entry.id, entry.bytes).expect("writes to String succeed");
        }
        write_atomic(&roots.stamp, &text)
    }
}

fn root_id(path: &Path) -> String {
    if linked_toolchains(path) {
        return "excluded".to_owned();
    }
    fs::metadata(path).map_or_else(
        |_| "-".to_owned(),
        |meta| format!("{:X}:{:X}", meta.dev(), meta.ino()),
    )
}

fn root_bytes(path: &Path) -> io::Result<u64> {
    if linked_toolchains(path) {
        return Ok(0);
    }
    match fs::canonicalize(path) {
        Ok(directory) => tree_bytes(&directory),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(0),
        Err(error) => Err(error),
    }
}

fn linked_toolchains(path: &Path) -> bool {
    path.ends_with("hol-toolchains") && path.is_symlink()
}

pub(super) fn tree_bytes(path: &Path) -> io::Result<u64> {
    let metadata = match fs::symlink_metadata(path) {
        Ok(metadata) => metadata,
        Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(0),
        Err(error) => return Err(error),
    };
    if metadata.is_file() {
        return Ok(metadata.len());
    }
    if !metadata.is_dir() {
        return Ok(0);
    }
    fs::read_dir(path)?.try_fold(0u64, |total, entry| {
        Ok(total.saturating_add(tree_bytes(&entry?.path())?))
    })
}

fn nanos() -> u128 {
    SystemTime::UNIX_EPOCH
        .elapsed()
        .unwrap_or_default()
        .as_nanos()
}

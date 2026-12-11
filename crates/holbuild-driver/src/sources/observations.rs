use std::collections::BTreeMap;
use std::fs::{self, DirEntry, FileType};
use std::io;
use std::path::{Path, PathBuf};

use super::classify;
use crate::extra_outputs::read_declarations;
use crate::files::{Stamp, Stamped, readable};
use crate::project::MANIFEST_NAMES;

#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Observation {
    pub(crate) stat: Stamped,
    pub(crate) entries: Vec<String>,
}

impl Observation {
    pub(crate) fn read(path: &Path, stamp: Stamp, start: i128) -> io::Result<Self> {
        let entries = if path.is_dir() {
            list(path)?
        } else {
            declarations(read_declarations(path)?)
        };
        Ok(Self {
            stat: Stamped {
                stamp,
                racy: stamp.racy_at(start),
            },
            entries,
        })
    }
}

pub(crate) struct Observations {
    start: Option<i128>,
    pub(crate) paths: BTreeMap<PathBuf, Observation>,
}

impl Observations {
    pub(crate) fn new(start: Option<i128>) -> Self {
        Self {
            start,
            paths: BTreeMap::new(),
        }
    }

    pub(super) fn stamp(&self, path: &Path, fixed: bool) -> Option<Stamp> {
        self.start.filter(|_| !fixed)?;
        Stamp::read(path).ok()
    }

    pub(super) fn record(&mut self, path: &Path, stamp: Stamp, mut entries: Vec<String>) {
        entries.sort_unstable();
        entries.dedup();
        self.paths.insert(
            path.to_owned(),
            Observation {
                stat: Stamped {
                    stamp,
                    racy: self.start.is_some_and(|start| stamp.racy_at(start)),
                },
                entries,
            },
        );
    }

    pub(super) fn boundary(&mut self, path: &Path, fixed: bool) {
        if let Some(stamp) = self.stamp(path, fixed)
            && !self.paths.contains_key(path)
            && let Ok(entries) = list(path)
        {
            self.record(path, stamp, entries);
        }
    }
}

pub(super) fn classified(entry: &DirEntry, kind: FileType) -> Option<String> {
    let file = entry.file_name();
    let name = file.to_str()?;
    if name.starts_with('.') {
        return None;
    }
    let source_or_manifest = matches!(
        Path::new(name)
            .extension()
            .and_then(|extension| extension.to_str()),
        Some("sml" | "sig")
    ) || MANIFEST_NAMES.contains(&name);
    let tag = if kind.is_symlink() && source_or_manifest {
        'l'
    } else if kind.is_symlink() {
        return None;
    } else if kind.is_dir() && name != "_build" {
        if readable(&entry.path()) { 'd' } else { 'D' }
    } else if MANIFEST_NAMES.contains(&name) || classify(name).is_some() {
        if readable(&entry.path()) { 'f' } else { 'F' }
    } else {
        return None;
    };
    Some(format!("{tag}{name}"))
}

pub(super) fn declarations(paths: Vec<String>) -> Vec<String> {
    let mut entries: Vec<_> = paths.into_iter().map(|name| format!("o{name}")).collect();
    entries.sort_unstable();
    entries.dedup();
    entries
}

fn list(path: &Path) -> io::Result<Vec<String>> {
    let mut entries = Vec::new();
    for entry in fs::read_dir(path)? {
        let entry = entry?;
        entries.extend(classified(&entry, entry.file_type()?));
    }
    entries.sort_unstable();
    Ok(entries)
}

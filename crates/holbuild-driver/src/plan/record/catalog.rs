use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File};
use std::path::{Path, PathBuf};

use anyhow::{Result, bail};

use crate::project::MANIFEST_NAMES;
use crate::sources::{Source, classify};

use super::format::{Directory, Package, Record, SourceEntry, Stamped};
use crate::file_stamp::Stamp;

pub(super) struct Catalog {
    pub(super) packages: Vec<Package>,
    pub(super) sources: Vec<SourceEntry>,
    pub(super) dirs: BTreeMap<PathBuf, Directory>,
}

impl Catalog {
    pub(super) fn observe(sources: &[Source], start_ns: i128) -> Self {
        let packages: Vec<_> = sources
            .iter()
            .map(Package::of)
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect();
        let indices: BTreeMap<_, _> = packages
            .iter()
            .enumerate()
            .map(|(index, package)| (package.name.as_str(), index))
            .collect();
        let entries = sources
            .iter()
            .map(|source| SourceEntry {
                package: indices[source.package.name.as_str()],
                kind: source.kind,
                logical: source.logical.clone(),
                relative: source.relative_path.clone(),
                path: source.path.clone(),
            })
            .collect();
        let parents = sources
            .iter()
            .filter_map(|source| source.path.parent())
            .collect::<BTreeSet<_>>();
        let dirs = parents
            .into_iter()
            .filter_map(|path| Some((path.to_owned(), observe_dir(path, start_ns).ok()?)))
            .collect();
        Self {
            packages,
            sources: entries,
            dirs,
        }
    }

    pub(super) fn matches(&self, record: &Record) -> Result<()> {
        if record.packages != self.packages {
            bail!("packages changed");
        }
        for (path, old) in &record.dirs {
            let entries = self.dirs.get(path).map_or(&[][..], |dir| &dir.entries[..]);
            if old.entries != entries {
                directory_changed(path, &old.entries, entries)?;
            }
        }
        let stored: BTreeMap<_, _> = record
            .sources
            .iter()
            .map(|entry| ((entry.package, entry.relative.as_str()), entry))
            .collect();
        let current: BTreeMap<_, _> = self
            .sources
            .iter()
            .map(|entry| ((entry.package, entry.relative.as_str()), entry))
            .collect();
        let different = stored
            .iter()
            .find(|(key, entry)| current.get(key) != Some(entry))
            .or_else(|| {
                current
                    .iter()
                    .find(|(key, entry)| stored.get(key) != Some(entry))
            });
        if let Some((_, entry)) = different {
            let path = &entry.path;
            let dir = path.parent().unwrap_or(path);
            bail!("sources added, removed or renamed in {}", dir.display());
        }
        Ok(())
    }
}

fn directory_changed(path: &Path, old: &[String], current: &[String]) -> Result<()> {
    for old in old {
        if let Some(name) = old.strip_prefix('F').or_else(|| old.strip_prefix('D'))
            && current
                .iter()
                .any(|entry| entry.get(1..) == Some(name) && entry.starts_with(['f', 'd']))
        {
            bail!("an unreadable entry became readable in {}", path.display());
        }
        if let Some(name) = old.strip_prefix('f')
            && current
                .iter()
                .any(|entry| entry.strip_prefix('F') == Some(name))
        {
            bail!("a source became unreadable in {}", path.display());
        }
    }
    bail!("sources added, removed or renamed in {}", path.display());
}

fn observe_dir(path: &Path, start_ns: i128) -> std::io::Result<Directory> {
    let stamp = Stamp::read(path)?;
    let mut entries = Vec::new();
    for entry in fs::read_dir(path)? {
        let entry = entry?;
        let name = entry.file_name();
        let Some(name) = name.to_str() else { continue };
        if name.starts_with('.') || name == "_build" {
            continue;
        }
        let interesting = MANIFEST_NAMES.contains(&name) || classify(name).is_some();
        let kind = entry.file_type()?;
        if kind.is_symlink() && interesting {
            entries.push(format!("l{name}"));
        } else if kind.is_dir() {
            let tag = if fs::read_dir(entry.path()).is_ok() {
                'd'
            } else {
                'D'
            };
            entries.push(format!("{tag}{name}"));
        } else if interesting {
            let tag = if File::open(entry.path()).is_ok() {
                'f'
            } else {
                'F'
            };
            entries.push(format!("{tag}{name}"));
        }
    }
    entries.sort_unstable();
    Ok(Directory {
        stat: Stamped {
            stamp,
            racy: stamp.racy_at(start_ns),
        },
        entries,
    })
}

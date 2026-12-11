use std::collections::{BTreeMap, BTreeSet};
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Result, bail};

use crate::files::{Stamp, readable};
use crate::project::Inventory;
use crate::sources::{Observation, Source};

use super::format::{Member, MemberKind, Package, Record, SourceEntry};

#[derive(Default)]
pub(super) struct Catalog {
    pub(super) packages: Vec<Package>,
    pub(super) members: Vec<Member>,
    pub(super) sources: Vec<SourceEntry>,
    pub(super) dirs: BTreeMap<PathBuf, Observation>,
}

impl Catalog {
    pub(super) fn observe(
        inventory: &Inventory,
        sources: &[Source],
        dirs: BTreeMap<PathBuf, Observation>,
    ) -> Self {
        let packages: Vec<_> = inventory
            .packages()
            .map(|package| Package::of(package))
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
        Self {
            packages,
            members: inventory.members().map(observe_member).collect(),
            sources: entries,
            dirs,
        }
    }

    pub(super) fn restore(
        inventory: &Inventory,
        record: &Record,
        start: i128,
    ) -> Result<(Self, Vec<Source>)> {
        let packages: Vec<_> = inventory.packages().collect();
        if !packages
            .iter()
            .map(|package| Package::of(package))
            .eq(record.packages.iter().cloned())
        {
            bail!("packages changed");
        }
        let members: Vec<_> = inventory.members().map(observe_member).collect();
        if members != record.members {
            bail!("a package member appeared or vanished");
        }
        let mut dirs = BTreeMap::new();
        let mut held = BTreeSet::new();
        for (path, old) in &record.dirs {
            let stamp = Stamp::read(path)
                .map_err(|_| anyhow::anyhow!("directory vanished: {}", path.display()))?;
            let entry = if old.stat.racy || stamp != old.stat.stamp {
                let current = Observation::read(path, stamp, start)
                    .map_err(|_| anyhow::anyhow!("cannot list {}", path.display()))?;
                if current.entries != old.entries {
                    if path.is_dir() {
                        bail!("sources added, removed or renamed in {}", path.display());
                    }
                    bail!("extra outputs declared in {} changed", path.display());
                }
                current
            } else {
                held.insert(path);
                old.clone()
            };
            dirs.insert(path.clone(), entry);
        }
        for path in held {
            check_modes(path, &dirs[path].entries, record)?;
        }
        let sources = record
            .sources
            .iter()
            .map(|entry| Source {
                package: Arc::clone(packages[entry.package]),
                logical: entry.logical.clone(),
                relative_path: entry.relative.clone(),
                kind: entry.kind,
                path: entry.path.clone(),
            })
            .collect();
        let catalog = Self {
            packages: record.packages.clone(),
            members,
            sources: record.sources.clone(),
            dirs,
        };
        Ok((catalog, sources))
    }
}

fn observe_member(path: PathBuf) -> Member {
    let kind = if path.is_dir() {
        MemberKind::Directory
    } else if readable(&path) {
        MemberKind::File
    } else {
        MemberKind::Missing
    };
    Member { path, kind }
}

fn check_modes(path: &Path, entries: &[String], record: &Record) -> Result<()> {
    for entry in entries {
        if let Some(name) = entry.strip_prefix(['F', 'D'])
            && readable(&path.join(name))
        {
            bail!("an unreadable entry became readable in {}", path.display());
        }
        if let Some(name) = entry.strip_prefix('f') {
            let entry_path = path.join(name);
            if !record.files.contains_key(&entry_path) && !readable(&entry_path) {
                bail!("a source became unreadable in {}", path.display());
            }
        }
    }
    Ok(())
}

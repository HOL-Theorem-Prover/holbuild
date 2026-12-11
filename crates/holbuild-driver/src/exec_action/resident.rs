mod stats;

use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io;
use std::path::{Component, Path, PathBuf};

use anyhow::{Context, Result};
use holbuild_core::{SpecTheory, file_sha256};

use crate::files::{read_optional, remove_if_present, write_atomic};
use crate::outputs::hol_objs_copy;
use crate::theory_keys::{dat_hash, dat_parents};
use crate::theory_manifest::TheoryMetadata;

use self::stats::ManifestStats;

const FORMAT: &str = "holbuild-action-resident-v1";
const ROOT_DIRS: [&str; 5] = ["obj", "packages", "action-src", "action-extra", "resident"];
const HASHED_SUFFIXES: [&str; 4] = ["sig", "sml", "ui", "uo"];
const THEORY_SUFFIXES: [&str; 6] = ["sig", "sml", "ui", "uo", "dat", "tr.gz"];

pub(super) struct Resident {
    root: PathBuf,
    records: PathBuf,
    entries: BTreeMap<PathBuf, Entry>,
    stats: ManifestStats,
}

enum Entry {
    Theory(Theory),
    File(String),
    Manifest(String),
    Scratch(String),
}

struct Theory {
    target: String,
    key: String,
    source: String,
    parents: String,
    mldeps: String,
    dat_hash: String,
    dat_parents: String,
    hashes: String,
}

impl Resident {
    pub(super) fn take(root: &Path) -> io::Result<Self> {
        let records = root.with_file_name("action-resident");
        let text = if regular(&root.join(".holbuild/resident")) {
            read_optional(&records)?
        } else {
            None
        };
        remove_if_present(&records)?;
        let entries = text.as_deref().and_then(|text| parse(root, text));
        if entries.is_none() {
            super::remove_worker_tree(root)?;
            fs::create_dir(root)?;
        }
        let resident = Self {
            root: root.to_owned(),
            records,
            entries: entries.unwrap_or_default(),
            stats: ManifestStats::load(root.with_file_name("action-manifest-stats"))?,
        };
        resident.clear_writable()?;
        Ok(resident)
    }

    pub(super) fn kept(&self) -> bool {
        regular(&self.records)
    }

    pub(super) fn discard_root(&mut self) -> io::Result<()> {
        self.entries.clear();
        super::remove_worker_tree(&self.root)?;
        fs::create_dir(&self.root)
    }

    pub(super) fn clear_writable(&self) -> io::Result<()> {
        for path in children(&self.root)? {
            if path.file_name().is_none_or(|name| name != ".holbuild") {
                super::remove_worker_tree(&path)?;
            }
        }
        for path in children(&self.root.join(".holbuild"))? {
            if !ROOT_DIRS
                .iter()
                .any(|name| path.file_name().is_some_and(|file| file == *name))
            {
                super::remove_worker_tree(&path)?;
            }
        }
        Ok(())
    }

    pub(super) fn prepare(&mut self, wanted: &BTreeSet<PathBuf>) -> io::Result<u64> {
        let unwanted: Vec<_> = self
            .entries
            .iter()
            .filter(|(path, entry)| !wanted.contains(*path) || matches!(entry, Entry::Scratch(_)))
            .map(|(path, _)| path.clone())
            .collect();
        for path in &unwanted {
            self.forget(path)?;
        }
        let known: BTreeSet<_> = self
            .entries
            .values()
            .filter_map(Entry::theory_key)
            .collect();
        for path in children(&self.root.join(".holbuild/action-extra"))? {
            if !path
                .file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| known.contains(name))
            {
                super::remove_worker_tree(&path)?;
            }
        }
        Ok(u64::try_from(unwanted.len()).unwrap_or(u64::MAX))
    }

    pub(super) fn keep_file(&self, path: &Path, hash: &str) -> bool {
        matches!(self.entries.get(path), Some(Entry::File(existing)) if existing == hash)
            && Self::files_present([path.to_owned()])
    }

    pub(super) fn keep_manifest(&self, path: &Path, hash: &str) -> bool {
        matches!(self.entries.get(path), Some(Entry::Manifest(existing)) if existing == hash)
            && Self::files_present([path.to_owned(), hol_objs_copy(path)])
    }

    pub(super) fn keep_theory(
        &mut self,
        path: &Path,
        target: &str,
        key: &str,
        manifest: &Path,
    ) -> io::Result<bool> {
        let Some(Entry::Theory(theory)) = self.entries.get(path) else {
            return Ok(false);
        };
        Ok(theory.target == target
            && theory.key == key
            && self.stats.hash(manifest)?.as_deref() == Some(&theory.source)
            && Self::files_present(Theory::files(path)))
    }

    pub(super) fn restored_file(&self, path: &Path) -> bool {
        let known = |path: &Path| {
            matches!(
                self.entries.get(path),
                Some(Entry::File(_) | Entry::Manifest(_))
            ) || (path.extension().is_some_and(|ext| {
                ["sig", "sml", "dat", "ui", "uo"]
                    .iter()
                    .any(|name| ext == *name)
            }) && matches!(
                self.entries.get(&path.with_extension("")),
                Some(Entry::Theory(_))
            ))
        };
        let original = path
            .parent()
            .filter(|dir| dir.ends_with(".hol/objs"))
            .and_then(|dir| dir.parent()?.parent())
            .zip(path.file_name());
        known(path)
            || known(&hol_objs_copy(path))
            || original.is_some_and(|(dir, name)| known(&dir.join(name)))
    }

    pub(super) fn misfit_dependencies<'a>(
        &self,
        dependencies: &[&'a SpecTheory],
    ) -> Result<Vec<&'a SpecTheory>> {
        let mut installed = Vec::with_capacity(dependencies.len());
        let mut parents: BTreeMap<&str, Vec<&str>> = BTreeMap::new();
        for &dep in dependencies {
            let Some(Entry::Theory(record)) = self.entries.get(&self.root.join(&dep.stem)) else {
                return Err(anyhow::anyhow!("no record of dependency {}", dep.stem));
            };
            let (_, name) = dep
                .target
                .split_once(':')
                .context("unqualified dependency")?;
            parents
                .entry(name.strip_suffix("Theory").unwrap_or(name))
                .or_default()
                .push(&record.dat_hash);
            installed.push((dep, record));
        }
        Ok(installed
            .into_iter()
            .filter_map(|(dep, record)| {
                record
                    .dat_parents
                    .split(',')
                    .filter_map(|line| line.split_once('='))
                    .any(|(name, hash)| {
                        parents
                            .get(name)
                            .is_some_and(|found| found.iter().any(|&parent| parent != hash))
                    })
                    .then_some(dep)
            })
            .collect())
    }

    pub(super) fn cutoff_hashes(
        &self,
        stem: &Path,
    ) -> Option<impl Iterator<Item = (PathBuf, String)> + '_> {
        let Entry::Theory(theory) = self.entries.get(stem)? else {
            return None;
        };
        let mut hashes = Vec::with_capacity(HASHED_SUFFIXES.len() + 1);
        hashes.push((stem.with_added_extension("dat"), theory.dat_hash.clone()));
        hashes.extend(
            HASHED_SUFFIXES
                .iter()
                .zip(theory.hashes.split(','))
                .map(|(suffix, hash)| (stem.with_added_extension(suffix), hash.to_owned())),
        );
        Some(hashes.into_iter())
    }

    pub(super) fn discard_record(&self) -> io::Result<()> {
        remove_if_present(&self.records)
    }

    pub(super) fn stat_hits(&self) -> u64 {
        self.stats.hits
    }

    fn files_present(paths: impl IntoIterator<Item = PathBuf>) -> bool {
        paths.into_iter().all(|path| {
            if regular(&path) {
                true
            } else {
                eprintln!("holbuild: warning: the action root lost {}", path.display());
                false
            }
        })
    }

    pub(super) fn file(&mut self, path: PathBuf, hash: String) {
        self.entries.insert(path, Entry::File(hash));
    }

    pub(super) fn manifest(&mut self, path: PathBuf, hash: String) {
        self.entries.insert(path, Entry::Manifest(hash));
    }

    pub(super) fn theory(
        &mut self,
        stem: PathBuf,
        target: &str,
        key: &str,
        source: String,
        metadata: &TheoryMetadata,
    ) -> io::Result<()> {
        let dat = stem.with_added_extension("dat");
        let hashes: io::Result<Vec<_>> = HASHED_SUFFIXES
            .iter()
            .map(|ext| file_sha256(&stem.with_added_extension(ext)))
            .collect();
        let dat_parents: Vec<_> = dat_parents(&dat)?
            .into_iter()
            .map(|(parent, hash)| format!("{parent}={hash}"))
            .collect();
        let theory = Theory {
            target: target.to_owned(),
            key: key.to_owned(),
            source,
            parents: commas(&metadata.parents),
            mldeps: commas(&metadata.mldeps),
            dat_hash: dat_hash(&dat)?,
            dat_parents: commas(&dat_parents),
            hashes: hashes?.join(","),
        };
        self.entries.insert(stem, Entry::Theory(theory));
        Ok(())
    }

    pub(super) fn scratch(&mut self, stem: &Path, key: String) -> io::Result<()> {
        if regular(&stem.with_added_extension("dat")) {
            self.entries.insert(stem.to_owned(), Entry::Scratch(key));
            self.forget(stem)?;
        }
        Ok(())
    }

    pub(super) fn forget(&mut self, path: &Path) -> io::Result<()> {
        let Some(entry) = self.entries.remove(path) else {
            return Ok(());
        };
        for file in entry.files(path) {
            remove_if_present(&file)?;
            for parent in file
                .ancestors()
                .skip(1)
                .take_while(|parent| *parent != self.root)
            {
                if fs::remove_dir(parent).is_err() {
                    break;
                }
            }
        }
        if let Some(key) = entry.theory_key() {
            super::remove_worker_tree(&self.root.join(".holbuild/action-extra").join(key))?;
        }
        Ok(())
    }

    pub(super) fn save(&self) -> io::Result<()> {
        let marker = self.root.join(".holbuild/resident");
        write_atomic(&marker, "")?;
        let mut lines = vec![FORMAT.to_owned()];
        lines.extend(self.entries.iter().map(|(path, entry)| entry.line(path)));
        write_atomic(&self.records, &crate::kv::render(&lines))?;
        self.stats.flush()
    }
}

impl Entry {
    fn theory_key(&self) -> Option<&str> {
        match self {
            Self::Theory(theory) => Some(&theory.key),
            Self::Scratch(key) => Some(key),
            _ => None,
        }
    }

    fn files(&self, path: &Path) -> Vec<PathBuf> {
        match self {
            Self::File(_) => vec![path.to_owned()],
            Self::Manifest(_) => vec![path.to_owned(), hol_objs_copy(path)],
            Self::Theory(_) | Self::Scratch(_) => THEORY_SUFFIXES
                .iter()
                .flat_map(|ext| {
                    let file = path.with_added_extension(ext);
                    let object = hol_objs_copy(&file);
                    [file, object]
                })
                .collect(),
        }
    }

    fn line(&self, path: &Path) -> String {
        let path = path.to_string_lossy();
        match self {
            Self::File(hash) => format!("file\t{path}\t{hash}"),
            Self::Manifest(hash) => format!("manifest\t{path}\t{hash}"),
            Self::Scratch(key) => format!("scratch\t{path}\t{key}"),
            Self::Theory(theory) => [
                "theory",
                &path,
                &theory.target,
                &theory.key,
                &theory.source,
                &theory.parents,
                &theory.mldeps,
                &theory.dat_hash,
                &theory.dat_parents,
                &theory.hashes,
            ]
            .join("\t"),
        }
    }
}

impl Theory {
    fn files(stem: &Path) -> impl Iterator<Item = PathBuf> {
        THEORY_SUFFIXES[..5].iter().flat_map(|ext| {
            let path = stem.with_added_extension(ext);
            let copy = hol_objs_copy(&path);
            [path, copy]
        })
    }
}

fn parse(root: &Path, text: &str) -> Option<BTreeMap<PathBuf, Entry>> {
    record_rows(text, FORMAT)?
        .map(|fields| {
            let (path, entry) = match fields.as_slice() {
                ["file", path, hash] => (path, Entry::File((*hash).to_owned())),
                ["manifest", path, hash] => (path, Entry::Manifest((*hash).to_owned())),
                ["scratch", path, key] => (path, Entry::Scratch((*key).to_owned())),
                [
                    "theory",
                    path,
                    target,
                    key,
                    source,
                    parents,
                    mldeps,
                    dat_hash,
                    dat_parents,
                    hashes,
                ] => (
                    path,
                    Entry::Theory(Theory {
                        target: (*target).to_owned(),
                        key: (*key).to_owned(),
                        source: (*source).to_owned(),
                        parents: (*parents).to_owned(),
                        mldeps: (*mldeps).to_owned(),
                        dat_hash: (*dat_hash).to_owned(),
                        dat_parents: (*dat_parents).to_owned(),
                        hashes: (*hashes).to_owned(),
                    }),
                ),
                _ => return None,
            };
            let path = PathBuf::from(path);
            let relative = path.strip_prefix(root).ok()?;
            if relative.as_os_str().is_empty()
                || !relative
                    .components()
                    .all(|component| matches!(component, Component::Normal(_)))
                || entry
                    .theory_key()
                    .is_some_and(|key| !super::path::hex_digest(key))
            {
                return None;
            }
            Some((path, entry))
        })
        .collect()
}

fn record_rows<'a>(text: &'a str, header: &str) -> Option<impl Iterator<Item = Vec<&'a str>>> {
    let mut lines = text.lines();
    (lines.next()? == header).then_some(lines.map(|line| line.split('\t').collect()))
}

fn commas(items: &[String]) -> String {
    if items.is_empty() {
        "-".to_owned()
    } else {
        items.join(",")
    }
}

fn regular(path: &Path) -> bool {
    fs::symlink_metadata(path).is_ok_and(|metadata| metadata.is_file())
}

fn children(path: &Path) -> io::Result<Vec<PathBuf>> {
    match fs::read_dir(path) {
        Ok(entries) => entries.map(|entry| Ok(entry?.path())).collect(),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(Vec::new()),
        Err(error) => Err(error),
    }
}

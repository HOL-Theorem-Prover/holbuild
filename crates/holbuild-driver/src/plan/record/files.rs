use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use anyhow::{Result, bail};
use holbuild_core::file_sha256;

use crate::files::Stamp;

use super::format::Record;

#[derive(Clone, PartialEq, Eq)]
pub(super) struct File {
    pub(super) stamp: Stamp,
    pub(super) racy: bool,
    pub(super) hash: String,
}

pub(super) struct Files {
    started_ns: i128,
    verified: BTreeMap<PathBuf, File>,
    pub(super) observed: BTreeMap<PathBuf, File>,
    pub(super) rehashed: usize,
}

impl Files {
    pub(super) fn new(started_ns: i128) -> Self {
        Self {
            started_ns,
            verified: BTreeMap::new(),
            observed: BTreeMap::new(),
            rehashed: 0,
        }
    }

    pub(super) fn restore(&mut self, record: &Record) -> Result<()> {
        for (path, entry) in &record.files {
            let stamp = Stamp::read(path)
                .map_err(|_| anyhow::anyhow!("file vanished: {}", path.display()))?;
            if !entry.racy && stamp == entry.stamp {
                continue;
            }
            let hash =
                file_sha256(path).map_err(|_| anyhow::anyhow!("cannot read {}", path.display()))?;
            if hash != entry.hash && record.generator_files.contains(path) {
                bail!("a generator's file changed: {}", path.display());
            }
            self.rehashed += 1;
            self.verified.insert(
                path.clone(),
                File {
                    stamp,
                    racy: stamp.racy_at(self.started_ns),
                    hash,
                },
            );
        }
        Ok(())
    }

    pub(super) fn hash(&mut self, path: &Path, previous: Option<&File>) -> std::io::Result<String> {
        let stamp = Stamp::read(path)?;
        if let Some(entry) = self.observed.get(path)
            && entry.stamp == stamp
        {
            return Ok(entry.hash.clone());
        }
        let verified = self.verified.remove(path);
        let hash = match verified.as_ref().or(previous) {
            Some(entry) if (verified.is_some() || !entry.racy) && entry.stamp == stamp => {
                entry.hash.clone()
            }
            prior => {
                self.rehashed += usize::from(prior.is_some());
                file_sha256(path)?
            }
        };
        self.observed.insert(
            path.to_owned(),
            File {
                stamp,
                racy: stamp.racy_at(self.started_ns),
                hash: hash.clone(),
            },
        );
        Ok(hash)
    }

    pub(super) fn settle(&mut self, generator_files: impl Fn(&Path) -> bool) -> Result<()> {
        for (path, entry) in &mut self.observed {
            let stamp =
                Stamp::read(path).map_err(|_| anyhow::anyhow!("cannot stat {}", path.display()))?;
            if stamp == entry.stamp {
                continue;
            }
            if file_sha256(path)? != entry.hash {
                let reason = if generator_files(path) {
                    "a generator's file"
                } else {
                    "a file"
                };
                bail!("{reason} changed while planning: {}", path.display());
            }
            entry.stamp = stamp;
            entry.racy = stamp.racy_at(self.started_ns);
        }
        Ok(())
    }
}

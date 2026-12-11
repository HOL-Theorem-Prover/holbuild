use std::collections::BTreeMap;
use std::fs;
use std::io;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::time::Duration;

use holbuild_core::file_sha256;

use crate::files::{read_optional, write_atomic};

const FORMAT: &str = "holbuild-action-manifest-stats-v1";

pub(super) struct ManifestStats {
    path: PathBuf,
    entries: BTreeMap<PathBuf, Record>,
    changed: bool,
    pub(super) hits: u64,
}

struct Record {
    stamp: Stamp,
    hash: String,
}

#[derive(PartialEq, Eq)]
struct Stamp {
    dev: u64,
    ino: u64,
    size: u64,
    modified: i64,
    modified_ns: i64,
    changed: i64,
    changed_ns: i64,
}

impl ManifestStats {
    pub(super) fn load(path: PathBuf) -> io::Result<Self> {
        let text = read_optional(&path)?;
        let entries = text.as_deref().and_then(parse).unwrap_or_default();
        Ok(Self {
            path,
            entries,
            changed: false,
            hits: 0,
        })
    }

    pub(super) fn hash(&mut self, path: &Path) -> io::Result<Option<String>> {
        let meta = match fs::symlink_metadata(path) {
            Ok(meta) if meta.is_file() => meta,
            Ok(_) => return Ok(None),
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error),
        };
        let stamp = Stamp::read(&meta);
        if let Some(record) = self.entries.get(path)
            && record.stamp == stamp
        {
            self.hits += 1;
            return Ok(Some(record.hash.clone()));
        }
        let hash = match file_sha256(path) {
            Ok(hash) => hash,
            Err(error) if error.kind() == io::ErrorKind::NotFound => return Ok(None),
            Err(error) => return Err(error),
        };
        if meta
            .modified()?
            .elapsed()
            .is_ok_and(|age| age >= Duration::from_secs(1))
            && fs::symlink_metadata(path).is_ok_and(|later| Stamp::read(&later) == stamp)
        {
            self.entries.insert(
                path.to_owned(),
                Record {
                    stamp,
                    hash: hash.clone(),
                },
            );
            self.changed = true;
        }
        Ok(Some(hash))
    }

    pub(super) fn flush(&self) -> io::Result<()> {
        if self.changed {
            let mut rows = vec![FORMAT.to_owned()];
            rows.extend(self.entries.iter().map(|(path, record)| record.line(path)));
            write_atomic(&self.path, &crate::kv::render(&rows))?;
        }
        Ok(())
    }
}

impl Record {
    fn line(&self, path: &Path) -> String {
        let stamp = &self.stamp;
        format!(
            "{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}",
            path.display(),
            stamp.dev,
            stamp.ino,
            stamp.size,
            stamp.modified,
            stamp.modified_ns,
            stamp.changed,
            stamp.changed_ns,
            self.hash,
        )
    }
}

impl Stamp {
    fn read(meta: &fs::Metadata) -> Self {
        Self {
            dev: meta.dev(),
            ino: meta.ino(),
            size: meta.size(),
            modified: meta.mtime(),
            modified_ns: meta.mtime_nsec(),
            changed: meta.ctime(),
            changed_ns: meta.ctime_nsec(),
        }
    }
}

fn parse(text: &str) -> Option<BTreeMap<PathBuf, Record>> {
    super::record_rows(text, FORMAT)?
        .map(|fields| {
            let [
                path,
                dev,
                ino,
                size,
                modified,
                modified_ns,
                changed,
                changed_ns,
                hash,
            ] = fields.as_slice()
            else {
                return None;
            };
            let stamp = Stamp {
                dev: dev.parse().ok()?,
                ino: ino.parse().ok()?,
                size: size.parse().ok()?,
                modified: modified.parse().ok()?,
                modified_ns: modified_ns.parse().ok()?,
                changed: changed.parse().ok()?,
                changed_ns: changed_ns.parse().ok()?,
            };
            Some((
                PathBuf::from(path),
                Record {
                    stamp,
                    hash: (*hash).to_owned(),
                },
            ))
        })
        .collect()
}

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use anyhow::{Context as _, Result, bail};
use holbuild_core::{SpecFile, file_sha256};

use crate::files::{Stamp, start_observations};

pub(crate) struct ExportHashes {
    started_ns: i128,
    by_path: BTreeMap<PathBuf, Fingerprint>,
}

struct Fingerprint {
    identity: Stamp,
    sha256: String,
}

impl Default for ExportHashes {
    fn default() -> Self {
        Self {
            started_ns: start_observations(),
            by_path: BTreeMap::new(),
        }
    }
}

impl ExportHashes {
    pub(crate) fn take_file(
        &mut self,
        path: &Path,
        name: &str,
        files: &mut BTreeMap<String, PathBuf>,
    ) -> Result<SpecFile> {
        let identity = Stamp::read(path)?;
        let sha256 = self.digest(path, identity)?;
        files
            .entry(sha256.clone())
            .or_insert_with(|| path.to_owned());
        Ok(SpecFile {
            path: super::token(name)?,
            sha256,
            size: identity.size(),
        })
    }

    fn digest(&mut self, path: &Path, identity: Stamp) -> Result<String> {
        if let Some(record) = self.by_path.get(path)
            && record.identity == identity
        {
            return Ok(record.sha256.clone());
        }
        let sha256 = file_sha256(path)?;
        let final_identity = Stamp::read(path)
            .with_context(|| format!("file disappeared while exporting: {}", path.display()))?;
        if identity != final_identity {
            bail!("file changed while exporting: {}", path.display());
        }
        if !identity.racy_at(self.started_ns) {
            self.by_path.insert(
                path.to_owned(),
                Fingerprint {
                    identity,
                    sha256: sha256.clone(),
                },
            );
        }
        Ok(sha256)
    }
}

#[cfg(test)]
mod tests {
    use std::fs::{File, FileTimes, rename, write};
    use std::time::Duration;

    use holbuild_core::sha256_hex;

    use super::{ExportHashes, Stamp, start_observations};

    #[test]
    fn stable_identity_reuses_a_hash_and_preserved_mtime_does_not_hide_edits() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("library.sml");
        let text = vec![b'a'; 70_000];
        write(&path, &text).unwrap();
        let mtime = path.metadata().unwrap().modified().unwrap();
        let before = Stamp::read(&path).unwrap();
        let mut hashes = ExportHashes {
            started_ns: start_observations() + 2_000_000_000,
            ..ExportHashes::default()
        };
        assert_eq!(hashes.digest(&path, before).unwrap(), sha256_hex(&text));
        let cached = &mut hashes.by_path.get_mut(&path).unwrap().sha256;
        *cached = "recorded".to_owned();
        assert_eq!(hashes.digest(&path, before).unwrap(), "recorded");
        std::thread::sleep(Duration::from_millis(20));
        let changed = vec![b'b'; text.len()];
        write(&path, &changed).unwrap();
        File::open(&path)
            .unwrap()
            .set_times(FileTimes::new().set_modified(mtime))
            .unwrap();
        let after = Stamp::read(&path).unwrap();
        assert_eq!(hashes.digest(&path, after).unwrap(), sha256_hex(&changed));
        let replacement = dir.path().join("replacement");
        write(&replacement, &text).unwrap();
        File::open(&replacement)
            .unwrap()
            .set_times(FileTimes::new().set_modified(mtime))
            .unwrap();
        rename(&replacement, &path).unwrap();
        let final_identity = Stamp::read(&path).unwrap();
        assert_eq!(
            hashes.digest(&path, final_identity).unwrap(),
            sha256_hex(&text)
        );
    }

    #[test]
    fn racy_stats_never_enter_the_export_cache() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("fresh.sml");
        let text = vec![b'c'; 70_000];
        write(&path, &text).unwrap();
        let mut hashes = ExportHashes::default();
        for _ in 0..2 {
            let identity = Stamp::read(&path).unwrap();
            assert_eq!(hashes.digest(&path, identity).unwrap(), sha256_hex(&text));
            assert!(hashes.by_path.is_empty());
        }
    }
}

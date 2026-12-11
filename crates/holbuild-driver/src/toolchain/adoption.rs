use std::fs;
use std::time::{Duration, SystemTime};

use anyhow::{Context, Result, bail};
use holbuild_core::{CacheClient, CacheRead, RecordLock};

use super::{Analyser, Entry, TheoryToolchain, bootstrap::BuildLock};
use crate::archive;
use crate::files::{test_signal, write_atomic};
use crate::toolchain_archive::{StagedArchive, ToolchainArchive};

const INTERVAL: Duration = Duration::from_mins(10);

impl Entry {
    pub(super) fn reconcile(&self, remote: &CacheClient, usage: &RecordLock, analyser: &Analyser) {
        let stamp = self.lock.with_extension("lock.published-check");
        if !self.dir.join("build.ok").is_file()
            || fs::metadata(&stamp)
                .and_then(|file| file.modified())
                .is_ok_and(|at| SystemTime::now().duration_since(at).unwrap_or_default() < INTERVAL)
        {
            return;
        }
        let result = self.compare_archive(remote, usage, analyser);
        if let Err(error) = &result {
            eprintln!(
                "holbuild: warning: could not compare the HOL toolchain with the remote's archive: {error:#}"
            );
        }
        if !matches!(result, Ok(false)) {
            fs::write(stamp, "").ok();
        }
    }

    fn compare_archive(
        &self,
        remote: &CacheClient,
        usage: &RecordLock,
        analyser: &Analyser,
    ) -> Result<bool> {
        let key = holbuild_core::sha256_hex(&self.material);
        let archive = ToolchainArchive::new(remote, &self.dir, &key)?;
        let recorded = fs::read_to_string(self.dir.join("archive-blob")).ok();
        let record = archive.record(true)?;
        if let Some(record) = &record {
            let hash = ToolchainArchive::record_digest(record)?;
            if recorded.as_deref().map(str::trim) != Some(hash) {
                return self.adopt_archive(&archive, usage, analyser);
            }
            if Self::published_blob(remote, hash)? {
                return Ok(true);
            }
        } else if let Some(recorded) = &recorded {
            Self::published_blob(remote, recorded.trim())?;
        }
        let Some(_lock) = BuildLock::try_acquire(&self.lock)? else {
            return Ok(false);
        };
        if self.built()
            && TheoryToolchain::read(&self.dir.join("theory-toolchain")).is_some()
            && self.heap_loads()
            && let Some(hash) = archive.publish(&self.dir, true)?
        {
            write_atomic(&self.dir.join("archive-blob"), &format!("{hash}\n"))?;
        }
        Ok(true)
    }

    fn adopt_archive(
        &self,
        archive: &ToolchainArchive<'_>,
        usage: &RecordLock,
        analyser: &Analyser,
    ) -> Result<bool> {
        let Some(_lock) = BuildLock::try_acquire(&self.lock)? else {
            return Ok(false);
        };
        if usage.with_exclusive(|| ())?.is_none() {
            return Ok(false);
        }
        let Some(record) = archive.record(true)? else {
            return Ok(true);
        };
        archive::sweep_toolchain_staging(&self.dir)?;
        let stage = archive.stage(&self.dir, &record)?;
        test_signal("HOLBUILD_TEST_TOOLCHAIN_STAGED")?;
        Ok(usage
            .with_exclusive(|| self.replace_staged(&stage, analyser))?
            .transpose()?
            .is_some())
    }

    fn published_blob(remote: &CacheClient, hash: &str) -> Result<bool> {
        Ok(remote.head_blob(
            hash,
            CacheRead {
                required: true,
                revalidate: true,
            },
        )?)
    }

    fn replace_staged(&self, stage: &StagedArchive, analyser: &Analyser) -> Result<()> {
        let aside = archive::toolchain_replaced(&self.dir);
        if aside.exists() {
            bail!(
                "HOL toolchain archive replacement already exists: {}",
                aside.display()
            );
        }
        fs::rename(&self.dir, &aside)?;
        let result = (|| {
            stage.install(&self.dir)?;
            self.checked_archive()?;
            if !self.manifest_built() {
                super::source_manifest::generate(self)?;
            }
            analyser.build(self)?;
            test_signal("HOLBUILD_TEST_TOOLCHAIN_REPLACE_COMPLETED")?;
            write_atomic(
                &self.dir.join("archive-blob"),
                &format!("{}\n", stage.digest()),
            )?;
            let trash = self.dir.with_file_name(".trash");
            fs::create_dir_all(&trash)?;
            let displaced = tempfile::tempdir_in(trash)?;
            let old = displaced.path().join("entry");
            fs::rename(&aside, &old)?;
            if let Err(error) = write_atomic(&self.dir.join("build.ok"), "ok\n") {
                if let Err(restore_error) = fs::rename(old, &aside) {
                    let retained = displaced.keep();
                    return Err(restore_error).with_context(|| {
                        format!(
                            "could not return the old HOL toolchain from {}",
                            retained.display()
                        )
                    });
                }
                return Err(error.into());
            }
            Ok(())
        })();
        if result.is_err() && aside.exists() {
            if self.dir.exists() {
                fs::remove_dir_all(&self.dir)?;
            }
            fs::rename(aside, &self.dir)?;
        }
        result
    }
}

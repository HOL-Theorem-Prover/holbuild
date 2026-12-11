mod families;
mod stamp;

use std::fs;
use std::path::Path;
use std::time::{Duration, Instant};

use anyhow::{Result, bail};
use holbuild_core::RecordLock;

use crate::cli::Invocation;
use crate::files::remove_obsolete_lock_dir;

use self::families::Inventory;
use self::stamp::{Roots, Stamp, tree_bytes};

const GB: u64 = 1 << 30;

pub(crate) struct WorkerCap {
    limit: u64,
    reserve: u64,
    floor: u64,
}

impl WorkerCap {
    pub(crate) fn read(invocation: &Invocation) -> Result<Self> {
        let value = |name| -> Result<Option<u64>> {
            invocation
                .value(name)
                .map(|text| {
                    text.parse::<u64>()
                        .ok()
                        .and_then(|gb| gb.checked_mul(GB))
                        .ok_or_else(|| anyhow::anyhow!("--{name} must be a non-negative integer"))
                })
                .transpose()
        };
        let Some(limit) = value("cache-limit-gb")? else {
            bail!("exec-action requires --cache-limit-gb N");
        };
        Ok(Self {
            limit,
            reserve: value("cache-reserve-gb")?.unwrap_or(limit / 10),
            floor: value("cache-min-free-gb")?.unwrap_or_default(),
        })
    }

    pub(crate) fn sweep(&self, root: &Path, refresh: bool) {
        if let Err(error) = self.try_sweep(root, refresh) {
            eprintln!("holbuild: warning: worker cache sweep failed: {error:#}");
        }
    }

    fn try_sweep(&self, root: &Path, refresh: bool) -> Result<()> {
        let roots = Roots::new(root);
        let path = root.join("locks/gc.lock");
        if refresh {
            if self.reserve != 0
                && Stamp::read(&roots.stamp)
                    .and_then(|stamp| stamp.age())
                    .is_none_or(|age| age >= Duration::from_secs(30))
                && let Some(_lock) = RecordLock::try_exclusive(&path)?
            {
                self.scan(root, &roots, None)?;
            }
            return Ok(());
        }
        if self.fits(root, &roots)? {
            return Ok(());
        }
        fs::create_dir_all(path.parent().expect("cache lock directory"))?;
        remove_obsolete_lock_dir(&path, "cache gc")?;
        let started = Instant::now();
        let _lock = RecordLock::exclusive(&path)?;
        if !self.fits(root, &roots)? {
            self.scan(root, &roots, Some(started.elapsed()))?;
        }
        Ok(())
    }

    fn fits(&self, root: &Path, roots: &Roots) -> Result<bool> {
        let Some(stamp) = Stamp::read(&roots.stamp).filter(|stamp| {
            self.reserve > 0 && stamp.age().is_some_and(|age| age < Duration::from_secs(60))
        }) else {
            return Ok(false);
        };
        Ok((stamp.floor_handled || self.floor_deficit(root) == 0)
            && stamp
                .total(roots)?
                .saturating_add(tree_bytes(&roots.private)?)
                <= self.limit)
    }

    fn scan(&self, root: &Path, roots: &Roots, wait: Option<Duration>) -> Result<()> {
        let started = Instant::now();
        let stamp = roots.measure()?;
        let walk = started.elapsed();
        let private = wait.map(|_| roots.private.as_path());
        let private_bytes = private.map(tree_bytes).transpose()?.unwrap_or_default();
        let total = stamp.shared().saturating_add(private_bytes);
        let deficit = self.floor_deficit(root);
        let target = self.limit.saturating_sub(self.reserve);
        let goal = target.min(total.saturating_sub(deficit));
        if total <= goal && deficit == 0 {
            stamp.write(roots, false)?;
            eprintln!(
                "holbuild: worker cache sweep (ms): walk={}",
                walk.as_millis()
            );
            return Ok(());
        }
        stamp.write(roots, deficit > 0)?;
        let planned = Instant::now();
        let inventory = Inventory::read(root, private)?;
        let families = planned.elapsed();
        let evict_started = Instant::now();
        let after = inventory.evict(total, |remaining| {
            remaining > goal || (deficit > 0 && self.floor_deficit(root) > 0)
        });
        let evict = evict_started.elapsed();
        let rewalk_started = Instant::now();
        self.record(roots, root, target, after)?;
        let rewalk = rewalk_started.elapsed();
        let wait = wait.map_or_else(String::new, |time| format!("wait={} ", time.as_millis()));
        eprintln!(
            "holbuild: worker cache sweep (ms): {wait}walk={} families={} evict={} rewalk={}",
            walk.as_millis(),
            families.as_millis(),
            evict.as_millis(),
            rewalk.as_millis()
        );
        Ok(())
    }

    fn record(&self, roots: &Roots, root: &Path, target: u64, after: u64) -> Result<()> {
        if after > target {
            crate::files::remove_if_present(&roots.stamp)?;
            eprintln!(
                "holbuild: warning: worker cache holds {} GB of entries in use, over the {} GB left under the cap after its reserve",
                super::checkpoints::gigabytes(after),
                super::checkpoints::gigabytes(target),
            );
            return Ok(());
        }
        let floor = self.floor_deficit(root) != 0;
        roots.measure()?.write(roots, floor)?;
        if floor {
            eprintln!(
                "holbuild: warning: the disk stays under the {} GB free-space floor with the worker cache down to {} GB of entries in use",
                super::checkpoints::gigabytes(self.floor),
                super::checkpoints::gigabytes(after),
            );
        }
        Ok(())
    }

    fn floor_deficit(&self, root: &Path) -> u64 {
        if self.floor == 0 {
            return 0;
        }
        rustix::fs::statvfs(root).map_or(0, |stat| {
            let bytes = stat.f_bavail.saturating_mul(stat.f_frsize);
            let low_inodes = stat.f_files != 0 && stat.f_favail < 65_536;
            if bytes >= self.floor && !low_inodes {
                0
            } else {
                (8 * GB).max(self.floor.saturating_add(8 * GB).saturating_sub(bytes))
            }
        })
    }
}

#[cfg(test)]
mod tests {
    use std::fs::{self, File, FileTimes};
    use std::os::unix::fs::symlink;
    use std::time::SystemTime;

    use super::WorkerCap;

    #[test]
    fn sweep_leaves_linked_toolchains_and_trash_under_pressure() {
        let scratch = tempfile::tempdir().unwrap();
        let external = scratch.path().join("external");
        let cache = scratch.path().join("worker");
        let blob = cache.join("blobs/old");
        let toolchain = external.join("toolchain/sentinel");
        let trash = external.join(".trash/retired/sentinel");
        for path in [&blob, &toolchain, &trash] {
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, b"sentinel").unwrap();
            File::open(path)
                .unwrap()
                .set_times(FileTimes::new().set_modified(SystemTime::UNIX_EPOCH))
                .unwrap();
        }
        symlink(&external, cache.join("hol-toolchains")).unwrap();
        let cap = WorkerCap {
            limit: 1,
            reserve: 0,
            floor: 0,
        };
        cap.try_sweep(&cache, false).unwrap();
        assert!(!blob.exists());
        assert_eq!(fs::read(toolchain).unwrap(), b"sentinel");
        assert_eq!(fs::read(trash).unwrap(), b"sentinel");
    }
}

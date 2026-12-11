use std::collections::{BTreeMap, BTreeSet};
use std::env;
use std::ffi::OsString;
use std::fs::{self, OpenOptions};
use std::io::{self, Write as _};
use std::os::unix::ffi::OsStringExt as _;
use std::path::{Component, Path, PathBuf};
use std::thread;
use std::time::{Duration, Instant, SystemTime};

use anyhow::Result;

use super::{
    FILES, Family, GB, ROOTS, file_base, gigabytes, oldest_first, remove_family, scan, total,
    with_suffix, write_index,
};
use crate::{files::children, timing};

const PHASE: &str = "build.exec.checkpoint_budget";

pub(crate) struct Budget {
    dir: PathBuf,
    limit_gb: u64,
    families: BTreeMap<PathBuf, Family>,
    watched: BTreeMap<PathBuf, Option<SystemTime>>,
    rescan: bool,
}

impl Budget {
    pub(crate) fn start(holbuild: &Path, limit_gb: u64) -> Result<Self> {
        timing::detail(PHASE, || {
            let dir = holbuild.join("checkpoints");
            fs::create_dir_all(&dir)?;
            let mut budget = Self {
                dir: dir.clone(),
                limit_gb,
                families: BTreeMap::new(),
                watched: BTreeMap::new(),
                rescan: false,
            };
            let mut found = BTreeSet::new();
            budget.discover(&dir, &mut found)?;
            let dirty = dir.join(".index-dirty");
            budget.families = if let Some(index) = read_index(&dir)
                && !dirty.exists()
                && found.iter().all(|base| index.contains_key(base))
                && index.keys().all(|base| found.contains(base))
            {
                index
            } else {
                rebuild(&dir)?
            };
            if let Err(error) = fs::write(&dirty, "building\n") {
                eprintln!("holbuild: warning: could not mark checkpoint index dirty: {error}");
                crate::files::remove_if_present(&dir.join(".index-v2"))?;
            }
            budget.enforce(&BTreeSet::new());
            Ok(budget)
        })
    }

    pub(crate) fn refresh(&mut self, finished: &Path, active: &BTreeSet<PathBuf>) {
        if let Err(error) = timing::detail(PHASE, || self.refresh_index(finished, active)) {
            self.rescan = true;
            eprintln!("holbuild: warning: checkpoint budget maintenance failed: {error:#}");
        }
    }

    fn refresh_index(&mut self, finished: &Path, active: &BTreeSet<PathBuf>) -> Result<()> {
        test_gate()?;
        let modified: Vec<_> = self
            .watched
            .iter()
            .filter(|(dir, before)| {
                fs::metadata(dir).and_then(|info| info.modified()).ok() != **before
            })
            .map(|(dir, _)| dir.clone())
            .collect();
        let mut check = BTreeSet::from([finished.to_path_buf()]);
        for dir in modified {
            self.discover(&dir, &mut check)?;
        }
        check.extend(active.iter().cloned());
        for base in check {
            let Some(parent) = base.parent() else {
                continue;
            };
            let mut measured = BTreeMap::new();
            for suffix in ROOTS {
                scan(&with_suffix(&base, suffix), Some(&base), &mut measured)?;
            }
            for suffix in FILES {
                let item = with_suffix(&base, suffix);
                if let Some(name) = item.file_name().and_then(|name| name.to_str())
                    && let Some(base_name) = file_base(name)
                    && parent.join(base_name) == base
                    && let Ok(info) = fs::symlink_metadata(&item)
                    && info.is_file()
                {
                    super::add_file(&mut measured, base.clone(), &info)?;
                }
            }
            if let Some(family) = measured.remove(&base) {
                self.families.insert(base, family);
            } else {
                self.families.remove(&base);
            }
        }
        self.enforce(active);
        Ok(())
    }

    fn discover(&mut self, dir: &Path, found: &mut BTreeSet<PathBuf>) -> io::Result<()> {
        let mtime = fs::metadata(dir).and_then(|info| info.modified()).ok();
        self.watched.insert(dir.to_path_buf(), mtime);
        for item in children(dir)? {
            let info = match fs::symlink_metadata(&item) {
                Ok(info) => info,
                Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
                Err(error) => return Err(error),
            };
            let Some(name) = item.file_name().and_then(|name| name.to_str()) else {
                continue;
            };
            if info.is_dir() {
                if let Some(base) = ROOTS.iter().find_map(|suffix| name.strip_suffix(suffix)) {
                    let base = dir.join(base);
                    if self.families.contains_key(&base) || has_artifact(&item)? {
                        found.insert(base);
                    }
                } else if !self.watched.contains_key(&item) {
                    self.discover(&item, found)?;
                }
            } else if info.is_file()
                && let Some(base) = file_base(name)
            {
                found.insert(dir.join(base));
            }
        }
        Ok(())
    }

    fn enforce(&mut self, active: &BTreeSet<PathBuf>) {
        let before = total(&self.families);
        let limit = self.limit_gb.saturating_mul(GB);
        if before <= limit {
            return;
        }
        let mut after = before;
        let mut evicted = 0;
        for (_, base) in oldest_first(&self.families) {
            if active.contains(&base) {
                continue;
            }
            if remove_family(&base, &mut BTreeSet::new()).is_err() {
                eprintln!(
                    "holbuild: warning: could not completely evict checkpoint family: {}",
                    base.display()
                );
                continue;
            }
            after -= self.families.remove(&base).expect("candidate exists").bytes;
            evicted += 1;
            if after <= limit {
                break;
            }
        }
        eprintln!(
            "holbuild: warning: checkpoint budget: checkpoint_gb_before={} checkpoint_gb_after={} checkpoint_max_gb={} checkpoint_bytes_before={before} checkpoint_bytes_after={after} checkpoint_max_bytes={limit} evicted={evicted} checkpoint_limit_gb={}",
            gigabytes(before),
            gigabytes(after),
            gigabytes(limit),
            self.limit_gb
        );
        if after > limit {
            eprintln!(
                "holbuild: warning: checkpoint budget still exceeds limit after eviction; check permissions or oversized live families"
            );
        }
    }

    pub(crate) fn finish(mut self, failed: bool) {
        let result = timing::detail(PHASE, || {
            if failed || self.rescan {
                self.families = rebuild(&self.dir)?;
            }
            self.enforce(&BTreeSet::new());
            write_index(&self.dir, &self.families)
        });
        if let Err(error) = result {
            eprintln!("holbuild: warning: could not finalize checkpoint index: {error:#}");
        }
    }
}

fn has_artifact(path: &Path) -> io::Result<bool> {
    for entry in children(path)? {
        let info = match fs::symlink_metadata(&entry) {
            Ok(info) => info,
            Err(error) if error.kind() == io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error),
        };
        if info.is_dir() && has_artifact(&entry)? {
            return Ok(true);
        }
        if info.is_file()
            && entry
                .file_name()
                .and_then(|name| name.to_str())
                .and_then(file_base)
                .is_some()
        {
            return Ok(true);
        }
    }
    Ok(false)
}

fn rebuild(dir: &Path) -> Result<BTreeMap<PathBuf, Family>> {
    if let Some(counter) = env::var_os("HOLBUILD_CHECKPOINT_SCAN_COUNTER") {
        OpenOptions::new()
            .create(true)
            .append(true)
            .open(counter)?
            .write_all(b"scan\n")?;
    }
    let mut families = BTreeMap::new();
    scan(dir, None, &mut families)?;
    Ok(families)
}

fn read_index(dir: &Path) -> Option<BTreeMap<PathBuf, Family>> {
    let text = fs::read_to_string(dir.join(".index-v2")).ok()?;
    let mut rows = text.lines();
    if rows.next()? != "holbuild-checkpoint-index-v2"
        || decode_path(rows.next()?.strip_prefix("root=")?)? != dir
    {
        return None;
    }
    let mut rows = rows.peekable();
    rows.next_if(|row| row.starts_with("created_by="));
    let mut index = BTreeMap::new();
    for row in rows {
        let fields: Vec<_> = row.split('\t').collect();
        let ["family", base, nanos, bytes] = fields.as_slice() else {
            return None;
        };
        let base = decode_path(base)?;
        let relative = base.strip_prefix(dir).ok()?;
        if relative.as_os_str().is_empty()
            || !relative
                .components()
                .all(|part| matches!(part, Component::Normal(_)))
        {
            return None;
        }
        let nanos: u128 = nanos.parse().ok()?;
        let mtime = SystemTime::UNIX_EPOCH.checked_add(Duration::new(
            (nanos / 1_000_000_000).try_into().ok()?,
            (nanos % 1_000_000_000).try_into().ok()?,
        ))?;
        let family = Family {
            mtime,
            bytes: bytes.parse().ok()?,
        };
        if index.insert(base, family).is_some() {
            return None;
        }
    }
    Some(index)
}

fn decode_path(text: &str) -> Option<PathBuf> {
    let mut bytes = text.bytes();
    let mut path = Vec::new();
    while let Some(byte) = bytes.next() {
        path.push(if byte == b'\\' {
            match bytes.next()? {
                b'a' => 7,
                b'b' => 8,
                b't' => 9,
                b'n' => 10,
                b'v' => 11,
                b'f' => 12,
                b'r' => 13,
                escaped @ (b'\\' | b'"') => escaped,
                digit @ b'0'..=b'9' => {
                    let digits = [digit, bytes.next()?, bytes.next()?];
                    std::str::from_utf8(&digits).ok()?.parse().ok()?
                }
                _ => return None,
            }
        } else {
            byte
        });
    }
    Some(OsString::from_vec(path).into())
}

fn test_gate() -> io::Result<()> {
    let Some(base) = env::var_os("HOLBUILD_TEST_CHECKPOINT_BUDGET_GATE") else {
        return Ok(());
    };
    let active = with_suffix(Path::new(&base), ".active");
    let release = with_suffix(Path::new(&base), ".release");
    fs::write(&active, "active\n")?;
    let deadline = Instant::now() + Duration::from_secs(30);
    while !release.exists() && Instant::now() < deadline {
        thread::sleep(Duration::from_millis(10));
    }
    if !release.exists() {
        eprintln!("holbuild: warning: checkpoint budget test gate timed out");
    }
    fs::remove_file(active)
}

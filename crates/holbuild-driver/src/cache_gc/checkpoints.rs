mod budget;
pub(crate) use budget::Budget;

use std::collections::{BTreeMap, BTreeSet};
use std::fmt::{self, Write as _};
use std::fs::{self, OpenOptions};
use std::io::Write as _;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use anyhow::Result;
use holbuild_core::FamilyLease;

use super::remove;
use crate::files::{children, remove_if_present};

const GB: u64 = 1 << 30;
const HEAP: &str = "deps_loaded.save";
const ROOTS: [&str; 3] = [".deps", ".theorems", ".decls"];
const FILES: [&str; 9] = [
    "", ".ok", ".tmp", ".ok.tmp", ".bak", ".ok.bak", ".meta", ".prefix", ".steps",
];

#[derive(Default)]
pub(super) struct Report {
    initial: u64,
    before: u64,
    after: u64,
    limit: u64,
    stale: usize,
    evicted: usize,
}

impl Report {
    pub(super) fn changed(&self) -> bool {
        self.stale + self.evicted > 0
    }
}

impl fmt::Display for Report {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(
            out,
            "checkpoints={} checkpoint_gb_initial={} checkpoint_bytes_initial={} checkpoint_gb_before={} checkpoint_gb_after={} checkpoint_max_gb={} checkpoint_bytes_before={} checkpoint_bytes_after={} checkpoint_max_bytes={} evicted={}",
            self.stale,
            gigabytes(self.initial),
            self.initial,
            gigabytes(self.before),
            gigabytes(self.after),
            gigabytes(self.limit),
            self.before,
            self.after,
            self.limit,
            self.evicted
        )
    }
}

pub(super) fn gigabytes(bytes: u64) -> String {
    let tenths = (u128::from(bytes) * 10 + u128::from(GB / 2)) / u128::from(GB);
    format!("{}.{}", tenths / 10, tenths % 10)
}

#[derive(Clone, Copy)]
pub(super) struct Family {
    pub(super) mtime: SystemTime,
    pub(super) bytes: u64,
}

pub(super) fn collect_project(
    dir: &Path,
    cache: &Path,
    cutoff: SystemTime,
    max_gb: u64,
) -> Result<Report> {
    let mut families = families(dir)?;
    let mut report = Report {
        initial: total(&families),
        limit: max_gb.saturating_mul(GB),
        ..Report::default()
    };
    let mut removed_heaps = BTreeSet::new();
    let oldest = oldest_first(&families);
    let young = oldest.partition_point(|(mtime, _)| *mtime < cutoff);
    for (_, base) in &oldest[..young] {
        remove_family(base, &mut removed_heaps)?;
        families.remove(base);
    }
    report.stale = young;
    report.before = total(&families);
    report.after = report.before;
    for (_, base) in &oldest[young..] {
        if report.limit == 0 || report.after <= report.limit {
            break;
        }
        remove_family(base, &mut removed_heaps)?;
        if let Some(family) = families.remove(base) {
            report.after -= family.bytes;
            report.evicted += 1;
        }
    }
    collect_removed_heaps(cache, &removed_heaps)?;
    write_index(dir, &families)?;
    Ok(report)
}

pub(crate) fn remove_checkpoint_family(base: &Path, cache: &Path) -> Result<()> {
    let mut removed_heaps = BTreeSet::new();
    remove_family(base, &mut removed_heaps)?;
    collect_removed_heaps(cache, &removed_heaps)
}

fn collect_removed_heaps(cache: &Path, removed_heaps: &BTreeSet<(u64, u64)>) -> Result<()> {
    if !removed_heaps.is_empty() {
        collect_store_if(cache, |family| {
            fs::metadata(family.join(HEAP)).is_ok_and(|info| {
                info.nlink() == 1 && removed_heaps.contains(&(info.dev(), info.ino()))
            })
        })?;
    }
    Ok(())
}

pub(super) fn families(dir: &Path) -> Result<BTreeMap<PathBuf, Family>> {
    let mut families = BTreeMap::new();
    scan(dir, None, &mut families)?;
    Ok(families)
}

pub(super) fn evict_private(base: &Path) -> Result<()> {
    remove_family(base, &mut BTreeSet::new())
}

fn scan(
    dir: &Path,
    enclosing: Option<&Path>,
    families: &mut BTreeMap<PathBuf, Family>,
) -> Result<()> {
    for item in children(dir)? {
        let info = match fs::symlink_metadata(&item) {
            Ok(info) => info,
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => continue,
            Err(error) => return Err(error.into()),
        };
        let Some(name) = item.file_name().and_then(|name| name.to_str()) else {
            continue;
        };
        if info.is_dir() {
            let base = ROOTS
                .iter()
                .find_map(|suffix| name.strip_suffix(suffix))
                .map(|base| dir.join(base));
            scan(&item, enclosing.or(base.as_deref()), families)?;
        } else if info.is_file()
            && let Some(base) = file_base(name)
        {
            let base = enclosing.map_or_else(|| dir.join(base), Path::to_path_buf);
            add_file(families, base, &info)?;
        }
    }
    Ok(())
}

fn add_file(
    families: &mut BTreeMap<PathBuf, Family>,
    base: PathBuf,
    info: &fs::Metadata,
) -> std::io::Result<()> {
    let mtime = info.modified()?;
    families
        .entry(base)
        .and_modify(|family| {
            family.bytes = family.bytes.saturating_add(info.len());
            family.mtime = family.mtime.max(mtime);
        })
        .or_insert(Family {
            mtime,
            bytes: info.len(),
        });
    Ok(())
}

fn file_base(name: &str) -> Option<&str> {
    if Path::new(name).extension().is_some_and(|ext| ext == "save") {
        return Some(name);
    }
    FILES[1..].iter().rev().find_map(|suffix| {
        let base = name.strip_suffix(suffix)?;
        (Path::new(base).extension().is_some_and(|ext| ext == "save")
            || matches!(*suffix, ".meta" | ".prefix" | ".steps"))
        .then_some(base)
    })
}

fn total(families: &BTreeMap<PathBuf, Family>) -> u64 {
    families
        .values()
        .map(|family| family.bytes)
        .fold(0, u64::saturating_add)
}

fn oldest_first(families: &BTreeMap<PathBuf, Family>) -> Vec<(SystemTime, PathBuf)> {
    let mut oldest: Vec<_> = families
        .iter()
        .map(|(base, family)| (family.mtime, base.clone()))
        .collect();
    oldest.sort_unstable();
    oldest
}

fn remove_family(base: &Path, removed_heaps: &mut BTreeSet<(u64, u64)>) -> Result<()> {
    for key in children(&with_suffix(base, ".deps"))? {
        if let Ok(info) = fs::metadata(key.join(HEAP))
            && info.nlink() > 1
        {
            removed_heaps.insert((info.dev(), info.ino()));
        }
    }
    for suffix in ROOTS.into_iter().chain(FILES) {
        remove(&with_suffix(base, suffix))?;
    }
    Ok(())
}

fn write_index(dir: &Path, families: &BTreeMap<PathBuf, Family>) -> Result<()> {
    let mut text = format!(
        "holbuild-checkpoint-index-v2\nroot={}\ncreated_by=holbuild\n",
        sml_text(dir)
    );
    for (base, family) in families {
        let nanos = family
            .mtime
            .duration_since(SystemTime::UNIX_EPOCH)
            .unwrap_or_default()
            .as_nanos();
        writeln!(
            text,
            "family\t{}\t{nanos}\t{}",
            sml_text(base),
            family.bytes
        )?;
    }
    fs::create_dir_all(dir)?;
    let temporary = dir.join(".index-v2.tmp");
    remove_if_present(&temporary)?;
    let mut index = OpenOptions::new()
        .write(true)
        .create_new(true)
        .open(&temporary)?;
    index.write_all(text.as_bytes())?;
    fs::rename(temporary, dir.join(".index-v2"))?;
    remove_if_present(&dir.join(".index-dirty"))?;
    Ok(())
}

fn sml_text(path: &Path) -> String {
    let mut text = String::new();
    for byte in path.as_os_str().as_encoded_bytes() {
        match byte {
            b'"' => text.push_str("\\\""),
            b'\\' => text.push_str("\\\\"),
            32..=126 => text.push(char::from(*byte)),
            _ => write!(text, "\\{byte:03}").expect("string write"),
        }
    }
    text
}

pub(super) fn collect_store(cache: &Path, cutoff: SystemTime) -> Result<usize> {
    collect_store_if(cache, |family| {
        super::modified(family).is_some_and(|mtime| mtime < cutoff)
            && !fs::metadata(family.join(HEAP)).is_ok_and(|info| info.nlink() > 1)
    })
}

fn collect_store_if(cache: &Path, eligible: impl Fn(&Path) -> bool) -> Result<usize> {
    let mut removed = 0;
    for family in children(&cache.join("checkpoint-store"))? {
        if family.extension().is_some_and(|ext| ext == "lease")
            || !fs::symlink_metadata(&family).is_ok_and(|info| info.is_dir())
            || !eligible(&family)
        {
            continue;
        }
        removed += usize::from(evict_store(&family, &eligible)?);
    }
    Ok(removed)
}

pub(super) fn evict_store(family: &Path, eligible: impl FnOnce(&Path) -> bool) -> Result<bool> {
    let lease = with_suffix(family, ".lease");
    if let Some(_lease) = FamilyLease::try_exclusive(&lease)?
        && !fs::metadata(family.join(HEAP)).is_ok_and(|info| info.nlink() > 1)
        && eligible(family)
    {
        return remove(family);
    }
    Ok(false)
}

fn with_suffix(path: &Path, suffix: &str) -> PathBuf {
    let mut name = path.as_os_str().to_os_string();
    name.push(suffix);
    PathBuf::from(name)
}

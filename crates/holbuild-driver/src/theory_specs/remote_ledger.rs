use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use holbuild_core::{CacheClient, RecordLock};

use crate::files::{remove_if_present, write_atomic};

const LIFETIME_SECS: u64 = 12 * 60 * 60;
const MAX_ENTRIES: usize = 100_000;
const HEADER: &str = "#started ";

#[derive(Clone, Copy)]
pub(super) enum Kind {
    Theory,
    Blob,
}

impl Kind {
    fn entry(self, digest: &str) -> String {
        let name = match self {
            Self::Theory => "theory",
            Self::Blob => "blob",
        };
        format!("{name} {digest}")
    }
}

pub(crate) struct Ledger {
    path: PathBuf,
    input: String,
    used: Mutex<BTreeSet<String>>,
    learned: Mutex<BTreeSet<String>>,
}

impl Ledger {
    pub(crate) fn read(cache_root: &Path, cache: &CacheClient) -> Self {
        let path = cache_root.join("remote-ledger").join(cache.endpoint_key());
        let (_, input) = read(&path);
        Self {
            path,
            input,
            used: Mutex::default(),
            learned: Mutex::default(),
        }
    }

    pub(super) fn knows(&self, kind: Kind, digest: &str) -> bool {
        let item = kind.entry(digest);
        let known = contains(&self.input, &item);
        if known {
            self.used.lock().expect("used ledger entries").insert(item);
        }
        known
    }

    pub(super) fn learn(&self, kind: Kind, digest: &str) {
        self.learned
            .lock()
            .expect("learned ledger entries")
            .insert(kind.entry(digest));
    }

    pub(crate) fn record(&self) {
        let learned = self.learned.lock().expect("learned ledger entries");
        if !learned.is_empty()
            && let Err(error) = self.merge(&learned)
        {
            eprintln!(
                "holbuild: warning: could not record the remote ledger {}: {error}",
                self.path.display()
            );
        }
    }

    pub(crate) fn forget(&self) {
        let remove = || {
            let _lock = RecordLock::exclusive(&self.path.with_extension("lock"))?;
            remove_if_present(&self.path)
        };
        if let Err(error) = remove() {
            eprintln!(
                "holbuild: warning: could not forget the remote ledger {}: {error}",
                self.path.display()
            );
        }
    }

    fn merge(&self, learned: &BTreeSet<String>) -> io::Result<()> {
        fs::create_dir_all(self.path.parent().expect("the ledger has a parent"))?;
        let _lock = RecordLock::exclusive(&self.path.with_extension("lock"))?;
        let (started, current) = read(&self.path);
        let mut entries: BTreeSet<_> = current
            .split('\n')
            .skip(1)
            .filter(|line| !line.is_empty() && !line.starts_with(HEADER))
            .chain(learned.iter().map(String::as_str))
            .collect();
        if entries.len() > MAX_ENTRIES {
            let used = self.used.lock().expect("used ledger entries");
            entries.retain(|entry| used.contains(*entry) || learned.contains(*entry));
        }
        let mut text = format!("{HEADER}{started}\n");
        for entry in entries {
            text.push_str(entry);
            text.push('\n');
        }
        write_atomic(&self.path, &text)
    }
}

fn read(path: &Path) -> (u64, String) {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs();
    let text = fs::read_to_string(path).unwrap_or_default();
    if let Some(started) = text
        .lines()
        .next()
        .and_then(|line| line.strip_prefix(HEADER))
        .and_then(|time| time.parse::<u64>().ok())
        && now
            .checked_sub(started)
            .is_some_and(|age| age < LIFETIME_SECS)
    {
        (started, text)
    } else {
        (now, String::new())
    }
}

fn contains(text: &str, item: &str) -> bool {
    let bytes = text.as_bytes();
    let (mut lo, mut hi) = (0, bytes.len());
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let start = bytes[lo..mid]
            .iter()
            .rposition(|&b| b == b'\n')
            .map_or(lo, |index| lo + index + 1);
        let end = bytes[start..hi]
            .iter()
            .position(|&b| b == b'\n')
            .map_or(hi, |index| start + index);
        match item.as_bytes().cmp(&bytes[start..end]) {
            std::cmp::Ordering::Less => hi = start,
            std::cmp::Ordering::Equal => return true,
            std::cmp::Ordering::Greater => lo = end.saturating_add(1),
        }
    }
    false
}

#[cfg(test)]
mod invalidation_test;

use std::collections::{BTreeMap, BTreeSet};
use std::fs::{self, File, FileTimes, OpenOptions};
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::SystemTime;

use anyhow::{Context, Result, bail};
use holbuild_core::{RecordLock, file_sha256};
use tempfile::{NamedTempFile, TempPath};

use crate::files::{copy_atomic, read_optional, remove_if_present, write_atomic};
use crate::kv;
use crate::theory_manifest::TheoryManifest;

const MANIFEST_ESTIMATE: u64 = 1 << 20;
static MUTATING_MANIFEST: Mutex<()> = Mutex::new(());
static PENDING_GROWTH: Mutex<BTreeMap<PathBuf, u64>> = Mutex::new(BTreeMap::new());
static MUTATION_ID: AtomicU64 = AtomicU64::new(0);

pub(crate) struct FileCache<'a> {
    pub(crate) root: &'a Path,
}

pub(crate) struct CacheEntry {
    pub(crate) key: String,
    pub(crate) text: String,
    pub(crate) blobs: BTreeSet<String>,
}

impl CacheEntry {
    pub(crate) fn theory(key: String, text: String) -> Result<Self> {
        require_digest(&key)?;
        let manifest = TheoryManifest::parse(&text, &key)?;
        let blobs = manifest.blobs.into_values().collect();
        Ok(Self { key, text, blobs })
    }
}

impl FileCache<'_> {
    pub(crate) fn action(&self, key: &str) -> PathBuf {
        self.root.join("actions").join(key)
    }

    pub(crate) fn blob(&self, digest: &str) -> PathBuf {
        self.root.join("blobs").join(digest)
    }

    fn journal(&self) -> PathBuf {
        self.root.join("locks/gc-growth.journal")
    }

    pub(crate) fn publish_blob(&self, digest: &str, source: &Path) -> Result<()> {
        require_digest(digest)?;
        let dest = self.blob(digest);
        if file_sha256(&dest).is_ok_and(|hash| hash == digest) {
            match touch(&dest) {
                Ok(()) => return Ok(()),
                Err(error) if error.kind() == io::ErrorKind::NotFound => {}
                Err(error) => return Err(error.into()),
            }
        }
        let parent = self.root.join("blobs");
        fs::create_dir_all(&parent)?;
        let mut file = NamedTempFile::new_in(&parent)?;
        io::copy(
            &mut File::open(source)
                .with_context(|| format!("source cache blob missing: {digest}"))?,
            file.as_file_mut(),
        )?;
        if file_sha256(file.path())? != digest {
            bail!("source cache blob corrupt: {digest} (local blob SHA256 mismatch)");
        }
        self.publish_verified_blob(digest, file.into_temp_path())
    }

    pub(crate) fn publish_verified_blob(&self, digest: &str, file: TempPath) -> Result<()> {
        let dest = self.blob(digest);
        let _threads = MUTATING_MANIFEST.lock().expect("cache mutation lock");
        let _commit = RecordLock::shared(&self.locks()?.join("commit.lock"))?;
        if file_sha256(&dest).is_ok_and(|hash| hash == digest) {
            return Ok(touch(&dest)?);
        }
        let size = fs::metadata(&file)?.len();
        file.persist(&dest)?;
        self.note_growth(size);
        Ok(())
    }

    pub(crate) fn put(&self, entry: &CacheEntry) -> Result<()> {
        self.put_if(entry, || true).map(|_| ())
    }

    pub(crate) fn put_if(&self, entry: &CacheEntry, active: impl FnOnce() -> bool) -> Result<bool> {
        self.with_action_lock(&entry.key, |locks| {
            if !active() {
                return Ok(false);
            }
            self.commit(locks, entry, None, BTreeMap::new())?;
            Ok(true)
        })
    }

    pub(crate) fn publish_theory(
        &self,
        entry: &CacheEntry,
        subject: &str,
        sources: BTreeMap<String, &Path>,
    ) -> Result<()> {
        self.with_action_lock(&entry.key, |locks| {
            self.commit(locks, entry, Some(subject), sources)
        })
    }

    pub(crate) fn drop_if_unchanged(&self, key: &str, old: &str) -> Result<bool> {
        self.with_action_lock(key, |locks| {
            let _manifest = RecordLock::exclusive(&locks.join("manifests.lock"))?;
            let path = self.action(key).join("manifest");
            if read_optional(&path)?.as_deref() != Some(old) {
                return Ok(false);
            }
            self.bump_generation()?;
            fs::remove_file(path)?;
            Ok(true)
        })
    }

    fn with_action_lock<T>(&self, key: &str, body: impl FnOnce(&Path) -> Result<T>) -> Result<T> {
        let _threads = MUTATING_MANIFEST.lock().expect("cache mutation lock");
        let locks = self.locks()?;
        let action = locks.join(&key[..2]).join(format!("{key}.lock"));
        fs::create_dir_all(action.parent().expect("action lock shard"))?;
        let _action = loop {
            let lock = RecordLock::exclusive(&action)?;
            if lock.at_path(&action) {
                break lock;
            }
        };
        body(&locks)
    }

    fn commit(
        &self,
        locks: &Path,
        entry: &CacheEntry,
        subject: Option<&str>,
        sources: BTreeMap<String, &Path>,
    ) -> Result<()> {
        let _commit = RecordLock::shared(&locks.join("commit.lock"))?;
        let _manifest = RecordLock::exclusive(&locks.join("manifests.lock"))?;
        for (digest, source) in sources {
            let blob = self.blob(&digest);
            if !blob.is_file() {
                copy_atomic(source, &blob)?;
                self.note_growth(fs::metadata(blob)?.len());
            }
        }
        self.commit_locked(entry, subject)
    }

    fn commit_locked(&self, entry: &CacheEntry, subject: Option<&str>) -> Result<()> {
        let path = self.action(&entry.key).join("manifest");
        let resident = read_optional(&path)?;
        if let Some(resident) = resident.as_deref() {
            if resident == entry.text {
                self.touch_entry(entry, &path);
                return Ok(());
            }
            if let Ok(existing) = TheoryManifest::parse(resident, &entry.key)
                && !replaceable(&entry.key, &entry.text, resident)
                && existing
                    .blobs
                    .values()
                    .all(|digest| file_sha256(&self.blob(digest)).is_ok_and(|hash| hash == *digest))
            {
                return report_conflict(entry, subject, &path, &existing);
            }
        }
        for blob in &entry.blobs {
            touch(&self.blob(blob))
                .with_context(|| format!("source cache blob missing: {blob}"))?;
        }
        if resident.is_some() {
            self.bump_generation()?;
        }
        write_atomic(&path, &entry.text)?;
        self.note_growth(MANIFEST_ESTIMATE);
        Ok(())
    }

    fn locks(&self) -> io::Result<PathBuf> {
        let dir = self.root.join("action-locks");
        fs::create_dir_all(&dir)?;
        Ok(dir)
    }

    pub(crate) fn mutate<T>(&self, body: impl FnOnce() -> Result<T>) -> Result<T> {
        let _threads = MUTATING_MANIFEST.lock().expect("manifest lock");
        let _lock = RecordLock::exclusive(&self.locks()?.join("manifests.lock"))?;
        let result = body()?;
        if let Some(path) = std::env::var_os("HOLBUILD_TEST_MANIFEST_MUTATED_GATE") {
            fs::read(path)?;
        }
        Ok(result)
    }

    pub(crate) fn blob_inventory_time(&self) -> Result<SystemTime> {
        let _threads = MUTATING_MANIFEST.lock().expect("cache mutation lock");
        let _commit = RecordLock::exclusive(&self.locks()?.join("commit.lock"))?;
        let dir = self.root.join("blobs");
        match touch(&dir) {
            Ok(()) => Ok(fs::metadata(dir)?.modified()?),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(SystemTime::UNIX_EPOCH),
            Err(error) => Err(error.into()),
        }
    }

    pub(crate) fn evict_blob(&self, body: impl FnOnce() -> Result<bool>) -> Result<bool> {
        let _threads = MUTATING_MANIFEST.lock().expect("cache mutation lock");
        let Some(_commit) = RecordLock::try_exclusive(&self.locks()?.join("commit.lock"))? else {
            return Ok(false);
        };
        body()
    }

    pub(crate) fn bump_generation(&self) -> io::Result<()> {
        let id = MUTATION_ID.fetch_add(1, Ordering::Relaxed);
        let path = self.root.join("action-locks/manifests.generation");
        let token = format!("{} {:?} {id}\n", std::process::id(), SystemTime::now());
        if write_atomic(&path, &token).is_err() {
            remove_if_present(&path)?;
        }
        Ok(())
    }

    fn touch_entry(&self, entry: &CacheEntry, manifest: &Path) {
        for blob in &entry.blobs {
            touch(&self.blob(blob)).ok();
        }
        touch(manifest).ok();
    }

    fn note_growth(&self, bytes: u64) {
        let mut growth = PENDING_GROWTH.lock().expect("cache growth lock");
        let total = growth.entry(self.root.to_path_buf()).or_default();
        *total = total.saturating_add(bytes);
    }

    pub(crate) fn growth(&self) -> u64 {
        let pending = PENDING_GROWTH.lock().expect("cache growth lock");
        fs::read_to_string(self.journal())
            .unwrap_or_default()
            .lines()
            .filter_map(|line| line.parse::<u64>().ok())
            .fold(
                pending.get(self.root).copied().unwrap_or_default(),
                u64::saturating_add,
            )
    }

    pub(crate) fn reset_growth(&self) {
        PENDING_GROWTH
            .lock()
            .expect("cache growth lock")
            .remove(self.root);
        fs::write(self.journal(), "0\n").ok();
    }

    pub(crate) fn flush_growth(&self) -> io::Result<()> {
        let bytes = PENDING_GROWTH
            .lock()
            .expect("cache growth lock")
            .remove(self.root);
        if let Some(bytes) = bytes.filter(|bytes| *bytes != 0) {
            fs::create_dir_all(self.root.join("locks"))?;
            OpenOptions::new()
                .create(true)
                .append(true)
                .open(self.journal())?
                .write_all(format!("{bytes}\n").as_bytes())?;
        }
        Ok(())
    }
}

pub(crate) fn replaceable(key: &str, incoming: &str, resident: &str) -> bool {
    if retired(key, resident) {
        return true;
    }
    let (Ok(left), Ok(right)) = (
        TheoryManifest::parse(incoming, key),
        TheoryManifest::parse(resident, key),
    ) else {
        return false;
    };
    left.metadata.proof_timeout.unwrap_or(f64::INFINITY)
        < right.metadata.proof_timeout.unwrap_or(f64::INFINITY)
        && equal_without_dat(left, right)
}

pub(crate) fn retired(key: &str, text: &str) -> bool {
    kv::find(text, "input_key") == Some(key)
        && kv::find(text, "kind") == Some("theory")
        && (text.starts_with("holbuild-cache-action-v3\n")
            || (text.starts_with("holbuild-cache-action-v4\n")
                && (kv::find(text, "proof-timeout").is_none()
                    || text
                        .lines()
                        .any(|line| line.starts_with("blob sml-template ")))))
}

fn report_conflict(
    incoming: &CacheEntry,
    subject: Option<&str>,
    path: &Path,
    resident: &TheoryManifest,
) -> Result<()> {
    let next = TheoryManifest::parse(&incoming.text, &incoming.key)?;
    if next.blobs == resident.blobs
        && next.metadata.parents == resident.metadata.parents
        && next.metadata.mldeps == resident.metadata.mldeps
    {
        return Ok(touch(path)?);
    }
    let Some(subject) = subject else {
        bail!(
            "destination cache action conflict: {} (existing manifest differs)",
            incoming.key
        );
    };
    eprintln!(
        "holbuild: warning: cache entry already exists with different outputs for {subject}: {}\n  existing cache entry: {}\n  existing outputs: {}\n  new outputs: {}",
        incoming.key,
        path.display(),
        resident.output_summary(),
        next.output_summary(),
    );
    Ok(())
}

fn equal_without_dat(mut left: TheoryManifest, mut right: TheoryManifest) -> bool {
    left.blobs.remove("dat");
    right.blobs.remove("dat");
    left.blobs == right.blobs
        && left.metadata.parents == right.metadata.parents
        && left.metadata.mldeps == right.metadata.mldeps
}

pub(crate) fn blob_refs(text: &str) -> impl Iterator<Item = &str> {
    text.lines().filter_map(|line| {
        if let Some(old) = line.strip_prefix("blob=") {
            return old.split_ascii_whitespace().next();
        }
        let mut parts = line.split_ascii_whitespace();
        (parts.next() == Some("blob"))
            .then(|| parts.nth(1))
            .flatten()
    })
}

pub(crate) fn require_digest(value: &str) -> Result<()> {
    if value.len() != 64
        || !value
            .bytes()
            .all(|byte| matches!(byte, b'0'..=b'9' | b'a'..=b'f'))
    {
        bail!("invalid SHA256: {value}");
    }
    Ok(())
}

pub(crate) fn touch(path: &Path) -> io::Result<()> {
    File::open(path)?.set_times(FileTimes::new().set_modified(SystemTime::now()))
}

#[cfg(test)]
mod tests {
    use std::fs;
    use std::os::unix::fs::MetadataExt as _;

    use holbuild_core::sha256_hex;

    use super::{CacheEntry, FileCache, MANIFEST_ESTIMATE, read_optional};

    fn theory_entry(key: &str, hash: &str, timeout: &str) -> CacheEntry {
        CacheEntry::theory(
            key.to_owned(),
            format!(
                "holbuild-cache-action-v4\ninput_key={key}\nkind=theory\nproof-timeout={timeout}\nload-metadata-v1\nblob sig {hash}\nblob sml {hash}\nblob dat {hash}\n"
            ),
        )
        .unwrap()
    }

    #[test]
    fn growth_counts_new_content_and_flushes_once_per_command() {
        let scratch = tempfile::tempdir().unwrap();
        let root = scratch.path();
        let cache = FileCache { root };
        let source = root.join("output");
        let content = "twelve bytes";
        let hash = sha256_hex(content);
        fs::write(&source, content).unwrap();
        let key = sha256_hex("action");
        let entry = theory_entry(&key, &hash, "none");
        for _ in 0..2 {
            cache.publish_blob(&hash, &source).unwrap();
            cache.put(&entry).unwrap();
        }
        let expected = 12 + MANIFEST_ESTIMATE;
        assert_eq!(cache.growth(), expected);
        assert!(!cache.journal().exists());
        cache.flush_growth().unwrap();
        assert_eq!(cache.growth(), expected);
        assert_eq!(
            fs::read_to_string(cache.journal()).unwrap(),
            format!("{expected}\n")
        );
        cache.reset_growth();
        assert_eq!(cache.growth(), 0);
    }

    #[test]
    fn manifest_generation_changes_only_when_an_existing_entry_changes() {
        let scratch = tempfile::tempdir().unwrap();
        let cache = FileCache {
            root: scratch.path(),
        };
        let contents = "one proof result";
        let hash = sha256_hex(contents);
        let source = scratch.path().join("output");
        fs::write(&source, contents).unwrap();
        cache.publish_blob(&hash, &source).unwrap();
        let key = sha256_hex("action");
        let weak = theory_entry(&key, &hash, "none");
        let strong = theory_entry(&key, &hash, "2.5");
        let generation =
            || read_optional(&scratch.path().join("action-locks/manifests.generation")).unwrap();
        let manifest = || fs::read_to_string(cache.action(&key).join("manifest")).unwrap();
        cache.put(&weak).unwrap();
        assert!(generation().is_none());
        cache.put(&strong).unwrap();
        let changed = generation();
        assert!(changed.is_some());
        cache.put(&weak).unwrap();
        assert_eq!(manifest(), strong.text);
        assert_eq!(generation(), changed);
        cache.drop_if_unchanged(&key, &weak.text).unwrap();
        assert_eq!(generation(), changed);
        cache.drop_if_unchanged(&key, &strong.text).unwrap();
        assert_ne!(generation(), changed);
    }

    #[test]
    fn a_verified_download_replaces_a_corrupt_blob_without_copying() {
        let scratch = tempfile::tempdir().unwrap();
        let cache = FileCache {
            root: scratch.path(),
        };
        let contents = "verified output";
        let hash = sha256_hex(contents);
        let target = cache.blob(&hash);
        let dir = target.parent().unwrap();
        fs::create_dir(dir).unwrap();
        fs::write(&target, "corruption").unwrap();
        let download = tempfile::NamedTempFile::new_in(dir)
            .unwrap()
            .into_temp_path();
        fs::write(&download, contents).unwrap();
        let inode = fs::metadata(&download).unwrap().ino();
        cache.publish_verified_blob(&hash, download).unwrap();
        assert_eq!(fs::read_to_string(&target).unwrap(), contents);
        assert_eq!(fs::metadata(target).unwrap().ino(), inode);
    }

    #[test]
    fn resident_contract_keeps_the_stronger_timeout_and_rejects_conflicting_outputs() {
        let temp = tempfile::tempdir().unwrap();
        let cache = FileCache { root: temp.path() };
        let source = temp.path().join("blob");
        let bytes = b"theory output\n";
        fs::write(&source, bytes).unwrap();
        let hash = sha256_hex(bytes);
        cache.publish_blob(&hash, &source).unwrap();
        let key = sha256_hex("theory action");
        let path = cache.action(&key).join("manifest");
        let weak = theory_entry(&key, &hash, "none");
        let strong = theory_entry(&key, &hash, "2.5");
        let strongest = theory_entry(&key, &hash, "1.0");
        for (incoming, expected) in [
            (&weak, &weak),
            (&strong, &strong),
            (&weak, &strong),
            (&strongest, &strongest),
            (&strong, &strongest),
            (&strongest, &strongest),
        ] {
            cache.put(incoming).unwrap();
            assert_eq!(fs::read_to_string(&path).unwrap(), expected.text);
        }
        let other = b"different theory data\n";
        fs::write(&source, other).unwrap();
        let other_hash = sha256_hex(other);
        cache.publish_blob(&other_hash, &source).unwrap();
        let replace_dat = |entry: &CacheEntry| {
            CacheEntry::theory(
                key.clone(),
                entry.text.replace(
                    &format!("blob dat {hash}"),
                    &format!("blob dat {other_hash}"),
                ),
            )
            .unwrap()
        };
        assert!(cache.put(&replace_dat(&weak)).is_err());
        assert_eq!(fs::read_to_string(&path).unwrap(), strongest.text);
        fs::write(&path, replace_dat(&weak).text).unwrap();
        cache.put(&strong).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), strong.text);
        let other_parent = weak.text.replace(
            "load-metadata-v1\n",
            "load-metadata-v1\nparent OtherTheory\n",
        );
        assert!(
            cache
                .put(&CacheEntry::theory(key, other_parent).unwrap())
                .is_err()
        );
        assert_eq!(fs::read_to_string(&path).unwrap(), strong.text);
    }

    #[test]
    fn malformed_incoming_manifests_are_rejected_before_publication() {
        let key = sha256_hex("theory action");
        let hash = sha256_hex("valid bytes");
        let entry = theory_entry(&key, &hash, "none");
        for proof_timeout in ["", "0", "~1", "-1", "nan", "inf", "1e999", "2.5junk"] {
            let text = entry.text.replace(
                "proof-timeout=none",
                &format!("proof-timeout={proof_timeout}"),
            );
            assert!(CacheEntry::theory(key.clone(), text).is_err());
        }
        for (old, bad) in [
            ("kind=theory", "kind=library"),
            ("holbuild-cache-action-v4", "holbuild-cache-action-v99"),
            ("load-metadata-v1", "unknown-field=true"),
            (
                "proof-timeout=none",
                "proof-timeout=none\nproof-timeout=2.5",
            ),
            ("input_key=", "not_input_key="),
        ] {
            assert!(CacheEntry::theory(key.clone(), entry.text.replace(old, bad)).is_err());
        }
        let dat = format!("blob dat {hash}");
        for bad in ["blob dat invalid", ""] {
            assert!(CacheEntry::theory(key.clone(), entry.text.replace(&dat, bad)).is_err());
        }
    }

    #[test]
    fn unverified_sources_and_missing_blobs_leave_the_resident_action_intact() {
        let temp = tempfile::tempdir().unwrap();
        let cache = FileCache { root: temp.path() };
        let source = temp.path().join("blob");
        let bytes = b"original payload";
        fs::write(&source, bytes).unwrap();
        let hash = sha256_hex(bytes);
        cache.publish_blob(&hash, &source).unwrap();
        let key = sha256_hex("theory action");
        let resident = theory_entry(&key, &hash, "none");
        cache.put(&resident).unwrap();
        let missing = sha256_hex("missing payload");
        let strong = theory_entry(&key, &hash, "1.0");
        let text = strong
            .text
            .replace(&format!("blob dat {hash}"), &format!("blob dat {missing}"));
        let incoming = CacheEntry::theory(key.clone(), text).unwrap();
        assert!(cache.publish_blob(&missing, &source).is_err());
        assert!(!cache.blob(&missing).exists());
        assert!(cache.put(&incoming).is_err());
        assert_eq!(
            fs::read_to_string(cache.action(&key).join("manifest")).unwrap(),
            resident.text
        );
    }
}

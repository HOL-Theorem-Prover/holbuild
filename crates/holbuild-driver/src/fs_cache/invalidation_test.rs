use std::collections::BTreeSet;
use std::fs;
use std::os::unix::fs::MetadataExt as _;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use holbuild_core::RecordLock;

use super::{CacheEntry, FileCache};

const CACHE_ENV: &str = "HOLBUILD_INVALIDATION_TEST_CACHE";
const KEY: &str = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const REJECTED: &str = "rejected\n";

#[test]
fn invalidation_waits_for_replacement_publish_lock() {
    if !Path::new("/proc/self/fd").is_dir() {
        return;
    }
    let scratch = tempfile::tempdir().unwrap();
    let cache = FileCache {
        root: scratch.path(),
    };
    let manifest = cache.action(KEY).join("manifest");
    fs::create_dir_all(manifest.parent().unwrap()).unwrap();
    fs::write(&manifest, REJECTED).unwrap();

    let lock = cache
        .root
        .join("action-locks/aa")
        .join(format!("{KEY}.lock"));
    fs::create_dir_all(lock.parent().unwrap()).unwrap();
    let original = RecordLock::exclusive(&lock).unwrap();
    let mut invalidator = Invalidator(
        Command::new(std::env::current_exe().unwrap())
            .args([
                "--exact",
                "fs_cache::invalidation_test::invalidate_test_manifest",
            ])
            .env(CACHE_ENV, cache.root)
            .stdout(Stdio::null())
            .spawn()
            .unwrap(),
    );
    invalidator.wait_for_inode(&lock);
    assert_eq!(fs::read_to_string(&manifest).unwrap(), REJECTED);

    fs::remove_file(&lock).unwrap();
    let replacement = RecordLock::exclusive(&lock).unwrap();
    drop(original);
    invalidator.wait_for_inode(&lock);
    assert_eq!(fs::read_to_string(&manifest).unwrap(), REJECTED);

    drop(replacement);
    assert!(invalidator.0.wait().unwrap().success());
    assert!(!manifest.exists());
    assert!(lock.exists());
}

#[test]
fn invalidate_test_manifest() {
    let Some(root) = std::env::var_os(CACHE_ENV) else {
        return;
    };
    let cache = FileCache {
        root: Path::new(&root),
    };
    let entry = CacheEntry {
        key: KEY.to_owned(),
        text: REJECTED.to_owned(),
        blobs: BTreeSet::new(),
    };
    cache.drop_if_unchanged(&entry).unwrap();
}

struct Invalidator(Child);

impl Invalidator {
    fn wait_for_inode(&mut self, lock: &Path) {
        let inode = lock.metadata().unwrap();
        let directory = format!("/proc/{}/fd", self.0.id());
        let deadline = Instant::now() + Duration::from_secs(30);
        loop {
            let opened = fs::read_dir(&directory).is_ok_and(|files| {
                files.flatten().any(|entry| {
                    entry
                        .path()
                        .metadata()
                        .is_ok_and(|other| (other.dev(), other.ino()) == (inode.dev(), inode.ino()))
                })
            });
            if opened {
                return;
            }
            assert!(
                self.0.try_wait().unwrap().is_none(),
                "invalidator never waited on the lock"
            );
            assert!(
                Instant::now() < deadline,
                "timed out waiting for the invalidator"
            );
            thread::sleep(Duration::from_millis(10));
        }
    }
}

impl Drop for Invalidator {
    fn drop(&mut self) {
        self.0.kill().ok();
        self.0.wait().ok();
    }
}

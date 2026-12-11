#![cfg(target_os = "linux")]

use std::env;
use std::fs;
use std::io::{self, Read as _, Write as _};
use std::os::unix::fs::MetadataExt as _;
use std::path::Path;
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use holbuild_core::FamilyLease;
use rustix::process::{Pid, Signal, WaitOptions, kill_process, waitpid};

const DIRECTORY: &str = "HOLBUILD_LEASE_TEST_DIRECTORY";

#[test]
fn shared_lease_waiter() {
    let Some(directory) = env::var_os(DIRECTORY) else {
        return;
    };
    let root = Path::new(&directory);
    let held = FamilyLease::shared(&root.join("heap.lease")).unwrap();
    let second = FamilyLease::shared(&root.join("heap.lease")).unwrap();
    drop(held);
    fs::copy(root.join("heap/blob"), root.join("placed")).unwrap();
    io::stdin().read_exact(&mut [0]).unwrap();
    drop(second);
}

#[test]
fn waiter_locks_the_replacement_lease_before_placing_data() {
    if !Path::new("/proc/self/fd").is_dir() {
        return;
    }
    let directory = tempfile::tempdir().unwrap();
    let root = directory.path();
    let name = root.join("heap.lease");
    let placed = root.join("placed");
    let family = root.join("heap");
    fs::create_dir(&family).unwrap();
    fs::write(family.join("blob"), b"heap").unwrap();

    let original = FamilyLease::try_exclusive(&name).unwrap().unwrap();
    let waiter = Command::new(env::current_exe().unwrap())
        .args(["--exact", "shared_lease_waiter"])
        .env(DIRECTORY, root)
        .stdin(Stdio::piped())
        .spawn()
        .unwrap();
    let mut waiter = Waiter(waiter);
    wait_until(|| has_open_inode(&waiter.0, &name));
    let pid = Pid::from_child(&waiter.0);
    kill_process(pid, Signal::STOP).unwrap();
    let (_, status) = waitpid(Some(pid), WaitOptions::UNTRACED).unwrap().unwrap();
    assert!(status.stopped());

    drop(original);
    let evictor = FamilyLease::try_exclusive(&name).unwrap().unwrap();
    fs::remove_file(&name).unwrap();
    drop(evictor);
    let replacement = FamilyLease::try_exclusive(&name).unwrap().unwrap();
    kill_process(pid, Signal::CONT).unwrap();
    wait_until(|| placed.exists() || has_open_inode(&waiter.0, &name));
    assert!(!placed.exists(), "waiter acquired the unlinked lease inode");
    assert!(FamilyLease::try_exclusive(&name).unwrap().is_none());

    drop(replacement);
    wait_until(|| placed.exists());
    assert_eq!(fs::read(&placed).unwrap(), b"heap");
    assert!(FamilyLease::try_exclusive(&name).unwrap().is_none());
    waiter.0.stdin.as_mut().unwrap().write_all(b"\n").unwrap();
    assert!(waiter.0.wait().unwrap().success());

    let evictor = FamilyLease::try_exclusive(&name).unwrap().unwrap();
    fs::remove_dir_all(&family).unwrap();
    fs::remove_file(&name).unwrap();
    drop(evictor);
    assert!(!family.exists() && !name.exists());
}

struct Waiter(Child);

impl Drop for Waiter {
    fn drop(&mut self) {
        self.0.kill().ok();
        self.0.wait().ok();
    }
}

fn wait_until(ready: impl Fn() -> bool) {
    let deadline = Instant::now() + Duration::from_secs(30);
    while !ready() {
        assert!(
            Instant::now() < deadline,
            "timed out waiting for lease holder"
        );
        thread::sleep(Duration::from_millis(10));
    }
}

fn has_open_inode(child: &Child, path: &Path) -> bool {
    let target = path.metadata().unwrap();
    let Ok(files) = fs::read_dir(format!("/proc/{}/fd", child.id())) else {
        return false;
    };
    files.flatten().any(|entry| {
        entry
            .path()
            .metadata()
            .is_ok_and(|metadata| (target.dev(), target.ino()) == (metadata.dev(), metadata.ino()))
    })
}

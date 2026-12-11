use std::env;
use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use anyhow::{Context, Result, bail};
use holbuild_core::RecordLock;

use crate::files::remove_obsolete_lock_dir;
use crate::kv;

/// Held while a command modifies the project's `.holbuild` directory.
pub(crate) struct ProjectLock {
    lock: RecordLock,
    owner: PathBuf,
}

impl ProjectLock {
    pub(crate) fn acquire(holbuild_dir: &Path, command: &str) -> Result<Self> {
        if let Some(lock) = Self::try_acquire(holbuild_dir, command)? {
            return Ok(lock);
        }
        let path = holbuild_dir.join("locks/project.lock");
        let owner = fs::read_to_string(path.with_extension("lock.owner")).unwrap_or_default();
        bail!(
            "project is already being modified by another holbuild process\nlock: {}\nowner: {}",
            path.display(),
            owner_summary(&owner),
        );
    }

    pub(crate) fn try_acquire(holbuild_dir: &Path, command: &str) -> Result<Option<Self>> {
        let path = holbuild_dir.join("locks/project.lock");
        let owner = path.with_extension("lock.owner");
        fs::create_dir_all(holbuild_dir.join("locks"))?;
        remove_obsolete_lock_dir(&path, "project")?;
        let acquired = RecordLock::try_exclusive(&path).with_context(|| {
            format!(
                "could not acquire project lock for {command}: could not acquire lock: {}",
                path.display()
            )
        })?;
        let Some(lock) = acquired else {
            return Ok(None);
        };
        fs::write(&owner, owner_text(command)?)?;
        Ok(Some(Self { lock, owner }))
    }
}

impl Drop for ProjectLock {
    fn drop(&mut self) {
        fs::remove_file(&self.owner).ok();
        self.lock.unlock();
    }
}

pub(crate) fn owner_text(command: &str) -> Result<String> {
    let started = SystemTime::now().duration_since(UNIX_EPOCH)?;
    let read = |path: &str| {
        fs::read_to_string(path)
            .map_or_else(|_| "unknown".to_owned(), |text| text.trim().to_owned())
    };
    let pid_ns = fs::read_link("/proc/self/ns/pid")
        .map_or_else(|_| "unknown".to_owned(), |link| link.display().to_string());
    let starttime = fs::read_to_string("/proc/self/stat")
        .ok()
        .and_then(|stat| {
            Some(
                stat.rsplit_once(')')?
                    .1
                    .split_whitespace()
                    .nth(19)?
                    .to_owned(),
            )
        })
        .unwrap_or_else(|| "unknown".to_owned());
    Ok(kv::render(&[
        "holbuild-project-lock-v2".to_owned(),
        format!("command={command}"),
        format!("pid={}", std::process::id()),
        format!("pid_ns={pid_ns}"),
        format!("starttime={starttime}"),
        format!("boot_id={}", read("/proc/sys/kernel/random/boot_id")),
        format!("cwd={}", env::current_dir()?.display()),
        format!("host={}", read("/proc/sys/kernel/hostname")),
        format!(
            "started={}.{:03}",
            started.as_secs(),
            started.subsec_millis()
        ),
    ]))
}

pub(crate) fn owner_summary(text: &str) -> String {
    let field = |key| kv::find(text, key).unwrap_or("unknown");
    format!(
        "command={} pid={} cwd={}",
        field("command"),
        field("pid"),
        field("cwd")
    )
}

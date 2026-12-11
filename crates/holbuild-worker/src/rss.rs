use std::collections::{HashMap, HashSet};
use std::fs::{self, File, OpenOptions};
use std::io::{self, Write as _};
use std::os::unix::fs::{MetadataExt as _, OpenOptionsExt as _};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use holbuild_core::Canceller;
use rustix::fs::{Mode, OFlags, open, openat};
use rustix::process::{Pid, PidfdFlags, Signal, pidfd_open, pidfd_send_signal};

use super::lifecycle::Wake;

pub(super) struct Sampler {
    cap_mb: u64,
    wake: Arc<Wake>,
    readings: Arc<Mutex<Reading>>,
    done: Sender<()>,
    thread: Option<JoinHandle<()>>,
}

#[derive(Clone, Default)]
pub(super) struct Reading {
    pub(super) cap_mb: u64,
    pub(super) peak_mb: Option<u64>,
    pub(super) failure: Option<String>,
}

impl Sampler {
    pub(super) fn start(
        pid: Pid,
        cap_mb: u64,
        theory: String,
        cache: PathBuf,
        cancel: Canceller,
    ) -> io::Result<Self> {
        let (done, stop) = mpsc::channel();
        let readings = Arc::new(Mutex::new(Reading::default()));
        let sample = Arc::clone(&readings);
        let wake = Arc::new(Wake::new()?);
        let exceeded = Arc::clone(&wake);
        let thread = thread::spawn(move || {
            let cap = cap_mb.saturating_mul(1024);
            let mut monitor = Monitor {
                pid,
                cap,
                cache,
                theory,
                sample,
                cancel,
                exceeded,
            };
            while stop.recv_timeout(Duration::from_secs(1)) == Err(RecvTimeoutError::Timeout) {
                if monitor.take() {
                    break;
                }
            }
        });
        Ok(Self {
            cap_mb,
            wake,
            readings,
            done,
            thread: Some(thread),
        })
    }

    pub(super) fn reading(&self) -> Reading {
        Reading {
            cap_mb: self.cap_mb,
            ..self.readings.lock().expect("RSS reading").clone()
        }
    }

    pub(super) fn wake(&self) -> &Wake {
        &self.wake
    }
}

impl Drop for Sampler {
    fn drop(&mut self) {
        self.done.send(()).ok();
        if let Some(thread) = self.thread.take() {
            thread.join().ok();
        }
    }
}

struct Monitor {
    pid: Pid,
    cap: u64,
    cache: PathBuf,
    theory: String,
    sample: Arc<Mutex<Reading>>,
    cancel: Canceller,
    exceeded: Arc<Wake>,
}

impl Monitor {
    fn take(&mut self) -> bool {
        let tree = tree(self.pid);
        let samples = TreeSnapshot::read(&tree, self.cap);
        let Some(largest) = samples.largest else {
            return false;
        };
        let mut sample = self.sample.lock().expect("RSS reading");
        let peak = samples.total / 1024;
        sample.peak_mb = Some(sample.peak_mb.unwrap_or_default().max(peak));
        if samples.total <= self.cap {
            return false;
        }
        let failure = format!(
            "worker RssAnon cap exceeded: process_tree_anon_peak_mb={peak} largest_process comm={:?} pid={} anon_mb={} cap_mb={}",
            largest.name,
            largest.pid.as_raw_pid(),
            largest.kib / 1024,
            self.cap / 1024,
        );
        sample.failure = Some(failure.clone());
        drop(sample);
        self.exceeded.notify();
        self.terminate(&failure);
        true
    }

    fn terminate(&self, detail: &str) {
        let pids = tree(self.pid);
        let log = live_log(&self.cache, pids.keys().copied());
        let targets: Vec<_> = pids
            .keys()
            .copied()
            .filter(|pid| *pid != self.pid)
            .filter_map(|pid| {
                pidfd_open(pid, PidfdFlags::empty())
                    .ok()
                    .map(|fd| (pid, fd))
            })
            .collect();
        let still_attached = tree(self.pid);
        for (pid, fd) in targets {
            if still_attached.contains_key(&pid) {
                pidfd_send_signal(&fd, Signal::KILL).ok();
            }
        }
        self.cancel.cancel();
        eprintln!("{}: {detail}", self.theory);
        let result = if let Some(mut log) = log {
            writeln!(log, "\nholbuild: {detail}")
        } else {
            worker_log(
                &self.cache,
                &format!("holbuild: {}: {detail}\n", self.theory),
            )
        };
        if let Err(error) = result {
            eprintln!("could not append the action memory diagnostic: {error}");
        }
    }
}

#[derive(Clone, Copy)]
struct Creator {
    pid: Pid,
    thread: StringId,
}

#[derive(Clone, Copy)]
struct StringId(u32);

fn tree(root: Pid) -> HashMap<Pid, Option<Creator>> {
    let mut result = HashMap::from([(root, None)]);
    let mut pending = vec![root];
    while let Some(pid) = pending.pop() {
        for (thread, child) in children(pid) {
            if let std::collections::hash_map::Entry::Vacant(slot) = result.entry(child) {
                slot.insert(Some(Creator { pid, thread }));
                pending.push(child);
            }
        }
    }
    result
}

fn children(pid: Pid) -> Vec<(StringId, Pid)> {
    let task_path = format!("/proc/{}/task", pid.as_raw_pid());
    fs::read_dir(task_path)
        .into_iter()
        .flatten()
        .filter_map(Result::ok)
        .filter_map(|thread| {
            let id: u32 = thread.file_name().to_str()?.parse().ok()?;
            let children = fs::read_to_string(thread.path().join("children")).ok()?;
            Some(
                children
                    .split_ascii_whitespace()
                    .filter_map(|item| Some((StringId(id), Pid::from_raw(item.parse().ok()?)?)))
                    .collect::<Vec<_>>(),
            )
        })
        .flatten()
        .collect()
}

struct TreeSnapshot {
    total: u64,
    largest: Option<Process>,
}

struct Process {
    pid: Pid,
    name: String,
    kib: u64,
}

impl TreeSnapshot {
    fn read(tree: &HashMap<Pid, Option<Creator>>, cap: u64) -> Self {
        let first = Self::sum(tree.keys().filter_map(|pid| Process::read(*pid)));
        if first.total <= cap {
            return first;
        }
        Self::sum(tree.iter().filter_map(|(&pid, &creator)| {
            let prefork = before_exec(pid);
            if prefork && creator.is_some_and(Creator::blocked) {
                return None;
            }
            let mut sample = Process::read(pid)?;
            let rollup = format!("/proc/{}/smaps_rollup", pid.as_raw_pid());
            if let Ok(rollup) = fs::read_to_string(rollup)
                && let Some(pss) = stat_value(&rollup, "Pss_Anon:").and_then(kib)
            {
                sample.kib = pss;
            }
            (!prefork || before_exec(pid)).then_some(sample)
        }))
    }

    fn sum(readings: impl Iterator<Item = Process>) -> Self {
        let mut snapshot = Self {
            total: 0,
            largest: None,
        };
        for process in readings {
            snapshot.total = snapshot.total.saturating_add(process.kib);
            if snapshot
                .largest
                .as_ref()
                .is_none_or(|current| current.kib < process.kib)
            {
                snapshot.largest = Some(process);
            }
        }
        snapshot
    }
}

impl Process {
    fn read(pid: Pid) -> Option<Self> {
        let status = fs::read_to_string(format!("/proc/{}/status", pid.as_raw_pid())).ok()?;
        Some(Self {
            pid,
            name: stat_value(&status, "Name:")?.into(),
            kib: kib(stat_value(&status, "RssAnon:")?)?,
        })
    }
}

impl Creator {
    fn blocked(self) -> bool {
        let path = format!(
            "/proc/{}/task/{}/stat",
            self.pid.as_raw_pid(),
            self.thread.0
        );
        stat_field(&path, 0).is_some_and(|state| state == "D")
    }
}

fn before_exec(pid: Pid) -> bool {
    const PF_EXITING: u64 = 0x4;
    const PF_FORKNOEXEC: u64 = 0x40;
    stat_field(&format!("/proc/{}/stat", pid.as_raw_pid()), 6)
        .and_then(|flags| flags.parse::<u64>().ok())
        .is_some_and(|flags| flags & (PF_EXITING | PF_FORKNOEXEC) == PF_FORKNOEXEC)
}

fn stat_field(path: &str, index: usize) -> Option<String> {
    let text = fs::read_to_string(path).ok()?;
    Some(
        text.rsplit_once(')')?
            .1
            .split_ascii_whitespace()
            .nth(index)?
            .into(),
    )
}

fn stat_value<'a>(text: &'a str, field: &str) -> Option<&'a str> {
    text.lines()
        .find_map(|line| line.strip_prefix(field))
        .map(str::trim)
}

fn kib(value: &str) -> Option<u64> {
    value.split_ascii_whitespace().next()?.parse().ok()
}

pub(super) fn runs_hol(pid: Pid, cooperate: &Path) -> bool {
    let root = cooperate
        .canonicalize()
        .unwrap_or_else(|_| cooperate.into());
    let mut seen = HashSet::new();
    let mut pending: Vec<_> = children(pid).into_iter().map(|(_, pid)| pid).collect();
    while let Some(pid) = pending.pop() {
        if seen.insert(pid) {
            let desc = fs::read_dir(format!("/proc/{}/fd", pid.as_raw_pid()));
            if desc.into_iter().flatten().filter_map(Result::ok).any(|fd| {
                fs::read_link(fd.path()).is_ok_and(|path| {
                    path.parent() == Some(&root)
                        && path
                            .file_name()
                            .is_some_and(|name| name.as_encoded_bytes().starts_with(b"lease-"))
                })
            }) {
                return true;
            }
            pending.extend(children(pid).into_iter().map(|(_, pid)| pid));
        }
    }
    false
}

fn live_log(cache: &Path, mut pids: impl Iterator<Item = Pid>) -> Option<File> {
    let state = cache.canonicalize().ok()?.join("action/.holbuild");
    let run = state.join("run.log");
    let stages = state.join("stage");
    pids.find_map(|pid| {
        let fd = PathBuf::from(format!("/proc/{}/fd/1", pid.as_raw_pid()));
        let path = fs::read_link(&fd).ok()?;
        if path != run && !(path.starts_with(&stages) && path.ends_with("holbuild-build.log")) {
            return None;
        }
        let before = fd.metadata().ok()?;
        let file = OpenOptions::new()
            .append(true)
            .custom_flags(i32::try_from(OFlags::NONBLOCK.bits()).ok()?)
            .open(fd)
            .ok()?;
        let info = file.metadata().ok()?;
        (info.is_file()
            && info.nlink() == 1
            && (info.dev(), info.ino()) == (before.dev(), before.ino()))
            .then_some(file)
    })
}

fn worker_log(cache: &Path, detail: &str) -> io::Result<()> {
    let directory = cache.join("action-memory");
    match fs::create_dir(&directory) {
        Err(error) if error.kind() == io::ErrorKind::AlreadyExists => (),
        result => result?,
    }
    let dir = open(
        directory,
        OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC,
        Mode::empty(),
    )?;
    let file = openat(
        dir,
        "build.log",
        OFlags::WRONLY
            | OFlags::APPEND
            | OFlags::CREATE
            | OFlags::NOFOLLOW
            | OFlags::NONBLOCK
            | OFlags::CLOEXEC,
        Mode::RUSR | Mode::WUSR | Mode::RGRP | Mode::ROTH,
    )?;
    let mut file = File::from(file);
    let meta = file.metadata()?;
    if meta.is_file() && meta.nlink() == 1 {
        file.write_all(detail.as_bytes())?;
    }
    Ok(())
}

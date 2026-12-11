use std::fs;
use std::io;
use std::os::fd::OwnedFd;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use anyhow::{Result, anyhow};
use holbuild_core::{ActionResult, ChildSpec, Finished, Supervised};
use rustix::event::{PollFd, PollFlags};
use rustix::fs::inotify::{self, CreateFlags, WatchFlags};
use rustix::io::{Errno, read};
use rustix::process::{Pid, PidfdFlags, Signal, getsid, pidfd_open, pidfd_send_signal};
use tempfile::{NamedTempFile, TempDir};

use super::admission::Start;
use super::legacy::LegacyAction;
use super::lifecycle::{Drain, Wake, wait};
use super::rss::{Reading, Sampler};

const ANON_HEADROOM_MIB: u64 = 12288;
const LEASE_LOST_GRACE: Duration = Duration::from_secs(15);
pub(super) const DRAIN_GRACE: Duration = Duration::from_secs(8);
pub(super) const POST_RESULT: Duration = Duration::from_secs(120);

pub(super) struct Running {
    child: Option<Supervised>,
    pid: Pid,
    exited: OwnedFd,
    changes: OwnedFd,
    scratch: TempDir,
    sampler: Sampler,
    _legacy: Option<LegacyAction>,
    _pending_start: Option<NamedTempFile>,
}

impl Running {
    pub(super) fn launch(
        command: &ChildSpec,
        scratch: TempDir,
        heap: u64,
        theory: String,
        cache: PathBuf,
        start: Start<'_>,
        legacy: Option<LegacyAction>,
    ) -> Result<Self> {
        let changes = inotify::init(CreateFlags::CLOEXEC | CreateFlags::NONBLOCK)?;
        inotify::add_watch(
            &changes,
            scratch.path(),
            WatchFlags::CLOSE_WRITE | WatchFlags::MOVED_TO,
        )?;
        let child = Supervised::spawn_observed(command, scratch.path())?;
        let pid = child.pid();
        let init = (|| {
            let exited = pidfd_open(pid, PidfdFlags::empty())?;
            let pending = start.track(pid)?;
            let sampler = Sampler::start(
                pid,
                heap.saturating_add(ANON_HEADROOM_MIB),
                theory,
                cache,
                child.canceller(),
            )?;
            Ok::<_, anyhow::Error>((exited, pending, sampler))
        })();
        let (exited, pending, sampler) = match init {
            Ok(values) => values,
            Err(error) => {
                child.canceller().cancel();
                child.wait().ok();
                return Err(error);
            }
        };
        Ok(Self {
            child: Some(child),
            pid,
            exited,
            changes,
            scratch,
            sampler,
            _legacy: legacy,
            _pending_start: pending,
        })
    }

    pub(super) fn result(&self) -> Result<Option<ActionResult>> {
        match self.read("result")? {
            Some(text) if !text.is_empty() => Ok(Some(text.parse().map_err(anyhow::Error::msg)?)),
            _ => Ok(None),
        }
    }

    pub(super) fn outlined(&self) -> bool {
        self.scratch.path().join("result.outline").is_file()
    }

    pub(super) fn published(&self) -> Result<Option<bool>> {
        Ok(self
            .read("result.published")?
            .map(|text| text.trim() == "ok"))
    }

    pub(super) fn memory(&self) -> Reading {
        self.sampler.reading()
    }

    pub(super) fn driver(&self) -> Option<Pid> {
        self.read("child-pid")
            .ok()
            .flatten()
            .and_then(|text| Pid::from_raw(text.parse().ok()?))
            .filter(|&pid| getsid(Some(pid)).ok() == Some(self.pid))
    }

    pub(super) fn changed(&self, others: &mut [PollFd<'_>], delay: Duration) -> io::Result<()> {
        let mut fds = Vec::with_capacity(3 + others.len());
        fds.extend([
            PollFd::new(&self.changes, PollFlags::IN),
            self.exit_fd(),
            self.sampler.wake().poll_fd(),
        ]);
        fds.extend(others.iter().cloned());
        wait(&mut fds, delay)?;
        if !fds[0].revents().is_empty() {
            let mut buffer = [0_u8; 4096];
            loop {
                match read(&self.changes, &mut buffer) {
                    Ok(0) | Err(Errno::AGAIN) => break,
                    Ok(_) | Err(Errno::INTR) => (),
                    Err(error) => return Err(error.into()),
                }
            }
        }
        Ok(())
    }

    pub(super) fn exited(&self) -> io::Result<bool> {
        let mut fd = [self.exit_fd()];
        wait(&mut fd, Duration::ZERO)?;
        Ok(!fd[0].revents().is_empty())
    }

    pub(super) fn finish(&mut self, drain: &Drain, flush: bool) -> Result<Finished> {
        if flush && !self.exited()? {
            self.term_driver();
            let latest = Instant::now() + LEASE_LOST_GRACE;
            let deadline = drain
                .deadline()
                .map_or(latest, |stop| latest.min(stop + DRAIN_GRACE));
            wait(
                &mut [self.exit_fd()],
                deadline.saturating_duration_since(Instant::now()),
            )?;
        }
        let exited = self.exited()?;
        let child = self
            .child
            .take()
            .ok_or_else(|| anyhow!("action child was already reaped"))?;
        if !exited {
            child.canceller().cancel();
        }
        Ok(child.wait()?)
    }

    pub(super) fn finish_background(mut self, deadline: Instant, stop: &Wake, drain: &Drain) {
        let fds = &mut [self.exit_fd(), stop.poll_fd(), drain.poll_fd()];
        let waited = wait(fds, deadline.saturating_duration_since(Instant::now()));
        if let Err(error) = waited {
            eprintln!("waiting for the finished action's child: {error}");
        }
        if let Err(error) = self.finish(drain, false) {
            eprintln!("reaping the finished action's child: {error}");
        }
    }

    fn term_driver(&self) {
        if let Some(pid) = self.driver()
            && let Ok(fd) = pidfd_open(pid, PidfdFlags::empty())
            && getsid(Some(pid)).ok() == Some(self.pid)
        {
            pidfd_send_signal(fd, Signal::TERM).ok();
        }
    }

    fn exit_fd(&self) -> PollFd<'_> {
        PollFd::new(&self.exited, PollFlags::IN)
    }

    fn read(&self, name: &str) -> io::Result<Option<String>> {
        match fs::read_to_string(self.scratch.path().join(name)) {
            Ok(text) => Ok(Some(text)),
            Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(None),
            Err(error) => Err(error),
        }
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        if let Some(child) = self.child.take() {
            child.canceller().cancel();
            child.wait().ok();
        }
    }
}

pub(super) fn scratch() -> io::Result<TempDir> {
    tempfile::Builder::new()
        .prefix("holbuild-worker-")
        .tempdir()
}

pub(super) fn action_root_released(lock: &Path) -> bool {
    holbuild_core::RecordLock::try_existing(lock).is_ok_and(|locked| locked.is_some())
}

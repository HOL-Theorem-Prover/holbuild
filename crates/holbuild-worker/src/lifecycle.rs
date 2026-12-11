use std::io;
use std::os::fd::OwnedFd;
use std::sync::{Arc, OnceLock};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use rustix::event::{EventfdFlags, PollFd, PollFlags, Timespec, eventfd, poll};
use rustix::io::{Errno, write};
use signal_hook::consts::SIGTERM;
use signal_hook::iterator::{Handle, Signals};

pub(super) struct Wake(OwnedFd);

impl Wake {
    pub(super) fn new() -> io::Result<Self> {
        Ok(Self(eventfd(
            0,
            EventfdFlags::CLOEXEC | EventfdFlags::NONBLOCK,
        )?))
    }

    pub(super) fn notify(&self) {
        write(&self.0, &1_u64.to_ne_bytes()).ok();
    }

    pub(super) fn poll_fd(&self) -> PollFd<'_> {
        PollFd::new(&self.0, PollFlags::IN)
    }
}

pub(super) fn wait(fds: &mut [PollFd<'_>], timeout: Duration) -> io::Result<()> {
    let started = Instant::now();
    loop {
        let remaining = timeout.saturating_sub(started.elapsed());
        let next = Timespec::try_from(remaining).unwrap_or(Timespec {
            tv_sec: i64::MAX,
            tv_nsec: 0,
        });
        match poll(fds, Some(&next)) {
            Ok(_) => return Ok(()),
            Err(Errno::INTR) => (),
            Err(error) => return Err(error.into()),
        }
    }
}

pub(super) struct Drain {
    deadline: OnceLock<Instant>,
    wake: Wake,
}

impl Drain {
    pub(super) fn install(
        seconds: Duration,
        abort_io: impl FnOnce() + Send + 'static,
    ) -> io::Result<(Arc<Self>, SignalThread)> {
        let drain = Arc::new(Self {
            deadline: OnceLock::new(),
            wake: Wake::new()?,
        });
        let mut signals = Signals::new([SIGTERM])?;
        let handle = signals.handle();
        let next = Arc::clone(&drain);
        let thread = thread::spawn(move || {
            if signals.forever().next().is_some() {
                let now = Instant::now();
                next.deadline
                    .set(
                        now.checked_add(seconds)
                            .unwrap_or_else(|| now + Duration::from_secs(u64::from(u32::MAX))),
                    )
                    .ok();
                next.wake.notify();
                abort_io();
                // Keep SIGTERM registered until cleanup is finished.
                for _ in signals.forever() {}
            }
        });
        Ok((
            drain,
            SignalThread {
                handle,
                thread: Some(thread),
            },
        ))
    }

    pub(super) fn deadline(&self) -> Option<Instant> {
        self.deadline.get().copied()
    }

    pub(super) fn stopping(&self) -> bool {
        self.deadline().is_some()
    }

    pub(super) fn poll_fd(&self) -> PollFd<'_> {
        self.wake.poll_fd()
    }

    pub(super) fn pause(&self, delay: Duration) {
        if let Err(error) = wait(&mut [self.poll_fd()], delay) {
            eprintln!("worker wait: {error}");
        }
    }
}

pub(super) struct SignalThread {
    handle: Handle,
    thread: Option<JoinHandle<()>>,
}

impl Drop for SignalThread {
    fn drop(&mut self) {
        self.handle.close();
        if let Some(thread) = self.thread.take() {
            thread.join().ok();
        }
    }
}

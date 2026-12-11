use std::cell::OnceCell;
use std::io;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, Receiver};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use holbuild_core::WorkerClaim;
use rustix::event::PollFd;

use super::coordinator::Coordinator;
use super::lifecycle::{Drain, Wake, wait};
use super::protection::Protection;

pub(super) struct Lease {
    state: Arc<State>,
    protected: Receiver<bool>,
    grant: OnceCell<bool>,
    thread: Option<JoinHandle<()>>,
}

struct State {
    expires: Mutex<Instant>,
    lost: AtomicBool,
    completing: AtomicBool,
    lost_wake: Wake,
    complete_wake: Wake,
    finished: Wake,
}

impl Lease {
    pub(super) fn start(
        coordinator: Arc<Coordinator>,
        drain: Arc<Drain>,
        protection: Arc<Protection>,
        claim: &WorkerClaim,
        claimed: Instant,
    ) -> io::Result<Self> {
        let span = claim.lease_s;
        let state = Arc::new(State {
            expires: Mutex::new(
                claimed
                    .checked_add(span)
                    .ok_or_else(|| io::Error::other("lease deadline overflow"))?,
            ),
            lost: AtomicBool::new(false),
            completing: AtomicBool::new(false),
            lost_wake: Wake::new()?,
            complete_wake: Wake::new()?,
            finished: Wake::new()?,
        });
        let (granted, protected) = mpsc::sync_channel(1);
        let token = claim.attempt_token.clone();
        let lease = Arc::clone(&state);
        let thread = thread::spawn(move || {
            granted.send(drain.stopping() || protection.enable()).ok();
            let beat = Beat {
                coordinator,
                drain,
                protection,
                state: lease,
                token,
                span,
            };
            if !beat.run() {
                beat.report_drain();
            }
        });
        Ok(Self {
            state,
            protected,
            grant: OnceCell::new(),
            thread: Some(thread),
        })
    }

    pub(super) fn protected(&self) -> bool {
        *self
            .grant
            .get_or_init(|| self.protected.recv().unwrap_or(false))
    }

    pub(super) fn lost(&self) -> bool {
        self.state.expired()
    }

    pub(super) fn expires(&self) -> Instant {
        *self.state.expires.lock().expect("lease expiry")
    }

    pub(super) fn lost_fd(&self) -> PollFd<'_> {
        self.state.lost_wake.poll_fd()
    }

    pub(super) fn completing(&self) {
        self.state.completing.store(true, Ordering::Release);
    }

    pub(super) fn completed(&self) {
        self.state.complete_wake.notify();
    }
}

impl Drop for Lease {
    fn drop(&mut self) {
        self.state.finished.notify();
        if let Some(thread) = self.thread.take() {
            thread.join().ok();
        }
    }
}

impl State {
    fn expired(&self) -> bool {
        let expired = !self.completing.load(Ordering::Acquire)
            && Instant::now() >= *self.expires.lock().expect("lease expiry");
        if expired && !self.lost.load(Ordering::Acquire) {
            self.lose("lease ran out without a renewal");
        }
        self.lost.load(Ordering::Acquire)
    }

    fn lose(&self, cause: &str) {
        if !self.lost.swap(true, Ordering::AcqRel) {
            eprintln!("{cause}; stopping the action");
            self.lost_wake.notify();
        }
    }
}

struct Beat {
    coordinator: Arc<Coordinator>,
    drain: Arc<Drain>,
    protection: Arc<Protection>,
    state: Arc<State>,
    token: String,
    span: Duration,
}

impl Beat {
    fn run(&self) -> bool {
        let interval = (self.span / 3).max(Duration::from_secs(1));
        let mut next = interval;
        let mut retry = Duration::from_secs(5);
        let mut drained = false;
        let mut seen_drain = false;
        while !self.state.expired() {
            let expires = *self.state.expires.lock().expect("lease expiry");
            let wait_for = if self.state.completing.load(Ordering::Acquire) {
                next
            } else {
                next.min(expires.saturating_duration_since(Instant::now()))
            };
            if self.stop_wait(wait_for, seen_drain) || self.state.expired() {
                break;
            }
            let sent = Instant::now();
            let draining = self.drain.stopping();
            seen_drain |= draining;
            match self.coordinator.heartbeat(&self.token, draining) {
                Ok(true) => {
                    drained |= draining;
                    if let Some(expires) = sent.checked_add(self.span) {
                        *self.state.expires.lock().expect("lease expiry") = expires;
                    }
                    next = interval;
                    retry = Duration::from_secs(5);
                    if !draining {
                        self.protection.enable();
                    }
                }
                Ok(false) => {
                    if !self.state.completing.load(Ordering::Acquire) {
                        self.state.lose("lease lost");
                    }
                    break;
                }
                Err(error) => {
                    let scaled = 0.5 + f64::from(uuid::Uuid::new_v4().as_bytes()[0]) / 510.0;
                    next = retry.min(interval).mul_f64(scaled);
                    retry = retry.saturating_mul(2).min(interval);
                    eprintln!(
                        "heartbeat failed, retrying in {:.1} s: {error}",
                        next.as_secs_f64()
                    );
                }
            }
        }
        drained
    }

    fn stop_wait(&self, delay: Duration, seen_drain: bool) -> bool {
        let mut fds = [
            self.state.finished.poll_fd(),
            self.state.complete_wake.poll_fd(),
            self.drain.poll_fd(),
        ];
        let length = if seen_drain || self.drain.stopping() {
            2
        } else {
            3
        };
        let duration = if self.drain.stopping() && !seen_drain {
            Duration::ZERO
        } else {
            delay
        };
        if let Err(error) = wait(&mut fds[..length], duration) {
            eprintln!("heartbeat wait: {error}");
            return true;
        }
        fds[..2].iter().any(|fd| !fd.revents().is_empty())
    }

    fn report_drain(&self) {
        let mut fds = [self.state.finished.poll_fd(), self.drain.poll_fd()];
        if wait(&mut fds, Duration::MAX).is_ok()
            && fds[0].revents().is_empty()
            && self.drain.stopping()
        {
            self.coordinator.report(&self.drain, false);
        }
    }
}

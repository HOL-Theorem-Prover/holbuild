use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use holbuild_core::{ChildSpec, Supervised};

use crate::cancellation::Cancellation;
use crate::machine_memory::Cooperation;
use crate::status::Mode;

pub(super) struct Observation {
    started: Stamp,
    outcome: Option<Outcome>,
    driver: u64,
}

struct Stamp {
    epoch: u64,
    instant: Instant,
}

#[derive(Clone, Copy)]
pub(super) struct Outcome {
    pub(super) code: i32,
    pub(super) timed_out: bool,
    end: u64,
    wall: u64,
}

impl Observation {
    pub(super) fn begin() -> Self {
        let instant = Instant::now();
        let epoch = now_ms();
        Self {
            started: Stamp { epoch, instant },
            outcome: None,
            driver: 0,
        }
    }

    pub(super) fn run(
        &mut self,
        spec: &ChildSpec,
        cooperation: Option<&Cooperation>,
        timeout: Option<u64>,
        cancel: &Cancellation,
    ) -> anyhow::Result<Outcome> {
        let lease = cooperation
            .map(|cooperation| {
                cooperation.reserve_until(
                    || cancel.stopped(),
                    |detail| Mode::Normal.waiting_for_memory(None, detail),
                )
            })
            .transpose()?;
        cancel.check()?;
        self.driver = millis(self.started.instant.elapsed());
        let child = Supervised::spawn_isolated(spec, lease.as_ref())?;
        drop(lease);
        let _registration = cancel.register(&spec.dir, child.canceller());
        let deadline =
            timeout.and_then(|seconds| Instant::now().checked_add(Duration::from_secs(seconds)));
        let (code, timed_out) = if let Some(deadline) = deadline {
            let finished = child.wait_until(deadline)?;
            (finished.result.code, finished.timed_out)
        } else {
            (child.wait()?.code, false)
        };
        Ok(self.finish(code, timed_out))
    }

    fn finish(&mut self, code: i32, timed_out: bool) -> Outcome {
        let wall = millis(self.started.instant.elapsed());
        let outcome = Outcome {
            code,
            timed_out,
            end: self.started.epoch.saturating_add(wall),
            wall,
        };
        self.outcome = Some(outcome);
        outcome
    }

    pub(super) fn phases(&self) -> impl Iterator<Item = (String, u64)> {
        let outcome = self.outcome.as_ref();
        std::iter::once(("holstart".to_owned(), self.started.epoch)).chain(
            outcome.into_iter().flat_map(|outcome| {
                [
                    ("holend".to_owned(), outcome.end),
                    ("hol".to_owned(), outcome.wall),
                    ("holdriver".to_owned(), self.driver),
                ]
            }),
        )
    }
}

pub(super) fn now_ms() -> u64 {
    millis(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default(),
    )
}

fn millis(duration: Duration) -> u64 {
    u64::try_from(duration.as_millis()).unwrap_or(u64::MAX)
}

#[cfg(test)]
mod tests {
    use std::process::Command;

    use super::Observation;

    #[test]
    fn nested_children_keep_their_own_timing_and_exit_status() {
        let mut outer = Observation::begin();
        let started = outer.started.epoch;
        let mut inner = Observation::begin();
        let run = |status| {
            Command::new("/bin/sh")
                .args(["-c", status])
                .status()
                .unwrap()
                .code()
                .unwrap()
        };
        let inner = inner.finish(run("exit 7"), false);
        assert_eq!(outer.started.epoch, started);
        assert!(outer.outcome.is_none());
        let outer = outer.finish(run("exit 0"), false);
        assert_eq!(inner.code, 7);
        assert_eq!(outer.code, 0);
        assert!(started <= inner.end && inner.end <= outer.end);
    }
}

use std::io;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::thread;
use std::time::{Duration, Instant};

use anyhow::Result;
use holbuild_core::{
    ActionFailure, ActionResult, Finished, Publication, ResultStartMemory, ResultStatus, SpecHead,
    WorkerClaim, WorkerPhases,
};
use rustix::process::Signal;

use super::action::Invocation;
use super::admission::{Memory, StartSample};
use super::child::{DRAIN_GRACE, POST_RESULT, Running, action_root_released, scratch};
use super::config::{ActionConfig, DEFAULT_HEAP_MB};
use super::coordinator::{Completion, Coordinator};
use super::lease::Lease;
use super::legacy::Legacy;
use super::lifecycle::Drain;
use super::protection::Protection;
use super::reaper::Reaper;
use super::releases::{PreparationError, Releases, Spec, command, wait_child};
use super::rss::{Reading, runs_hol};
use super::telemetry::Disk;

const MIN_AHEAD_RELEASE: holbuild_core::ReleaseVersion =
    holbuild_core::ReleaseVersion::new(0, 14, 26);
const MIN_SWEEP_ONLY_RELEASE: holbuild_core::ReleaseVersion =
    holbuild_core::ReleaseVersion::new(0, 14, 60);
const DRAINING: &str = "the worker is draining";

pub(super) struct Runner<'a> {
    pub(super) action: &'a ActionConfig,
    pub(super) releases: Releases,
    pub(super) coordinator: Arc<Coordinator>,
    pub(super) drain: Arc<Drain>,
    pub(super) protection: Arc<Protection>,
    pub(super) memory: Arc<Memory>,
    pub(super) cache: &'a Path,
    pub(super) disk: Arc<Disk>,
    pub(super) legacy: Arc<Legacy>,
    pub(super) reaper: Reaper,
}

impl Runner<'_> {
    pub(super) fn run(
        &mut self,
        claim: &WorkerClaim,
        claimed: Instant,
        phases: &mut WorkerPhases,
    ) -> Result<bool> {
        if let Some(batch) = &claim.batch_id {
            eprintln!(
                "running {} ({}) in batch {batch}",
                claim.theory, claim.input_key
            );
        } else {
            eprintln!("running {} ({})", claim.theory, claim.input_key);
        }
        let started = Instant::now();
        let lease = Lease::start(
            Arc::clone(&self.coordinator),
            Arc::clone(&self.drain),
            Arc::clone(&self.protection),
            claim,
            claimed,
        )?;
        phases.lease += started.elapsed().as_secs_f64();
        let mut attempt = Attempt {
            coordinator: Arc::clone(&self.coordinator),
            drain: Arc::clone(&self.drain),
            lease,
            claim,
            heap: claim.max_heap_mb.unwrap_or(self.action.max_heap),
            head: None,
            start: None,
            publication_grace: Duration::ZERO,
            reported: false,
            retry: false,
        };
        let outcome = self.run_attempt(&mut attempt, phases);
        let result = match outcome {
            Ok(Some(record)) if !attempt.reported => attempt.report(record, None, phases),
            Ok(_) => Ok(()),
            Err(error) if !attempt.reported => {
                let reason = self.disk.shortfall().ok().flatten();
                let full = error.downcast_ref::<io::Error>().is_some_and(|error| {
                    error.raw_os_error() == Some(rustix::io::Errno::NOSPC.raw_os_error())
                });
                let kind = if reason.is_some() || full {
                    ActionFailure::Unavailable
                } else {
                    ActionFailure::Internal
                };
                let record = attempt.failure(kind, format!("{error:#}"));
                attempt.report(record, None, phases)
            }
            Err(error) => Err(error),
        };
        let started = Instant::now();
        let retry = attempt.retry;
        drop(attempt);
        phases.lease += started.elapsed().as_secs_f64();
        result.map(|()| retry)
    }

    fn run_attempt(
        &mut self,
        attempt: &mut Attempt<'_>,
        phases: &mut WorkerPhases,
    ) -> Result<Option<ActionResult>> {
        let began = Instant::now();
        let prepared = self.prepare(attempt);
        phases.release += began.elapsed().as_secs_f64();
        let (executable, spec) = match prepared {
            Prepared::Ready { executable, spec } => (executable, spec),
            Prepared::Stopped(record) => return Ok(record.map(|record| *record)),
        };
        let work = scratch()?;
        let invocation = Invocation {
            action: self.action,
            releases: &self.releases,
            spec: &spec,
            claim: attempt.claim,
            cone_records: self.action.cone_records && self.legacy.records(),
        };
        let command = invocation.command(executable, work.path())?;
        let legacy = self.legacy.enter(spec.head.version)?;
        let Some(start) = self.memory.start(&self.drain)? else {
            return Ok(Some(attempt.failure(ActionFailure::Unavailable, DRAINING)));
        };
        attempt.start = start.sample;
        if let Some(why) = start.refusal {
            return Ok(Some(attempt.failure(ActionFailure::MemoryRefused, why)));
        }
        let heap = if invocation.heap() == 0 {
            DEFAULT_HEAP_MB
        } else {
            invocation.heap()
        };
        let running = Running::launch(
            &command,
            work,
            heap,
            attempt.claim.theory.clone(),
            self.cache.to_owned(),
            start,
            legacy,
        )?;
        let mut monitor = Monitor::new(running, self.action.cooperate.clone());
        let outcome = monitor.before_result(attempt, &self.reaper, phases)?;
        monitor.finish(
            outcome,
            attempt,
            &mut self.reaper,
            &self.cache.join("action.lock"),
            phases,
        )?;
        Ok(None)
    }

    fn prepare(&mut self, attempt: &mut Attempt<'_>) -> Prepared {
        let prepared = self.prepare_release(attempt);
        if !attempt.lease.protected() {
            let record = attempt.failure(
                ActionFailure::Declined,
                "ECS refused scale-in protection: the task is being scaled in",
            );
            return Prepared::Stopped(Some(Box::new(record)));
        }
        if self.drain.stopping() {
            return Prepared::Stopped(Some(Box::new(
                attempt.failure(ActionFailure::Unavailable, DRAINING),
            )));
        }
        let (executable, spec) = match prepared {
            Ok(ready) => ready,
            Err(error) => {
                return Prepared::Stopped(Some(Box::new(attempt.preparation_failure(error))));
            }
        };
        if attempt.lease.lost() {
            return Prepared::Stopped(None);
        }
        Prepared::Ready { executable, spec }
    }

    fn prepare_release(
        &mut self,
        attempt: &mut Attempt<'_>,
    ) -> Result<(PathBuf, Spec), PreparationError> {
        if self.drain.stopping() {
            return Err(PreparationError::Drain);
        }
        let spec = self.releases.spec(attempt.claim, &self.drain)?;
        attempt.head = Some(spec.head.clone());
        if !attempt.claim.ahead_parents.is_empty() && spec.head.version < MIN_AHEAD_RELEASE {
            return Err(PreparationError::Unreleased(format!(
                "holbuild {} predates loading ahead",
                spec.head.version
            )));
        }
        let binary = self.releases.holbuild(spec.head.version, &self.drain)?;
        Ok((binary, spec))
    }

    pub(super) fn sweep(&self) {
        let Some((version, path)) = self.releases.newest(MIN_SWEEP_ONLY_RELEASE) else {
            return;
        };
        let result = (|| {
            let _guard = self.legacy.enter(version)?;
            let child = holbuild_core::Supervised::spawn_isolated(
                &command(
                    path,
                    [
                        "exec-action".into(),
                        "--sweep-only".into(),
                        "--cache-limit-gb".into(),
                        self.action.cache_limit.to_string().into(),
                        "--cache-min-free-gb".into(),
                        self.action.min_free.to_string().into(),
                    ],
                    PathBuf::from("."),
                    self.releases.environment(version),
                ),
                None,
            )?;
            wait_child(child, &self.drain, Duration::from_mins(15))
                .map_err(|error| anyhow::anyhow!("{error:?}"))?;
            Ok::<_, anyhow::Error>(())
        })();
        if let Err(error) = result {
            eprintln!("sweeping the cache for disk space: {error}");
        }
    }
}

enum Prepared {
    Ready { executable: PathBuf, spec: Spec },
    Stopped(Option<Box<ActionResult>>),
}

struct Attempt<'a> {
    coordinator: Arc<Coordinator>,
    drain: Arc<Drain>,
    lease: Lease,
    claim: &'a WorkerClaim,
    heap: u64,
    head: Option<SpecHead>,
    start: Option<StartSample>,
    publication_grace: Duration,
    reported: bool,
    retry: bool,
}

impl Attempt<'_> {
    fn failure(&self, failure: ActionFailure, detail: impl Into<String>) -> ActionResult {
        let mut result = ActionResult::new(
            self.claim.spec_sha256.clone(),
            None,
            ResultStatus::Failed(failure),
        );
        result.detail = Some(detail.into());
        result
    }

    fn preparation_failure(&self, error: PreparationError) -> ActionResult {
        match error {
            PreparationError::Drain => self.failure(ActionFailure::Unavailable, DRAINING),
            PreparationError::Unreleased(detail)
                if !self.claim.ahead_parents.is_empty()
                    && self
                        .head
                        .as_ref()
                        .is_some_and(|head| head.version < MIN_AHEAD_RELEASE) =>
            {
                self.failure(ActionFailure::AheadAbandoned, detail)
            }
            PreparationError::Unreleased(detail) => {
                self.failure(ActionFailure::SpecRejected, detail)
            }
            PreparationError::Unavailable(detail) => {
                self.failure(ActionFailure::Unavailable, detail)
            }
            PreparationError::Internal(error) => {
                self.failure(ActionFailure::Internal, format!("{error:#}"))
            }
        }
    }

    fn report(
        &mut self,
        mut record: ActionResult,
        memory: Option<Reading>,
        phases: &mut WorkerPhases,
    ) -> Result<()> {
        self.reported = true;
        self.lease.completing();
        if let Some(head) = &self.head {
            if head.deps_key.is_some() {
                record.deps_key.clone_from(&head.deps_key);
            }
            record.checkpoint_saves &= head.checkpoint_saves;
            record.checkpoint_target |= head.checkpoint_target;
        }
        if let Some(memory) = memory {
            record.anon_cap_mb = Some(memory.cap_mb);
            record.peak_anon_mb = memory.peak_mb;
        }
        if record.status == ResultStatus::Failed(ActionFailure::Memory) {
            record.max_heap_mb = Some(self.heap);
        }
        record.start_memory = self.start.map(|sample| ResultStartMemory {
            available_bytes: sample.available,
            age_secs: 0.0,
        });
        self.retry = matches!(
            record.status,
            ResultStatus::Failed(ActionFailure::Unavailable | ActionFailure::Declined)
        );
        let began = Instant::now();
        let result = self.coordinator.complete(
            &mut Completion {
                record,
                token: &self.claim.attempt_token,
                lease: self.claim.lease_s,
                sampled: self.start.map(|sample| sample.at),
                publication_grace: self.publication_grace,
            },
            &self.drain,
        );
        phases.complete += began.elapsed().as_secs_f64();
        self.lease.completed();
        result
    }

    fn outline(&self) {
        let coordinator = Arc::clone(&self.coordinator);
        let token = self.claim.attempt_token.clone();
        thread::spawn(move || coordinator.outlined(&token));
    }

    fn publish(&self, ok: bool) {
        self.coordinator.published(&self.claim.attempt_token, ok);
    }
}

enum Ending {
    Result(Box<ActionResult>),
    Exited,
    Memory,
    Lost,
    Draining,
}

struct Monitor {
    running: Running,
    cooperate: Option<PathBuf>,
    spans: Spans,
    outlined: bool,
}

impl Monitor {
    fn new(running: Running, cooperate: Option<PathBuf>) -> Self {
        Self {
            running,
            cooperate,
            spans: Spans::new(),
            outlined: false,
        }
    }

    fn before_result(
        &mut self,
        attempt: &mut Attempt<'_>,
        reaper: &Reaper,
        phases: &mut WorkerPhases,
    ) -> Result<Ending> {
        let ending = self.watch(attempt)?;
        if !matches!(ending, Ending::Result(_)) {
            reaper.stop_soon();
        }
        self.spans.report(self.cooperate.is_some(), phases);
        Ok(ending)
    }

    fn watch(&mut self, attempt: &Attempt<'_>) -> Result<Ending> {
        loop {
            let observation = self.observe(attempt)?;
            if let Some(ending) = observation {
                return Ok(ending);
            }
            let now = Instant::now();
            let timeout = self.wait_duration(attempt, now);
            let mut wakes = vec![attempt.lease.lost_fd()];
            if !attempt.drain.stopping() {
                wakes.push(attempt.drain.poll_fd());
            }
            self.running.changed(&mut wakes, timeout)?;
            if let Some(cooperate) = &self.cooperate {
                self.spans.observe(&self.running, cooperate);
            }
        }
    }

    fn observe(&mut self, attempt: &Attempt<'_>) -> Result<Option<Ending>> {
        if self.running.memory().failure.is_some() {
            return Ok(Some(Ending::Memory));
        }
        if self.running.exited()? {
            return Ok(Some(Ending::Exited));
        }
        if attempt.lease.lost() {
            return Ok(Some(Ending::Lost));
        }
        if !self.outlined && self.running.outlined() {
            self.outlined = true;
            attempt.outline();
        }
        if let Some(record) = self.running.result()? {
            return Ok(Some(Ending::Result(Box::new(record))));
        }
        let exceeded = attempt
            .drain
            .deadline()
            .is_some_and(|deadline| deadline <= Instant::now());
        Ok(exceeded.then_some(Ending::Draining))
    }

    fn wait_duration(&self, attempt: &Attempt<'_>, now: Instant) -> Duration {
        let lease = attempt.lease.expires();
        let deadline = attempt
            .drain
            .deadline()
            .map_or(lease, |deadline| deadline.min(lease));
        let wait = deadline.saturating_duration_since(now);
        if self.cooperate.is_some() {
            wait.min(self.spans.until_sample(now))
        } else {
            wait
        }
    }

    fn finish(
        mut self,
        ending: Ending,
        attempt: &mut Attempt<'_>,
        reaper: &mut Reaper,
        lock: &Path,
        phases: &mut WorkerPhases,
    ) -> Result<()> {
        if let Ending::Result(record) = ending {
            return self.early(*record, attempt, reaper, lock, phases);
        }
        let flush = matches!(ending, Ending::Lost | Ending::Draining);
        if flush {
            attempt.publication_grace = DRAIN_GRACE;
        }
        let exit = self.running.finish(&attempt.drain, flush)?;
        let memory = self.running.memory();
        let record = self.late(&ending, attempt, &exit, &memory)?;
        if let Some(record) = record {
            let pending = record.publication != Publication::Complete;
            let result = attempt.report(record, Some(memory), phases);
            if pending {
                attempt.publish(self.running.published()?.unwrap_or(false));
            }
            result?;
        }
        Ok(())
    }

    fn early(
        mut self,
        record: ActionResult,
        attempt: &mut Attempt<'_>,
        reaper: &mut Reaper,
        lock: &Path,
        phases: &mut WorkerPhases,
    ) -> Result<()> {
        let deadline = Instant::now() + POST_RESULT;
        let pending = record.publication != Publication::Complete;
        let posted = attempt.report(record, Some(self.running.memory()), phases);
        let began = Instant::now();
        reaper.stop_soon();
        let follow = self.after_result(attempt, deadline, lock, pending);
        if matches!(follow, Ok(true)) {
            reaper.hand(self.running, deadline, Arc::clone(&attempt.drain))?;
        } else {
            self.running.finish(&attempt.drain, false)?;
        }
        phases.after_result += began.elapsed().as_secs_f64();
        posted?;
        follow.map(|_| ())
    }

    fn after_result(
        &self,
        attempt: &Attempt<'_>,
        deadline: Instant,
        lock: &Path,
        pending: bool,
    ) -> Result<bool> {
        let mut tracking = pending;
        loop {
            if tracking && let Some(ok) = self.running.published()? {
                tracking = false;
                attempt.publish(ok);
            }
            let now = Instant::now();
            let expired =
                now >= deadline || attempt.drain.deadline().is_some_and(|stop| stop <= now);
            if expired || self.running.exited()? || self.running.memory().failure.is_some() {
                if tracking {
                    attempt.publish(false);
                }
                return Ok(false);
            }
            if action_root_released(lock) && !tracking {
                return Ok(true);
            }
            let mut fds = Vec::new();
            if !attempt.drain.stopping() {
                fds.push(attempt.drain.poll_fd());
            }
            let stop = attempt
                .drain
                .deadline()
                .map_or(deadline, |stop| deadline.min(stop));
            self.running.changed(
                &mut fds,
                stop.saturating_duration_since(now)
                    .min(Duration::from_millis(100)),
            )?;
        }
    }

    fn late(
        &self,
        ending: &Ending,
        attempt: &Attempt<'_>,
        exit: &Finished,
        memory: &Reading,
    ) -> Result<Option<ActionResult>> {
        if let Some(failure) = &memory.failure {
            let mut record = attempt.failure(ActionFailure::Memory, failure);
            record.memory_cause = Some("worker-anon-cap".into());
            return Ok(Some(record));
        }
        let result = self.running.result()?;
        if matches!(ending, Ending::Draining) {
            let mut failed = attempt.failure(
                ActionFailure::Unavailable,
                "the worker's drain deadline passed before exec-action finished",
            );
            failed.log = result.and_then(|late| late.log);
            return Ok(Some(failed));
        }
        if result.is_some() || matches!(ending, Ending::Lost) {
            return Ok(result);
        }
        Ok(Some(recordless(attempt, exit)))
    }
}

fn recordless(attempt: &Attempt<'_>, exit: &Finished) -> ActionResult {
    if attempt.drain.stopping()
        || [Signal::TERM, Signal::INT]
            .iter()
            .any(|signal| exit.code == 128 + signal.as_raw())
    {
        return attempt.failure(
            ActionFailure::Unavailable,
            format!(
                "exec-action exited {} without a result while interrupted",
                exit.code
            ),
        );
    }
    if exit.code == 128 + Signal::KILL.as_raw() {
        let mut record = attempt.failure(
            ActionFailure::Memory,
            "exec-action was killed by SIGKILL without a result",
        );
        record.memory_cause = Some("sigkill-unknown".into());
        return record;
    }
    attempt.failure(
        ActionFailure::Internal,
        format!("exec-action exited {} without a result", exit.code),
    )
}

struct Spans {
    started: Instant,
    last: Instant,
    before: Duration,
    hol: Duration,
    after: Duration,
    seen_hol: bool,
}

impl Spans {
    fn new() -> Self {
        let now = Instant::now();
        Self {
            started: now,
            last: now,
            before: Duration::ZERO,
            hol: Duration::ZERO,
            after: Duration::ZERO,
            seen_hol: false,
        }
    }

    fn until_sample(&self, now: Instant) -> Duration {
        Duration::from_secs(1).saturating_sub(now.duration_since(self.last))
    }

    fn observe(&mut self, running: &Running, cooperate: &Path) {
        let now = Instant::now();
        if self.until_sample(now).is_zero() {
            let hol = running.driver().is_some_and(|pid| runs_hol(pid, cooperate));
            self.step(now, hol);
        }
    }

    fn step(&mut self, now: Instant, hol: bool) {
        let delay = now.duration_since(self.last);
        self.last = now;
        if hol {
            self.seen_hol = true;
            self.hol += delay + self.after;
            self.after = Duration::ZERO;
        } else if self.seen_hol {
            self.after += delay;
        } else {
            self.before += delay;
        }
    }

    fn report(&mut self, cooperate: bool, phases: &mut WorkerPhases) {
        if cooperate {
            self.step(Instant::now(), false);
            phases.before_hol += self.before.as_secs_f64();
            phases.hol += self.hol.as_secs_f64();
            phases.after_hol += self.after.as_secs_f64();
        } else {
            phases.exec += self.started.elapsed().as_secs_f64();
        }
    }
}

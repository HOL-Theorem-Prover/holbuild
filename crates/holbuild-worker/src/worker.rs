use std::fs;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{Context, Result};
use holbuild_core::{HttpClient, WorkerClaim, WorkerPhases};
use rustix::process::{DumpableBehavior, set_dumpable_behavior};

use super::admission::Memory;
use super::config::Config;
use super::coordinator::{ClaimReply, Coordinator};
use super::legacy::Legacy;
use super::lifecycle::{Drain, SignalThread};
use super::protection::Protection;
use super::reaper::Reaper;
use super::releases::Releases;
use super::runner::Runner;
use super::telemetry::{Disk, Host};

const CLAIM_RETRY: Duration = Duration::from_secs(5);
const IDLE_EXIT: Duration = Duration::from_secs(600);
const SPELL_GAP: Duration = Duration::from_secs(60);
const REPORT: Duration = Duration::from_secs(10);

pub(super) fn run() -> Result<()> {
    set_dumpable_behavior(DumpableBehavior::NotDumpable)
        .context("cannot protect worker process")?;
    let config = Config::read()?;
    fs::create_dir_all(&config.cache)?;
    let memory = Arc::new(Memory::new(
        config.action.cooperate.clone(),
        config.action.max_heap,
        config.checks_only,
    ));
    if let Some(margin) = config.action.margin_gib {
        memory.initialize_budget(margin)?;
    }
    let disk = Arc::new(Disk::new(config.cache.clone()));
    let host = Host::new(&config, Arc::clone(&memory), Arc::clone(&disk));
    let protection = Arc::new(Protection::new(&config));
    let transport = Transport::new();
    let (drain, _signal) = transport.install(config.drain)?;
    let releases = Releases::new(&config, transport.cache, transport.download)?;
    let coordinator = Arc::new(Coordinator::new(&config, host, transport.claim));
    let runner = Runner {
        action: &config.action,
        releases,
        coordinator,
        drain,
        protection,
        memory,
        cache: &config.cache,
        disk,
        legacy: Legacy::new(&config.cache, config.action.cone_records),
        reaper: Reaper::default(),
    };
    let mut worker = Worker {
        runner,
        phases: WorkerPhases::default(),
        idle_since: None,
        burst: config.tiers[0] != "standard",
        claim_wait: config.claim_wait,
        protect_first: false,
    };
    let result = worker.run_loop();
    worker.runner.reaper.stop();
    if worker.runner.drain.stopping() {
        worker.runner.coordinator.report(&worker.runner.drain, true);
    }
    worker
        .runner
        .protection
        .clear(worker.runner.drain.stopping());
    result
}

struct Transport {
    claim: HttpClient,
    cache: HttpClient,
    download: HttpClient,
}

impl Transport {
    fn new() -> Self {
        Self {
            claim: HttpClient::with_idle_connections(1),
            cache: HttpClient::with_idle_connections(4),
            download: HttpClient::for_download(),
        }
    }

    fn install(&self, seconds: Duration) -> Result<(Arc<Drain>, SignalThread)> {
        let abort = [
            self.claim.clone(),
            self.cache.clone(),
            self.download.clone(),
        ];
        Ok(Drain::install(seconds, move || {
            for http in abort {
                http.cancel();
            }
        })?)
    }
}

struct Worker<'a> {
    runner: Runner<'a>,
    phases: WorkerPhases,
    idle_since: Option<Instant>,
    burst: bool,
    claim_wait: Duration,
    protect_first: bool,
}

impl Worker<'_> {
    fn run_loop(&mut self) -> Result<()> {
        while !self.runner.drain.stopping() {
            self.wait_for_room()?;
            if self.runner.drain.stopping() {
                break;
            }
            if self.protect_first && !self.reacquire() {
                self.pause(CLAIM_RETRY);
                continue;
            }
            let started = Instant::now();
            let claim = self.runner.coordinator.claim(&mut self.phases);
            match claim {
                Ok(ClaimReply::Action(action)) => self.act(&action, started),
                Ok(ClaimReply::Empty { spilled }) => {
                    self.unprotect();
                    if self.idle_exit(spilled, started.elapsed()) {
                        eprintln!("no work after an action: exiting so the task can go or move");
                        break;
                    }
                    self.pause(CLAIM_RETRY.saturating_sub(started.elapsed()));
                }
                Err(error) => {
                    self.unprotect();
                    if !self.runner.drain.stopping() {
                        eprintln!("claim failed: {error}");
                    }
                    self.pause(CLAIM_RETRY.saturating_sub(started.elapsed()));
                }
            }
        }
        Ok(())
    }

    fn wait_for_room(&mut self) -> Result<()> {
        let started = Instant::now();
        self.wait_disk()?;
        self.phases.idle += started.elapsed().as_secs_f64();
        let started = Instant::now();
        self.wait_memory()?;
        self.phases.memory_wait += started.elapsed().as_secs_f64();
        Ok(())
    }

    fn wait_disk(&mut self) -> Result<()> {
        let Some(why) = self.runner.disk.shortfall()? else {
            return Ok(());
        };
        self.unprotect();
        self.runner.reaper.stop();
        if let Err(error) = self.runner.disk.clear_scratch() {
            eprintln!("cleaning the worker's scratch: {error}");
        }
        eprintln!("waiting for disk space before claiming: {why}");
        while !self.runner.drain.stopping() && self.runner.disk.shortfall()?.is_some() {
            self.runner.sweep();
            if !self.runner.drain.stopping() && self.runner.disk.shortfall()?.is_some() {
                self.runner.coordinator.report(&self.runner.drain, true);
                self.runner.drain.pause(REPORT);
            }
        }
        Ok(())
    }

    fn wait_memory(&mut self) -> Result<()> {
        if self.runner.action.cooperate.is_none() {
            return Ok(());
        }
        let mut last_report: Option<Instant> = None;
        while !self.runner.drain.stopping() {
            let Some(why) = self.runner.memory.preclaim(&self.runner.drain)? else {
                break;
            };
            if last_report.is_none() {
                eprintln!("waiting for memory before claiming: {why}");
            }
            if last_report.is_none_or(|last| last.elapsed() >= REPORT) {
                last_report = Some(Instant::now());
                self.runner.coordinator.report(&self.runner.drain, true);
                self.unprotect();
            }
            self.runner.drain.pause(Duration::from_secs(2));
        }
        Ok(())
    }

    fn act(&mut self, claim: &WorkerClaim, started: Instant) {
        let unavailable = self
            .runner
            .run(claim, started, &mut self.phases)
            .unwrap_or_else(|error| {
                eprintln!("action failed in the worker: {error:#}");
                true
            });
        self.idle_since = Some(Instant::now());
        let blocked = self.runner.protection.blocked();
        if blocked || unavailable || self.runner.protection.spell_over() {
            self.unprotect();
            self.protect_first = blocked || !unavailable;
            if self.protect_first && !blocked {
                self.pause(SPELL_GAP);
            }
        } else {
            self.protect_first = !self.runner.protection.protected();
        }
        if unavailable {
            self.pause(CLAIM_RETRY);
        }
    }

    fn idle_exit(&self, spilled: bool, waited: Duration) -> bool {
        waited >= self.claim_wait
            && self.burst
            && self.runner.protection.spells()
            && self
                .idle_since
                .is_some_and(|since| spilled || since.elapsed() >= IDLE_EXIT)
            && !self.runner.reaper.busy()
    }

    fn unprotect(&mut self) {
        let started = Instant::now();
        self.protect_first = false;
        self.runner.protection.clear(self.runner.drain.stopping());
        self.phases.lease += started.elapsed().as_secs_f64();
    }

    fn reacquire(&mut self) -> bool {
        let started = Instant::now();
        if self.runner.protection.blocked() {
            self.runner.protection.clear(self.runner.drain.stopping());
        }
        let granted = self.runner.protection.reacquire();
        self.phases.lease += started.elapsed().as_secs_f64();
        granted
    }

    fn pause(&mut self, delay: Duration) {
        let started = Instant::now();
        self.runner.drain.pause(delay);
        self.phases.idle += started.elapsed().as_secs_f64();
    }
}

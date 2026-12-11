mod history;
mod packing;
mod restore;

pub(super) use packing::Demand;

use std::collections::{BTreeMap, HashMap, HashSet};
use std::time::Duration;

use holbuild_core::{ActionFailure, WorkerHost, WorkerIdentity, WorkerKind, WorkerTier};
use serde::Serialize;
use tokio::time::Instant;
use uuid::Uuid;

const HOST_TTL: Duration = Duration::from_secs(120);
const TURNAROUND: Duration = Duration::from_secs(15);
const RESULT_TTL: Duration = Duration::from_secs(122);
const MIN_DISK: u64 = 4 << 30;
const MIN_CHECK_MEMORY: u64 = 6 << 30;
const PROBE_INTERVAL: Duration = Duration::from_secs(60);
const MAX_HOSTS: usize = 1_000;

#[derive(Default)]
pub(super) struct Hosts {
    reports: BTreeMap<String, Report>,
    leases: HashMap<Uuid, HostedLease>,
}

pub(super) enum Saver {
    Waiting,
    Available,
    Unavailable(&'static str),
}

struct Report {
    host: WorkerHost,
    at: Instant,
    base: Option<u32>,
    restored: Option<Instant>,
    failures: Failures,
    workers: BTreeMap<String, Sighting>,
}

#[derive(Default)]
struct Failures {
    ordinary: Streak,
    checks: Streak,
}

#[derive(Default)]
struct Streak {
    count: u32,
    batch: Option<Uuid>,
    last_probe: Option<Instant>,
}

impl Failures {
    fn for_kind(&mut self, kind: WorkerKind) -> &mut Streak {
        match kind {
            WorkerKind::Ordinary => &mut self.ordinary,
            WorkerKind::Check => &mut self.checks,
        }
    }

    fn quarantined(&self, kind: WorkerKind) -> bool {
        match kind {
            WorkerKind::Ordinary => self.ordinary.quarantined(),
            WorkerKind::Check => self.checks.quarantined(),
        }
    }
}

impl Streak {
    fn quarantined(&self) -> bool {
        self.count >= 5 && self.batch.is_none()
    }

    fn record(&mut self, batch: Uuid, failure: Option<ActionFailure>, at: Instant) {
        use ActionFailure as Failed;
        match failure {
            None
            | Some(Failed::Proof | Failed::Timeout | Failed::TacticTimeout | Failed::Memory) => {
                *self = Self::default();
            }
            Some(
                Failed::Internal
                | Failed::Disk
                | Failed::Toolchain
                | Failed::Publish
                | Failed::Unavailable,
            ) => {
                if self.count == 0 {
                    self.batch = Some(batch);
                } else if self.batch != Some(batch) {
                    self.batch = None;
                }
                self.count = self.count.saturating_add(1);
                if self.quarantined() {
                    self.last_probe = Some(at);
                }
            }
            Some(Failed::AheadAbandoned | Failed::Declined | Failed::MemoryRefused) => {}
            Some(_) if self.quarantined() => self.last_probe = Some(at),
            Some(_) => *self = Self::default(),
        }
    }
}

struct Sighting {
    at: Instant,
    kind: WorkerKind,
    draining: bool,
    tiers: Vec<WorkerTier>,
    claims: usize,
    ahead: bool,
}

struct HostedLease {
    host: String,
    worker: String,
    kind: WorkerKind,
    until: Instant,
    state: LeaseState,
    burst: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum LeaseState {
    Local,
    Restored,
    Finishing,
}

#[derive(Clone, Copy)]
pub(super) struct Room {
    pub(super) workers: i32,
    pub(super) children: i32,
    pub(super) checks: i32,
    pub(super) refused: bool,
}

#[derive(Serialize)]
pub(super) struct HostStatus {
    #[serde(flatten)]
    host: WorkerHost,
    age_s: f64,
    quarantined: Option<&'static str>,
    workers: usize,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    check_workers: Vec<CheckWorker>,
}

#[derive(Serialize)]
struct CheckWorker {
    worker: String,
    draining: bool,
    kind: WorkerKind,
}

impl Hosts {
    pub(super) fn observe(&mut self, host: &WorkerHost, now: Instant) -> bool {
        if self.reports.len() >= MAX_HOSTS && !self.reports.contains_key(&host.id) {
            return false;
        }
        let report = self
            .reports
            .entry(host.id.clone())
            .or_insert_with(|| Report {
                host: host.clone(),
                at: now - HOST_TTL,
                base: None,
                restored: None,
                failures: Failures::default(),
                workers: BTreeMap::new(),
            });
        if host.memory_short.is_some() {
            let idle = host.cpu_idle_pct.or(report.host.cpu_idle_pct);
            report.host = host.clone();
            report.host.cpu_idle_pct = idle;
            report.at = now;
        }
        true
    }

    pub(super) fn report(
        &mut self,
        worker: &WorkerIdentity,
        idle: bool,
        draining: bool,
        now: Instant,
    ) {
        let Some(host) = &worker.host else {
            return;
        };
        if !self.observe(host, now) {
            return;
        }
        let report = self.reports.get_mut(&host.id).expect("just observed host");
        if worker.kind == WorkerKind::Check
            && let Some(base) = worker.host_workers
        {
            report.base = Some(base);
        }
        let sighting = report
            .workers
            .entry(worker.worker.clone())
            .or_insert_with(|| Sighting {
                at: now,
                kind: worker.kind,
                draining,
                tiers: Vec::new(),
                claims: 0,
                ahead: false,
            });
        sighting.at = now;
        sighting.kind = worker.kind;
        sighting.draining |= draining;
        sighting.tiers = std::iter::once(worker.tier)
            .chain(worker.also_claim.iter().copied())
            .collect();
        if idle {
            self.leases.retain(|_, lease| {
                lease.state != LeaseState::Finishing
                    || lease.host != host.id
                    || lease.worker != worker.worker
            });
        }
    }

    pub(super) fn room(
        &self,
        host: &str,
        kind: WorkerKind,
        extra: u32,
        now: Instant,
    ) -> Option<Room> {
        let report = self.reports.get(host)?;
        let base = report.base?;
        let limit = if kind == WorkerKind::Check {
            base.saturating_add(base.saturating_mul(extra) / 32)
        } else {
            base
        };
        let mut checks = 0u32;
        let mut ordinary = 0u32;
        for lease in self
            .leases
            .values()
            .filter(|lease| lease.host == host && lease.until > now)
        {
            if lease.kind == WorkerKind::Check {
                checks += 1;
            } else {
                ordinary += 1;
            }
        }
        Some(Room {
            workers: i32::try_from(base).expect("validated host_workers"),
            children: i32::try_from(ordinary).expect("ordinary children fit i32"),
            checks: i32::try_from(checks).expect("check children fit i32"),
            refused: checks + ordinary >= limit,
        })
    }

    pub(super) fn quarantined(
        &self,
        host: &str,
        kind: WorkerKind,
        now: Instant,
    ) -> Option<&'static str> {
        if self.disk_quarantined(host, now) {
            Some("disk")
        } else {
            self.reports
                .get(host)
                .filter(|report| report.failures.quarantined(kind))
                .map(|_| "failures")
        }
    }

    pub(super) fn can_probe(
        &mut self,
        host: &str,
        worker: &str,
        kind: WorkerKind,
        now: Instant,
    ) -> bool {
        let Some(report) = self.reports.get_mut(host) else {
            return false;
        };
        if kind == WorkerKind::Check && report.workers.get(worker).is_some_and(|seen| seen.draining)
        {
            return false;
        }
        let streak = report.failures.for_kind(kind);
        if streak
            .last_probe
            .is_some_and(|last| now - last < PROBE_INTERVAL)
        {
            return false;
        }
        streak.last_probe = Some(now);
        true
    }

    pub(super) fn result(
        &mut self,
        host: &str,
        kind: WorkerKind,
        batch: Uuid,
        failure: Option<ActionFailure>,
    ) {
        if let Some(report) = self.reports.get_mut(host) {
            report
                .failures
                .for_kind(kind)
                .record(batch, failure, Instant::now());
        }
    }

    pub(super) fn disk_quarantined(&self, host: &str, now: Instant) -> bool {
        self.reports.get(host).is_some_and(|report| {
            now - report.at < HOST_TTL
                && report.host.disk_free.is_some_and(|bytes| bytes < MIN_DISK)
        })
    }

    pub(super) fn has_check_hosts(&self) -> bool {
        self.reports.values().any(|report| report.base.is_some())
    }

    pub(super) fn holds_build(&self, host: &str, tier: WorkerTier, now: Instant) -> bool {
        self.reports.get(host).is_some_and(|report| {
            self.quarantined(host, WorkerKind::Ordinary, now).is_none()
                && report.host.memory_short != Some(true)
                && report.workers.values().any(|worker| {
                    worker.kind == WorkerKind::Ordinary
                        && !worker.draining
                        && worker.tiers.contains(&tier)
                        && now - worker.at < HOST_TTL
                })
        })
    }

    pub(super) fn saver(&self, host: &str, tier: WorkerTier, extra: u32, now: Instant) -> Saver {
        let Some(report) = self.reports.get(host) else {
            return Saver::Unavailable("target_down");
        };
        if self.quarantined(host, WorkerKind::Check, now).is_some() {
            return Saver::Unavailable("target_down");
        }
        let checks = report
            .workers
            .iter()
            .filter(|(_, seen)| seen.kind == WorkerKind::Check);
        if checks.clone().next().is_none() {
            return Saver::Unavailable("no_check_worker");
        }
        let eligible = checks.filter(|(_, seen)| {
            !seen.draining && now - seen.at < HOST_TTL && seen.tiers.contains(&tier)
        });
        if eligible.clone().next().is_none() {
            return Saver::Unavailable("target_down");
        }
        if now - report.at >= HOST_TTL
            || report
                .host
                .mem_available
                .is_none_or(|bytes| bytes < MIN_CHECK_MEMORY)
        {
            return Saver::Unavailable("target_short");
        }
        if self
            .room(host, WorkerKind::Check, extra, now)
            .is_some_and(|room| room.refused)
        {
            return Saver::Unavailable("target_full");
        }
        let mut free = eligible.filter(|(worker, _)| {
            !self
                .leases
                .values()
                .any(|lease| lease.host == host && &lease.worker == *worker && lease.until > now)
        });
        let Some((_, first)) = free.next() else {
            return Saver::Unavailable("target_busy");
        };
        if first.claims > 0 || free.any(|(_, seen)| seen.claims > 0) {
            Saver::Waiting
        } else {
            Saver::Available
        }
    }

    pub(super) fn first_check_hosts(&self, tier: WorkerTier, now: Instant) -> HashSet<String> {
        let mut candidates: Vec<_> = self
            .reports
            .values()
            .filter(|report| {
                report.base.is_some()
                    && now - report.at < HOST_TTL
                    && report.host.memory_short != Some(true)
                    && self
                        .quarantined(&report.host.id, WorkerKind::Ordinary, now)
                        .is_none()
                    && first_check_workers(report, tier, now)
            })
            .collect();
        candidates.sort_by_key(|report| {
            (
                report.host.rank,
                std::cmp::Reverse(report.workers.len()),
                &report.host.id,
            )
        });
        let take = candidates.len().div_ceil(2);
        candidates
            .into_iter()
            .take(take)
            .map(|report| report.host.id.clone())
            .collect()
    }

    pub(super) fn reserve(&mut self, token: Uuid, worker: &WorkerIdentity, until: Instant) {
        if let Some(host) = &worker.host {
            self.leases.insert(
                token,
                HostedLease {
                    host: host.id.clone(),
                    worker: worker.worker.clone(),
                    kind: worker.kind,
                    until,
                    state: LeaseState::Local,
                    burst: worker.tier == WorkerTier::High
                        || worker.also_claim.contains(&WorkerTier::High),
                },
            );
        }
    }

    pub(super) fn renew(&mut self, token: Uuid, until: Instant, draining: bool) {
        if let Some(lease) = self.leases.get_mut(&token) {
            lease.until = until;
            if let Some(worker) = self
                .reports
                .get_mut(&lease.host)
                .and_then(|report| report.workers.get_mut(&lease.worker))
            {
                worker.at = Instant::now();
                worker.draining |= draining;
            }
        }
    }

    pub(super) fn lease_host(&self, token: Uuid) -> Option<String> {
        self.leases.get(&token).map(|lease| lease.host.clone())
    }

    pub(super) fn is_local_lease(&self, token: Uuid) -> bool {
        self.leases
            .get(&token)
            .is_some_and(|lease| lease.state == LeaseState::Local)
    }

    pub(super) fn release(&mut self, token: Uuid, spawned: bool) {
        if spawned {
            if let Some(lease) = self.leases.get_mut(&token) {
                lease.until = Instant::now() + RESULT_TTL;
                lease.state = LeaseState::Finishing;
            }
        } else {
            self.leases.remove(&token);
        }
    }

    pub(super) fn status(&self, now: Instant) -> Vec<HostStatus> {
        self.reports
            .values()
            .filter(|report| now - report.at < HOST_TTL)
            .map(|report| {
                let recent = report
                    .workers
                    .iter()
                    .filter(|(_, sighting)| now - sighting.at < HOST_TTL);
                let mut workers = 0;
                let mut check_workers = Vec::new();
                for (name, sighting) in recent {
                    if sighting.kind == WorkerKind::Ordinary {
                        workers += 1;
                    } else {
                        check_workers.push(CheckWorker {
                            worker: name.clone(),
                            draining: sighting.draining,
                            kind: sighting.kind,
                        });
                    }
                }
                HostStatus {
                    host: report.host.clone(),
                    age_s: ((now - report.at).as_secs_f64() * 10.0).round_ties_even() / 10.0,
                    quarantined: self.quarantined(&report.host.id, WorkerKind::Ordinary, now),
                    workers,
                    check_workers,
                }
            })
            .collect()
    }

    pub(super) fn burst_slots(&self, now: Instant) -> i32 {
        self.reports
            .iter()
            .filter(|(id, _)| self.quarantined(id, WorkerKind::Ordinary, now).is_none())
            .map(|(_, report)| {
                let count = report
                    .workers
                    .values()
                    .filter(|worker| {
                        worker.kind == WorkerKind::Ordinary
                            && !worker.draining
                            && worker.tiers.contains(&WorkerTier::High)
                            && now - worker.at < HOST_TTL
                    })
                    .count();
                i32::try_from(count).expect("host worker count fits i32")
            })
            .sum()
    }
}

fn first_check_workers(report: &Report, tier: WorkerTier, now: Instant) -> bool {
    let recent = report
        .workers
        .values()
        .filter(|sighting| !sighting.draining && now - sighting.at < HOST_TTL);
    recent.clone().any(|seen| seen.kind == WorkerKind::Check)
        && recent.clone().any(|seen| {
            seen.kind == WorkerKind::Ordinary
                && seen.tiers.contains(&WorkerTier::High)
                && seen.tiers.contains(&tier)
        })
}

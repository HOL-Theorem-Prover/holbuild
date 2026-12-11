mod ahead;
mod claims;
mod complete;
mod hosts;
mod locality;
mod lost;
mod missing;
mod queue;
mod ranking;
mod release;
mod spans;
mod sweep;

pub(crate) use claims::ClaimDelivery;
pub(crate) use complete::CompleteError;
pub(crate) use locality::theory_key;
pub(crate) use queue::Queue;

use std::collections::HashMap;
use std::io;
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use chrono::{DateTime, Utc};
use holbuild_core::{
    WorkerClaimRequest, WorkerHeartbeat, WorkerHost, WorkerIdentity, WorkerKind, WorkerTier,
};
use sqlx::{PgConnection, PgPool};
use tokio::sync::{Notify, oneshot};
use tokio::time::Instant;
use uuid::Uuid;

use crate::batches::Watches;
use crate::settings::{flag, parse, secs};

use self::claims::{ClaimResult, Poll};
use self::hosts::Hosts;
use self::lost::LeaseReturn;
use self::ranking::{Rankings, RunGate};

struct ClaimSettings {
    lease: Duration,
    lease_seconds: i32,
    run_slots: i64,
    run_floor: i64,
    priority_cap: i64,
    extra_checks: u32,
    ranking_ttl: Duration,
    pipeline: bool,
    locality: bool,
    max_interruptions: i32,
    max_attempts: i32,
    ahead_depth: Option<i32>,
    on_demand_hosts: usize,
}

impl ClaimSettings {
    fn load() -> io::Result<Self> {
        let run_slots: u32 = parse("RUN_SLOTS", 30)?;
        let lease_seconds = parse("LEASE_SECONDS", 120)?;
        let lease = u64::try_from(lease_seconds)
            .ok()
            .filter(|seconds| *seconds != 0)
            .map(Duration::from_secs)
            .ok_or_else(|| io::Error::other("REMOTE_EXEC_LEASE_SECONDS must be positive"))?;
        Ok(Self {
            lease,
            lease_seconds,
            run_slots: i64::from(run_slots),
            run_floor: i64::from(parse::<u32>("RUN_FLOOR", 0)?.min(run_slots)),
            priority_cap: i64::from(parse::<u32>("PRIORITY_CAP", 128)?),
            extra_checks: parse("CHECKS_ABOVE_BASE_PER_32", 3)?,
            ranking_ttl: secs("CLAIM_RANKING_SECONDS", 0.5)?,
            pipeline: flag("PIPELINE", true)?,
            locality: flag("LOCALITY", true)?,
            max_interruptions: parse("MAX_INTERRUPTIONS", 5)?,
            max_attempts: parse("MAX_ATTEMPTS", 3)?,
            ahead_depth: Some(parse("AHEAD_DEPTH", 1)?).filter(|depth| *depth != 0),
            on_demand_hosts: parse("ON_DEMAND_BURST_HOSTS", 1)?,
        })
    }
}

pub(crate) struct Work {
    db: PgPool,
    watches: Arc<Watches>,
    settings: ClaimSettings,
    rankings: Rankings,
    runs: RunGate,
    hosts: Mutex<Hosts>,
    locality: locality::Locality,
    ready: Notify,
    host_wakes: Mutex<HashMap<String, Weak<HostWakes>>>,
    standard_tier_mb: i32,
    releases: release::Releases,
    maintenance: sweep::Maintenance,
    ahead: ahead::Ahead,
    telemetry: queue::Telemetry,
    missing: missing::MissingInputs,
    spans: spans::Spans,
}

#[derive(Default)]
struct HostWakes {
    ordinary: Notify,
    checks: Notify,
}

impl Work {
    pub(crate) fn new(
        db: PgPool,
        settings: &crate::settings::Settings,
        watches: Arc<Watches>,
    ) -> io::Result<Self> {
        Ok(Self {
            db,
            watches,
            settings: ClaimSettings::load()?,
            rankings: Rankings::default(),
            runs: RunGate::default(),
            hosts: Mutex::default(),
            locality: locality::Locality::default(),
            ready: Notify::new(),
            host_wakes: Mutex::default(),
            standard_tier_mb: settings.standard_tier_mb,
            releases: release::Releases::new(settings.cache_nodes.clone()),
            maintenance: sweep::Maintenance::load()?,
            ahead: ahead::Ahead::default(),
            telemetry: queue::Telemetry::load()?,
            missing: missing::MissingInputs::default(),
            spans: spans::Spans::default(),
        })
    }

    pub(crate) fn changed(&self) {
        self.rankings.invalidate();
        self.runs.invalidate();
        self.ahead.changed();
        self.ready.notify_waiters();
    }

    fn host_notifications(&self, host: &str) -> Arc<HostWakes> {
        let mut wakes = self.host_wakes.lock().expect("host wakes mutex");
        let entry = wakes.entry(host.to_owned()).or_default();
        entry.upgrade().unwrap_or_else(|| {
            let wake = Arc::new(HostWakes::default());
            *entry = Arc::downgrade(&wake);
            wake
        })
    }

    pub(crate) fn host_changed(&self, host: &str, room_freed: bool) {
        let wakes = self.host_wakes.lock().expect("host wakes mutex");
        if let Some(wake) = wakes.get(host).and_then(Weak::upgrade) {
            wake.checks.notify_waiters();
            if room_freed {
                wake.ordinary.notify_one();
            }
        }
    }

    pub(crate) fn start_claim(
        self: &Arc<Self>,
        request: WorkerClaimRequest,
    ) -> io::Result<oneshot::Receiver<ClaimResult>> {
        let poll = Poll::new(request)?;
        if let Some(phases) = poll.request.phases {
            self.telemetry.report(phases)?;
        }
        let (mut client, receiver) = oneshot::channel();
        let work = Arc::clone(self);
        tokio::spawn(async move {
            let identity = poll.request.identity.clone();
            let arrived = poll.arrived;
            work.report(&identity, true, false);
            let _activity = work.claim_activity(&identity, poll.request.ahead);
            let result = work.poll(poll, &mut client).await;
            if let Ok(lease) = &result {
                let held = lease.as_ref().map(|delivery| delivery.token);
                if lease.is_none() && !client.is_closed() {
                    work.report(&identity, false, false);
                }
                if let Err(error) = work.release_unheld(&identity.worker, held, arrived).await {
                    let _answer = client.send(Err(error));
                    return;
                }
            }
            let _answer = client.send(result);
        });
        Ok(receiver)
    }

    pub(crate) fn worker_report(&self, worker: &WorkerIdentity, idle: bool, draining: bool) {
        self.report(worker, idle, draining);
        if let Some(host) = &worker.host {
            self.host_changed(&host.id, false);
        }
    }

    fn report(&self, worker: &WorkerIdentity, idle: bool, draining: bool) {
        let Some(host) = &worker.host else {
            return;
        };
        let mut hosts = self.hosts.lock().expect("host mutex");
        let now = Instant::now();
        let blocked = |hosts: &Hosts| {
            hosts.disk_quarantined(&host.id, now)
                || hosts
                    .room(
                        &host.id,
                        WorkerKind::Ordinary,
                        self.settings.extra_checks,
                        now,
                    )
                    .is_some_and(|room| room.refused)
        };
        let was_blocked = blocked(&hosts);
        hosts.report(worker, idle, draining, now);
        hosts.observe_worker(&self.spans, worker);
        if worker.kind == WorkerKind::Check
            && let Some(base) = worker.host_workers
        {
            self.spans.check_host(&host.id, base);
        }
        let room_freed = was_blocked && !blocked(&hosts);
        drop(hosts);
        if room_freed || draining {
            self.host_changed(&host.id, room_freed);
        }
    }

    pub(crate) async fn heartbeat(
        &self,
        token: Uuid,
        body: WorkerHeartbeat,
        arrived: DateTime<Utc>,
    ) -> Result<Option<i32>, sqlx::Error> {
        if let Some(host) = &body.host {
            let _reported = self
                .hosts
                .lock()
                .expect("host mutex")
                .observe(host, Instant::now());
        }
        let seconds = self.settings.lease_seconds;
        let worker = sqlx::query_file_scalar!("sql/work/heartbeat.sql", token, seconds)
            .fetch_optional(&self.db)
            .await?;
        let Some(worker) = worker else {
            return Ok(None);
        };
        self.hosts.lock().expect("host mutex").renew(
            token,
            Instant::now() + self.settings.lease,
            body.draining,
        );
        self.release_unheld(&worker, Some(token), arrived).await?;
        Ok(Some(seconds))
    }

    fn release_room(&self, token: Uuid, spawned: bool) {
        let mut hosts = self.hosts.lock().expect("host mutex");
        let host = (!spawned).then(|| hosts.lease_host(token)).flatten();
        hosts.release(token, spawned);
        drop(hosts);
        if let Some(host) = host {
            self.host_changed(&host, true);
        }
    }

    async fn release_unheld(
        &self,
        worker: &str,
        held: Option<Uuid>,
        arrived: DateTime<Utc>,
    ) -> Result<(), sqlx::Error> {
        let stale = sqlx::query_file!("sql/work/unheld_leases.sql", worker, held, arrived)
            .fetch_all(&self.db)
            .await?;
        for lease in stale {
            self.return_lease(lease.batch_id, lease.attempt_token, LeaseReturn::Unheld)
                .await?;
        }
        Ok(())
    }

    async fn give_back(&self, batch: Uuid, token: Uuid) -> Result<(), sqlx::Error> {
        self.return_lease(batch, token, LeaseReturn::Unanswered)
            .await
    }

    pub(crate) async fn outlined(&self, token: Uuid) -> Result<(), sqlx::Error> {
        let found = sqlx::query_file_scalar!("sql/work/outlined.sql", token)
            .fetch_optional(&self.db)
            .await?;
        if found.is_some() {
            self.ahead.outlined(token);
            self.ready.notify_waiters();
        }
        Ok(())
    }

    pub(crate) async fn published(&self, token: Uuid, ok: bool) -> Result<(), sqlx::Error> {
        self.receipt(token, ok);
        sqlx::query_file!("sql/work/published.sql", token, ok)
            .execute(&self.db)
            .await?;
        Ok(())
    }
}

struct AttemptEnd<'a> {
    token: Uuid,
    outcome: &'a str,
    counted: &'a str,
    state: &'a str,
    expired: Option<DateTime<Utc>>,
    saved: bool,
    resume_kind: Option<&'a str>,
    start_read_at: Option<DateTime<Utc>>,
    start_mem_available: Option<i64>,
    release: bool,
}

impl AttemptEnd<'_> {
    async fn record(&self, db: &mut PgConnection) -> Result<(), sqlx::Error> {
        sqlx::query_file!(
            "sql/work/record_end.sql",
            self.token,
            self.outcome,
            self.counted,
            self.state,
            self.expired,
            self.saved,
            self.resume_kind,
            self.start_read_at,
            self.start_mem_available,
            self.release,
        )
        .execute(db)
        .await?;
        Ok(())
    }
}

fn kind(kind: WorkerKind) -> &'static str {
    match kind {
        WorkerKind::Ordinary => "ordinary",
        WorkerKind::Check => "check",
    }
}

fn tier_name(tier: WorkerTier) -> &'static str {
    match tier {
        WorkerTier::Standard => "standard",
        WorkerTier::High => "high",
    }
}

pub(crate) fn validate_identity(worker: &WorkerIdentity) -> io::Result<Vec<String>> {
    if worker.kind == WorkerKind::Check && (worker.host.is_none() || worker.host_workers.is_none())
    {
        return Err(io::Error::other(
            "check workers require a host and its ordinary worker count",
        ));
    }
    if worker
        .host_workers
        .is_some_and(|count| count == 0 || i32::try_from(count).is_err())
    {
        return Err(io::Error::other(
            "host_workers must be a positive PostgreSQL integer",
        ));
    }
    if let Some(host) = &worker.host {
        validate_host(host)?;
    }
    Ok(std::iter::once(worker.tier)
        .chain(
            worker
                .also_claim
                .iter()
                .copied()
                .filter(|tier| *tier != worker.tier),
        )
        .map(|tier| tier_name(tier).to_owned())
        .collect())
}

pub(crate) fn validate_host(host: &WorkerHost) -> io::Result<()> {
    if host.id.chars().count() > 64
        || host.rank > 1_000
        || host
            .cpu_idle_pct
            .is_some_and(|cpu| !(0.0..=100.0).contains(&cpu))
        || [
            host.mem_total,
            host.mem_available,
            host.budget,
            host.reserved,
            host.leases,
            host.disk_free,
        ]
        .into_iter()
        .flatten()
        .any(|amount| amount > 1 << 53)
    {
        return Err(io::Error::other("host report is out of range"));
    }
    Ok(())
}

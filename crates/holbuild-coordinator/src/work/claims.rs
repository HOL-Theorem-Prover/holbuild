use std::collections::HashSet;
use std::io;
use std::sync::Arc;
use std::time::Duration;

use chrono::{DateTime, Utc};
use futures_util::future::{Either, select};
use holbuild_core::{InlineBlob, WorkerAheadParent, WorkerClaim, WorkerClaimRequest, WorkerKind};
use serde::Serialize;
use sqlx::types::Json;
use sqlx::{PgConnection, Transaction};
use tokio::sync::oneshot;
use tokio::time::{Instant, timeout_at};
use uuid::Uuid;

use super::hosts::{Demand, Room};
use super::locality::{Check, retry_interval};
use super::ranking::{self, Candidate};
use super::{Work, kind};

pub(super) struct CandidateAction {
    pub(super) input_key: String,
    pub(super) spec_sha256: String,
    pub(super) theory: String,
    pub(super) check_mark: Option<String>,
    pub(super) checkout: Option<String>,
    pub(super) claimable_at: Option<DateTime<Utc>>,
}

pub(super) struct ClaimPick<'a> {
    pub(super) batch: Uuid,
    pub(super) class: &'static str,
    pub(super) tier: &'a str,
    pub(super) action: CandidateAction,
    pub(super) parents: Vec<WorkerAheadParent>,
}

struct GrantRow {
    checkout: Option<String>,
    pipelined: bool,
    max_heap_mb: Option<i32>,
}

#[derive(Serialize)]
struct GrantObservation<'a> {
    tiers: &'a [String],
    kind: &'static str,
    rank: Option<i32>,
    host: Option<&'a str>,
    available: Option<i64>,
    observed_at: DateTime<Utc>,
    ahead: bool,
    locality: Option<String>,
    target: Option<&'a str>,
    saver: Option<&'a str>,
    dispatch: Option<&'static str>,
    workers: Option<i32>,
    children: Option<i32>,
    checks: Option<i32>,
    refused: Option<bool>,
}

pub(super) struct Poll {
    pub(super) request: WorkerClaimRequest,
    pub(super) arrived: DateTime<Utc>,
    pub(super) tiers: Vec<String>,
    deadline: Instant,
}

impl Poll {
    pub(super) fn new(request: WorkerClaimRequest) -> io::Result<Self> {
        let wait = Duration::try_from_secs_f64(request.wait_s)
            .ok()
            .filter(|wait| *wait <= Duration::from_secs(50))
            .ok_or_else(|| io::Error::other("wait_s must be from 0 to 50 seconds"))?;
        let tiers = super::validate_identity(&request.identity)?;
        Ok(Self {
            request,
            arrived: Utc::now(),
            tiers,
            deadline: Instant::now() + wait,
        })
    }

    fn host(&self) -> Option<&str> {
        self.request
            .identity
            .host
            .as_ref()
            .map(|host| host.id.as_str())
    }

    pub(super) fn is_check(&self) -> bool {
        self.request.identity.kind == WorkerKind::Check
    }
}

pub(crate) struct ClaimDelivery {
    work: Arc<Work>,
    batch: Uuid,
    pub(crate) token: Uuid,
    reply: Option<Box<WorkerClaim>>,
}

impl ClaimDelivery {
    pub(crate) fn deliver(mut self) -> WorkerClaim {
        *self.reply.take().expect("claim can only be delivered once")
    }
}

impl Drop for ClaimDelivery {
    fn drop(&mut self) {
        if self.reply.is_some() {
            let work = Arc::clone(&self.work);
            let (batch, token) = (self.batch, self.token);
            tokio::spawn(async move {
                if let Err(error) = work.give_back(batch, token).await {
                    eprintln!("giving back unanswered claim {token}: {error}");
                }
            });
        }
    }
}

pub(super) type ClaimResult = Result<Option<ClaimDelivery>, sqlx::Error>;

enum RunClaim {
    Granted(ClaimDelivery),
    PreferBuild,
    Empty,
}

enum BuildClaim {
    Granted(ClaimDelivery),
    Held,
    Empty,
}

struct ReadyBuild {
    present: bool,
}

impl Work {
    pub(super) async fn poll(
        self: &Arc<Self>,
        poll: Poll,
        client: &mut oneshot::Sender<ClaimResult>,
    ) -> ClaimResult {
        let host_wakes = poll.host().map(|host| self.host_notifications(host));
        let nearby = host_wakes.as_ref().map_or(&self.ready, |wakes| {
            if poll.is_check() {
                &wakes.checks
            } else {
                &wakes.ordinary
            }
        });
        let worker = poll.request.identity.worker.as_str();
        let category = kind(poll.request.identity.kind);
        let host = poll.host().unwrap_or_default();
        loop {
            let mut local = std::pin::pin!(nearby.notified());
            let mut ready = std::pin::pin!(self.ready.notified());
            local.as_mut().enable();
            let accepts_shared = host_wakes.is_some() && !poll.is_check();
            if accepts_shared {
                ready.as_mut().enable();
            }
            if client.is_closed() {
                return Ok(None);
            }
            let quarantine = self.quarantine(&poll);
            if quarantine == Some("failures") && self.probe(&poll) {
                return self.try_claim(&poll, client).await;
            }
            if quarantine.is_none() && self.allowed(&poll) {
                log::trace!("claim polled worker={worker:?} host={host:?} category={category:?}");
                if let Some(delivery) = self.try_claim(&poll, client).await? {
                    return Ok(Some(delivery));
                }
            }
            if Instant::now() >= poll.deadline || client.is_closed() {
                return Ok(None);
            }
            let shared = accepts_shared && quarantine.is_none() && self.allowed(&poll);
            let until = poll
                .deadline
                .min(Instant::now() + retry_interval(poll.host().is_some()));
            log::debug!(
                "claim parked worker={worker:?} host={host:?} category={category:?} quarantined={}",
                quarantine.is_some(),
            );
            let signal = async {
                if shared {
                    let _notice = select(ready, local).await;
                } else {
                    local.await;
                }
            };
            let reason = wait_for_claim(until, signal, client.closed()).await;
            log::debug!(
                "claim resumed worker={worker:?} host={host:?} category={category:?} reason={reason:?}"
            );
        }
    }

    pub(super) fn allowed(&self, poll: &Poll) -> bool {
        let identity = &poll.request.identity;
        let hosts = self.hosts.lock().expect("host mutex");
        let now = Instant::now();
        poll.host().is_none_or(|host| {
            !hosts.disk_quarantined(host, now)
                && hosts
                    .room(host, identity.kind, self.settings.extra_checks, now)
                    .is_none_or(|room| !room.refused)
        })
    }

    fn quarantine(&self, poll: &Poll) -> Option<&'static str> {
        self.hosts.lock().expect("host mutex").quarantined(
            poll.host()?,
            poll.request.identity.kind,
            Instant::now(),
        )
    }

    fn probe(&self, poll: &Poll) -> bool {
        let identity = &poll.request.identity;
        poll.host().is_some_and(|host| {
            self.hosts.lock().expect("host mutex").can_probe(
                host,
                &identity.worker,
                identity.kind,
                Instant::now(),
            )
        })
    }

    async fn try_claim(
        self: &Arc<Self>,
        poll: &Poll,
        client: &oneshot::Sender<ClaimResult>,
    ) -> ClaimResult {
        if poll.is_check() && !poll.host().is_some_and(|host| self.check_on_host(host)) {
            return Ok(None);
        }
        if !poll.is_check()
            && let RunClaim::Granted(lease) = self.claim_run(poll, client, false).await?
        {
            return Ok(Some(lease));
        }
        loop {
            match self.claim_build(poll, client).await? {
                BuildClaim::Granted(lease) => return Ok(Some(lease)),
                BuildClaim::Held => return Ok(None),
                BuildClaim::Empty if poll.is_check() || client.is_closed() => return Ok(None),
                BuildClaim::Empty => {}
            }
            if let Some(lease) = self.claim_ahead(poll, client, None).await? {
                return Ok(Some(lease));
            }
            match self.claim_run(poll, client, true).await? {
                RunClaim::Granted(lease) => return Ok(Some(lease)),
                RunClaim::Empty => return Ok(None),
                RunClaim::PreferBuild => self.rankings.invalidate(),
            }
        }
    }

    async fn claim_build(
        self: &Arc<Self>,
        poll: &Poll,
        client: &oneshot::Sender<ClaimResult>,
    ) -> Result<BuildClaim, sqlx::Error> {
        let ranking = self
            .rankings
            .build(&self.db, &poll.tiers, &self.settings)
            .await?;
        let accepted: Vec<_> = ranking
            .candidates
            .iter()
            .filter(|candidate| {
                !self
                    .releases
                    .settling(candidate.batch_id, &candidate.input_key)
                    && self.allows_check(
                        &candidate.check(),
                        poll.request.identity.kind,
                        poll.host(),
                    )
            })
            .collect();
        let mut tried = HashSet::new();
        let local = poll
            .host()
            .filter(|_| !poll.is_check() && self.settings.locality)
            .map(|host| {
                move |candidate: &Candidate| self.local_build_level(&candidate.check(), host)
            });
        while let Some(mut turn) = self.rankings.next(
            &ranking,
            accepted.iter().copied().filter(|candidate| {
                !tried.contains(&(candidate.batch_id, candidate.tier.as_str()))
            }),
            &poll.tiers,
            self.settings.priority_cap,
            local,
        ) {
            let candidate = turn.candidate;
            tried.insert((candidate.batch_id, candidate.tier.as_str()));
            let demand = Demand::for_tier(&candidate.tier, 1, false);
            if !self.host_may_build(poll, demand) {
                return Ok(BuildClaim::Held);
            }
            if client.is_closed() {
                return Ok(BuildClaim::Held);
            }
            if let Some(lease) = self.claim_ahead(poll, client, Some(&mut turn)).await? {
                return Ok(BuildClaim::Granted(lease));
            }
            let tx = self.db.begin().await?;
            if !self.allowed(poll) || client.is_closed() {
                return Ok(BuildClaim::Held);
            }
            if let Some(lease) = self
                .claim_candidate(tx, candidate, poll, "build", client)
                .await?
            {
                if turn.granted() {
                    self.telemetry
                        .locality
                        .lock()
                        .expect("locality counters mutex")
                        .claims += 1;
                }
                return Ok(BuildClaim::Granted(lease));
            }
        }
        if accepted.len() != ranking.candidates.len() {
            return Ok(BuildClaim::Held);
        }
        Ok(BuildClaim::Empty)
    }

    async fn claim_run(
        self: &Arc<Self>,
        poll: &Poll,
        client: &oneshot::Sender<ClaimResult>,
        builds_first: bool,
    ) -> Result<RunClaim, sqlx::Error> {
        let slots = if builds_first {
            self.settings.run_slots
        } else {
            self.settings.run_floor
        };
        let Some(mut admission) = self
            .runs
            .admit(&self.db, &poll.tiers, slots, self.settings.ranking_ttl)
            .await?
        else {
            return Ok(RunClaim::Empty);
        };
        if client.is_closed() {
            return Ok(RunClaim::Empty);
        }
        if builds_first
            && ready_build!(ReadyBuild, &poll.tiers)
                .fetch_one(&mut *admission.tx)
                .await?
                .present
        {
            return Ok(RunClaim::PreferBuild);
        }
        let rows = ranking::candidates(&mut admission.tx, "run", &poll.tiers, slots).await?;
        for candidate in &rows {
            let Some(action) = lock_action(&mut admission.tx, candidate, "run").await? else {
                continue;
            };
            let lease = self
                .grant(
                    admission.tx,
                    poll,
                    ClaimPick {
                        batch: candidate.batch_id,
                        action,
                        class: "run",
                        tier: &candidate.tier,
                        parents: Vec::new(),
                    },
                    client,
                )
                .await?;
            return Ok(lease.map_or(RunClaim::Empty, RunClaim::Granted));
        }
        Ok(RunClaim::Empty)
    }

    async fn claim_candidate(
        self: &Arc<Self>,
        mut tx: Transaction<'_, sqlx::Postgres>,
        candidate: &Candidate,
        poll: &Poll,
        class: &'static str,
        client: &oneshot::Sender<ClaimResult>,
    ) -> ClaimResult {
        let Some(action) = lock_action(&mut tx, candidate, class).await? else {
            return Ok(None);
        };
        let checked = action.check(candidate.batch_id, &candidate.tier);
        if self
            .releases
            .settling(candidate.batch_id, &action.input_key)
            || !self.allows_check(&checked, poll.request.identity.kind, poll.host())
        {
            return Ok(None);
        }
        self.grant(
            tx,
            poll,
            ClaimPick {
                batch: candidate.batch_id,
                action,
                class,
                tier: &candidate.tier,
                parents: Vec::new(),
            },
            client,
        )
        .await
    }

    pub(super) async fn grant(
        self: &Arc<Self>,
        mut tx: Transaction<'_, sqlx::Postgres>,
        poll: &Poll,
        pick: ClaimPick<'_>,
        client: &oneshot::Sender<ClaimResult>,
    ) -> ClaimResult {
        let action = &pick.action;
        let token = Uuid::new_v4();
        let lease = self.settings.lease;
        let reserved = Reservation::acquire(self, token, poll);
        let Some(mut reserved) = reserved else {
            return Ok(None);
        };
        if client.is_closed() {
            return Ok(None);
        }
        let row = sqlx::query_file_as!(
            GrantRow,
            "sql/work/lease_action.sql",
            pick.batch,
            action.input_key,
            poll.request.identity.worker,
            !pick.parents.is_empty()
        )
        .fetch_one(&mut *tx)
        .await?;
        self.record_grant(&mut tx, poll, &pick, &reserved).await?;
        let inline = inline_blobs(&mut tx, pick.batch).await?;
        tx.commit().await?;
        reserved.committed = true;
        if row.pipelined {
            self.ready.notify_one();
        }
        let last_host = pick.class == "build"
            && self.record_local_claim(&action.check(pick.batch, pick.tier).key(), poll.host());
        let action = pick.action;
        let reply = WorkerClaim {
            attempt_token: token.to_string(),
            spec_sha256: action.spec_sha256,
            input_key: action.input_key,
            theory: action.theory,
            lease_s: lease,
            batch_id: Some(pick.batch.to_string()),
            max_heap_mb: row.max_heap_mb.and_then(|mb| u64::try_from(mb).ok()),
            ahead_parents: pick.parents,
            pipeline: self.settings.pipeline && row.pipelined,
            last_host,
            checkout: row.checkout,
            inline,
        };
        Ok(Some(ClaimDelivery {
            work: Arc::clone(self),
            batch: pick.batch,
            token,
            reply: Some(Box::new(reply)),
        }))
    }

    async fn record_grant(
        &self,
        tx: &mut PgConnection,
        poll: &Poll,
        pick: &ClaimPick<'_>,
        reservation: &Reservation<'_>,
    ) -> Result<(), sqlx::Error> {
        let action = &pick.action;
        let worker = &poll.request.identity;
        let mem = worker
            .host
            .as_ref()
            .and_then(|host| host.mem_available)
            .map(|bytes| i64::try_from(bytes).expect("host memory validation"));
        let check = action.check(pick.batch, pick.tier);
        let location = (pick.class == "build").then(|| check.key());
        let route = self.route(&check);
        let target = route.saver.as_deref().filter(|_| check.marked);
        let dispatch = if check.marked {
            route.dispatch(poll.host())
        } else {
            None
        };
        let room = reservation.room;
        let observation = GrantObservation {
            tiers: &poll.tiers,
            kind: kind(worker.kind),
            rank: worker.host.as_ref().map(|host| i32::from(host.rank)),
            host: poll.host(),
            available: mem,
            observed_at: poll.arrived,
            ahead: !pick.parents.is_empty(),
            locality: location,
            target,
            saver: route.saver.as_deref(),
            dispatch,
            workers: room.map(|room| room.workers),
            children: room.map(|room| room.children),
            checks: room.map(|room| room.checks),
            refused: room.map(|room| room.refused),
        };
        sqlx::query_file!(
            "sql/work/record_grant.sql",
            reservation.token,
            pick.batch,
            action.input_key,
            pick.class,
            action.spec_sha256,
            worker.worker,
            self.settings.lease_seconds,
            action.claimable_at,
            Json(observation) as Json<GrantObservation<'_>>,
        )
        .execute(tx)
        .await?;
        Ok(())
    }
}

async fn wait_for_claim(
    until: Instant,
    signal: impl Future<Output = ()>,
    disconnected: impl Future<Output = ()>,
) -> &'static str {
    match select(
        std::pin::pin!(timeout_at(until, signal)),
        std::pin::pin!(disconnected),
    )
    .await
    {
        Either::Left((Ok(()), _)) => "notification",
        Either::Left((Err(_), _)) => "timer",
        Either::Right(_) => "disconnect",
    }
}

impl CandidateAction {
    fn check<'a>(&'a self, batch: Uuid, tier: &'a str) -> Check<'a> {
        Check {
            batch,
            input_key: &self.input_key,
            theory: &self.theory,
            checkout: self.checkout.as_deref(),
            tier,
            claimable: self.claimable_at,
            marked: self.check_mark.is_some(),
        }
    }
}

struct Reservation<'a> {
    work: &'a Work,
    token: Uuid,
    room: Option<Room>,
    committed: bool,
}

impl<'a> Reservation<'a> {
    fn acquire(work: &'a Work, token: Uuid, poll: &Poll) -> Option<Self> {
        let mut hosts = work.hosts.lock().expect("host mutex");
        let now = Instant::now();
        let identity = &poll.request.identity;
        let room = poll
            .host()
            .and_then(|host| hosts.room(host, identity.kind, work.settings.extra_checks, now));
        if room.is_some_and(|room| room.refused) {
            return None;
        }
        hosts.reserve(token, identity, now + work.settings.lease);
        Some(Self {
            work,
            token,
            room,
            committed: false,
        })
    }
}

impl Drop for Reservation<'_> {
    fn drop(&mut self) {
        if !self.committed {
            self.work
                .hosts
                .lock()
                .expect("host mutex")
                .release(self.token, false);
        }
    }
}

async fn lock_action(
    db: &mut PgConnection,
    candidate: &Candidate,
    class: &str,
) -> Result<Option<CandidateAction>, sqlx::Error> {
    let mut taken = Vec::new();
    loop {
        let Some(action) = claim_action!(
            CandidateAction,
            candidate.batch_id,
            class,
            candidate.tier,
            &taken
        )
        .fetch_optional(&mut *db)
        .await?
        else {
            return Ok(None);
        };
        if class == "run" || available_key(db, &action).await? {
            return Ok(Some(action));
        }
        taken.push(action.input_key);
    }
}

pub(super) async fn available_key(
    db: &mut PgConnection,
    action: &CandidateAction,
) -> Result<bool, sqlx::Error> {
    if !sqlx::query_file_scalar!(
        "sql/work/lock_key.sql",
        action.input_key,
        action.spec_sha256
    )
    .fetch_one(&mut *db)
    .await?
    {
        return Ok(false);
    }
    let leased = sqlx::query_file_scalar!(
        "sql/work/key_leased.sql",
        action.input_key,
        action.spec_sha256
    )
    .fetch_one(db)
    .await?;
    Ok(!leased)
}

async fn inline_blobs(db: &mut PgConnection, batch: Uuid) -> Result<Vec<InlineBlob>, sqlx::Error> {
    let rows = sqlx::query_file!("sql/work/load_inline.sql", batch)
        .fetch_all(db)
        .await?;
    rows.into_iter()
        .map(|row| InlineBlob::new(row.content).map_err(sqlx::Error::Protocol))
        .collect()
}

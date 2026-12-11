use std::collections::{HashMap, HashSet};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, Weak};

use holbuild_core::WorkerAheadParent;
use sqlx::{PgConnection, PgPool};
use tokio::sync::{Mutex as AsyncMutex, OwnedMutexGuard};
use tokio::time::Instant;
use uuid::Uuid;

use super::claims::{CandidateAction, ClaimPick, ClaimResult, Poll, available_key};
use super::hosts::Demand;
use super::ranking::{Candidate, RankTurn};
use super::{ClaimSettings, Work};

const CLAIM_KEYS: usize = 32;
const OUTLINE_LIMIT: usize = 10_000;

#[derive(Default)]
pub(super) struct Ahead {
    generation: AtomicU64,
    outlines: Mutex<HashSet<Uuid>>,
    cached: AsyncMutex<Option<Arc<Reading>>>,
    turns: Mutex<HashMap<Uuid, Weak<AsyncMutex<()>>>>,
}

struct Reading {
    began: Instant,
    generation: u64,
    ranked: Mutex<Vec<Ranked>>,
}

#[derive(Clone)]
struct Ranked {
    batch_id: Uuid,
    input_key: String,
    tier: String,
    priority: i32,
    critical_depth: i32,
    descendant_count: i32,
    outlined: bool,
    spec_sha256: String,
}

struct AheadAction {
    input_key: String,
    spec_sha256: String,
    theory: String,
    checkout: Option<String>,
}

impl Reading {
    fn keys(&self, candidate: &Ranked, build: Option<&Candidate>, full: bool) -> Vec<String> {
        self.ranked
            .lock()
            .expect("ahead ranking mutex")
            .iter()
            .filter(|row| {
                row.batch_id == candidate.batch_id
                    && row.tier == candidate.tier
                    && (!full || row.outlined)
                    && outranks(row, build)
            })
            .take(CLAIM_KEYS)
            .map(|row| row.input_key.clone())
            .collect()
    }

    fn remove_grant(&self, batch: Uuid, key: &str, spec: &str, count: i64, cap: i64) -> bool {
        let mut rows = self.ranked.lock().expect("ahead ranking mutex");
        let outlined = rows
            .iter()
            .any(|row| row.batch_id == batch && row.input_key == key && row.outlined);
        let full = count + i64::from(!outlined) >= cap;
        rows.retain(|row| {
            (row.input_key != key || row.spec_sha256 != spec)
                && (!full || row.batch_id != batch || row.outlined)
        });
        full
    }
}

impl Ahead {
    pub(super) fn changed(&self) {
        self.generation.fetch_add(1, Ordering::Release);
    }

    pub(super) fn outlined(&self, token: Uuid) {
        let mut outlines = self.outlines.lock().expect("outline mutex");
        if outlines.len() >= OUTLINE_LIMIT
            && let Some(old) = outlines.iter().next().copied()
        {
            outlines.remove(&old);
        }
        outlines.insert(token);
        self.changed();
    }

    pub(super) fn ended(&self, token: Uuid) {
        self.outlines.lock().expect("outline mutex").remove(&token);
        self.changed();
    }

    pub(super) fn outline_tokens(&self) -> Vec<Uuid> {
        self.outlines
            .lock()
            .expect("outline mutex")
            .iter()
            .copied()
            .collect()
    }

    async fn read(
        &self,
        pool: &PgPool,
        settings: &ClaimSettings,
    ) -> Result<Arc<Reading>, sqlx::Error> {
        let asked = Instant::now();
        let mut cache = self.cached.lock().await;
        let generation = self.generation.load(Ordering::Acquire);
        if let Some(read) = cache.as_ref().filter(|read| {
            read.began >= asked
                || (read.generation == generation && read.began.elapsed() < settings.ranking_ttl)
        }) {
            return Ok(Arc::clone(read));
        }
        let began = Instant::now();
        let ranked = ahead_candidates!(Ranked, &self.outline_tokens(), settings.ahead_depth)
            .fetch_all(pool)
            .await?;
        let read = Arc::new(Reading {
            began,
            generation,
            ranked: Mutex::new(ranked),
        });
        *cache = Some(Arc::clone(&read));
        Ok(read)
    }

    async fn turn(&self, batch: Uuid) -> OwnedMutexGuard<()> {
        let turn = {
            let mut turns = self.turns.lock().expect("ahead turn mutex");
            turns.retain(|_, turn| turn.strong_count() > 0);
            let entry = turns.entry(batch).or_default();
            entry.upgrade().unwrap_or_else(|| {
                let turn = Arc::new(AsyncMutex::new(()));
                *entry = Arc::downgrade(&turn);
                turn
            })
        };
        turn.lock_owned().await
    }
}

impl Work {
    pub(super) async fn claim_ahead(
        self: &Arc<Self>,
        poll: &Poll,
        client: &tokio::sync::oneshot::Sender<ClaimResult>,
        mut build: Option<&mut RankTurn<'_>>,
    ) -> ClaimResult {
        if !poll.request.ahead || poll.is_check() || client.is_closed() || !self.allowed(poll) {
            return Ok(None);
        }
        let read = self.ahead.read(&self.db, &self.settings).await?;
        let ranked = read.ranked.lock().expect("ahead ranking mutex").clone();
        let mut tried = HashSet::new();
        for candidate in &ranked {
            let competing = build.as_ref().map(|turn| turn.candidate);
            let higher = competing.is_some_and(|row| row.priority < candidate.priority);
            if !poll.tiers.contains(&candidate.tier)
                || self
                    .releases
                    .settling(candidate.batch_id, &candidate.input_key)
                || !outranks(candidate, competing)
                || (higher && build.as_ref().is_some_and(|turn| !turn.allows_priority()))
                || !tried.insert((candidate.batch_id, candidate.tier.as_str()))
            {
                continue;
            }
            if let Some(outcome) = self
                .try_ahead(&read, candidate, poll, client, build.as_deref_mut())
                .await?
            {
                return Ok(Some(outcome));
            }
        }
        Ok(None)
    }

    async fn try_ahead(
        self: &Arc<Self>,
        read: &Reading,
        candidate: &Ranked,
        poll: &Poll,
        client: &tokio::sync::oneshot::Sender<ClaimResult>,
        mut build: Option<&mut RankTurn<'_>>,
    ) -> ClaimResult {
        let demand = Demand::for_tier(&candidate.tier, 1, true);
        if !self.host_may_build(poll, demand) {
            return Ok(None);
        }
        let _turn = self.ahead.turn(candidate.batch_id).await;
        if client.is_closed() || !self.allowed(poll) {
            return Ok(None);
        }
        let competing = build.as_ref().map(|turn| turn.candidate);
        let higher = competing.is_some_and(|row| row.priority < candidate.priority);
        if higher
            && build
                .as_mut()
                .is_some_and(|turn| !turn.charge_priority(self.settings.priority_cap))
        {
            return Ok(None);
        }
        let readings = self.rankings.readings();
        let outcome = self
            .claim_ahead_batch(read, candidate, competing, poll, client)
            .await?;
        if outcome.is_some() {
            for reading in readings {
                reading.note_ahead(candidate.batch_id, candidate.priority);
            }
        } else if let Some(turn) = build {
            turn.release_extra_priority();
        }
        Ok(outcome)
    }

    async fn claim_ahead_batch(
        self: &Arc<Self>,
        read: &Reading,
        candidate: &Ranked,
        build: Option<&Candidate>,
        poll: &Poll,
        client: &tokio::sync::oneshot::Sender<ClaimResult>,
    ) -> ClaimResult {
        let batch = candidate.batch_id;
        let eligible = read.keys(candidate, build, false);
        if eligible.is_empty() {
            return Ok(None);
        }
        let mut tx = self.db.begin().await?;
        let cap = sqlx::query_file_scalar!("sql/ahead_batch.sql", batch)
            .fetch_optional(&mut *tx)
            .await?
            .flatten();
        let Some(cap) = cap else {
            return Ok(None);
        };
        let outlines = self.ahead.outline_tokens();
        let count = count_waiting_ahead!(Waiting, &outlines, batch)
            .fetch_one(&mut *tx)
            .await?
            .waiting;
        let full = count >= i64::from(cap);
        let keys = if full {
            read.keys(candidate, build, true)
        } else {
            eligible
        };
        if keys.is_empty() || client.is_closed() {
            return Ok(None);
        }
        let search = Search {
            batch,
            keys: &keys,
            outlines: &outlines,
            depth: self.settings.ahead_depth,
            tier: &candidate.tier,
            full,
        };
        let Some(action) = search.pick(&mut tx).await? else {
            return Ok(None);
        };
        let parents = ahead_parents!(
            WorkerAheadParent,
            &outlines,
            batch,
            std::slice::from_ref(&action.input_key),
            self.settings.ahead_depth
        )
        .fetch_all(&mut *tx)
        .await?;
        let key = action.input_key.clone();
        let spec = action.spec_sha256.clone();
        let leased = self
            .grant(
                tx,
                poll,
                ClaimPick {
                    batch,
                    action,
                    class: "build",
                    tier: &candidate.tier,
                    parents,
                },
                client,
            )
            .await?;
        if leased.is_some() && !read.remove_grant(batch, &key, &spec, count, i64::from(cap)) {
            self.ahead.changed();
            self.ready.notify_one();
        }
        Ok(leased)
    }
}

struct Waiting {
    waiting: i64,
}

struct Search<'a> {
    batch: Uuid,
    keys: &'a [String],
    outlines: &'a [Uuid],
    depth: Option<i32>,
    tier: &'a str,
    full: bool,
}

impl Search<'_> {
    async fn pick(&self, db: &mut PgConnection) -> Result<Option<CandidateAction>, sqlx::Error> {
        let mut taken = Vec::new();
        loop {
            let picked = claim_ahead_action!(
                AheadAction,
                self.outlines,
                self.batch,
                self.keys,
                self.depth,
                self.tier,
                &taken,
                self.full
            )
            .fetch_optional(&mut *db)
            .await?;
            let Some(picked) = picked else {
                return Ok(None);
            };
            let action = CandidateAction {
                input_key: picked.input_key,
                spec_sha256: picked.spec_sha256,
                theory: picked.theory,
                checkout: picked.checkout,
                check_mark: None,
                claimable_at: None,
            };
            if available_key(db, &action).await? {
                return Ok(Some(action));
            }
            taken.push(action.input_key);
        }
    }
}

fn outranks(ahead: &Ranked, build: Option<&Candidate>) -> bool {
    build.is_none_or(|build| {
        ahead.priority > build.priority
            || (ahead.batch_id == build.batch_id
                && ahead.tier == build.tier
                && (ahead.critical_depth, ahead.descendant_count)
                    > (build.critical_depth, build.descendant_count))
    })
}

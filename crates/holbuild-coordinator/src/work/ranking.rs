use std::cmp::Reverse;
use std::collections::HashMap;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use chrono::{DateTime, Utc};
use sqlx::{PgConnection, PgPool};
use tokio::sync::Mutex as AsyncMutex;
use tokio::time::Instant;
use uuid::Uuid;

use super::ClaimSettings;
use super::locality::Check;

const LOCALITY_WINDOW: usize = 8;
const MAX_PASSES: usize = 10_000;
type PassCounts = Mutex<HashMap<(Uuid, String), usize>>;

pub(super) struct Candidate {
    pub(super) batch_id: Uuid,
    pub(super) tier: String,
    pub(super) input_key: String,
    pub(super) priority: i32,
    pub(super) running: i64,
    pub(super) last_claimed_at: Option<DateTime<Utc>>,
    pub(super) running_priority: i64,
    pub(super) created_at: DateTime<Utc>,
    pub(super) checkout: Option<String>,
    pub(super) theory: String,
    pub(super) critical_depth: i32,
    pub(super) descendant_count: i32,
    pub(super) check_mark: Option<String>,
    pub(super) claimable_at: Option<DateTime<Utc>>,
}

impl Candidate {
    pub(super) fn check(&self) -> Check<'_> {
        Check {
            batch: self.batch_id,
            input_key: &self.input_key,
            theory: &self.theory,
            checkout: self.checkout.as_deref(),
            tier: &self.tier,
            claimable: self.claimable_at,
            marked: self.check_mark.is_some(),
        }
    }
}

#[derive(Default)]
pub(super) struct Rankings {
    generation: AtomicU64,
    cached: Mutex<HashMap<Vec<String>, Arc<RankSlot>>>,
    passes: PassCounts,
}

#[derive(Default)]
struct RankSlot {
    reading: AsyncMutex<Option<Arc<Ranked>>>,
}

pub(super) struct Ranked {
    generation: u64,
    read_at: Instant,
    pub(super) candidates: Vec<Candidate>,
    entries: Mutex<Entries>,
}

struct Entries {
    active_priority: i64,
    batches: HashMap<Uuid, BatchRank>,
}

#[derive(Default)]
struct BatchRank {
    additional: i64,
    last_grant: Option<DateTime<Utc>>,
}

pub(super) struct RankTurn<'a> {
    ranking: &'a Ranked,
    passes: &'a PassCounts,
    pub(super) candidate: &'a Candidate,
    passed: Option<(Uuid, String)>,
    charged_priority: bool,
    capped: bool,
    granted: bool,
}

impl Drop for RankTurn<'_> {
    fn drop(&mut self) {
        let mut entries = self.ranking.entries.lock().expect("rank mutex");
        let batch = entries.batches.entry(self.candidate.batch_id).or_default();
        let mut passes = self.passes.lock().expect("locality pass mutex");
        if self.granted {
            batch.last_grant = Some(Utc::now());
            passes.remove(&self.candidate.identity());
        } else {
            batch.additional -= 1;
            entries.active_priority -= i64::from(self.charged_priority);
            if let Some(key) = &self.passed
                && let Some(n) = passes.get_mut(key)
            {
                *n = n.saturating_sub(1);
            }
        }
    }
}

impl RankTurn<'_> {
    pub(super) fn granted(mut self) -> bool {
        self.granted = true;
        self.passed.is_some()
    }

    pub(super) fn allows_priority(&self) -> bool {
        !self.capped
    }

    pub(super) fn charge_priority(&mut self, cap: i64) -> bool {
        let mut entries = self.ranking.entries.lock().expect("rank mutex");
        if self.capped || (entries.active_priority >= cap && !self.charged_priority) {
            return false;
        }
        if !self.charged_priority {
            entries.active_priority += 1;
            self.charged_priority = true;
        }
        true
    }

    pub(super) fn release_extra_priority(&mut self) {
        if self.charged_priority && self.candidate.priority == 0 {
            self.ranking
                .entries
                .lock()
                .expect("rank mutex")
                .active_priority -= 1;
            self.charged_priority = false;
        }
    }
}

impl Candidate {
    fn identity(&self) -> (Uuid, String) {
        (self.batch_id, self.tier.clone())
    }
}

impl Entries {
    fn band(&self, candidate: &Candidate, capped: bool) -> (Reverse<i32>, i64) {
        let extra = self
            .batches
            .get(&candidate.batch_id)
            .map_or(0, |row| row.additional);
        (
            Reverse(if capped { 0 } else { candidate.priority }),
            candidate.running + extra,
        )
    }

    fn order(&self, candidate: &Candidate, tiers: &[String], capped: bool) -> impl Ord + use<> {
        let last = self
            .batches
            .get(&candidate.batch_id)
            .and_then(|row| row.last_grant);
        (
            self.band(candidate, capped),
            last.or(candidate.last_claimed_at),
            candidate.created_at,
            candidate.batch_id,
            tiers.iter().position(|tier| tier == &candidate.tier),
        )
    }
}

struct Selection<'a> {
    candidates: Vec<&'a Candidate>,
    tiers: &'a [String],
    capped: bool,
}

impl<'a> Selection<'a> {
    fn choose_local(
        mut self,
        entries: &Entries,
        head: &'a Candidate,
        local_level: impl Fn(&Candidate) -> u8,
    ) -> Option<&'a Candidate> {
        let current = local_level(head);
        if current == 3 {
            return None;
        }
        let band = entries.band(head, self.capped);
        self.candidates
            .retain(|candidate| entries.band(candidate, self.capped) == band);
        let order = |candidate: &&Candidate| entries.order(candidate, self.tiers, self.capped);
        if self.candidates.len() > LOCALITY_WINDOW + 1 {
            self.candidates
                .select_nth_unstable_by_key(LOCALITY_WINDOW + 1, order);
            self.candidates.truncate(LOCALITY_WINDOW + 1);
        }
        self.candidates
            .into_iter()
            .filter_map(|candidate| {
                let level = local_level(candidate);
                (level > current).then_some((Reverse(level), candidate))
            })
            .min_by_key(|(level, candidate)| (*level, order(candidate)))
            .map(|(_, candidate)| candidate)
    }
}

impl Ranked {
    pub(super) fn note_ahead(&self, batch: Uuid, priority: i32) {
        let mut entries = self.entries.lock().expect("rank mutex");
        let rank = entries.batches.entry(batch).or_default();
        rank.additional += 1;
        rank.last_grant = Some(Utc::now());
        entries.active_priority += i64::from(priority > 0);
    }
}

impl Rankings {
    pub(super) fn next<'a>(
        &'a self,
        ranking: &'a Ranked,
        candidates: impl Iterator<Item = &'a Candidate>,
        tiers: &'a [String],
        priority_cap: i64,
        is_local: Option<impl Fn(&Candidate) -> u8>,
    ) -> Option<RankTurn<'a>> {
        let mut entries = ranking.entries.lock().expect("rank mutex");
        let capped = entries.active_priority >= priority_cap;
        let candidates: Vec<_> = candidates.collect();
        let head = *candidates
            .iter()
            .min_by_key(|row| entries.order(row, tiers, capped))?;
        let mut passes = self.passes.lock().expect("locality pass mutex");
        let key = head.identity();
        let local = is_local
            .filter(|_| passes.get(&key).copied().unwrap_or(0) < LOCALITY_WINDOW)
            .and_then(|local| {
                Selection {
                    candidates,
                    tiers,
                    capped,
                }
                .choose_local(&entries, head, local)
            });
        let candidate = local.unwrap_or(head);
        let skipped_head = local.map(|_| {
            if passes.len() >= MAX_PASSES {
                passes.retain(|_, count| *count > 0);
                if let Some(old) = passes.keys().next().cloned() {
                    passes.remove(&old);
                }
            }
            *passes.entry(key.clone()).or_default() += 1;
            key
        });
        entries
            .batches
            .entry(candidate.batch_id)
            .or_default()
            .additional += 1;
        let charged_priority = candidate.priority > 0;
        entries.active_priority += i64::from(charged_priority);
        Some(RankTurn {
            ranking,
            passes: &self.passes,
            candidate,
            passed: skipped_head,
            charged_priority,
            capped,
            granted: false,
        })
    }

    pub(super) fn invalidate(&self) {
        self.generation.fetch_add(1, Ordering::Release);
    }

    pub(super) fn readings(&self) -> Vec<Arc<Ranked>> {
        let generation = self.generation.load(Ordering::Acquire);
        self.cached
            .lock()
            .expect("rankings mutex")
            .values()
            .filter_map(|slot| {
                let read = slot.reading.try_lock().ok()?;
                read.as_ref()
                    .filter(|read| read.generation == generation)
                    .cloned()
            })
            .collect()
    }

    pub(super) async fn build(
        &self,
        db: &PgPool,
        tiers: &[String],
        settings: &ClaimSettings,
    ) -> Result<Arc<Ranked>, sqlx::Error> {
        let asked = Instant::now();
        let slot = Arc::clone(
            self.cached
                .lock()
                .expect("rankings mutex")
                .entry(tiers.to_vec())
                .or_default(),
        );
        let mut cache = slot.reading.lock().await;
        let generation = self.generation.load(Ordering::Acquire);
        if let Some(read) = cache.as_ref().filter(|read| {
            read.generation == generation
                && (read.read_at >= asked || read.read_at.elapsed() < settings.ranking_ttl)
        }) {
            return Ok(Arc::clone(read));
        }
        let read_at = Instant::now();
        let mut connection = db.acquire().await?;
        let candidates = candidates(&mut connection, "build", tiers, settings.run_slots).await?;
        let current = generation == self.generation.load(Ordering::Acquire);
        log::trace!(
            "build ranking read generation={generation} current={current} candidates={}",
            candidates.len()
        );
        let read = Arc::new(Ranked {
            generation,
            read_at,
            entries: Mutex::new(Entries {
                active_priority: candidates.first().map_or(0, |first| first.running_priority),
                batches: HashMap::new(),
            }),
            candidates,
        });
        if current {
            *cache = Some(Arc::clone(&read));
        }
        Ok(read)
    }
}

pub(super) async fn candidates(
    db: &mut PgConnection,
    class: &str,
    tiers: &[String],
    slots: i64,
) -> Result<Vec<Candidate>, sqlx::Error> {
    claim_candidates!(Candidate, &[class.to_owned()], slots, tiers)
        .fetch_all(db)
        .await
}

pub(super) struct RunAdmission<'a> {
    pub(super) tx: sqlx::Transaction<'a, sqlx::Postgres>,
    _turn: tokio::sync::MutexGuard<'a, ()>,
}

pub(super) struct RunGate {
    turn: AsyncMutex<()>,
    negatives: Mutex<HashMap<(Vec<String>, i64), Instant>>,
}

impl Default for RunGate {
    fn default() -> Self {
        Self {
            turn: AsyncMutex::new(()),
            negatives: Mutex::new(HashMap::new()),
        }
    }
}

impl RunGate {
    pub(super) fn invalidate(&self) {
        self.negatives.lock().expect("run cache mutex").clear();
    }

    pub(super) async fn admit<'a>(
        &'a self,
        db: &'a PgPool,
        tiers: &[String],
        slots: i64,
        cache_age: Duration,
    ) -> Result<Option<RunAdmission<'a>>, sqlx::Error> {
        let key = (tiers.to_vec(), slots);
        if slots == 0
            || self
                .negatives
                .lock()
                .expect("run cache mutex")
                .get(&key)
                .is_some_and(|seen| seen.elapsed() < cache_age)
        {
            return Ok(None);
        }
        let turn = self.turn.lock().await;
        let started = Instant::now();
        if self
            .negatives
            .lock()
            .expect("run cache mutex")
            .get(&key)
            .is_some_and(|seen| seen.elapsed() < cache_age)
        {
            return Ok(None);
        }
        let mut tx = db.begin().await?;
        if !available(&mut tx, tiers, slots).await? {
            self.negatives
                .lock()
                .expect("run cache mutex")
                .insert(key, started);
            return Ok(None);
        }
        sqlx::query_file!("sql/work/run_turn.sql")
            .execute(&mut *tx)
            .await?;
        if !available(&mut tx, tiers, slots).await? {
            return Ok(None);
        }
        Ok(Some(RunAdmission { tx, _turn: turn }))
    }
}

async fn available(
    db: &mut PgConnection,
    tiers: &[String],
    slots: i64,
) -> Result<bool, sqlx::Error> {
    sqlx::query_file_scalar!("sql/work/run_available.sql", tiers, slots)
        .fetch_one(db)
        .await
}

use std::collections::{BTreeMap, HashMap, VecDeque};

use chrono::{DateTime, TimeDelta, Utc};
use serde::{Deserialize, Serialize};
use sqlx::{PgConnection, PgPool};
use uuid::Uuid;

const HOLD: TimeDelta = TimeDelta::milliseconds(500);
const MEMORY_WINDOW: TimeDelta = TimeDelta::seconds(30);
const MEMORY_FLOOR: i64 = 6 << 30;
const START_CHARGE: i64 = 3 << 30;

#[derive(Clone, Copy, Deserialize)]
pub(crate) struct Window {
    pub(crate) since: DateTime<Utc>,
    pub(crate) until: DateTime<Utc>,
}

#[derive(Serialize)]
pub(crate) struct Summary {
    #[serde(flatten)]
    counts: Totals,
    rechecks: u64,
    hits: u64,
    misses: BTreeMap<String, u64>,
    dispatch: BTreeMap<String, u64>,
    no_saved_state: u64,
    resume_kinds: BTreeMap<String, i64>,
    memory: BTreeMap<i32, MemoryCounts>,
    room: Vec<RoomCounts>,
    first_wait: Wait,
    recheck_wait: Wait,
}

#[derive(Default, Serialize)]
struct Totals {
    checks: i64,
    shape_checks: i64,
    satisfied_by_peer: i64,
}

#[derive(Serialize)]
struct RoomCounts {
    host_workers: Option<i32>,
    grants: i64,
    refused: i64,
}

#[derive(Default, Serialize)]
struct MemoryCounts {
    passed: u64,
    under_floor: u64,
    starting_charges: u64,
    no_evidence: u64,
}

#[derive(Serialize)]
struct Wait {
    median_seconds: Option<f64>,
    p90_seconds: Option<f64>,
}

impl Wait {
    fn new(mut waits: Vec<f64>) -> Self {
        waits.sort_unstable_by(f64::total_cmp);
        let len = waits.len();
        if len == 0 {
            return Self {
                median_seconds: None,
                p90_seconds: None,
            };
        }
        let last = len - 1;
        let median = f64::midpoint(waits[last / 2], waits[len / 2]);
        let tenths = last * 9;
        let at = tenths / 10;
        let remainder = u32::try_from(tenths % 10).expect("remainder less than 10");
        let p90 = if remainder == 0 {
            waits[at]
        } else {
            waits[at] + (waits[at + 1] - waits[at]) * f64::from(remainder) / 10.0
        };
        Self {
            median_seconds: Some(median),
            p90_seconds: Some(p90),
        }
    }
}

struct Check {
    attempt_token: Uuid,
    host: Option<String>,
    prior_saver: Option<String>,
    target: Option<String>,
    dispatch: Option<String>,
    ready_at: Option<DateTime<Utc>>,
    leased_at: DateTime<Utc>,
    recheck: bool,
    result_kind: String,
    saver: Option<String>,
    has_save: bool,
}

impl Check {
    fn held(&self) -> bool {
        self.ready_at.is_some_and(|at| self.leased_at - at > HOLD)
    }

    fn local(&self) -> bool {
        self.saver.is_some() && self.saver == self.host
    }

    fn miss(&self) -> &str {
        if self.result_kind == "refused" {
            "memory_refused"
        } else if self.result_kind == "no_result" {
            "no_result"
        } else if self.result_kind == "ran_after_refusal" {
            "memory_refused"
        } else if self.local() && self.held() {
            "held"
        } else if self.target.is_some()
            && self.host != self.target
            && let Some(dispatch) = &self.dispatch
        {
            dispatch
        } else if self.prior_saver.is_none() {
            "forgotten"
        } else {
            "state_elsewhere"
        }
    }
}

struct Grant {
    attempt_token: Uuid,
    prior_saver: String,
    leased_at: DateTime<Utc>,
    read_at: Option<DateTime<Utc>>,
    available: Option<i64>,
    workers: i32,
}

#[derive(Clone, Copy)]
enum Memory {
    Pass,
    UnderFloor,
    StartingCharges,
    NoEvidence,
}

impl Grant {
    fn evaluate(&self, starts: &mut VecDeque<DateTime<Utc>>) -> Memory {
        let since = self.leased_at - MEMORY_WINDOW;
        while starts.front().is_some_and(|at| *at <= since) {
            starts.pop_front();
        }
        let Some(available) = self.available.filter(|_| {
            self.read_at
                .is_some_and(|at| (since..=self.leased_at).contains(&at))
        }) else {
            return Memory::NoEvidence;
        };
        if available < MEMORY_FLOOR {
            return Memory::UnderFloor;
        }
        let recent = i64::try_from(starts.len()).expect("recent starts fit i64");
        if available - recent.saturating_mul(START_CHARGE) < MEMORY_FLOOR {
            return Memory::StartingCharges;
        }
        starts.push_back(self.leased_at);
        Memory::Pass
    }
}

impl MemoryCounts {
    fn add(&mut self, decision: Memory) {
        match decision {
            Memory::Pass => self.passed += 1,
            Memory::UnderFloor => self.under_floor += 1,
            Memory::StartingCharges => self.starting_charges += 1,
            Memory::NoEvidence => self.no_evidence += 1,
        }
    }
}

impl Window {
    pub(crate) async fn summarize(self, pool: &PgPool) -> Result<Summary, sqlx::Error> {
        let mut db = pool.begin().await?;
        sqlx::query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
            .execute(&mut *db)
            .await?;
        let result = self.read_summary(&mut db).await?;
        db.commit().await?;
        Ok(result)
    }

    async fn read_summary(self, db: &mut PgConnection) -> Result<Summary, sqlx::Error> {
        let counts = sqlx::query_file_as!(Totals, "sql/summary/totals.sql", self.since, self.until)
            .fetch_one(&mut *db)
            .await?;
        let grants = if counts.checks > 0 {
            self.grants(db).await?
        } else {
            HashMap::new()
        };
        let room = sqlx::query_file_as!(
            RoomCounts,
            "sql/summary/room_counts.sql",
            self.since,
            self.until
        )
        .fetch_all(&mut *db)
        .await?;
        let resume_kinds =
            sqlx::query_file!("sql/summary/resume_counts.sql", self.since, self.until)
                .fetch_all(&mut *db)
                .await?
                .into_iter()
                .map(|row| (row.resume_kind, row.attempts))
                .collect();
        let checks = sqlx::query_file_as!(
            Check,
            "sql/summary/judged_checks.sql",
            self.since,
            self.until
        )
        .fetch_all(db)
        .await?;
        Ok(Observation::new(counts, room, resume_kinds, grants).observe(&checks))
    }

    async fn grants(
        self,
        db: &mut PgConnection,
    ) -> Result<HashMap<Uuid, (i32, Memory)>, sqlx::Error> {
        let grants = sqlx::query_file_as!(
            Grant,
            "sql/summary/memory_grants.sql",
            self.since,
            self.until
        )
        .fetch_all(db)
        .await?;
        let mut starts = HashMap::<_, VecDeque<_>>::new();
        let mut memory = HashMap::new();
        for grant in &grants {
            let decision = grant.evaluate(starts.entry(grant.prior_saver.as_str()).or_default());
            if grant.leased_at >= self.since {
                memory.insert(grant.attempt_token, (grant.workers, decision));
            }
        }
        Ok(memory)
    }
}

struct Observation {
    summary: Summary,
    grants: HashMap<Uuid, (i32, Memory)>,
    first: Vec<f64>,
    recheck: Vec<f64>,
}

impl Observation {
    fn new(
        counts: Totals,
        room: Vec<RoomCounts>,
        resume_kinds: BTreeMap<String, i64>,
        grants: HashMap<Uuid, (i32, Memory)>,
    ) -> Self {
        Self {
            summary: Summary {
                counts,
                rechecks: 0,
                hits: 0,
                misses: BTreeMap::new(),
                dispatch: BTreeMap::new(),
                no_saved_state: 0,
                resume_kinds,
                memory: BTreeMap::new(),
                room,
                first_wait: Wait::new(Vec::new()),
                recheck_wait: Wait::new(Vec::new()),
            },
            grants,
            first: Vec::new(),
            recheck: Vec::new(),
        }
    }

    fn observe(mut self, checks: &[Check]) -> Summary {
        for check in checks {
            self.add(check);
        }
        self.summary.first_wait = Wait::new(self.first);
        self.summary.recheck_wait = Wait::new(self.recheck);
        self.summary
    }

    fn add(&mut self, check: &Check) {
        if let Some((workers, decision)) = self.grants.get(&check.attempt_token) {
            self.summary
                .memory
                .entry(*workers)
                .or_default()
                .add(*decision);
        }
        if let Some(dispatch) = &check.dispatch {
            *self.summary.dispatch.entry(dispatch.clone()).or_default() += 1;
        }
        if let Some(ready) = check.ready_at {
            let waits = if check.prior_saver.is_some() {
                &mut self.recheck
            } else {
                &mut self.first
            };
            waits.push((check.leased_at - ready).as_seconds_f64());
        }
        if check.recheck {
            self.summary.rechecks += 1;
            if !check.has_save {
                self.summary.no_saved_state += 1;
            } else if check.local() && !check.held() && check.result_kind != "refused" {
                self.summary.hits += 1;
            } else {
                *self
                    .summary
                    .misses
                    .entry(check.miss().to_owned())
                    .or_default() += 1;
            }
        }
    }
}

mod scale;

use std::collections::{BTreeSet, VecDeque};
use std::io;
use std::sync::Mutex;
use std::time::Duration;

use holbuild_core::WorkerPhases;
use serde::Serialize;
use tokio::time::Instant;
use uuid::Uuid;

use self::scale::{Scale, ScaleRun};
use super::Work;
use super::hosts::HostStatus;

const PHASE_WINDOW: Duration = Duration::from_secs(600);
const PHASE_REPORTS: usize = 100_000;

#[derive(Default, Serialize)]
struct Counts {
    waiting: i64,
    ready_standard: i64,
    ready_high: i64,
    running_standard: i64,
    running_high: i64,
    ready_run: i64,
    running_run: i64,
    ready_priority: i64,
    running_priority: i64,
    waiting_ahead_standard: i64,
    waiting_ahead_high: i64,
    #[serde(skip)]
    high_run: i64,
    #[serde(skip)]
    ready_high_run: i64,
    #[serde(skip)]
    packing: Packing,
}

#[derive(Clone, Copy, Default)]
pub(super) struct Packing {
    pub(super) builds: usize,
    pub(super) high_builds: usize,
    pub(super) standard_claimable: usize,
    pub(super) high_claimable: usize,
}

#[derive(Default)]
struct TrackedChecks {
    batches: Vec<Uuid>,
    keys: Vec<String>,
    held: Vec<bool>,
}

struct QueueRow {
    state: String,
    tier: String,
    class: String,
    prioritized: bool,
    count: i64,
    batch_id: Option<Uuid>,
    input_key: Option<String>,
}

impl Counts {
    fn add(&mut self, row: &QueueRow) {
        let n = row.count;
        let high = row.tier == "high";
        match (row.state.as_str(), high) {
            ("waiting", _) => self.waiting += n,
            ("ready", false) => self.ready_standard += n,
            ("ready", true) => self.ready_high += n,
            ("running", false) => self.running_standard += n,
            ("running", true) => self.running_high += n,
            ("ahead", false) => self.waiting_ahead_standard += n,
            ("ahead", true) => self.waiting_ahead_high += n,
            _ => unreachable!("queue state constrained by schema"),
        }
        match (row.state.as_str(), row.class.as_str()) {
            ("ready", "run") => self.ready_run += n,
            ("running", "run") => self.running_run += n,
            ("ready", "build") if row.prioritized => self.ready_priority += n,
            ("running", "build") if row.prioritized => self.running_priority += n,
            _ => {}
        }
        if high && row.class == "run" && matches!(row.state.as_str(), "ready" | "running") {
            self.high_run += n;
            self.ready_high_run += i64::from(row.state == "ready") * n;
        }
    }

    fn demand(&self, warm: i64, run_slots: i64, cap: i64) -> i32 {
        let ready = self.ready_standard + self.ready_high;
        let running = self.running_standard + self.running_high;
        let runs = self.ready_run + self.running_run;
        let ahead = self.waiting_ahead_standard + self.waiting_ahead_high;
        let active = ready + running - ahead - runs + run_slots.min(runs);
        let active_high =
            self.ready_high + self.running_high - self.waiting_ahead_high - self.high_run
                + run_slots.min(self.high_run);
        i32::try_from((0.max(active - warm).max(active_high) + ahead).min(cap))
            .expect("burst cap is i32")
    }

    fn from_rows(rows: Vec<QueueRow>) -> Self {
        let mut counts = Self::default();
        let mut held = 0;
        let mut high_held = 0;
        for row in rows {
            match row.state.as_str() {
                "claimable" if row.tier == "high" => {
                    counts.packing.high_claimable = amount(row.count);
                }
                "claimable" => counts.packing.standard_claimable = amount(row.count),
                "tracked" if row.batch_id.is_some() && row.input_key.is_some() => {
                    held += row.count;
                    if row.tier == "high" {
                        high_held += row.count;
                    }
                }
                _ => counts.add(&row),
            }
        }
        counts.packing.builds =
            amount(counts.ready_standard + counts.ready_high - counts.ready_run - held);
        counts.packing.high_builds = amount(counts.ready_high - counts.ready_high_run - high_held);
        counts
    }
}

#[derive(Default, Serialize, Clone)]
pub(super) struct LocalityCounts {
    pub(super) claims: u64,
    pub(super) wakes: u64,
    pub(super) hosts_left: u64,
    pub(super) keys_left: u64,
    pub(super) keys_lost: u64,
    pub(super) hit_theory: u64,
    pub(super) hit_deps: u64,
    pub(super) missed_held: u64,
    pub(super) unheld: u64,
    pub(super) held_waits: u64,
    pub(super) held_ms_total: u64,
    pub(super) last_hit: u64,
    pub(super) last_unknown: u64,
    pub(super) last_above_line: u64,
    pub(super) last_hold_expired: u64,
    pub(super) last_unheld: u64,
    pub(super) last_not_waiting: u64,
    pub(super) last_reclaims: u64,
    pub(super) last_reclaim_ms_total: u64,
    pub(super) pending_registered: u64,
    pub(super) pending_finished: u64,
    pub(super) pending_failed: u64,
    pub(super) pending_replaced: u64,
    pub(super) pending_lost: u64,
    pub(super) pending_quarantined: u64,
    pub(super) pending_expired: u64,
    pub(super) pending_hit: u64,
    pub(super) pending_held: u64,
    pub(super) pending_held_ms_total: u64,
}

#[derive(Serialize)]
struct Phases {
    window_s: u64,
    reports: usize,
    seconds: WorkerPhases,
}

macro_rules! phases {
    ($calculation:ident, $($arg:expr),+ $(,)?) => {
        $calculation! {
            ($($arg),+)
            memory_wait claim idle lease release before_hol hol after_hol exec complete after_result
        }
    };
}

macro_rules! add {
    (($totals:expr,$phase:expr) $($field:ident)+) => {
        $( $totals.$field += $phase.$field; )+
    };
}

macro_rules! round {
    (($totals:expr) $($field:ident)+) => {
        $( $totals.$field = ($totals.$field * 10.0).round_ties_even() / 10.0; )+
    };
}

macro_rules! valid {
    (($phase:expr) $($field:ident)+) => {
        $( $phase.$field.is_finite() && $phase.$field >= 0.0 )&&+
    };
}

pub(super) struct Telemetry {
    phases: Mutex<VecDeque<(Instant, WorkerPhases)>>,
    pub(super) locality: Mutex<LocalityCounts>,
    scale: Scale,
    pub(super) packing: Mutex<Packing>,
}

impl Telemetry {
    pub(super) fn load() -> io::Result<Self> {
        Ok(Self {
            phases: Mutex::default(),
            locality: Mutex::default(),
            scale: Scale::load()?,
            packing: Mutex::default(),
        })
    }

    pub(super) fn warm(&self) -> usize {
        usize::try_from(self.scale.warm.max(0)).expect("worker count fits usize")
    }

    fn totals(&self, now: Instant) -> Phases {
        let mut phases = self.phases.lock().expect("phase mutex");
        while phases
            .front()
            .is_some_and(|(at, _)| now - *at >= PHASE_WINDOW)
        {
            phases.pop_front();
        }
        let mut sums = WorkerPhases::default();
        for (_, report) in &*phases {
            phases!(add, sums, report);
        }
        phases!(round, sums);
        Phases {
            window_s: PHASE_WINDOW.as_secs(),
            reports: phases.len(),
            seconds: sums,
        }
    }

    pub(super) fn report(&self, report: WorkerPhases) -> io::Result<()> {
        if !phases!(valid, report) {
            return Err(io::Error::other(
                "phase seconds must be finite and nonnegative",
            ));
        }
        let mut phases = self.phases.lock().expect("phase mutex");
        if phases.len() == PHASE_REPORTS {
            phases.pop_front();
        }
        phases.push_back((Instant::now(), report));
        Ok(())
    }
}

#[derive(Serialize)]
pub(crate) struct Queue {
    #[serde(flatten)]
    counts: Counts,
    run_slots: i64,
    run_floor: i64,
    priority_cap: i64,
    desired_burst_workers: i32,
    max_burst_workers: i32,
    hosts: Vec<HostStatus>,
    phases: Phases,
    scaler: Option<ScaleRun>,
    locality: LocalityCounts,
}

impl Work {
    fn tracked_checks(&self) -> TrackedChecks {
        let rankings = self.rankings.readings();
        let mut tracked = TrackedChecks::default();
        let mut seen = BTreeSet::new();
        for row in rankings.iter().flat_map(|read| &read.candidates) {
            let check = row.check();
            if check.marked && seen.insert((check.batch, check.input_key)) {
                tracked.batches.push(check.batch);
                tracked.keys.push(check.input_key.to_owned());
                tracked.held.push(self.route(&check).held());
            }
        }
        tracked
    }

    async fn queue_counts(&self, active: bool) -> Result<Counts, sqlx::Error> {
        let tracked = self.tracked_checks();
        let outlines = self.ahead.outline_tokens();
        let rows = if active {
            count_active!(
                QueueRow,
                &outlines,
                &tracked.batches,
                &tracked.keys,
                &tracked.held
            )
            .fetch_all(&self.db)
            .await?
        } else {
            count_unfinished!(
                QueueRow,
                &outlines,
                &tracked.batches,
                &tracked.keys,
                &tracked.held
            )
            .fetch_all(&self.db)
            .await?
        };
        let counts = Counts::from_rows(rows);
        *self.telemetry.packing.lock().expect("packing counts mutex") = counts.packing;
        Ok(counts)
    }

    pub(crate) async fn queue(&self) -> Result<Queue, sqlx::Error> {
        let counts = self.queue_counts(false).await?;
        let now = chrono::Utc::now();
        let desired = self
            .telemetry
            .scale
            .target(
                self.burst_demand(&counts),
                now,
                self.burst_slots(),
                &self.db,
            )
            .await?;
        let tick = Instant::now();
        let hosts = self.hosts.lock().expect("host mutex").status(tick);
        Ok(Queue {
            counts,
            run_slots: self.settings.run_slots,
            run_floor: self.settings.run_floor,
            priority_cap: self.settings.priority_cap,
            desired_burst_workers: desired,
            max_burst_workers: self.telemetry.scale.cap,
            hosts,
            phases: self.telemetry.totals(tick),
            scaler: self
                .telemetry
                .scale
                .last
                .lock()
                .expect("scale mutex")
                .clone(),
            locality: self
                .telemetry
                .locality
                .lock()
                .expect("locality mutex")
                .clone(),
        })
    }

    pub(super) async fn scale(&self) -> Result<(), sqlx::Error> {
        let counts = self.queue_counts(true).await?;
        self.telemetry
            .scale
            .update(self.burst_demand(&counts), self.burst_slots(), &self.db)
            .await
    }

    fn burst_demand(&self, counts: &Counts) -> i32 {
        let scale = &self.telemetry.scale;
        counts.demand(
            i64::from(scale.warm),
            self.settings.run_slots,
            i64::from(scale.cap),
        )
    }

    fn burst_slots(&self) -> i32 {
        self.hosts
            .lock()
            .expect("host mutex")
            .burst_slots(Instant::now())
    }
}

fn amount(count: i64) -> usize {
    usize::try_from(count.max(0)).expect("fleet count fits usize")
}

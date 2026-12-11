use std::collections::VecDeque;
use std::io;
use std::sync::Mutex;
use std::time::Duration;

use chrono::{DateTime, TimeDelta, Utc};
use serde::Serialize;
use sqlx::PgPool;

use crate::settings::{parse, secs};

pub(super) struct Scale {
    pub(super) cap: i32,
    pub(super) warm: i32,
    down_hold: TimeDelta,
    up_hold: TimeDelta,
    free: i32,
    command: Vec<String>,
    live: Mutex<VecDeque<Sample>>,
    pub(super) last: Mutex<Option<ScaleRun>>,
}

#[derive(Clone, Serialize)]
pub(super) struct ScaleRun {
    workers: i32,
    at: DateTime<Utc>,
    error: Option<String>,
}

#[derive(Clone, Copy)]
struct Sample {
    at: DateTime<Utc>,
    workers: i32,
}

impl Scale {
    pub(super) fn load() -> io::Result<Self> {
        let down = secs("SCALE_DOWN_HOLD_S", 900.0)?;
        let up = secs("SCALE_UP_HOLD_S", 0.0)?;
        let command = shlex::split(&parse("SCALE_CMD", String::new())?)
            .ok_or_else(|| io::Error::other("invalid quoting in REMOTE_EXEC_SCALE_CMD"))?;
        Ok(Self {
            cap: parse("MAX_BURST_WORKERS", 0)?,
            warm: parse("WARM_WORKERS", 0)?,
            down_hold: TimeDelta::from_std(down).map_err(io::Error::other)?,
            up_hold: TimeDelta::from_std(up).map_err(io::Error::other)?,
            free: parse("SCALE_UP_FREE_WORKERS", 0)?,
            command,
            live: Mutex::default(),
            last: Mutex::default(),
        })
    }

    fn window(&self) -> TimeDelta {
        (self.down_hold + self.up_hold) * 2
    }

    pub(super) async fn target(
        &self,
        demand: i32,
        now: DateTime<Utc>,
        slots: i32,
        db: &PgPool,
    ) -> Result<i32, sqlx::Error> {
        let history = self.history(demand, now, db).await?;
        let mut live = self.live.lock().expect("burst slots mutex");
        while live.back().is_some_and(|sample| sample.at >= now) {
            live.pop_back();
        }
        live.push_back(Sample {
            at: now,
            workers: slots,
        });
        while live
            .front()
            .is_some_and(|sample| sample.at < now - self.window())
        {
            live.pop_front();
        }
        let desired = self.held_target(&history, &live, now);
        Ok(desired)
    }

    async fn history(
        &self,
        demand: i32,
        now: DateTime<Utc>,
        db: &PgPool,
    ) -> Result<Vec<Sample>, sqlx::Error> {
        let ends = self.window().as_seconds_f64();
        let mut history = sqlx::query_file_as!(Sample, "sql/queue/demand_history.sql", now, ends)
            .fetch_all(db)
            .await?;
        history.push(Sample {
            at: now,
            workers: demand,
        });
        Ok(history)
    }

    fn held_target(&self, samples: &[Sample], slots: &VecDeque<Sample>, now: DateTime<Utc>) -> i32 {
        let since = now - self.down_hold;
        if self.up_hold.is_zero() {
            return samples
                .iter()
                .filter(|sample| (since..=now).contains(&sample.at))
                .map(|sample| sample.workers)
                .max()
                .unwrap_or(0)
                .clamp(0, self.cap);
        }
        let mut state = Holds::new(samples, slots);
        for at in 0..samples.len() {
            state.admit(at, self);
        }
        state
            .highs
            .iter()
            .find(|sample| sample.at >= since)
            .map_or(0, |sample| sample.workers)
    }

    pub(super) async fn update(
        &self,
        demand: i32,
        slots: i32,
        db: &PgPool,
    ) -> Result<(), sqlx::Error> {
        let now = Utc::now();
        let desired = self.target(demand, now, slots, db).await?;
        let window = self.window().as_seconds_f64();
        sqlx::query_file!("sql/queue/save_demand.sql", now, demand)
            .execute(db)
            .await?;
        sqlx::query_file!("sql/queue/prune_demand.sql", now, window)
            .execute(db)
            .await?;
        if self.command.is_empty()
            || self
                .last
                .lock()
                .expect("scale mutex")
                .as_ref()
                .is_some_and(|last| last.error.is_none() && last.workers == desired)
        {
            return Ok(());
        }
        let error = self
            .invoke(desired)
            .await
            .err()
            .map(|error| error.to_string());
        if let Some(error) = &error {
            eprintln!("scaling to {desired} burst workers failed: {error}");
        }
        *self.last.lock().expect("scale mutex") = Some(ScaleRun {
            workers: desired,
            at: now,
            error,
        });
        Ok(())
    }

    async fn invoke(&self, workers: i32) -> io::Result<()> {
        let result = tokio::time::timeout(
            Duration::from_secs(60),
            tokio::process::Command::new(&self.command[0])
                .args(&self.command[1..])
                .arg(workers.to_string())
                .kill_on_drop(true)
                .status(),
        )
        .await
        .map_err(io::Error::other)??;
        if result.success() {
            Ok(())
        } else {
            Err(io::Error::other(format!("scale command {result}")))
        }
    }
}

struct Holds<'a> {
    samples: &'a [Sample],
    slots: std::iter::Peekable<std::collections::vec_deque::Iter<'a, Sample>>,
    live: i32,
    first: usize,
    lows: VecDeque<usize>,
    highs: VecDeque<Sample>,
}

impl<'a> Holds<'a> {
    fn new(samples: &'a [Sample], slots: &'a VecDeque<Sample>) -> Self {
        Self {
            samples,
            slots: slots.iter().peekable(),
            live: 0,
            first: 0,
            lows: VecDeque::new(),
            highs: VecDeque::new(),
        }
    }

    fn admit(&mut self, index: usize, scale: &Scale) {
        let sample = self.samples[index];
        while self.slots.peek().is_some_and(|live| live.at <= sample.at) {
            self.live = self.slots.next().expect("peeked burst slots").workers;
        }
        let sustained = self.sustained(index, sample.at - scale.up_hold);
        while self
            .highs
            .front()
            .is_some_and(|old| old.at < sample.at - scale.down_hold)
        {
            self.highs.pop_front();
        }
        let held = self.highs.front().map_or(0, |old| old.workers);
        let workers = sample
            .workers
            .max(0)
            .min(self.live.max(held).max(scale.free).max(sustained))
            .min(scale.cap);
        while self.highs.back().is_some_and(|old| old.workers <= workers) {
            self.highs.pop_back();
        }
        self.highs.push_back(Sample { workers, ..sample });
    }

    fn sustained(&mut self, index: usize, since: DateTime<Utc>) -> i32 {
        while self.first < index && self.samples[self.first + 1].at <= since {
            self.first += 1;
        }
        while self.lows.front().is_some_and(|low| *low < self.first) {
            self.lows.pop_front();
        }
        while self
            .lows
            .back()
            .is_some_and(|low| self.samples[*low].workers >= self.samples[index].workers)
        {
            self.lows.pop_back();
        }
        self.lows.push_back(index);
        if self.samples[self.first].at > since {
            0
        } else {
            self.samples[*self.lows.front().expect("just pushed demand sample")].workers
        }
    }
}

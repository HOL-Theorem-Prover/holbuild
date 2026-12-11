use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use chrono::{DateTime, SubsecRound, TimeDelta, Utc};
use holbuild_core::WorkerTier;
use serde::Serialize;
use sqlx::types::Json;
use uuid::Uuid;

use super::{Work, tier_name};

pub(super) struct Spans {
    process: String,
    started: DateTime<Utc>,
    state: Mutex<State>,
    flushing: tokio::sync::Mutex<()>,
}

#[derive(Default)]
struct State {
    active: BTreeMap<(String, Option<String>), Span>,
    offered_bases: HashMap<String, (i32, DateTime<Utc>)>,
    opened: Vec<Span>,
    closed: Vec<Span>,
}

#[derive(Clone, Serialize)]
struct Span {
    host: String,
    worker: Option<String>,
    tiers: Option<Vec<&'static str>>,
    kind: String,
    state: &'static str,
    rank: i32,
    started_at: DateTime<Utc>,
    ended_at: Option<DateTime<Utc>>,
}

#[derive(Clone, Copy)]
pub(super) struct Observation<'a> {
    pub(super) host: &'a str,
    pub(super) worker: Option<&'a str>,
    pub(super) tiers: Option<&'a [WorkerTier]>,
    pub(super) kind: &'static str,
    pub(super) rank: u16,
    pub(super) state: Option<&'static str>,
}

impl Default for Spans {
    fn default() -> Self {
        Self {
            process: Uuid::new_v4().to_string(),
            started: Utc::now(),
            state: Mutex::default(),
            flushing: tokio::sync::Mutex::default(),
        }
    }
}

impl Spans {
    pub(super) fn observe(&self, observation: Observation<'_>, at: DateTime<Utc>) {
        let kind = format!("{}@{}", observation.kind, self.process);
        let mut current = self.state.lock().expect("span mutex");
        let key = (
            observation.host.to_owned(),
            observation.worker.map(str::to_owned),
        );
        if current
            .active
            .get(&key)
            .is_some_and(|span| Some(span.state) == observation.state && span.kind == kind)
        {
            return;
        }
        if let Some(mut old) = current.active.remove(&key) {
            old.ended_at = Some(at);
            current.closed.push(old);
        }
        let Some(state) = observation.state else {
            return;
        };
        let span = Span {
            host: key.0.clone(),
            worker: key.1.clone(),
            tiers: observation
                .tiers
                .map(|tiers| tiers.iter().copied().map(tier_name).collect()),
            kind,
            state,
            rank: i32::from(observation.rank),
            started_at: at,
            ended_at: (state == "gone").then_some(at),
        };
        if span.ended_at.is_none() {
            current.active.insert(key, span.clone());
        }
        current.opened.push(span);
    }

    pub(super) fn check_host(&self, host: &str, base: u32) {
        self.state.lock().expect("span mutex").base(
            host,
            i32::try_from(base).expect("validated host_workers"),
            Utc::now(),
        );
    }
}

impl State {
    fn base(&mut self, host: &str, count: i32, now: DateTime<Utc>) {
        if self
            .offered_bases
            .get(host)
            .is_some_and(|(previous, at)| *previous == count && now - *at < TimeDelta::seconds(30))
        {
            return;
        }
        self.offered_bases.insert(host.to_owned(), (count, now));
        self.opened.push(Span {
            host: host.to_owned(),
            worker: None,
            tiers: None,
            kind: "check-host".to_owned(),
            state: "observed",
            rank: count,
            started_at: now,
            ended_at: Some(now),
        });
    }

    fn snapshot(&mut self, now: DateTime<Utc>, stopping: bool) -> (Vec<Span>, Vec<Span>) {
        if stopping {
            for (_, mut span) in std::mem::take(&mut self.active) {
                span.ended_at = Some(now);
                self.closed.push(span);
            }
        }
        self.offered_bases
            .retain(|_, (_, at)| now - *at < TimeDelta::seconds(30));
        (self.opened.clone(), self.closed.clone())
    }
}

impl Work {
    pub(crate) async fn start_spans(
        self: &Arc<Self>,
    ) -> Result<tokio::task::JoinHandle<()>, sqlx::Error> {
        sqlx::query_file!(
            "sql/spans/epoch.sql",
            self.spans.process,
            self.spans.started
        )
        .execute(&self.db)
        .await?;
        let work = Arc::clone(self);
        Ok(tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(5)).await;
                if let Err(error) = work.flush_spans(false).await {
                    eprintln!("recording fleet observations: {error}");
                }
            }
        }))
    }

    pub(crate) async fn flush_spans(&self, stopping: bool) -> Result<(), sqlx::Error> {
        let _flushing = self.spans.flushing.lock().await;
        let now = Utc::now().trunc_subsecs(6);
        if !stopping {
            self.hosts
                .lock()
                .expect("host mutex")
                .observe_states(&self.spans, now);
        }
        let (opened, closed) = self
            .spans
            .state
            .lock()
            .expect("span mutex")
            .snapshot(now, stopping);
        let mut db = self.db.begin().await?;
        if !opened.is_empty() {
            sqlx::query_file!("sql/spans/open.sql", Json(&opened) as Json<&Vec<Span>>)
                .execute(&mut *db)
                .await?;
        }
        if !closed.is_empty() {
            sqlx::query_file!("sql/spans/close.sql", Json(&closed) as Json<&Vec<Span>>)
                .execute(&mut *db)
                .await?;
        }
        sqlx::query_file!(
            "sql/spans/update_epoch.sql",
            self.spans.process,
            self.spans.started,
            now,
            stopping
        )
        .execute(&mut *db)
        .await?;
        db.commit().await?;
        let mut state = self.spans.state.lock().expect("span mutex");
        state.opened.drain(..opened.len());
        state.closed.drain(..closed.len());
        Ok(())
    }
}

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use chrono::{DateTime, TimeDelta, Utc};
use holbuild_core::WorkerIdentity;
use serde::Serialize;
use sqlx::types::Json;
use uuid::Uuid;

use super::{Work, kind, tier_name};

pub(super) struct Spans {
    process: String,
    started: DateTime<Utc>,
    state: Mutex<State>,
    flushing: tokio::sync::Mutex<()>,
}

#[derive(Default)]
struct State {
    active: BTreeMap<(String, String), Span>,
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
    pub(super) fn observe(&self, identity: &WorkerIdentity, state: &'static str) {
        let Some(host) = &identity.host else {
            return;
        };
        let kind = format!("{}@{}", kind(identity.kind), self.process);
        let mut current = self.state.lock().expect("span mutex");
        let at = Utc::now();
        if let Some(base) = identity.host_workers {
            current.base(
                &host.id,
                i32::try_from(base).expect("validated host_workers"),
                at,
            );
        }
        let key = (host.id.clone(), identity.worker.clone());
        if current
            .active
            .get(&key)
            .is_some_and(|span| span.state == state && span.kind == kind)
        {
            return;
        }
        if let Some(mut old) = current.active.remove(&key) {
            old.ended_at = Some(at);
            current.closed.push(old);
        }
        let tiers = std::iter::once(identity.tier)
            .chain(identity.also_claim.iter().copied())
            .map(tier_name)
            .collect();
        let span = Span {
            host: host.id.clone(),
            worker: Some(identity.worker.clone()),
            tiers: Some(tiers),
            kind,
            state,
            rank: i32::from(host.rank),
            started_at: at,
            ended_at: None,
        };
        current.active.insert(key, span.clone());
        current.opened.push(span);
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
                tokio::time::sleep(Duration::from_secs(2)).await;
                if let Err(error) = work.flush_spans(false).await {
                    eprintln!("recording fleet observations: {error}");
                }
            }
        }))
    }

    pub(crate) async fn flush_spans(&self, stopping: bool) -> Result<(), sqlx::Error> {
        let _flushing = self.spans.flushing.lock().await;
        let now = Utc::now();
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

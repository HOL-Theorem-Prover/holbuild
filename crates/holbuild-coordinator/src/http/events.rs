use std::collections::{HashMap, HashSet};
use std::sync::{Arc, Mutex};

use axum::body::{Body, Bytes};
use axum::http::{StatusCode, header};
use axum::response::Response;
use holbuild_core::{BatchState, BatchStreamEvent};
use tokio::sync::watch;
use tokio::time::{Instant, sleep_until};
use uuid::Uuid;

use crate::batches::{ActionSnapshot, Snapshot, SnapshotRead};
use crate::errors::HttpError;
use crate::settings::EventSettings;

use super::Service;

#[derive(Default)]
pub(super) struct Watches(Mutex<HashMap<Uuid, watch::Sender<()>>>);

impl Watches {
    fn open(self: &Arc<Self>, id: Uuid) -> Watch {
        let mut watches = self.0.lock().expect("watch mutex");
        let sender = watches.entry(id).or_insert_with(|| watch::Sender::new(()));
        Watch {
            owner: Arc::clone(self),
            id,
            updates: sender.subscribe(),
        }
    }

    pub(super) fn changed(&self, id: Uuid) {
        if let Some(sender) = self.0.lock().expect("watch mutex").get(&id) {
            sender.send_replace(());
        }
    }
}

struct Watch {
    owner: Arc<Watches>,
    id: Uuid,
    updates: watch::Receiver<()>,
}

impl Watch {
    async fn written(&mut self) {
        if self.updates.changed().await.is_ok() {
            self.updates.mark_changed();
        }
    }
}

impl Drop for Watch {
    fn drop(&mut self) {
        let mut watches = self.owner.0.lock().expect("watch mutex");
        if watches[&self.id].receiver_count() == 1 {
            watches.remove(&self.id);
        }
    }
}

struct Schedule {
    last_read: Instant,
    last_line: Instant,
    credit: f64,
}

impl Schedule {
    fn new(settings: &EventSettings) -> Self {
        let now = Instant::now();
        Self {
            last_read: now,
            last_line: now,
            credit: f64::from(settings.burst) - 1.0,
        }
    }

    fn next_read(&self, settings: &EventSettings, written: bool) -> Instant {
        if written {
            self.last_read
                + settings
                    .spacing
                    .max(settings.poll.mul_f64((1.0 - self.credit).max(0.0)))
        } else {
            self.last_read + settings.fallback
        }
    }

    fn read(&mut self, settings: &EventSettings) {
        let now = Instant::now();
        self.credit = if settings.poll.is_zero() {
            0.0
        } else {
            let refilled =
                self.credit + (now - self.last_read).as_secs_f64() / settings.poll.as_secs_f64();
            (refilled.min(f64::from(settings.burst)) - 1.0).max(0.0)
        };
        self.last_read = now;
    }
}

pub(super) async fn response(service: Service, id: Uuid) -> Result<Response, HttpError> {
    let watch = service.watches.open(id);
    let first = SnapshotRead {
        id,
        since: "0",
        held_before: &HashSet::new(),
    }
    .read(&service.db)
    .await?
    .ok_or_else(|| HttpError::no_batch(id))?;
    Response::builder()
        .header(header::CONTENT_TYPE, "application/x-ndjson")
        .body(Body::from_stream(lines(service, watch, first)))
        .map_err(|error| HttpError::new(StatusCode::INTERNAL_SERVER_ERROR, error.to_string()))
}

fn lines(
    service: Service,
    mut watch: Watch,
    mut snapshot: Snapshot,
) -> impl futures_core::Stream<Item = Result<Bytes, serde_json::Error>> {
    async_stream::try_stream! {
        let settings = &service.settings.events;
        let mut schedule = Schedule::new(settings);
        let mut seen: HashMap<String, ActionSnapshot> = HashMap::new();
        let mut held = HashSet::new();
        loop {
            for action in std::mem::take(&mut snapshot.batch.actions) {
                if seen.get(&action.action.input_key) != Some(&action) {
                    seen.insert(action.action.input_key.clone(), action.clone());
                    if action.action.held_by.is_some() {
                        held.insert(action.action.input_key.clone());
                    } else {
                        held.remove(&action.action.input_key);
                    }
                    yield line(&BatchStreamEvent::Action(Box::new(action)))?;
                    schedule.last_line = Instant::now();
                }
            }
            if snapshot.batch.outcome.state != BatchState::Running {
                yield line(&BatchStreamEvent::Batch(snapshot.batch.outcome))?;
                return;
            }
            loop {
                let written = watch.updates.has_changed().unwrap_or_default();
                let read_at = schedule.next_read(settings, written);
                let keepalive = schedule.last_line + settings.keepalive;
                if Instant::now() >= keepalive {
                    yield Bytes::from_static(b"\n");
                    schedule.last_line = Instant::now();
                } else if Instant::now() >= read_at {
                    break;
                } else if written {
                    sleep_until(read_at.min(keepalive)).await;
                } else {
                    let _outcome = tokio::time::timeout_at(read_at.min(keepalive), watch.written()).await;
                }
            }
            watch.updates.mark_unchanged();
            schedule.read(settings);
            let request = SnapshotRead { id: watch.id, since: &snapshot.xmin, held_before: &held };
            match request.read(&service.db).await {
                Ok(Some(changed)) => snapshot = changed,
                Ok(None) => return,
                Err(error) => eprintln!("reading events of batch {} failed: {error}", watch.id),
            }
        }
    }
}

fn line(event: &BatchStreamEvent<ActionSnapshot>) -> Result<Bytes, serde_json::Error> {
    let mut bytes = serde_json::to_vec(event)?;
    bytes.push(b'\n');
    Ok(Bytes::from(bytes))
}

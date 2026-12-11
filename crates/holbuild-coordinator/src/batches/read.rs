use std::collections::{BTreeMap, HashMap, HashSet};

use chrono::{DateTime, Utc};
use holbuild_core::{ActionEvent, ActionState, BatchEvent, BatchReply};
use serde::Serialize;
use sqlx::{PgConnection, PgPool};
use uuid::Uuid;

use super::parse_batch_state;

include!(concat!(env!("OUT_DIR"), "/queries.rs"));

#[derive(Clone, PartialEq, Eq, Serialize)]
pub(crate) struct ActionSnapshot {
    #[serde(flatten)]
    pub(crate) action: ActionEvent,
    interruptions: u32,
    last_claimed_at: Option<String>,
    finished_at: Option<String>,
    worker: Option<String>,
}

pub(crate) struct Snapshot {
    pub(crate) batch: BatchReply<ActionSnapshot>,
    pub(crate) xmin: String,
}

struct ActionRow {
    input_key: String,
    theory: String,
    state: String,
    tier: String,
    attempts: i32,
    interruptions: i32,
    last_failure: Option<String>,
    log_sha256: Option<String>,
    failure_detail: Option<String>,
    last_claimed_at: Option<DateTime<Utc>>,
    finished_at: Option<DateTime<Utc>>,
    worker: Option<String>,
    timings: Option<String>,
    log_inline: Option<String>,
}

struct HoldRow {
    input_key: String,
    held_by: Uuid,
    held_since: Option<DateTime<Utc>>,
}

impl ActionRow {
    fn event(self, held: Option<&HoldRow>) -> Result<ActionSnapshot, sqlx::Error> {
        let timings: Option<BTreeMap<String, u64>> = self
            .timings
            .as_deref()
            .map(serde_json::from_str)
            .transpose()
            .map_err(|error| sqlx::Error::Decode(Box::new(error)))?;
        Ok(ActionSnapshot {
            action: ActionEvent {
                input_key: self.input_key,
                theory: self.theory,
                state: parse_action_state(&self.state)?,
                tier: Some(self.tier),
                attempts: parse_count(self.attempts)?,
                last_failure: self.last_failure,
                log_sha256: self.log_sha256,
                failure_detail: self.failure_detail,
                log_inline: self.log_inline,
                held_by: held.map(|hold| hold.held_by.to_string()),
                held_since: held
                    .and_then(|hold| hold.held_since)
                    .map(|time| time.to_rfc3339()),
                timings,
            },
            interruptions: parse_count(self.interruptions)?,
            last_claimed_at: self.last_claimed_at.map(|time| time.to_rfc3339()),
            finished_at: self.finished_at.map(|time| time.to_rfc3339()),
            worker: self.worker,
        })
    }
}

fn parse_action_state(state: &str) -> Result<ActionState, sqlx::Error> {
    match state {
        "waiting" => Ok(ActionState::Waiting),
        "ready" => Ok(ActionState::Ready),
        "running" => Ok(ActionState::Running),
        "done" => Ok(ActionState::Done),
        "failed" => Ok(ActionState::Failed),
        "cancelled" => Ok(ActionState::Cancelled),
        _ => Err(sqlx::Error::Protocol(format!(
            "unknown action state {state}"
        ))),
    }
}

fn parse_count(value: i32) -> Result<u32, sqlx::Error> {
    value
        .try_into()
        .map_err(|error| sqlx::Error::Decode(Box::new(error)))
}

pub(crate) struct SnapshotRead<'a> {
    pub(crate) id: Uuid,
    pub(crate) since: &'a str,
    pub(crate) held_before: &'a HashSet<String>,
}

impl SnapshotRead<'_> {
    pub(crate) async fn read(&self, pool: &PgPool) -> Result<Option<Snapshot>, sqlx::Error> {
        struct BatchRow {
            state: String,
            failure: Option<String>,
            xmin: String,
        }
        let mut tx = pool
            .begin_with("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY")
            .await?;
        let Some(row) = sqlx::query_file_as!(BatchRow, "sql/batches/batch_changes.sql", self.id)
            .fetch_optional(&mut *tx)
            .await?
        else {
            return Ok(None);
        };
        let actions = self.actions(&mut tx).await?;
        tx.commit().await?;
        Ok(Some(Snapshot {
            batch: BatchReply {
                batch_id: self.id.to_string(),
                outcome: BatchEvent {
                    state: parse_batch_state(&row.state)?,
                    failure: row.failure,
                },
                actions,
            },
            xmin: row.xmin,
        }))
    }

    async fn actions(&self, db: &mut PgConnection) -> Result<Vec<ActionSnapshot>, sqlx::Error> {
        let mut rows = changed_actions!(ActionRow, self.id, self.since)
            .fetch_all(&mut *db)
            .await?;
        let mut holds = HashMap::new();
        for row in sqlx::query_file_as!(HoldRow, "sql/batches/held_ready_actions.sql", self.id)
            .fetch_all(&mut *db)
            .await?
        {
            holds.entry(row.input_key.clone()).or_insert(row);
        }
        let changed: HashSet<_> = rows.iter().map(|row| row.input_key.as_str()).collect();
        let mut unchanged: Vec<_> = holds
            .keys()
            .chain(self.held_before)
            .filter(|key| !changed.contains(key.as_str()))
            .cloned()
            .collect();
        unchanged.sort_unstable();
        unchanged.dedup();
        if !unchanged.is_empty() {
            rows.extend(
                actions_of_keys!(ActionRow, &unchanged, self.id)
                    .fetch_all(db)
                    .await?,
            );
            rows.sort_unstable_by(|a, b| (&a.theory, &a.input_key).cmp(&(&b.theory, &b.input_key)));
        }
        rows.into_iter()
            .map(|row| {
                let held = holds.get(&row.input_key);
                row.event(held)
            })
            .collect()
    }
}

use std::collections::{BTreeMap, HashMap, HashSet};
use std::sync::Mutex;

use holbuild_core::{ActionResult, BatchEdge, MissingKind};
use sqlx::PgConnection;
use uuid::Uuid;

use crate::batches::{self, priorities_for};

use super::Work;
use super::complete::{Decision, LeasedAction, Refund, set_state, skip};

type MissingActions = BTreeMap<String, Vec<String>>;

#[derive(Default)]
pub(super) struct MissingInputs(Mutex<HashMap<Uuid, MissingActions>>);

impl MissingInputs {
    fn remember(&self, batch: Uuid, key: &str, missing: Vec<String>) {
        let mut batches = self.0.lock().expect("missing inputs mutex");
        if batches.len() >= 1_000
            && !batches.contains_key(&batch)
            && let Some(old) = batches.keys().next().copied()
        {
            batches.remove(&old);
        }
        batches
            .entry(batch)
            .or_default()
            .insert(key.to_owned(), missing);
    }

    pub(super) fn ended(&self, batch: Uuid, key: &str) {
        let mut batches = self.0.lock().expect("missing inputs mutex");
        if let Some(keys) = batches.get_mut(&batch) {
            keys.remove(key);
            if keys.is_empty() {
                batches.remove(&batch);
            }
        }
    }

    async fn also(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        first: &str,
        own: &[String],
    ) -> Result<String, sqlx::Error> {
        let remembered = self
            .0
            .lock()
            .expect("missing inputs mutex")
            .get(&batch)
            .cloned()
            .unwrap_or_default();
        let keys: Vec<_> = remembered.keys().cloned().collect();
        let unfinished = if keys.is_empty() {
            Vec::new()
        } else {
            sqlx::query_file_scalar!("sql/missing/remembered_unfinished.sql", batch, &keys)
                .fetch_all(db)
                .await?
        };
        let mut seen = HashSet::from([first]);
        let named: Vec<_> = own
            .iter()
            .chain(unfinished.iter().flat_map(|key| &remembered[key]))
            .map(String::as_str)
            .filter(|item| seen.insert(*item))
            .collect();
        Ok(if named.is_empty() {
            String::new()
        } else {
            format!("; also missing {}", named.join(", "))
        })
    }
}

struct Parent {
    theory: String,
    state: String,
}

struct Vertex {
    input_key: String,
    critical_depth: i32,
    descendant_count: i32,
}

impl Work {
    pub(super) async fn input_missing(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        action: &LeasedAction,
        result: &ActionResult,
    ) -> Result<Decision, sqlx::Error> {
        self.releases.forget();
        let mut named = result
            .missing
            .iter()
            .map(|item| format!("{} {}", item.kind, item.key));
        let first = named.next();
        let more: Vec<_> = named.collect();
        let parent_key = result
            .missing
            .first()
            .filter(|item| item.kind == MissingKind::Theory)
            .map(|item| item.key.as_str());
        let Some(key) = parent_key else {
            if action.attempts >= self.settings.max_attempts {
                return self
                    .resubmit(
                        db,
                        batch,
                        action,
                        first.as_deref().unwrap_or("an input"),
                        "",
                    )
                    .await;
            }
            return self
                .retry_missing(db, batch, action, first.into_iter().chain(more).collect())
                .await;
        };
        self.missing_parent(db, batch, action, key, more).await
    }

    async fn missing_parent(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        action: &LeasedAction,
        key: &str,
        more: Vec<String>,
    ) -> Result<Decision, sqlx::Error> {
        let parent = sqlx::query_file_as!(Parent, "sql/missing/parent.sql", batch, key)
            .fetch_optional(&mut *db)
            .await?;
        if let Some(parent) = &parent
            && matches!(parent.state.as_str(), "failed" | "cancelled")
        {
            skip(
                db,
                batch,
                &action.input_key,
                &format!("skipped because of {} ({key})", parent.theory),
            )
            .await?;
            sqlx::query_file!("sql/complete/finish_batch.sql", batch)
                .execute(db)
                .await?;
            return Ok(Decision::Cancelled);
        }
        let unfinished = parent
            .as_ref()
            .is_some_and(|parent| matches!(parent.state.as_str(), "waiting" | "ready" | "running"));
        if parent.is_some()
            && (unfinished || action.attempts < self.settings.max_attempts)
            && add_edge(db, batch, &action.input_key, key).await?
        {
            let refund = unfinished.then_some(if action.ahead_batch {
                Refund::Ahead
            } else {
                Refund::Attempt
            });
            self.missing.remember(batch, &action.input_key, more);
            self.retry_action(
                db,
                batch,
                &action.input_key,
                action.ahead_batch,
                refund,
                false,
            )
            .await?;
            self.requeue(db, batch, key).await?;
            return Ok(Decision::Retry(refund));
        }
        let first = format!("theory {key}");
        if action.attempts >= self.settings.max_attempts {
            let also = self.missing.also(db, batch, &first, &more).await?;
            let what = parent.map_or(first.clone(), |parent| {
                format!("{} ({first})", parent.theory)
            });
            return self.resubmit(db, batch, action, &what, &also).await;
        }
        self.retry_missing(
            db,
            batch,
            action,
            std::iter::once(first).chain(more).collect(),
        )
        .await
    }

    async fn retry_missing(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        action: &LeasedAction,
        named: Vec<String>,
    ) -> Result<Decision, sqlx::Error> {
        self.missing.remember(batch, &action.input_key, named);
        self.retry_action(
            db,
            batch,
            &action.input_key,
            action.ahead_batch,
            None,
            false,
        )
        .await?;
        Ok(Decision::Retry(None))
    }

    async fn resubmit(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        action: &LeasedAction,
        what: &str,
        also: &str,
    ) -> Result<Decision, sqlx::Error> {
        set_state(db, batch, &action.input_key, "failed", false).await?;
        let reason = format!(
            "resubmit: {} is still missing {what} after {} attempts{also}",
            action.theory, action.attempts
        );
        batches::end(db, batch, "failed", Some(&reason)).await?;
        Ok(Decision::Failed)
    }
}

async fn add_edge(
    db: &mut PgConnection,
    batch: Uuid,
    child: &str,
    parent: &str,
) -> Result<bool, sqlx::Error> {
    let mut edges = sqlx::query_file_as!(BatchEdge, "sql/missing/edges.sql", batch)
        .fetch_all(&mut *db)
        .await?;
    if edges
        .iter()
        .any(|edge| edge.input_key == child && edge.parent == parent)
    {
        return Ok(true);
    }
    edges.push(BatchEdge {
        input_key: child.to_owned(),
        parent: parent.to_owned(),
    });
    let vertices = sqlx::query_file_as!(Vertex, "sql/missing/vertices.sql", batch)
        .fetch_all(&mut *db)
        .await?;
    let keys = vertices.iter().map(|vertex| vertex.input_key.as_str());
    let Some(priorities) = priorities_for(keys, &edges) else {
        return Ok(false);
    };
    sqlx::query_file!("sql/missing/add_edge.sql", batch, child, parent)
        .execute(&mut *db)
        .await?;
    update_priorities(db, batch, vertices, priorities).await?;
    Ok(true)
}

async fn update_priorities(
    db: &mut PgConnection,
    batch: Uuid,
    vertices: Vec<Vertex>,
    priorities: Vec<crate::batches::Priority>,
) -> Result<(), sqlx::Error> {
    let mut changed = Vec::new();
    let mut depths = Vec::new();
    let mut descendants = Vec::new();
    for (old, new) in vertices.into_iter().zip(priorities) {
        if old.critical_depth != new.depth || old.descendant_count != new.descendants {
            changed.push(old.input_key);
            depths.push(new.depth);
            descendants.push(new.descendants);
        }
    }
    if !changed.is_empty() {
        sqlx::query_file!(
            "sql/missing/priorities.sql",
            batch,
            &changed,
            &depths,
            &descendants
        )
        .execute(db)
        .await?;
    }
    Ok(())
}

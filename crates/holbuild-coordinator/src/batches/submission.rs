use std::collections::HashSet;

use holbuild_core::{BatchAction, BatchSubmission};
use serde::Deserialize;
use sqlx::{PgConnection, PgPool};
use uuid::Uuid;

use super::dag::{Priority, priorities};
use super::{lock, queue_events};

#[derive(Clone, Copy, Default, PartialEq, Eq, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum ActionClass {
    #[default]
    Build,
    Run,
}

impl ActionClass {
    fn as_str(self) -> &'static str {
        match self {
            Self::Build => "build",
            Self::Run => "run",
        }
    }
}

#[derive(Clone, Copy, Deserialize)]
#[serde(rename_all = "snake_case")]
pub(crate) enum Probe {
    True,
    False,
}

#[derive(Deserialize)]
pub(crate) struct Options {
    #[serde(default = "profile")]
    pub(crate) profile: String,
    #[serde(default, rename = "class")]
    pub(crate) class: ActionClass,
    #[serde(default)]
    pub(crate) fail_fast: bool,
    #[serde(default)]
    pub(crate) priority: i32,
    pub(crate) max_heap_mb: Option<i32>,
    pub(crate) speculative_loading: Option<i32>,
    pub(crate) probe: Option<Probe>,
}

fn profile() -> String {
    "default".to_owned()
}

pub(crate) struct Submission {
    pub(crate) id: Uuid,
    pub(crate) checkout: Option<String>,
    pub(crate) options: Options,
    pub(crate) batch: BatchSubmission,
}

impl Submission {
    pub(crate) async fn store(self, db: &PgPool, tier_mb: i32) -> Result<(), sqlx::Error> {
        let graph = priorities(&self.batch);
        let mut tx = db.begin().await?;
        if !self.write(&mut tx).await? {
            return Ok(());
        }
        let high = self.refresh_peak_hints(&mut tx, tier_mb).await?;
        if let Some(first) = self.batch.actions.first() {
            store_actions(&mut tx, &self, &graph, &high).await?;
            self.store_edges(&mut tx).await?;
            for blob in &self.batch.inline {
                sqlx::query_file!(
                    "sql/batches/store_blob.sql",
                    self.id,
                    blob.sha256(),
                    blob.bytes()
                )
                .execute(&mut *tx)
                .await?;
            }
            queue_events(
                &mut tx,
                self.id,
                "batch_submitted",
                "waiting",
                std::slice::from_ref(&first.input_key),
            )
            .await?;
        }
        tx.commit().await?;
        self.release_roots(db, &graph).await
    }

    async fn write(&self, db: &mut PgConnection) -> Result<bool, sqlx::Error> {
        let running = !self.batch.actions.is_empty();
        let mark = match (
            self.options.class,
            self.batch.actions.len(),
            self.options.probe,
        ) {
            (ActionClass::Build, 1, Some(Probe::True)) => Some("client"),
            (ActionClass::Build, 1, None) => Some("shape"),
            _ => None,
        };
        Ok(sqlx::query_file_scalar!(
            "sql/batches/store_batch.sql",
            self.id,
            if running { "running" } else { "done" },
            self.options.profile,
            self.options.max_heap_mb,
            self.options.fail_fast,
            self.options.priority,
            self.options.speculative_loading,
            self.checkout,
            mark
        )
        .fetch_optional(db)
        .await?
        .is_some())
    }

    async fn refresh_peak_hints(
        &self,
        db: &mut PgConnection,
        tier_mb: i32,
    ) -> Result<HashSet<String>, sqlx::Error> {
        struct Hint {
            theory: String,
            peak_rss_mb: i32,
        }
        let (packages, names): (Vec<_>, Vec<_>) = self
            .batch
            .actions
            .iter()
            .map(|action| {
                let (package, theory) = action
                    .theory
                    .split_once(':')
                    .expect("batch parser checks theory name");
                (package.to_owned(), theory.to_owned())
            })
            .unzip();
        let hints = sqlx::query_file_as!(
            Hint,
            "sql/batches/refresh_peak_hints.sql",
            self.options.profile,
            &packages,
            &names
        )
        .fetch_all(db)
        .await?;
        Ok(hints
            .into_iter()
            .filter(|hint| hint.peak_rss_mb >= tier_mb)
            .map(|hint| hint.theory)
            .collect())
    }

    async fn store_edges(&self, db: &mut PgConnection) -> Result<(), sqlx::Error> {
        if !self.batch.edges.is_empty() {
            let (children, parents): (Vec<_>, Vec<_>) = self
                .batch
                .edges
                .iter()
                .map(|edge| (edge.input_key.clone(), edge.parent.clone()))
                .unzip();
            sqlx::query_file!("sql/batches/store_edges.sql", self.id, &children, &parents)
                .execute(db)
                .await?;
        }
        Ok(())
    }

    async fn release_roots(&self, db: &PgPool, graph: &[Priority]) -> Result<(), sqlx::Error> {
        let roots: Vec<_> = self
            .batch
            .actions
            .iter()
            .zip(graph)
            .filter(|(_, priority)| priority.parents == 0)
            .map(|(action, _)| action.input_key.clone())
            .collect();
        if roots.is_empty() {
            return Ok(());
        }
        let mut tx = db.begin().await?;
        if lock(&mut tx, self.id).await?.as_deref() == Some("running") {
            let ready = sqlx::query_file_scalar!("sql/complete/make_ready.sql", self.id, &roots)
                .fetch_all(&mut *tx)
                .await?;
            queue_events(&mut tx, self.id, "ready", "ready", &ready).await?;
        }
        tx.commit().await
    }
}

#[derive(Default)]
struct ActionColumns {
    keys: Vec<String>,
    ac_keys: Vec<String>,
    specs: Vec<String>,
    names: Vec<String>,
    tiers: Vec<String>,
    parents: Vec<i32>,
    depth: Vec<i32>,
    descendants: Vec<i32>,
}

impl ActionColumns {
    fn push(&mut self, action: &BatchAction, priority: &Priority, high: bool) {
        self.keys.push(action.input_key.clone());
        self.ac_keys.push(action.ac_key.clone());
        self.specs.push(action.spec_sha256.clone());
        self.names.push(action.theory.clone());
        self.tiers
            .push(if high { "high" } else { "standard" }.to_owned());
        self.parents.push(priority.parents);
        self.depth.push(priority.depth);
        self.descendants.push(priority.descendants);
    }
}

async fn store_actions(
    db: &mut PgConnection,
    submission: &Submission,
    graph: &[Priority],
    high: &HashSet<String>,
) -> Result<(), sqlx::Error> {
    let mut rows = ActionColumns::default();
    for (action, priority) in submission.batch.actions.iter().zip(graph) {
        rows.push(action, priority, high.contains(&action.theory));
    }
    sqlx::query_file!(
        "sql/batches/store_actions.sql",
        submission.id,
        submission.options.class.as_str(),
        &rows.keys,
        &rows.ac_keys,
        &rows.specs,
        &rows.names,
        &rows.parents,
        &rows.tiers,
        &rows.depth,
        &rows.descendants
    )
    .execute(db)
    .await?;
    Ok(())
}

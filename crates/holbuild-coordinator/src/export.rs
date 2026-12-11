mod rows;

use std::collections::HashSet;
use std::io::{self, Write};

use chrono::{DateTime, Utc};
use futures_util::TryStreamExt;
use serde::Serialize;
use sqlx::{PgConnection, PgPool};
use uuid::Uuid;

use crate::migrations::database_url;
use crate::summary::Window;

use self::rows::{
    ActionEvent, Batch, CheckSeed, Edge, Epoch, ExportAction, ExportAttempt, FleetSpan, Gap,
};

type ExportResult<T = ()> = Result<T, Box<dyn std::error::Error>>;

#[derive(Serialize)]
struct Record<'a, T> {
    #[serde(rename = "type")]
    kind: &'static str,
    #[serde(flatten)]
    row: &'a T,
}

struct Lines<W>(W);

impl<W: Write> Lines<W> {
    fn write<T: Serialize>(&mut self, kind: &'static str, row: &T) -> ExportResult {
        serde_json::to_writer(&mut self.0, &Record { kind, row })?;
        self.0.write_all(b"\n")?;
        Ok(())
    }
}

pub(crate) async fn run(window: Window) -> ExportResult {
    if window.since >= window.until {
        return Err(io::Error::other(
            "--since and --until must be increasing ISO 8601 instants with time zones",
        )
        .into());
    }
    let pool = PgPool::connect(&database_url()?).await?;
    let mut db = pool.begin().await?;
    sqlx::query!("SET TRANSACTION ISOLATION LEVEL REPEATABLE READ READ ONLY")
        .execute(&mut *db)
        .await?;
    let replay = Replay::read(&mut db, window).await?;
    let mut output = Lines(io::BufWriter::new(io::stdout().lock()));
    replay.batches(&mut db, &mut output).await?;
    replay.observations(&mut db, &mut output).await?;
    replay.seeds(&mut db, &mut output).await?;
    db.commit().await?;
    output.0.flush()?;
    Ok(())
}

#[derive(Serialize)]
struct Coverage {
    incomplete: bool,
    uncertified_prior: Vec<Uuid>,
}

struct Replay {
    window: Window,
    epochs: Vec<Epoch>,
    covering: Option<usize>,
    coverage: Coverage,
}

impl Replay {
    async fn read(db: &mut PgConnection, window: Window) -> Result<Self, sqlx::Error> {
        let epochs = sqlx::query_file_as!(Epoch, "sql/export/epoch.sql", window.until)
            .fetch_all(db)
            .await?;
        let covering = epochs.iter().position(|epoch| {
            epoch.started_at <= window.since && epoch.last_alive_at >= window.until
        });
        let mut coverage = Coverage {
            incomplete: covering.is_none(),
            uncertified_prior: Vec::new(),
        };
        for (index, epoch) in epochs.iter().enumerate() {
            if Some(index) == covering {
                continue;
            }
            coverage.incomplete |= !epoch.stopped_cleanly || epoch.last_alive_at > window.since;
            if !epoch.stopped_cleanly && epoch.last_alive_at < window.since {
                coverage.uncertified_prior.push(epoch.process_id);
            }
        }
        Ok(Self {
            window,
            epochs,
            covering,
            coverage,
        })
    }

    async fn batches(&self, db: &mut PgConnection, output: &mut Lines<impl Write>) -> ExportResult {
        let mut after_at: Option<chrono::DateTime<chrono::Utc>> = None;
        let mut after_id: Option<Uuid> = None;
        loop {
            let page = sqlx::query_file_as!(
                Batch,
                "sql/export/batches.sql",
                self.window.since,
                self.window.until,
                after_at as Option<chrono::DateTime<chrono::Utc>>,
                after_id as Option<Uuid>
            )
            .fetch_all(&mut *db)
            .await?;
            let Some(last) = page.last() else {
                return Ok(());
            };
            let mut ids = Vec::with_capacity(page.len());
            for batch in &page {
                output.write("batch", batch)?;
                ids.push(batch.id);
            }
            self.batch_page(db, output, &ids).await?;
            after_at = Some(last.created_at);
            after_id = Some(last.id);
        }
    }

    async fn batch_page(
        &self,
        db: &mut PgConnection,
        output: &mut Lines<impl Write>,
        ids: &[Uuid],
    ) -> ExportResult {
        let mut actions =
            sqlx::query_file_as!(ExportAction, "sql/export/actions.sql", ids).fetch(&mut *db);
        while let Some(action) = actions.try_next().await? {
            output.write("action", &action)?;
        }
        drop(actions);
        let mut edges = sqlx::query_file_as!(Edge, "sql/export/edges.sql", ids).fetch(&mut *db);
        while let Some(edge) = edges.try_next().await? {
            output.write("edge", &edge)?;
        }
        drop(edges);
        self.attempt_page(db, output, ids).await
    }

    async fn attempt_page(
        &self,
        db: &mut PgConnection,
        output: &mut Lines<impl Write>,
        ids: &[Uuid],
    ) -> ExportResult {
        let mut outlines = self.inherited_outlines();
        let mut events =
            sqlx::query_file_as!(ActionEvent, "sql/export/events.sql", ids).fetch(&mut *db);
        while let Some(event) = events.try_next().await? {
            if event.kind == "outlined"
                && let (Some(outline), Some(token)) = (&mut outlines, event.attempt_token)
            {
                outline.observe(token, event.at);
            }
            output.write("action_event", &event)?;
        }
        drop(events);
        let mut attempts = sqlx::query_file_as!(
            ExportAttempt,
            "sql/export/attempts.sql",
            ids,
            self.window.until
        )
        .fetch(db);
        while let Some(attempt) = attempts.try_next().await? {
            if let Some(gap) = outlines.as_mut().and_then(|outline| outline.gap(&attempt)) {
                output.write("observation_gap", &gap)?;
            }
            output.write("attempt", &attempt)?;
        }
        Ok(())
    }

    async fn observations(
        &self,
        db: &mut PgConnection,
        output: &mut Lines<impl Write>,
    ) -> ExportResult {
        for epoch in &self.epochs {
            output.write("process_epoch", epoch)?;
        }
        output.write("coordinator_coverage", &self.coverage)?;
        let mut spans = sqlx::query_file_as!(
            FleetSpan,
            "sql/export/span.sql",
            self.window.since,
            self.window.until
        )
        .fetch(&mut *db);
        while let Some(span) = spans.try_next().await? {
            let cut = span.ended_at.is_none()
                && !self.epochs.iter().any(|epoch| {
                    epoch.process_id == span.process_id && epoch.last_alive_at >= self.window.until
                });
            output.write("fleet_span", &Span { span, cut })?;
        }
        drop(spans);
        let mut gaps =
            sqlx::query_file_as!(Gap, "sql/export/observation_gap.sql", self.window.until)
                .fetch(db);
        while let Some(gap) = gaps.try_next().await? {
            output.write("observation_gap", &gap)?;
        }
        Ok(())
    }

    async fn seeds(&self, db: &mut PgConnection, output: &mut Lines<impl Write>) -> ExportResult {
        let mut saves = sqlx::query_file_as!(
            ExportAttempt,
            "sql/export/saving_seed.sql",
            self.window.since,
            self.window.until
        )
        .fetch(&mut *db);
        while let Some(attempt) = saves.try_next().await? {
            output.write("saving_seed", &attempt)?;
        }
        drop(saves);
        let mut checks = sqlx::query_file_as!(
            CheckSeed,
            "sql/export/check_seed.sql",
            self.window.since,
            self.window.until
        )
        .fetch(db);
        while let Some(check) = checks.try_next().await? {
            output.write("check_seed", &check)?;
        }
        Ok(())
    }

    fn inherited_outlines(&self) -> Option<Outlines<'_>> {
        let covering = &self.epochs[self.covering?];
        if self.coverage.incomplete {
            return None;
        }
        let overlap: Vec<_> = self
            .epochs
            .iter()
            .filter(|epoch| {
                epoch.process_id != covering.process_id && epoch.last_alive_at > covering.started_at
            })
            .collect();
        (!overlap.is_empty()).then(|| Outlines {
            covering,
            overlap,
            since: self.window.since,
            uncertain: HashSet::new(),
            confirmed: HashSet::new(),
        })
    }
}

#[derive(Serialize)]
struct Span {
    #[serde(flatten)]
    span: FleetSpan,
    cut: bool,
}

struct Outlines<'a> {
    covering: &'a Epoch,
    overlap: Vec<&'a Epoch>,
    since: DateTime<Utc>,
    uncertain: HashSet<Uuid>,
    confirmed: HashSet<Uuid>,
}

impl Outlines<'_> {
    fn observe(&mut self, token: Uuid, at: DateTime<Utc>) {
        if (self.covering.started_at..=self.since).contains(&at) {
            if self
                .overlap
                .iter()
                .any(|epoch| (epoch.started_at..epoch.last_alive_at).contains(&at))
            {
                self.uncertain.insert(token);
            } else {
                self.confirmed.insert(token);
            }
        }
    }

    fn gap(&mut self, attempt: &ExportAttempt) -> Option<Gap> {
        if attempt
            .ended_at
            .into_iter()
            .chain(attempt.expired_at)
            .any(|at| at <= self.since)
        {
            return None;
        }
        if let Some(at) = attempt.outlined_at {
            self.observe(attempt.attempt_token, at);
        }
        (self.uncertain.contains(&attempt.attempt_token)
            && !self.confirmed.contains(&attempt.attempt_token))
        .then(|| Gap {
            process_id: self.covering.process_id,
            attempt_token: attempt.attempt_token,
            at: self.since,
            reason: "outline_overlap".to_owned(),
        })
    }
}

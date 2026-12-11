use std::io;
use std::sync::Arc;
use std::time::Duration;

use sqlx::PgConnection;
use uuid::Uuid;

use crate::batches;
use crate::settings::{parse, secs};

use super::{LeaseReturn, Work};

pub(super) struct Maintenance {
    interval: Duration,
    retention: i32,
    deadline_hours: f64,
    hint_days: i32,
}

impl Maintenance {
    pub(super) fn load() -> io::Result<Self> {
        Ok(Self {
            interval: secs("SWEEP_SECONDS", 5.0)?,
            retention: parse("RETENTION_HOURS", 168)?,
            deadline_hours: parse("BATCH_DEADLINE_HOURS", 12.0)?,
            hint_days: parse("HINT_TTL_DAYS", 30)?,
        })
    }
}

impl Work {
    pub(crate) fn start_sweeper(self: &Arc<Self>) {
        let work = Arc::clone(self);
        tokio::spawn(async move {
            loop {
                tokio::time::sleep(work.maintenance.interval).await;
                if let Err(error) = work.sweep().await {
                    eprintln!("coordinator sweep: {error}");
                }
            }
        });
    }

    async fn sweep(&self) -> Result<(), sqlx::Error> {
        self.expire_leases().await?;
        let overdue = sqlx::query_file_scalar!(
            "sql/sweep/overdue.sql",
            self.maintenance.deadline_hours * 3600.0
        )
        .fetch_all(&self.db)
        .await?;
        for batch in overdue {
            self.deadline(batch).await?;
        }
        let finished = sqlx::query_file_scalar!("sql/sweep/finished.sql")
            .fetch_all(&self.db)
            .await?;
        for batch in finished {
            self.finish_batch(batch).await?;
        }
        let waiting = sqlx::query_file_scalar!("sql/sweep/release_batches.sql")
            .fetch_all(&self.db)
            .await?;
        for batch in waiting {
            self.request_release(batch);
        }
        self.prune_records().await?;
        self.releases.prune();
        self.prune_locality();
        self.hosts
            .lock()
            .expect("host mutex")
            .prune(tokio::time::Instant::now());
        self.scale().await
    }

    async fn prune_records(&self) -> Result<(), sqlx::Error> {
        loop {
            let removed =
                sqlx::query_file!("sql/sweep/trim_batches.sql", self.maintenance.retention)
                    .execute(&self.db)
                    .await?
                    .rows_affected();
            if removed < 100 {
                break;
            }
        }
        sqlx::query_file!("sql/sweep/trim_hints.sql", self.maintenance.hint_days)
            .execute(&self.db)
            .await?;
        sqlx::query_file!("sql/spans/prune.sql", self.maintenance.retention)
            .execute(&self.db)
            .await?;
        sqlx::query_file!("sql/spans/prune_releases.sql", self.maintenance.retention)
            .execute(&self.db)
            .await?;
        Ok(())
    }

    async fn expire_leases(&self) -> Result<(), sqlx::Error> {
        let expired = sqlx::query_file!("sql/sweep/expired.sql", self.settings.lease_seconds)
            .fetch_all(&self.db)
            .await?;
        for lease in expired {
            self.return_lease(lease.batch_id, lease.attempt_token, LeaseReturn::Expired)
                .await?;
        }
        Ok(())
    }

    async fn deadline(&self, batch: Uuid) -> Result<(), sqlx::Error> {
        let mut db = self.db.begin().await?;
        if batches::lock(&mut db, batch).await?.as_deref() != Some("running") {
            return Ok(());
        }
        let finished = sqlx::query_file!("sql/complete/finish_batch.sql", batch)
            .execute(&mut *db)
            .await?
            .rows_affected()
            != 0;
        if !finished {
            self.revoke_overdue(&mut db, batch).await?;
        }
        db.commit().await?;
        self.watches.changed(batch);
        self.changed();
        Ok(())
    }

    async fn revoke_overdue(&self, db: &mut PgConnection, batch: Uuid) -> Result<(), sqlx::Error> {
        let lease = sqlx::query_file_scalar!("sql/sweep/has_leases.sql", batch)
            .fetch_one(&mut *db)
            .await?;
        let detail = format!("still running after {} h", self.maintenance.deadline_hours);
        let failure = format!("deadline: {detail}");
        if !lease {
            batches::end(db, batch, "failed", Some(&failure)).await?;
        } else if sqlx::query_file_scalar!("sql/sweep/deadline.sql", batch, failure)
            .fetch_optional(&mut *db)
            .await?
            .is_some()
        {
            sqlx::query_file!("sql/sweep/deadline_actions.sql", batch, detail)
                .execute(&mut *db)
                .await?;
            batches::cancel_actions(db, batch).await?;
        }
        Ok(())
    }
}

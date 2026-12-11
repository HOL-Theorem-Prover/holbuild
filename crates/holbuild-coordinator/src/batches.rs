mod dag;
mod read;
mod submission;

pub(crate) use read::{ActionSnapshot, Snapshot, SnapshotRead};
pub(crate) use submission::{ActionClass, Options, Submission};

use holbuild_core::BatchState;
use sqlx::{PgConnection, PgPool};
use uuid::Uuid;

pub(crate) async fn cancel(pool: &PgPool, id: Uuid) -> Result<Option<BatchState>, sqlx::Error> {
    let mut tx = pool.begin().await?;
    let Some(state) = lock(&mut tx, id).await? else {
        return Ok(None);
    };
    if state != "running" {
        return parse_batch_state(&state).map(Some);
    }
    let cancelled = sqlx::query_file_scalar!("sql/batches/cancel_unfinished.sql", id)
        .fetch_all(&mut *tx)
        .await?;
    sqlx::query_file!("sql/batches/revoke_leases.sql", id)
        .execute(&mut *tx)
        .await?;
    queue_events(&mut tx, id, "cancelled", "cancelled", &cancelled).await?;
    sqlx::query_file!("sql/batches/end_batch.sql", id, "cancelled", None::<&str>)
        .execute(&mut *tx)
        .await?;
    tx.commit().await?;
    Ok(Some(BatchState::Cancelled))
}

async fn lock(db: &mut PgConnection, id: Uuid) -> Result<Option<String>, sqlx::Error> {
    sqlx::query_file_scalar!("sql/batches/lock_batch.sql", id)
        .fetch_optional(db)
        .await
}

async fn queue_events(
    db: &mut PgConnection,
    id: Uuid,
    kind: &str,
    state: &str,
    keys: &[String],
) -> Result<(), sqlx::Error> {
    if !keys.is_empty() {
        sqlx::query_file!("sql/batches/queue_events.sql", id, kind, state, keys)
            .execute(db)
            .await?;
    }
    Ok(())
}

fn parse_batch_state(state: &str) -> Result<BatchState, sqlx::Error> {
    match state {
        "running" => Ok(BatchState::Running),
        "done" => Ok(BatchState::Done),
        "failed" => Ok(BatchState::Failed),
        "cancelled" => Ok(BatchState::Cancelled),
        _ => Err(sqlx::Error::Protocol(format!(
            "unknown batch state {state}"
        ))),
    }
}

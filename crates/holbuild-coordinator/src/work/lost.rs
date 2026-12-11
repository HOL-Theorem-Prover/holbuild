use chrono::{DateTime, Utc};
use sqlx::PgConnection;
use uuid::Uuid;

use crate::batches;

use super::complete::Refund;
use super::{AttemptEnd, Work};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum LeaseReturn {
    Unanswered,
    Unheld,
    Expired,
}

impl LeaseReturn {
    fn outcome(self) -> &'static str {
        match self {
            Self::Unanswered => "give_back",
            Self::Unheld => "unheld",
            Self::Expired => "expired",
        }
    }

    fn refund(self, action: &LostAction, max_interruptions: i32) -> Option<Refund> {
        match self {
            Self::Unanswered => Some(Refund::Attempt),
            Self::Unheld if action.interruptions < max_interruptions => Some(Refund::Interruption),
            _ if action.ahead == "ahead" && action.remaining_deps > 0 => Some(Refund::Ahead),
            _ => None,
        }
    }
}

struct LostAction {
    input_key: String,
    theory: String,
    state: String,
    remaining_deps: i32,
    attempts: i32,
    interruptions: i32,
    action_class: String,
    ahead: String,
    fail_fast: bool,
    ahead_batch: bool,
}

impl Work {
    pub(super) async fn return_lease(
        &self,
        batch: Uuid,
        token: Uuid,
        reason: LeaseReturn,
    ) -> Result<(), sqlx::Error> {
        let mut db = self.db.begin().await?;
        batches::lock(&mut db, batch).await?;
        let expired = reason == LeaseReturn::Expired;
        let lease = sqlx::query_file!("sql/work/lost_lease.sql", token, expired)
            .fetch_optional(&mut *db)
            .await?;
        let Some(lease) = lease else {
            return Ok(());
        };
        let action = sqlx::query_file_as!(
            LostAction,
            "sql/work/lost_action.sql",
            batch,
            lease.input_key
        )
        .fetch_one(&mut *db)
        .await?;
        let end = LostAttempt {
            token,
            reason,
            worker: &lease.worker,
            expired_at: expired.then_some(lease.expires_at),
        };
        self.finish_lost(&mut db, batch, &action, &end).await?;
        db.commit().await?;
        self.ahead.ended(token);
        self.release_room(token, false);
        self.request_release(batch);
        self.watches.changed(batch);
        self.changed();
        Ok(())
    }

    async fn finish_lost(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        action: &LostAction,
        attempt: &LostAttempt<'_>,
    ) -> Result<(), sqlx::Error> {
        if action.state != "running" {
            return attempt
                .record(db, "revoked", "attempt", &action.state)
                .await;
        }
        let refund = attempt
            .reason
            .refund(action, self.settings.max_interruptions);
        let final_attempt = refund.is_none() && action.attempts >= self.settings.max_attempts;
        let reason = attempt
            .write_failure(db, batch, action, refund, final_attempt)
            .await?;
        if final_attempt {
            let failure = format!(
                "{}: lease expired {} times: {reason}",
                action.theory, action.attempts
            );
            self.fail_action(
                db,
                batch,
                &action.input_key,
                &action.action_class,
                action.fail_fast,
                &failure,
            )
            .await?;
            attempt
                .record(db, attempt.reason.outcome(), "attempt", "failed")
                .await?;
        } else {
            self.retry_action(
                db,
                batch,
                &action.input_key,
                action.ahead_batch,
                refund,
                attempt.reason == LeaseReturn::Unanswered,
            )
            .await?;
            let counted = match refund {
                Some(Refund::Interruption) => "interruption",
                Some(Refund::Attempt | Refund::Ahead) => "none",
                None => "attempt",
            };
            attempt
                .record(db, attempt.reason.outcome(), counted, "waiting")
                .await?;
        }
        Ok(())
    }
}

struct LostAttempt<'a> {
    token: Uuid,
    reason: LeaseReturn,
    worker: &'a str,
    expired_at: Option<DateTime<Utc>>,
}

impl LostAttempt<'_> {
    async fn write_failure(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        action: &LostAction,
        refund: Option<Refund>,
        final_attempt: bool,
    ) -> Result<String, sqlx::Error> {
        let (failure, detail, unavailable) = match refund {
            Some(Refund::Attempt | Refund::Ahead) => return Ok(String::new()),
            Some(Refund::Interruption) => (
                "unavailable".to_owned(),
                format!(
                    "{} went on without this lease: its claim's answer or its result was lost",
                    self.worker
                ),
                true,
            ),
            None => {
                let failure = if final_attempt && action.action_class == "run" {
                    "internal".to_owned()
                } else if final_attempt {
                    format!("lease expired {} times", action.attempts)
                } else {
                    "lease expired".to_owned()
                };
                (failure, self.worker.to_owned(), false)
            }
        };
        sqlx::query_file_scalar!(
            "sql/work/lost_failure.sql",
            batch,
            action.input_key,
            unavailable,
            detail,
            failure
        )
        .fetch_one(db)
        .await
    }

    async fn record(
        &self,
        db: &mut PgConnection,
        outcome: &str,
        counted: &str,
        state: &str,
    ) -> Result<(), sqlx::Error> {
        AttemptEnd {
            token: self.token,
            outcome,
            counted,
            state,
            expired: self.expired_at,
            saved: false,
            resume_kind: None,
            start_read_at: None,
            start_mem_available: None,
            release: true,
        }
        .record(db)
        .await
    }
}

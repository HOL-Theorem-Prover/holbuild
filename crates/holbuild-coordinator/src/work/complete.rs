use std::collections::BTreeMap;

use chrono::{DateTime, Utc};
use holbuild_core::{ActionFailure, ActionResult, InlineBlob, ResultStatus};
use sqlx::PgConnection;
use tokio::time::Instant;
use uuid::Uuid;

use crate::batches;

use super::locality::{ContextUpdate, Observation, theory_key};
use super::{AttemptEnd, Work};

pub(crate) enum CompleteError {
    Database(sqlx::Error),
    Mismatch(String),
}

impl From<sqlx::Error> for CompleteError {
    fn from(error: sqlx::Error) -> Self {
        Self::Database(error)
    }
}

pub(super) struct LeasedAction {
    pub(super) input_key: String,
    spec_sha256: String,
    pub(super) theory: String,
    tier: String,
    pub(super) attempts: i32,
    interruptions: i32,
    last_failure: Option<String>,
    action_class: String,
    ahead: String,
    profile: String,
    pub(super) ahead_batch: bool,
    max_heap_mb: Option<i32>,
    checkout: Option<String>,
    fail_fast: bool,
    host: Option<String>,
    kind: Option<String>,
    tiers: Option<Vec<String>>,
}

impl LeasedAction {
    fn check(&self, result: &ActionResult) -> Result<(), CompleteError> {
        if result.spec_sha256 != self.spec_sha256
            || result
                .input_key
                .as_ref()
                .is_some_and(|key| key != &self.input_key)
        {
            return Err(CompleteError::Mismatch(format!(
                "result for {} (spec {}) does not match the lease's action {} (spec {})",
                result.input_key.as_deref().unwrap_or("None"),
                result.spec_sha256,
                self.input_key,
                self.spec_sha256,
            )));
        }
        Ok(())
    }

    fn build(&self) -> bool {
        self.action_class == "build"
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Refund {
    Attempt,
    Interruption,
    Ahead,
}

pub(super) enum Decision {
    Done,
    Retry(Option<Refund>),
    Failed,
    Cancelled,
}

impl Decision {
    fn state(&self) -> &'static str {
        match self {
            Self::Done => "done",
            Self::Retry(_) => "waiting",
            Self::Failed => "failed",
            Self::Cancelled => "cancelled",
        }
    }

    fn counted(&self) -> &'static str {
        match self {
            Self::Retry(Some(Refund::Attempt | Refund::Ahead)) => "none",
            Self::Retry(Some(Refund::Interruption)) => "interruption",
            _ => "attempt",
        }
    }
}

struct ResultRecord<'a> {
    result: &'a ActionResult,
    failure: Option<ActionFailure>,
    log: Option<&'a str>,
    returned: bool,
    outcome: String,
}

impl<'a> ResultRecord<'a> {
    fn new(result: &'a ActionResult) -> Self {
        let (failure, outcome) = match result.status {
            ResultStatus::Built => (None, "built".to_owned()),
            ResultStatus::Cached => (None, "cached".to_owned()),
            ResultStatus::Failed(failure) => (Some(failure), failure.to_string()),
        };
        Self {
            result,
            failure,
            log: result.log.as_ref().map(|log| log.sha256.as_str()),
            returned: matches!(
                failure,
                Some(ActionFailure::Declined | ActionFailure::MemoryRefused)
            ),
            outcome,
        }
    }

    fn decide(&self, work: &Work, action: &LeasedAction) -> Decision {
        let Some(failure) = self.failure else {
            return Decision::Done;
        };
        let refund = match failure {
            _ if self.returned => Some(Refund::Attempt),
            ActionFailure::AheadAbandoned if action.ahead == "ahead" => Some(Refund::Ahead),
            ActionFailure::Unavailable
                if action.interruptions < work.settings.max_interruptions =>
            {
                Some(Refund::Interruption)
            }
            _ => None,
        };
        let retry = matches!(
            failure,
            ActionFailure::Publish
                | ActionFailure::Toolchain
                | ActionFailure::Internal
                | ActionFailure::Memory
                | ActionFailure::Unavailable
                | ActionFailure::AheadAbandoned
        ) || (failure == ActionFailure::Disk
            && action.last_failure.as_deref() != Some("disk"));
        if refund.is_some() || (retry && action.attempts < work.settings.max_attempts) {
            Decision::Retry(refund)
        } else {
            Decision::Failed
        }
    }

    async fn write(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        key: &str,
    ) -> Result<(), sqlx::Error> {
        if self.returned {
            return Ok(());
        }
        let mut timings = self.result.phases_ms.clone();
        for (name, value) in [
            ("wall", self.result.wall_ms),
            ("peak-rss-mb", self.result.peak_rss_mb),
            ("anon-cap-mb", self.result.anon_cap_mb),
            ("peak-anon-mb", self.result.peak_anon_mb),
            ("max-heap-mb", self.result.max_heap_mb),
        ] {
            if let Some(value) = value {
                timings.insert(name.to_owned(), value);
            }
        }
        let timings = (!timings.is_empty()).then_some(sqlx::types::Json(timings));
        let display = self
            .result
            .log
            .as_ref()
            .and_then(|log| log.inline.as_ref())
            .map(InlineBlob::bytes);
        sqlx::query_file!(
            "sql/complete/write_result.sql",
            batch,
            key,
            self.failure.is_some(),
            self.log,
            self.failure.map(|_| self.outcome.as_str()),
            self.result.detail,
            timings as Option<sqlx::types::Json<BTreeMap<String, u64>>>,
            display,
        )
        .execute(db)
        .await?;
        Ok(())
    }

    fn host_memory_failure(&self) -> bool {
        self.failure == Some(ActionFailure::Memory)
            && self.result.memory_cause.as_deref() != Some("poly-out-of-store")
    }

    fn ran(&self) -> bool {
        self.failure.is_none()
            || matches!(
                self.failure,
                Some(
                    ActionFailure::Proof
                        | ActionFailure::Timeout
                        | ActionFailure::TacticTimeout
                        | ActionFailure::Memory
                )
            )
    }

    fn lost_locality(&self) -> bool {
        self.host_memory_failure()
            || matches!(
                self.failure,
                Some(
                    ActionFailure::Internal
                        | ActionFailure::Disk
                        | ActionFailure::Toolchain
                        | ActionFailure::Publish
                        | ActionFailure::Unavailable
                )
            )
    }

    fn context_update(&self) -> ContextUpdate {
        if self.lost_locality() {
            ContextUpdate::Forget
        } else if self.ran() {
            ContextUpdate::Remember
        } else {
            ContextUpdate::Keep
        }
    }

    fn saved(&self, action: &LeasedAction) -> bool {
        let prefix = self.failure.is_some() && self.result.input_key.is_some();
        action.build()
            && self.ran()
            && !self.host_memory_failure()
            && self.result.checkpoint_saves
            && (prefix
                || (self.result.checkpoint_target && self.result.status != ResultStatus::Cached))
    }

    fn resume(&self) -> &'static str {
        [
            ("resfpn", "failed_prefix"),
            ("resctxn", "context"),
            ("resdepsn", "deps"),
        ]
        .into_iter()
        .find_map(|(name, kind)| {
            self.result
                .phases_ms
                .get(name)
                .filter(|ms| **ms != 0)
                .map(|_| kind)
        })
        .unwrap_or("none")
    }

    fn end(
        &self,
        token: Uuid,
        action: &LeasedAction,
        decision: &Decision,
        arrived: DateTime<Utc>,
    ) -> AttemptEnd<'_> {
        let start = self.result.start_memory;
        AttemptEnd {
            token,
            outcome: &self.outcome,
            counted: decision.counted(),
            state: decision.state(),
            expired: None,
            saved: self.saved(action),
            resume_kind: Some(self.resume()),
            start_read_at: start.and_then(|start| {
                let age = std::time::Duration::try_from_secs_f64(start.age_secs).ok()?;
                arrived.checked_sub_signed(chrono::TimeDelta::from_std(age).ok()?)
            }),
            start_mem_available: start.and_then(|start| i64::try_from(start.available_bytes).ok()),
            release: self.failure.is_some(),
        }
    }

    fn promotes(&self, action: &LeasedAction) -> bool {
        let collateral = action
            .tiers
            .as_ref()
            .is_some_and(|tiers| tiers.iter().any(|tier| tier == "high"))
            && matches!(
                self.result.memory_cause.as_deref(),
                Some("kernel-oom" | "sigkill-unknown")
            );
        self.failure == Some(ActionFailure::Memory) && action.tier == "standard" && !collateral
    }

    fn demotes(&self, action: &LeasedAction, peak: i32, standard: i32) -> bool {
        action.build()
            && action.tier == "high"
            && self.result.status == ResultStatus::Built
            && peak < standard.saturating_mul(3) / 4
            && !["resctxn", "resfpn", "resboundary", "resstepn"]
                .iter()
                .any(|phase| self.result.phases_ms.get(*phase).is_some_and(|ms| *ms != 0))
            && action.max_heap_mb.is_none_or(|cap| cap >= standard)
    }
}

struct LockedCompletion {
    batch: Uuid,
    action: LeasedAction,
    revoked: bool,
}

impl LockedCompletion {
    async fn read(
        db: &mut PgConnection,
        token: Uuid,
        built: bool,
    ) -> Result<Option<Self>, sqlx::Error> {
        let batch = sqlx::query_file_scalar!("sql/complete/lease_batch.sql", token)
            .fetch_optional(&mut *db)
            .await?;
        let Some(batch) = batch else {
            return Ok(None);
        };
        let revoked = Self::is_revoked(db, batch, built).await?;
        let key = sqlx::query_file_scalar!("sql/complete/complete_lease.sql", token, revoked)
            .fetch_optional(&mut *db)
            .await?;
        let Some(key) = key else {
            return Ok(None);
        };
        if built && !revoked {
            sqlx::query_file_scalar!("sql/complete/lock_built.sql", batch, key)
                .fetch_all(&mut *db)
                .await?;
        }
        let action = sqlx::query_file_as!(
            LeasedAction,
            "sql/complete/leased_action.sql",
            batch,
            key,
            token
        )
        .fetch_one(db)
        .await?;
        Ok(Some(Self {
            batch,
            action,
            revoked,
        }))
    }

    async fn is_revoked(
        db: &mut PgConnection,
        batch: Uuid,
        built: bool,
    ) -> Result<bool, sqlx::Error> {
        let state = if built {
            sqlx::query_file_scalar!("sql/complete/lock_batch_shared.sql", batch)
                .fetch_optional(&mut *db)
                .await?
        } else {
            batches::lock(db, batch).await?
        };
        let failing = sqlx::query_file_scalar!("sql/complete/failing.sql", batch)
            .fetch_one(db)
            .await?;
        Ok(state.as_deref() != Some("running") || failing)
    }
}

impl Work {
    pub(crate) async fn complete(
        &self,
        token: Uuid,
        result: &ActionResult,
        arrived: DateTime<Utc>,
    ) -> Result<Option<Uuid>, CompleteError> {
        let record = ResultRecord::new(result);
        let local = self.hosts.lock().expect("host mutex").is_local_lease(token);
        let mut db = self.db.begin().await?;
        let Some(completion) =
            LockedCompletion::read(&mut db, token, record.failure.is_none()).await?
        else {
            self.revoked_receipt(&mut db, token, arrived, &record)
                .await?;
            db.commit().await?;
            self.release_completed_room(token, &record);
            return Ok(None);
        };
        let LockedCompletion {
            batch,
            action,
            revoked,
        } = completion;
        action.check(result)?;
        if revoked {
            record_revoked(&mut db, token, batch, &action.input_key, record.log).await?;
            self.revoked_receipt(&mut db, token, arrived, &record)
                .await?;
            db.commit().await?;
            self.release_completed_room(token, &record);
            return Ok(Some(batch));
        }
        let decision = self.apply_result(&mut db, batch, &action, &record).await?;
        record
            .end(token, &action, &decision, arrived)
            .record(&mut db)
            .await?;
        db.commit().await?;
        self.ahead.ended(token);
        self.release_completed_room(token, &record);
        self.after_completion(token, batch, &action, &record, &decision, local)
            .await?;
        Ok(Some(batch))
    }

    async fn revoked_receipt(
        &self,
        db: &mut PgConnection,
        token: Uuid,
        arrived: DateTime<Utc>,
        record: &ResultRecord<'_>,
    ) -> Result<(), sqlx::Error> {
        let known = self
            .hosts
            .lock()
            .expect("host mutex")
            .lease_host(token)
            .is_some();
        if known {
            let state = if record.returned {
                "returned"
            } else {
                "received"
            };
            sqlx::query_file!(
                "sql/spans/revoked_result.sql",
                token,
                arrived,
                state,
                f64::from(self.settings.lease_seconds) + 2.0
            )
            .execute(db)
            .await?;
        }
        Ok(())
    }

    fn release_completed_room(&self, token: Uuid, record: &ResultRecord<'_>) {
        self.release_room(token, !record.returned);
    }

    async fn apply_result(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        action: &LeasedAction,
        record: &ResultRecord<'_>,
    ) -> Result<Decision, sqlx::Error> {
        record.write(db, batch, &action.input_key).await?;
        if record.promotes(action) {
            set_high(db, batch, &action.input_key).await?;
        }
        if record.failure == Some(ActionFailure::InputMissing) {
            return self.input_missing(db, batch, action, record.result).await;
        }
        let decision = record.decide(self, action);
        self.apply_decision(db, batch, action, &decision, record)
            .await?;
        Ok(decision)
    }

    async fn apply_decision(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        action: &LeasedAction,
        decision: &Decision,
        record: &ResultRecord<'_>,
    ) -> Result<(), sqlx::Error> {
        let key = &action.input_key;
        match decision {
            Decision::Done => {
                set_state(db, batch, key, "done", false).await?;
                sqlx::query_file!(
                    "sql/complete/refresh_children.sql",
                    batch,
                    std::slice::from_ref(key)
                )
                .execute(&mut *db)
                .await?;
                if action.ahead_batch {
                    sqlx::query_file!("sql/complete/refresh_ahead_children.sql", batch, key)
                        .execute(db)
                        .await?;
                }
            }
            Decision::Retry(refund) => {
                self.retry_action(db, batch, key, action.ahead_batch, *refund, record.returned)
                    .await?;
            }
            Decision::Failed => {
                let suffix = record
                    .result
                    .detail
                    .as_ref()
                    .map_or_else(String::new, |detail| format!(": {detail}"));
                let failure = format!("{}: {}{suffix}", action.theory, record.outcome);
                self.fail_action(
                    db,
                    batch,
                    key,
                    &action.action_class,
                    action.fail_fast,
                    &failure,
                )
                .await?;
            }
            Decision::Cancelled => unreachable!("missing input is handled separately"),
        }
        Ok(())
    }

    pub(super) async fn retry_action(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        key: &str,
        ahead: bool,
        refund: Option<Refund>,
        preserve: bool,
    ) -> Result<(), sqlx::Error> {
        if ahead {
            self.revoke_ahead(db, batch, key).await?;
        }
        sqlx::query_file!(
            "sql/complete/charge_retry.sql",
            batch,
            key,
            refund.is_some(),
            refund == Some(Refund::Interruption),
            refund == Some(Refund::Ahead)
        )
        .execute(&mut *db)
        .await?;
        set_state(db, batch, key, "waiting", preserve).await?;
        sqlx::query_file!("sql/complete/refresh_action.sql", batch, key)
            .execute(db)
            .await?;
        Ok(())
    }

    pub(super) async fn revoke_ahead(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        key: &str,
    ) -> Result<(), sqlx::Error> {
        let rows = sqlx::query_file!("sql/complete/revoke_ahead.sql", batch, &[key.to_owned()])
            .fetch_all(&mut *db)
            .await?;
        for row in rows {
            if let Some(token) = row.attempt_token {
                AttemptEnd {
                    token,
                    outcome: "revoked",
                    counted: "none",
                    state: "waiting",
                    expired: row.expired_at,
                    saved: false,
                    resume_kind: None,
                    start_read_at: None,
                    start_mem_available: None,
                    release: true,
                }
                .record(&mut *db)
                .await?;
            }
        }
        Ok(())
    }

    pub(super) async fn fail_action(
        &self,
        db: &mut PgConnection,
        batch: Uuid,
        key: &str,
        class: &str,
        fail_fast: bool,
        failure: &str,
    ) -> Result<(), sqlx::Error> {
        set_state(db, batch, key, "failed", false).await?;
        if class == "build" {
            if fail_fast {
                batches::end(db, batch, "failed", Some(failure)).await?;
                return Ok(());
            }
            let reason = format!("skipped because of {failure} ({key})");
            skip(db, batch, key, &reason).await?;
        }
        sqlx::query_file!("sql/complete/finish_batch.sql", batch)
            .execute(db)
            .await?;
        Ok(())
    }

    async fn after_completion(
        &self,
        token: Uuid,
        batch: Uuid,
        action: &LeasedAction,
        record: &ResultRecord<'_>,
        decision: &Decision,
        local: bool,
    ) -> Result<(), sqlx::Error> {
        if local && let Some(host) = &action.host {
            let kind = if action.kind.as_deref() == Some("check") {
                holbuild_core::WorkerKind::Check
            } else {
                holbuild_core::WorkerKind::Ordinary
            };
            let quarantined = {
                let mut hosts = self.hosts.lock().expect("host mutex");
                hosts.result(host, kind, batch, record.failure);
                hosts.quarantined(host, kind, Instant::now()).is_some()
            };
            self.note_locality(Observation {
                batch,
                key: &action.input_key,
                theory: theory_key(&action.theory, action.checkout.as_deref()),
                deps: record.result.deps_key.as_deref(),
                host,
                token,
                saved: record.saved(action),
                context: record.context_update(),
                refused: record.failure == Some(ActionFailure::MemoryRefused),
                publication: record.result.publication,
                quarantined,
            });
        }
        if record.promotes(action) {
            self.peak(action, self.standard_tier_mb, false).await?;
        }
        if !matches!(decision, Decision::Retry(_)) {
            self.missing.ended(batch, &action.input_key);
        }
        if matches!(decision, Decision::Done) {
            if let Some(peak) = record
                .result
                .peak_rss_mb
                .and_then(|mb| i32::try_from(mb).ok())
            {
                self.peak(
                    action,
                    peak,
                    record.demotes(action, peak, self.standard_tier_mb),
                )
                .await?;
            }
            self.finish_batch(batch).await?;
            if action.build() {
                self.finish_peers(batch, &action.input_key, &action.spec_sha256, record.log)
                    .await?;
            }
        }
        self.request_release(batch);
        self.changed();
        Ok(())
    }

    async fn peak(
        &self,
        action: &LeasedAction,
        peak: i32,
        demotes: bool,
    ) -> Result<(), sqlx::Error> {
        let (package, theory) = action
            .theory
            .split_once(':')
            .expect("validated action theory");
        sqlx::query_file!(
            "sql/complete/record_peak.sql",
            package,
            theory,
            action.profile,
            peak,
            demotes,
            self.standard_tier_mb
        )
        .execute(&self.db)
        .await?;
        Ok(())
    }

    pub(super) async fn finish_batch(&self, batch: Uuid) -> Result<(), sqlx::Error> {
        let unfinished = sqlx::query_file_scalar!("sql/complete/first_unfinished.sql", batch)
            .fetch_optional(&self.db)
            .await?;
        if unfinished.is_none() {
            let mut db = self.db.begin().await?;
            if batches::lock(&mut db, batch).await?.as_deref() == Some("running") {
                sqlx::query_file!("sql/complete/finish_batch.sql", batch)
                    .execute(&mut *db)
                    .await?;
            }
            db.commit().await?;
        }
        Ok(())
    }
}

pub(super) async fn skip(
    db: &mut PgConnection,
    batch: Uuid,
    key: &str,
    reason: &str,
) -> Result<(), sqlx::Error> {
    let skipped = sqlx::query_file_scalar!("sql/complete/skip_descendants.sql", batch, key, reason)
        .fetch_all(&mut *db)
        .await?;
    batches::queue_events(db, batch, "cancelled", "cancelled", &skipped).await?;
    remove_skipped_leases(db, batch, &skipped).await
}

async fn remove_skipped_leases(
    db: &mut PgConnection,
    batch: Uuid,
    keys: &[String],
) -> Result<(), sqlx::Error> {
    let rows = sqlx::query_file!("sql/complete/remove_skipped_leases.sql", batch, keys)
        .fetch_all(&mut *db)
        .await?;
    for row in rows {
        AttemptEnd {
            token: row.attempt_token,
            outcome: "cancelled",
            counted: "attempt",
            state: "cancelled",
            expired: row.expired_at,
            saved: false,
            resume_kind: None,
            start_read_at: None,
            start_mem_available: None,
            release: true,
        }
        .record(&mut *db)
        .await?;
    }
    Ok(())
}

async fn set_high(db: &mut PgConnection, batch: Uuid, key: &str) -> Result<(), sqlx::Error> {
    sqlx::query_file!("sql/complete/set_high.sql", batch, key)
        .execute(&mut *db)
        .await?;
    batches::queue_events(db, batch, "tier_high", "running", &[key.to_owned()]).await
}

pub(super) async fn set_state(
    db: &mut PgConnection,
    batch: Uuid,
    key: &str,
    state: &str,
    preserve: bool,
) -> Result<(), sqlx::Error> {
    sqlx::query_file!("sql/complete/set_state.sql", batch, key, state, preserve)
        .execute(&mut *db)
        .await?;
    batches::queue_events(db, batch, state, state, &[key.to_owned()]).await
}

async fn record_revoked(
    db: &mut PgConnection,
    token: Uuid,
    batch: Uuid,
    key: &str,
    log: Option<&str>,
) -> Result<(), sqlx::Error> {
    sqlx::query_file!("sql/complete/keep_log.sql", batch, key, log)
        .execute(&mut *db)
        .await?;
    AttemptEnd {
        token,
        outcome: "revoked",
        counted: "attempt",
        state: "cancelled",
        expired: None,
        saved: false,
        resume_kind: None,
        start_read_at: None,
        start_mem_available: None,
        release: true,
    }
    .record(db)
    .await
}

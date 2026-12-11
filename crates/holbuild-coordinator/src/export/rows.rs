use chrono::{DateTime, Utc};
use serde::Serialize;
use uuid::Uuid;

#[derive(Serialize)]
pub(super) struct Batch {
    pub(super) id: Uuid,
    pub(super) created_at: DateTime<Utc>,
    pub(super) ended_at: Option<DateTime<Utc>>,
    pub(super) state: String,
    #[serde(rename = "class")]
    pub(super) action_class: Option<String>,
    pub(super) profile: String,
    pub(super) priority: i32,
    pub(super) max_heap_mb: Option<i32>,
    pub(super) fail_fast: bool,
    pub(super) ahead_cap: Option<i32>,
    pub(super) checkout: Option<String>,
    pub(super) check_mark: Option<String>,
    pub(super) recorded_from_submission: bool,
}

#[derive(Serialize)]
pub(super) struct ExportAction {
    pub(super) batch_id: Uuid,
    pub(super) input_key: String,
    pub(super) ac_key: String,
    pub(super) spec_sha256: String,
    pub(super) theory: String,
    #[serde(rename = "class")]
    pub(super) action_class: String,
    pub(super) tier: String,
    pub(super) critical_depth: i32,
    pub(super) descendant_count: i32,
    pub(super) state: String,
    pub(super) ready_at: Option<DateTime<Utc>>,
}

#[derive(Serialize)]
pub(super) struct Edge {
    pub(super) batch_id: Uuid,
    pub(super) input_key: String,
    pub(super) parent_key: String,
}

#[derive(Serialize)]
pub(super) struct ActionEvent {
    pub(super) id: i64,
    pub(super) batch_id: Uuid,
    pub(super) action_key: String,
    pub(super) at: DateTime<Utc>,
    pub(super) kind: String,
    pub(super) left_state: String,
    pub(super) parent_key: Option<String>,
    pub(super) attempt_token: Option<Uuid>,
}

#[derive(Serialize)]
pub(super) struct ExportAttempt {
    pub(super) attempt_token: Uuid,
    pub(super) batch_id: Uuid,
    pub(super) action_key: String,
    pub(super) spec_sha256: String,
    #[serde(rename = "class")]
    pub(super) action_class: String,
    pub(super) leased_ahead: Option<bool>,
    pub(super) locality_key: Option<String>,
    pub(super) host: Option<String>,
    pub(super) worker: String,
    pub(super) tiers: Vec<String>,
    pub(super) kind: Option<String>,
    pub(super) rank: Option<i32>,
    pub(super) ready_at: Option<DateTime<Utc>>,
    pub(super) leased_at: DateTime<Utc>,
    pub(super) outlined_at: Option<DateTime<Utc>>,
    pub(super) expired_at: Option<DateTime<Utc>>,
    pub(super) ended_at: Option<DateTime<Utc>>,
    pub(super) outcome: Option<String>,
    pub(super) left_state: Option<String>,
    pub(super) counted: Option<String>,
    pub(super) saved: Option<bool>,
    pub(super) resume_kind: Option<String>,
    pub(super) published_at: Option<DateTime<Utc>>,
    pub(super) published_ok: Option<bool>,
    pub(super) target: Option<String>,
    pub(super) prior_saver: Option<String>,
    pub(super) dispatch: Option<String>,
    pub(super) claim_read_at: Option<DateTime<Utc>>,
    pub(super) claim_mem_available: Option<i64>,
    pub(super) start_read_at: Option<DateTime<Utc>>,
    pub(super) start_mem_available: Option<i64>,
    pub(super) host_workers: Option<i32>,
    pub(super) host_children: Option<i32>,
    pub(super) host_checks: Option<i32>,
    pub(super) room_refused: Option<bool>,
}

#[derive(Serialize)]
pub(super) struct CheckSeed {
    pub(super) locality_key: String,
    pub(super) batch_id: Uuid,
    pub(super) action_key: String,
    pub(super) at: DateTime<Utc>,
    pub(super) source: String,
    pub(super) attempt_token: Option<Uuid>,
}

#[derive(Serialize)]
pub(super) struct FleetSpan {
    pub(super) host: String,
    pub(super) worker: Option<String>,
    pub(super) tiers: Option<Vec<String>>,
    pub(super) kind: String,
    pub(super) rank: Option<i32>,
    pub(super) state: String,
    pub(super) started_at: DateTime<Utc>,
    pub(super) ended_at: Option<DateTime<Utc>>,
    pub(super) process_id: Uuid,
}

#[derive(Serialize)]
pub(super) struct Epoch {
    pub(super) process_id: Uuid,
    pub(super) started_at: DateTime<Utc>,
    pub(super) last_alive_at: DateTime<Utc>,
    pub(super) stopped_cleanly: bool,
}

#[derive(Serialize)]
pub(super) struct Gap {
    pub(super) process_id: Uuid,
    pub(super) attempt_token: Uuid,
    pub(super) at: DateTime<Utc>,
    pub(super) reason: String,
}

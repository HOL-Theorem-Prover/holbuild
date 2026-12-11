use std::collections::{BTreeMap, BTreeSet};

use holbuild_core::{ActionEvent, ActionState, sha256_hex};
use serde::Serialize;

#[derive(Default, Serialize)]
pub(crate) struct FleetSummary {
    fleet_submissions: Vec<Submission>,
    client_phases: Vec<Phase>,
    fleet_follows: Vec<Follow>,
    fleet_batches: BTreeSet<String>,
    #[serde(serialize_with = "as_list")]
    fleet_actions: BTreeMap<String, Observation>,
    #[serde(serialize_with = "as_list")]
    failures: BTreeMap<String, Failure>,
    #[serde(skip_serializing_if = "Option::is_none")]
    first_failure_at_ms: Option<u128>,
}

#[derive(Serialize)]
struct Submission {
    batch_id: String,
    submitted_at_ms: u128,
}

#[derive(Serialize)]
struct Phase {
    name: &'static str,
    started_at_ms: u128,
    ended_at_ms: u128,
}

#[derive(Serialize)]
struct Follow {
    batch_id: String,
    started_at_ms: u128,
    ended_at_ms: u128,
}

#[derive(Serialize)]
struct Observation {
    batch_id: String,
    #[serde(flatten)]
    action: Seen,
}

#[derive(Serialize)]
#[serde(tag = "observation", content = "action", rename_all = "snake_case")]
enum Seen {
    Result(Box<ActionEvent>),
    Untimed(Box<ActionEvent>),
    Attempt(Attempt),
}

#[derive(Serialize)]
struct Attempt {
    input_key: String,
    state: ActionState,
    attempts: u32,
}

#[derive(Serialize)]
struct Failure {
    theory: String,
    kind: String,
}

impl FleetSummary {
    pub(crate) fn complete(&self) -> bool {
        self.fleet_batches.is_empty() && self.fleet_actions.is_empty()
    }

    pub(crate) fn submitted(&mut self, batch: &str) {
        self.fleet_batches.insert(batch.to_owned());
        self.fleet_submissions.push(Submission {
            batch_id: batch.to_owned(),
            submitted_at_ms: now(),
        });
    }

    pub(crate) fn followed<T>(&mut self, batch: &str, follow: impl FnOnce(&mut Self) -> T) -> T {
        let start = now();
        self.fleet_batches.insert(batch.to_owned());
        let result = follow(self);
        self.fleet_follows.push(Follow {
            batch_id: batch.to_owned(),
            started_at_ms: start,
            ended_at_ms: now(),
        });
        result
    }

    pub(crate) fn phase(&mut self, name: &'static str, start: u128) {
        self.client_phases.push(Phase {
            name,
            started_at_ms: start,
            ended_at_ms: now(),
        });
    }

    pub(crate) fn action(&mut self, batch: &str, action: &ActionEvent) {
        if action.state == ActionState::Failed
            || action.state == ActionState::Cancelled
                && action.last_failure.as_deref() == Some("deadline")
        {
            self.first_failure_at_ms.get_or_insert_with(now);
            let name = action
                .theory
                .rsplit_once(':')
                .map_or(action.theory.as_str(), |(_, leaf)| leaf);
            self.failures
                .entry(name.to_owned())
                .or_insert_with(|| Failure {
                    theory: name.to_owned(),
                    kind: action
                        .last_failure
                        .as_deref()
                        .unwrap_or("internal")
                        .to_owned(),
                });
        }
        let began = action
            .timings
            .as_ref()
            .and_then(|times| times.get("started"));
        if let Some(started) = began {
            self.retain(
                batch,
                &action.input_key,
                &format!("result\0{started}"),
                Seen::Result(without_log(action)),
            );
        } else if action.last_failure.is_some()
            || action.failure_detail.is_some()
            || action.log_sha256.is_some()
        {
            let hash = sha256_hex(format!(
                "{:?}",
                (
                    &action.last_failure,
                    &action.failure_detail,
                    &action.log_sha256
                )
            ));
            self.retain(
                batch,
                &action.input_key,
                &format!("untimed-failure\0{hash}"),
                Seen::Untimed(without_log(action)),
            );
        } else if action.state != ActionState::Running
            && let Ok(text) = serde_json::to_string(action)
        {
            let hash = sha256_hex(text);
            self.retain(
                batch,
                &action.input_key,
                &format!("untimed\0{hash}"),
                Seen::Untimed(without_log(action)),
            );
        }
        if action.state == ActionState::Running {
            self.retain(
                batch,
                &action.input_key,
                &format!("attempt\0{}", action.attempts),
                Seen::Attempt(Attempt {
                    input_key: action.input_key.clone(),
                    state: action.state,
                    attempts: action.attempts,
                }),
            );
        }
    }

    fn retain(&mut self, batch: &str, key: &str, suffix: &str, action: Seen) {
        self.fleet_actions
            .entry(format!("{batch}\0{key}\0{suffix}"))
            .or_insert_with(|| Observation {
                batch_id: batch.to_owned(),
                action,
            });
    }
}

fn without_log(action: &ActionEvent) -> Box<ActionEvent> {
    Box::new(ActionEvent {
        log_inline: None,
        ..action.clone()
    })
}

pub(crate) fn now() -> u128 {
    super::unix_micros() / 1_000
}

fn as_list<S: serde::Serializer, T: Serialize>(
    value: &BTreeMap<String, T>,
    serializer: S,
) -> Result<S::Ok, S::Error> {
    serializer.collect_seq(value.values())
}

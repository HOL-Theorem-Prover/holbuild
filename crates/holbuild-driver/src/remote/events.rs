use std::collections::BTreeMap;
use std::fmt::Write as _;

use holbuild_core::{ActionEvent, ActionState, BatchState};

#[derive(Default)]
pub(super) struct Events {
    actions: BTreeMap<String, Seen>,
    changed: usize,
    sequence: usize,
}

struct Seen {
    event: ActionEvent,
    order: usize,
    retried: bool,
    last_active_log: Option<String>,
}

impl Events {
    pub(super) fn actions(&self) -> impl Iterator<Item = &ActionEvent> {
        self.actions.values().map(|seen| &seen.event)
    }

    pub(super) fn progress(&self) -> String {
        let total = self.actions.len();
        if total == 0 {
            return "the coordinator reported no theories".to_owned();
        }
        let done = self
            .actions()
            .filter(|action| action.state == ActionState::Done)
            .count();
        format!("remote workers finished {done} of {total} theories")
    }

    pub(super) fn changes(&self) -> usize {
        self.changed
    }

    pub(super) fn action(&self, key: &str) -> Option<&ActionEvent> {
        self.actions.get(key).map(|seen| &seen.event)
    }

    pub(super) fn saw_active_log(&self, action: &ActionEvent) -> bool {
        self.actions
            .get(&action.input_key)
            .is_some_and(|seen| seen.last_active_log == action.log_sha256)
    }

    pub(super) fn update(&mut self, action: ActionEvent) {
        let previous = self.action(&action.input_key);
        if previous == Some(&action) {
            return;
        }
        let state_changed = previous.is_none_or(|old| old.state != action.state);
        let hold_changed = previous
            .is_none_or(|old| old.held_by != action.held_by || old.held_since != action.held_since);
        if state_changed {
            self.changed += 1;
            report_action(&action);
        }
        if let Some(holder) = &action.held_by
            && action.state == ActionState::Ready
            && hold_changed
        {
            let since = action
                .held_since
                .as_ref()
                .map_or_else(String::new, |time| format!(" since {time}"));
            eprintln!(
                "holbuild: remote {}: held by batch {holder}{since}",
                action.theory
            );
        }
        let previous = self.actions.get(&action.input_key);
        let retried = action.attempts > 1 || previous.is_some_and(|seen| seen.retried);
        let last_active_log = if action.state == ActionState::Cancelled {
            previous.and_then(|seen| seen.last_active_log.clone())
        } else {
            action.log_sha256.clone()
        };
        self.sequence += 1;
        self.actions.insert(
            action.input_key.clone(),
            Seen {
                event: action,
                order: self.sequence,
                retried,
                last_active_log,
            },
        );
    }

    pub(super) fn report_end(&self, id: &str, state: BatchState) {
        let mut actions: Vec<_> = self.actions.values().collect();
        actions.sort_by_key(|seen| seen.order);
        let (mut failed, mut skipped) = (Vec::new(), Vec::new());
        for seen in actions {
            let action = &seen.event;
            let reason = action.last_failure.as_deref().unwrap_or_default();
            if is_skipped(action) {
                skipped.push((action, reason));
            } else if action.state == ActionState::Failed
                || (state == BatchState::Failed
                    && action.state == ActionState::Cancelled
                    && reason == "deadline")
            {
                failed.push((action, reason));
            } else if state == BatchState::Cancelled && action.state == ActionState::Cancelled {
                report_stopped(id, seen, reason);
            }
        }
        if !failed.is_empty() || !skipped.is_empty() {
            eprintln!(
                "holbuild: remote failure summary: {} failed, {} skipped",
                failed.len(),
                skipped.len()
            );
        }
        for (action, reason) in failed {
            let log = action.log_sha256.as_ref().map_or_else(
                || ", no worker log".to_owned(),
                |log| format!(", log /cas/{log}"),
            );
            eprintln!("holbuild: remote {}: failed ({reason}){log}", action.theory);
        }
        for (action, reason) in skipped {
            eprintln!("holbuild: remote {}: {reason}", action.theory);
        }
    }
}

fn report_stopped(id: &str, seen: &Seen, reason: &str) {
    let theory = &seen.event.theory;
    if seen.event.log_sha256.is_some() {
        match reason {
            "" => {}
            "deadline" if seen.retried => eprintln!(
                "holbuild: remote {theory}: stopped at the batch deadline after an earlier attempt failed; the log below may be that attempt's"
            ),
            "deadline" => eprintln!("holbuild: remote {theory}: stopped at the batch deadline"),
            earlier => eprintln!(
                "holbuild: remote {theory}: cancelled after an attempt that failed ({earlier}); the log below may be that attempt's"
            ),
        }
    } else if seen.event.attempts > 0 {
        eprintln!(
            "holbuild: remote {theory}: stopped with no worker log yet; if its worker uploads one, holbuild build --attach {id} shows it"
        );
    }
}

fn is_skipped(action: &ActionEvent) -> bool {
    action.state == ActionState::Skipped
        || (action.state == ActionState::Cancelled
            && action
                .last_failure
                .as_ref()
                .is_some_and(|reason| reason.starts_with("skipped because of ")))
}

fn report_action(action: &ActionEvent) {
    let state = match action.state {
        ActionState::Waiting => "waiting",
        ActionState::Ready => "ready",
        ActionState::Running => "running",
        ActionState::Done => "done",
        ActionState::Failed => "failed",
        ActionState::Cancelled if !is_skipped(action) => "cancelled",
        ActionState::Cancelled | ActionState::Skipped => "skipped",
    };
    let mut line = format!("holbuild: remote {}: {state}", action.theory);
    match (
        action.last_failure.as_deref(),
        action.failure_detail.as_deref(),
    ) {
        (Some(failure), Some(detail)) => {
            let _ = write!(line, " ({failure}: {detail})");
        }
        (Some(text), None) | (None, Some(text)) => {
            let _ = write!(line, " ({text})");
        }
        (None, None) => {}
    }
    let retrying = action.last_failure.is_some()
        && matches!(
            action.state,
            ActionState::Waiting | ActionState::Ready | ActionState::Running
        );
    if retrying {
        let _ = write!(line, ", attempts {}", action.attempts);
        if let Some(tier) = &action.tier {
            let _ = write!(line, ", tier {tier}");
        }
    }
    if let Some(log) = &action.log_sha256
        && (retrying || state == "failed" || state == "cancelled")
    {
        let _ = write!(line, ", log /cas/{log}");
    }
    eprintln!("{line}");
}

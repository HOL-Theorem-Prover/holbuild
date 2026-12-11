use std::path::Path;

use anyhow::{Result, bail};
use holbuild_core::{ActionState, BatchState, CacheClient};

use crate::command_summary::FleetSummary;
use crate::remote::{BatchOutcome, Coordinator, OnUnreachable};

use super::{RemoteOptions, logs};

pub(crate) const GENERATED_REASON: &str =
    "theories that write SML sources build before the rest is planned";

impl RemoteOptions {
    pub(crate) fn follow_generated(
        &self,
        coordinator: &Coordinator,
        id: &str,
        cache: &CacheClient,
        holbuild: &Path,
        summary: &mut FleetSummary,
    ) -> Result<()> {
        let prefix = format!("batch {id} ");
        let (ended, failed) = match coordinator.attach(id, summary, OnUnreachable::LeaveRunning) {
            Ok(batch) => generated_verdict(&batch, cache, holbuild),
            Err(error) => {
                let detail = format!("{error:#}");
                if detail == "interrupted" {
                    return Err(error);
                }
                (
                    detail.strip_prefix(&prefix).unwrap_or(&detail).to_owned(),
                    false,
                )
            }
        };
        let reason = format!("remote execution: {prefix}{ended}; {GENERATED_REASON}");
        if self.remote_only {
            if failed {
                bail!("{reason}, so this build restored nothing from it");
            }
            eprintln!("holbuild: {reason}; restoring from the cache");
        } else {
            eprintln!("holbuild: warning: {reason}; building locally");
        }
        Ok(())
    }
}

fn generated_verdict(batch: &BatchOutcome, cache: &CacheClient, holbuild: &Path) -> (String, bool) {
    let verdict = batch
        .verdict
        .as_ref()
        .expect("a followed batch has an outcome");
    if verdict.state == BatchState::Done {
        return ("finished".to_owned(), false);
    }
    for action in batch
        .actions()
        .filter(|action| matches!(action.state, ActionState::Failed | ActionState::Cancelled))
    {
        let Some(hash) = &action.log_sha256 else {
            continue;
        };
        let kind = action
            .last_failure
            .as_deref()
            .unwrap_or(match action.state {
                ActionState::Failed => "failed",
                _ => "cancelled",
            });
        eprintln!(
            "holbuild: remote {}: {kind}; its worker log:",
            action.theory
        );
        logs::report_batch_log(cache, holbuild, action, hash);
    }
    let ended = match verdict.state {
        BatchState::Cancelled => "cancelled".to_owned(),
        BatchState::Failed => verdict.failure.as_ref().map_or_else(
            || "failed".to_owned(),
            |failure| format!("failed: {failure}"),
        ),
        BatchState::Running => "running".to_owned(),
        BatchState::Done => unreachable!(),
    };
    (ended, true)
}

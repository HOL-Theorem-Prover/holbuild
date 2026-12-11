use std::fs;

use anyhow::{Result, bail};
use holbuild_core::{ActionEvent, ActionState, BatchState, sha256_hex};

use crate::cancellation::Cancellation;
use crate::command_summary::Summary;
use crate::diagnostics::{Failure, FailureReport};
use crate::proof_analysis::ProofAnalysis;
use crate::remote::BatchOutcome;
use crate::run_action::NeedsRemote;
use crate::scheduler::Build;
use crate::status::Status;

use super::{Followed, RemoteBuild, deferred::failed_cone};

impl RemoteBuild<'_> {
    pub(super) fn finish_failed(
        &self,
        build: &Build<'_>,
        workers: usize,
        status: &mut Status,
        summary: &mut Summary,
        followed: &Followed,
    ) -> Result<u64> {
        let last = &followed.batch;
        let primary = followed.prior_failure.as_ref().unwrap_or(last);
        let verdict = primary
            .verdict
            .as_ref()
            .expect("a failed batch has a verdict");
        let reason = primary.verdict_message(verdict);
        let proof = primary.actions().any(proof_failed);
        if proof {
            eprintln!("holbuild: remote execution: {reason}");
        }
        let diagnostics = self.report_batch_failure(build, primary);
        if followed.prior_failure.is_some() {
            self.report_later_batch(build, followed);
        }
        if verdict.state == BatchState::Cancelled && self.options.remote_only {
            bail!("remote execution: {reason}");
        }
        self.restore_independent(build, workers, status, summary, followed);
        match diagnostics {
            ProofVerdict::Failed(error) => Err(error),
            ProofVerdict::MissingLog { name, kind } => {
                let missing = "could not fetch the failed theory's build log";
                if self.options.remote_only {
                    return Err(NeedsRemote(format!("{missing}: {name} ({kind})")).into());
                }
                eprintln!(
                    "holbuild: warning: remote execution: {missing}; building {name} locally"
                );
                build.run(workers, status, summary)?;
                bail!("{name} failed remotely: {kind}");
            }
            ProofVerdict::None => self.fallback(build, workers, status, summary, &reason),
        }
    }

    fn restore_independent(
        &self,
        build: &Build<'_>,
        workers: usize,
        status: &mut Status,
        summary: &mut Summary,
        followed: &Followed,
    ) {
        let mut settled = failed_cone(self.specs, &followed.batch);
        if let Some(prior) = &followed.prior_failure {
            settled.extend(failed_cone(self.specs, prior));
        }
        settled.extend(build.remote_settled);
        let options = build.options.for_remote_restore(true);
        let restore = Build {
            options: &options,
            remote_settled: &settled,
            ..*build
        };
        let _ = restore.restore_only(workers, status, summary);
    }

    fn report_later_batch(&self, build: &Build<'_>, followed: &Followed) {
        let batch = &followed.batch;
        let verdict = batch
            .verdict
            .as_ref()
            .expect("a followed batch has an outcome");
        if verdict.state == BatchState::Done {
            if let Err(error) = self.report_completed(followed) {
                eprintln!("holbuild: remote execution: {error:#}");
            }
            return;
        }
        eprintln!(
            "holbuild: remote execution: {}",
            batch.verdict_message(verdict)
        );
        let _ = self.report_batch_failure(build, batch);
    }

    fn report_batch_failure<'a>(
        &self,
        build: &Build<'_>,
        batch: &'a BatchOutcome,
    ) -> ProofVerdict<'a> {
        let mut errors = Vec::new();
        let mut missing = None;
        for action in batch.actions().filter(|action| proof_failed(action)) {
            let name = action
                .theory
                .rsplit_once(':')
                .map_or(action.theory.as_str(), |(_, name)| name);
            match crate::timing::detail("build.remote_failure.report", || {
                self.diagnose_proof(build, action)
            }) {
                Ok(Some(failure)) => errors.push((name, failure.into())),
                Ok(None) | Err(_) => {
                    missing.get_or_insert(ProofVerdict::MissingLog {
                        name,
                        kind: action
                            .last_failure
                            .as_deref()
                            .expect("a proof or timeout failure"),
                    });
                }
            }
        }
        self.restore_other_logs(batch, |action| {
            !proof_failed(action) || !self.specs.keys.contains(&action.input_key)
        });
        if errors.is_empty() {
            missing.unwrap_or(ProofVerdict::None)
        } else {
            ProofVerdict::Failed(crate::scheduler::build_failures(errors))
        }
    }

    fn diagnose_proof(&self, build: &Build<'_>, action: &ActionEvent) -> Result<Option<Failure>> {
        let Some(index) = self
            .specs
            .keys
            .iter()
            .position(|key| key == &action.input_key)
        else {
            return Ok(None);
        };
        let Some(path) =
            crate::timing::detail("build.remote_failure.log", || self.fetch_log(action))?
        else {
            return Ok(None);
        };
        let node = &self.specs.plan.nodes[index];
        let source = node.source;
        let source_text = fs::read_to_string(&source.path)?;
        let matching = sha256_hex(&source_text) == node.source_hash();
        let scan = if matching {
            ProofAnalysis::scan(build.analysis, &source.path, &Cancellation::default()).ok()
        } else {
            None
        };
        let log = fs::read(&path)?;
        let heading = if action.last_failure.as_deref() == Some("tactic-timeout") {
            "tactic timed out"
        } else {
            "proof failed"
        };
        let mut failure = FailureReport {
            source,
            source_text: if matching { &source_text } else { "" },
            source_name: node.source_name.as_deref().unwrap_or(&source.relative_path),
            path: &path,
            retain_log: true,
            log: &String::from_utf8_lossy(&log),
            timeout: None,
            scan: scan.as_ref(),
            trace_steps: build.options.tracing.steps,
            code: 1,
        }
        .render(None);
        failure.detail.insert_str(
            0,
            &format!(
                "{heading} on a remote worker while building {}\n",
                source.logical
            ),
        );
        build
            .options
            .mode
            .node_failed(source, &failure.detail, failure.retained_log.as_deref())?;
        Ok(Some(failure))
    }
}

enum ProofVerdict<'a> {
    None,
    MissingLog { name: &'a str, kind: &'a str },
    Failed(anyhow::Error),
}

fn proof_failed(action: &ActionEvent) -> bool {
    action.state == ActionState::Failed
        && matches!(
            action.last_failure.as_deref(),
            Some("proof" | "tactic-timeout")
        )
}

use std::collections::BTreeSet;
use std::fs;

use anyhow::{Context, Result, bail};
use holbuild_core::{ActionEvent, ActionState, BatchState, CacheClient, HttpClient, sha256_hex};

use crate::cancellation::Cancellation;
use crate::command_summary::{FleetSummary, Summary};
use crate::diagnostics::{Failure, FailureReport};
use crate::plan::Plan;
use crate::proof_analysis::ProofAnalysis;
use crate::remote::BatchOutcome;
use crate::run_action::NeedsRemote;
use crate::scheduler::Build;
use crate::status::{Mode, Status};
use crate::theory_keys::TheoryKeys;

use super::{Followed, RemoteBuild, deferred::failed_cone};

impl RemoteBuild<'_> {
    pub(super) fn observe_proof_failure(
        &self,
        build: &Build<'_>,
        action: &ActionEvent,
        summary: &mut FleetSummary,
        transport: &HttpClient,
    ) {
        if !proof_failed(action) || action.log_sha256.is_none() || summary.diagnosed_log(action) {
            return;
        }
        let cache = self.cache.with_transport(transport.clone());
        if let Ok(Some(failure)) = self.diagnose_proof(build, action, &cache) {
            summary.diagnosed(action, &failure.detail);
            if build.options.mode != Mode::Json {
                eprintln!("holbuild: {}", failure.detail);
            }
        }
    }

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
        if followed.prior_failure.is_some() {
            self.report_later_batch(build, followed, &mut summary.fleet);
        }
        if verdict.state == BatchState::Cancelled && self.options.remote_only {
            self.report_batch_failure(build, primary, &mut summary.fleet);
            bail!("remote execution: {reason}");
        }
        self.restore_independent(build, workers, status, summary, followed);
        let diagnostics = self.report_batch_failure(build, primary, &mut summary.fleet);
        if diagnostics.reported.is_empty() && diagnostics.missing.is_empty() {
            if self.options.remote_only && build.options.mode == Mode::Json {
                self.report_worker_failures(build, primary)?;
            }
            return self.fallback(build, workers, status, summary, &reason);
        }
        Err(self.finish_proof_failures(diagnostics, build, workers, status, summary))
    }

    fn finish_proof_failures(
        &self,
        mut failures: ProofFailures<'_>,
        build: &Build<'_>,
        workers: usize,
        status: &mut Status,
        summary: &mut Summary,
    ) -> anyhow::Error {
        let needs_local = self.options.remote_only && !failures.missing.is_empty();
        let missing_log = "could not fetch the failed theory's build log";
        for MissingLog { action, name, kind } in failures.missing {
            let error = if self.options.remote_only {
                anyhow::anyhow!("{missing_log}: {name} ({kind})")
            } else {
                eprintln!(
                    "holbuild: warning: remote execution: {missing_log}; building {name} locally"
                );
                match self.retry_proof(action, build, workers, status, summary) {
                    Ok(()) => anyhow::anyhow!("{name} failed remotely: {kind}"),
                    Err(error) => error,
                }
            };
            failures.reported.push((name, error));
        }
        let error = crate::scheduler::build_failures(failures.reported);
        if needs_local {
            NeedsRemote(error.to_string()).into()
        } else {
            error
        }
    }

    fn retry_proof(
        &self,
        action: &ActionEvent,
        build: &Build<'_>,
        workers: usize,
        status: &mut Status,
        summary: &mut Summary,
    ) -> Result<()> {
        let previous = self
            .node_for_key(&action.input_key)
            .with_context(|| format!("failed remote action {}", action.input_key))?
            .source;
        let sources = self.graph.sources(build.toolchain)?;
        let target = sources
            .iter()
            .position(|source| {
                source.logical == previous.logical && source.package.name == previous.package.name
            })
            .with_context(|| format!("unknown build target: {}", previous.logical))?;
        let plan = Plan::new(&sources, &[target], build.analysis, self.sigobj)?;
        let keys = plan.input_keys(&build.toolchain.action_key);
        let context = TheoryKeys {
            plan: &plan,
            ..*build.context
        };
        let retry = Build {
            context: &context,
            keys: &keys,
            remote_settled: &BTreeSet::new(),
            remote_checks: &BTreeSet::new(),
            ..*build
        };
        retry
            .run(workers, status, summary)
            .map(|_| ())
            .map_err(|error| {
                if build.options.mode != Mode::Json
                    && let Some(failure) = error.downcast_ref::<Failure>()
                    && let Some(heading) = failure.detail.lines().next()
                {
                    return anyhow::anyhow!("{heading}");
                }
                error
            })
    }

    fn restore_independent(
        &self,
        build: &Build<'_>,
        workers: usize,
        status: &mut Status,
        summary: &mut Summary,
        followed: &Followed,
    ) {
        let mut blocked = failed_cone(self.specs, &followed.batch);
        if let Some(prior) = &followed.prior_failure {
            blocked.extend(failed_cone(self.specs, prior));
        }
        let options = build.options.for_remote_restore(true);
        let restore = Build {
            options: &options,
            ..*build
        };
        let _ = restore.restore_after_failure(workers, status, summary, &blocked);
    }

    fn report_worker_failures(&self, build: &Build<'_>, batch: &BatchOutcome) -> Result<()> {
        for action in batch
            .actions()
            .filter(|action| action.state == ActionState::Failed)
        {
            if let Some(node) = self.node_for_key(&action.input_key)
                && let Some(kind) = &action.last_failure
            {
                let message = format!("{} failed on a remote worker: {kind}", node.source.logical);
                build
                    .options
                    .mode
                    .node_failed(node.source, &message, None)?;
            }
        }
        Ok(())
    }

    fn report_later_batch(
        &self,
        build: &Build<'_>,
        followed: &Followed,
        summary: &mut FleetSummary,
    ) {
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
        self.report_batch_failure(build, batch, summary);
    }

    fn report_batch_failure<'a>(
        &self,
        build: &Build<'_>,
        batch: &'a BatchOutcome,
        summary: &mut FleetSummary,
    ) -> ProofFailures<'a> {
        let mut failures = ProofFailures::default();
        for action in batch.actions().filter(|action| proof_failed(action)) {
            let name = action
                .theory
                .rsplit_once(':')
                .map_or(action.theory.as_str(), |(_, name)| name);
            let kind = action
                .last_failure
                .as_deref()
                .expect("a proof or timeout failure");
            let Some(node) = self.node_for_key(&action.input_key) else {
                failures.reported.push((
                    name,
                    anyhow::anyhow!("failed remote action {}: {kind}", action.input_key),
                ));
                continue;
            };
            if let Ok(Some(failure)) = crate::timing::detail("build.remote_failure.report", || {
                self.diagnose_proof(build, action, self.cache)
            }) {
                if build.options.mode == Mode::Json {
                    build
                        .options
                        .mode
                        .node_failed(
                            node.source,
                            &failure.detail,
                            failure.retained_log.as_deref(),
                        )
                        .ok();
                } else if !summary.diagnosed_log(action) {
                    eprintln!("holbuild: {}", failure.detail);
                }
                summary.diagnosed(action, &failure.detail);
                failures.reported.push((name, failure.into()));
            } else {
                failures.missing.push(MissingLog { action, name, kind });
            }
        }
        self.restore_other_logs(batch, |action| {
            !proof_failed(action) || !self.specs.keys.contains(&action.input_key)
        });
        failures
    }

    fn diagnose_proof(
        &self,
        build: &Build<'_>,
        action: &ActionEvent,
        cache: &CacheClient,
    ) -> Result<Option<Failure>> {
        let Some(node) = self.node_for_key(&action.input_key) else {
            return Ok(None);
        };
        let Some(path) = crate::timing::detail("build.remote_failure.log", || {
            self.fetch_log_on(cache, action)
        })?
        else {
            return Ok(None);
        };
        let source = node.source;
        let source_text = fs::read_to_string(&source.path)?;
        let matching = sha256_hex(&source_text) == node.source_hash();
        let scan = if matching {
            ProofAnalysis::scan(build.analysis, &source.path, &Cancellation::default()).ok()
        } else {
            None
        };
        let bytes = fs::read(&path)?;
        let log = String::from_utf8_lossy(&bytes);
        let terminal = log
            .split_once("\nholbuild: pipeline: building plain:")
            .map_or(log.as_ref(), |(terminal, _)| terminal);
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
            retain_log: build.options.mode != Mode::Json || build.options.retain_debug_artifacts,
            log: terminal,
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
        Ok(Some(failure))
    }
}

#[derive(Default)]
struct ProofFailures<'a> {
    missing: Vec<MissingLog<'a>>,
    reported: Vec<(&'a str, anyhow::Error)>,
}

struct MissingLog<'a> {
    action: &'a ActionEvent,
    name: &'a str,
    kind: &'a str,
}

fn proof_failed(action: &ActionEvent) -> bool {
    action.state == ActionState::Failed
        && matches!(
            action.last_failure.as_deref(),
            Some("proof" | "tactic-timeout")
        )
}

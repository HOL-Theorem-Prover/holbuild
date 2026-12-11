mod options;
mod recovery;
mod settled;

pub(crate) use options::{RemoteMode, RemoteOptions};

use std::collections::BTreeSet;

use anyhow::{Result, bail};
use holbuild_core::{ActionState, BatchState, CacheClient, sha256_hex};

use crate::files::write_atomic;

use crate::command_summary::{FleetSummary, Summary};
use crate::execution_options::CheckpointMode;
use crate::remote::{BatchOutcome, BuildRequest, Coordinator, SubmitKind, SubmitOptions};
use crate::run_action::NeedsRemote;
use crate::scheduler::Build;
use crate::status::Status;
use crate::theory_specs::{SpecExport, SpecUpload};
use options::checkout_id;
use recovery::Recovery;
use settled::Followed;

pub(crate) struct RemoteBuild<'a> {
    pub(crate) coordinator: &'a Coordinator,
    pub(crate) cache: &'a CacheClient,
    pub(crate) specs: &'a SpecExport<'a>,
    pub(crate) options: &'a RemoteOptions,
    pub(crate) probes: usize,
    pub(crate) quiet: bool,
}

impl RemoteBuild<'_> {
    pub(crate) fn run(
        &self,
        build: &Build<'_>,
        workers: usize,
        status: &mut Status,
        summary: &mut Summary,
        record: impl FnOnce(),
    ) -> Result<u64> {
        let detach = matches!(self.options.mode, RemoteMode::Detach);
        let mut pending = Some(record);
        let mut write_record = || {
            if let Some(record) = pending.take() {
                record();
            }
        };
        let outcome = self.submit(build, &mut summary.fleet, &mut write_record);
        if !matches!(&outcome, Err(error) if error.to_string() == "interrupted") {
            write_record();
        }
        match outcome {
            Ok(_) if detach => Ok(0),
            Ok(None) => self.restore(build, workers, status, summary),
            Ok(Some(batch)) => self.finish(build, workers, status, summary, &batch),
            Err(error) if detach || error.to_string() == "interrupted" => Err(error),
            Err(error) => self.fallback(build, workers, status, summary, &error.to_string()),
        }
    }

    fn fallback(
        &self,
        build: &Build<'_>,
        workers: usize,
        status: &mut Status,
        summary: &mut Summary,
        reason: &str,
    ) -> Result<u64> {
        if self.options.remote_only {
            return Err(NeedsRemote(format!("remote execution: {reason}")).into());
        }
        eprintln!("holbuild: warning: remote execution: {reason}; building locally");
        build.run(workers, status, summary)
    }

    fn restore(
        &self,
        build: &Build<'_>,
        workers: usize,
        status: &mut Status,
        summary: &mut Summary,
    ) -> Result<u64> {
        if self.options.remote_only {
            build.restore_only(workers, status, summary)
        } else {
            build.run(workers, status, summary)
        }
    }

    fn submit(
        &self,
        build: &Build<'_>,
        summary: &mut FleetSummary,
        mut write_record: impl FnMut(),
    ) -> Result<Option<Followed>> {
        let reattach = self
            .options
            .remote_only
            .then(|| self.options.reattach_args());
        if let RemoteMode::Attach(batch) = &self.options.mode {
            write_record();
            return self
                .coordinator
                .attach(batch, summary, reattach.as_deref())
                .map(|batch| {
                    Some(Followed {
                        batch,
                        settled: BTreeSet::new(),
                    })
                });
        }
        let checkout = checkout_id(&self.specs.project.root);
        let execution = self.specs.options;
        let detach = matches!(self.options.mode, RemoteMode::Detach);
        let stage = tempfile::tempdir()?;
        let mut recovery = Recovery::default();
        loop {
            let include =
                self.specs
                    .uncached(self.cache, self.probes, self.quiet, recovery.theories())?;
            if include.is_empty() {
                eprintln!("holbuild: remote execution: nothing to build remotely");
                return Ok(None);
            }
            let upload = SpecUpload {
                cache: self.cache,
                width: self.probes,
                quiet: self.quiet,
            };
            let batch = self.specs.batch(&include, Some(upload), stage.path())?;
            let submit = SubmitOptions {
                kind: SubmitKind::Build(BuildRequest {
                    checkout: &checkout,
                    fail_fast: execution.fail_fast,
                    priority: self.options.priority,
                    speculative_loading: self.options.speculative_loading,
                    probe: self.options.probe.unwrap_or_else(|| {
                        execution.checkpoints != CheckpointMode::Skip
                            && !detach
                            && !recovery.retried()
                    }),
                }),
                max_heap: execution.max_heap.map(std::num::NonZeroU32::get),
                wait_unreachable: self.options.remote_only || detach,
                reattach: reattach.clone(),
                detach,
            };
            let outcome = self
                .submit_live(build, &batch, &include, &submit, summary, &mut write_record)
                .map_err(|error| {
                    if detach && error.to_string() != "interrupted" {
                        anyhow::anyhow!("remote execution: {error:#}")
                    } else {
                        error
                    }
                })?;
            if let Some(reason) = outcome
                .batch
                .verdict
                .as_ref()
                .and_then(|verdict| verdict.failure.as_deref())
                && recovery.note(reason)
            {
                eprintln!("holbuild: remote execution: {reason}; resubmitting");
                continue;
            }
            return Ok(Some(outcome));
        }
    }

    fn finish(
        &self,
        build: &Build<'_>,
        workers: usize,
        status: &mut Status,
        summary: &mut Summary,
        followed: &Followed,
    ) -> Result<u64> {
        let batch = &followed.batch;
        let verdict = batch
            .verdict
            .as_ref()
            .expect("a followed batch has an outcome");
        let completed = batch
            .actions()
            .filter(|action| action.state == ActionState::Done)
            .map(|action| action.input_key.clone())
            .collect();
        let build = &Build {
            remote_checks: &completed,
            remote_settled: &followed.settled,
            ..*build
        };
        let progress = batch.progress();
        if verdict.state == BatchState::Done {
            eprintln!("holbuild: remote execution: {progress}");
            let options = build.options.for_remote_restore(self.options.remote_only);
            let restored = Build {
                options: &options,
                ..*build
            };
            let result = self.restore(&restored, workers, status, summary);
            self.restore_logs(batch);
            return result;
        }
        let id = &batch.id;
        let failure = verdict
            .failure
            .as_ref()
            .map_or_else(String::new, |reason| format!(": {reason}"));
        let state = match verdict.state {
            BatchState::Cancelled => "cancelled",
            BatchState::Failed => "failed",
            BatchState::Running => "running",
            BatchState::Done => unreachable!(),
        };
        let reason = format!("batch {id} {state}{failure}; {progress}");
        if self.options.remote_only && verdict.state == BatchState::Cancelled {
            self.restore_logs(batch);
            bail!("remote execution: {reason}");
        }
        let proof = batch.actions().find(|action| {
            action.state == ActionState::Failed
                && matches!(
                    action.last_failure.as_deref(),
                    Some("proof" | "tactic-timeout")
                )
        });
        if let Some(action) = proof {
            eprintln!("holbuild: remote execution: {reason}");
            return self.proof_failed(build, workers, status, summary, batch, action);
        }
        self.restore_logs(batch);
        self.fallback(build, workers, status, summary, &reason)
    }

    fn proof_failed(
        &self,
        build: &Build<'_>,
        workers: usize,
        status: &mut Status,
        summary: &mut Summary,
        batch: &BatchOutcome,
        action: &holbuild_core::ActionEvent,
    ) -> Result<u64> {
        let name = action
            .theory
            .rsplit_once(':')
            .map_or(action.theory.as_str(), |(_, leaf)| leaf);
        let kind = action
            .last_failure
            .as_deref()
            .expect("a proof or timeout failure");
        let retained = self.fetch_log(action).ok().flatten();
        if let Some(path) = retained {
            let text = std::fs::read_to_string(path)?;
            let _ = build.restore_only(workers, status, summary);
            self.restore_logs(batch);
            bail!("{name} failed on a remote worker: {kind}\n{text}");
        }
        let missing = "could not fetch the failed theory's build log";
        if self.options.remote_only {
            let _ = build.restore_only(workers, status, summary);
            self.restore_logs(batch);
            return Err(NeedsRemote(format!("{missing}: {name} ({kind})")).into());
        }
        eprintln!("holbuild: warning: remote execution: {missing}; building {name} locally");
        build.run(workers, status, summary)?;
        self.restore_logs(batch);
        bail!("{name} failed remotely: {kind}");
    }

    fn restore_logs(&self, batch: &BatchOutcome) {
        for action in batch.actions().filter(|action| action.log_sha256.is_some()) {
            if let Err(error) = self.fetch_log(action) {
                eprintln!(
                    "holbuild: warning: could not fetch the build log of {}: {error:#}",
                    action.theory
                );
            }
        }
    }

    fn fetch_log(&self, action: &holbuild_core::ActionEvent) -> Result<Option<std::path::PathBuf>> {
        let Some(hash) = &action.log_sha256 else {
            return Ok(None);
        };
        let Some(index) = self
            .specs
            .keys
            .iter()
            .position(|key| key == &action.input_key)
        else {
            return Ok(None);
        };
        let source = self.specs.plan.nodes[index].source;
        let path = self
            .specs
            .project
            .holbuild_dir()
            .join("logs/current")
            .join(&source.package.name)
            .join(&source.logical)
            .join("build.log");
        if let Some(text) = &action.log_inline
            && sha256_hex(text) == *hash
        {
            write_atomic(&path, text)?;
        } else if !self.cache.fetch_blob(hash, None, &path)? {
            return Ok(None);
        }
        Ok(Some(path))
    }
}

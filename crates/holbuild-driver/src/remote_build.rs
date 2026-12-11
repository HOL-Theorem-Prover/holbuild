mod generated;
mod logs;
mod options;
mod prefetch;
mod recovery;
mod settled;

pub(crate) use generated::GENERATED_REASON;
pub(crate) use options::{RemoteMode, RemoteOptions};

use std::collections::BTreeSet;

use anyhow::{Result, bail};
use holbuild_core::{ActionState, BatchState, CacheClient};

use crate::command_summary::{FleetSummary, Summary};
use crate::execution_options::CheckpointMode;
use crate::remote::{BatchOutcome, BuildRequest, Coordinator, SubmitKind, SubmitOptions};
use crate::run_action::NeedsRemote;
use crate::scheduler::Build;
use crate::status::Status;
use crate::theory_specs::{Ledger, SpecExport, SpecUpload};
use options::checkout_id;
use recovery::Recovery;
use settled::Followed;

pub(crate) struct RemoteBuild<'a> {
    pub(crate) coordinator: &'a Coordinator,
    pub(crate) cache: &'a CacheClient,
    pub(crate) specs: &'a SpecExport<'a>,
    pub(crate) options: &'a RemoteOptions,
    pub(crate) probes: usize,
    pub(crate) prefetch_width: usize,
    pub(crate) quiet: bool,
}

struct Selection {
    include: BTreeSet<usize>,
    ledger: Ledger,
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
                .attach(batch, summary, reattach.as_deref().into())
                .map(|batch| {
                    Some(Followed {
                        batch,
                        settled: BTreeSet::new(),
                    })
                });
        }
        let checkout = checkout_id(&self.specs.project.root);
        let detach = matches!(self.options.mode, RemoteMode::Detach);
        let stage = tempfile::tempdir()?;
        let mut recovery = Recovery::default();
        loop {
            let Some(Selection { include, ledger }) =
                self.select(build, detach, recovery.theories())?
            else {
                eprintln!("holbuild: remote execution: nothing to build remotely");
                return Ok(None);
            };
            let upload = SpecUpload {
                ledger: Some(&ledger),
                cache: self.cache,
                width: self.probes,
                quiet: self.quiet,
            };
            let batch = self.specs.batch(&include, Some(upload), stage.path())?;
            let submit =
                self.submit_options(&checkout, reattach.clone(), detach, recovery.retried());
            let outcome = self
                .submit_live(build, &batch, &include, &submit, summary, &mut || {
                    ledger.record();
                    write_record();
                })
                .map_err(|error| {
                    if detach && error.to_string() != "interrupted" {
                        anyhow::anyhow!("remote execution: {error:#}")
                    } else {
                        error
                    }
                })?;
            if let Some(verdict) = &outcome.batch.verdict
                && verdict
                    .failure
                    .as_deref()
                    .is_some_and(|reason| recovery.note(reason))
            {
                let reason = outcome.batch.verdict_message(verdict);
                eprintln!("holbuild: remote execution: {reason}; resubmitting");
                ledger.forget();
                continue;
            }
            return Ok(Some(outcome));
        }
    }

    fn select(
        &self,
        build: &Build<'_>,
        detach: bool,
        forced: &BTreeSet<String>,
    ) -> Result<Option<Selection>> {
        let built_here = if detach {
            BTreeSet::new()
        } else {
            self.specs.built_here(build, self.probes, forced)?
        };
        let mut include =
            self.specs
                .uncached(self.cache, self.probes, self.quiet, forced, &built_here)?;
        if include.is_empty() {
            return Ok(None);
        }
        let ledger = Ledger::read(build.cache_root, self.cache);
        include.extend(self.specs.missing_dependencies(
            &include,
            &built_here,
            self.probes,
            |index| {
                self.specs.available(self.cache, &ledger, index, || {
                    build.cache.require_remote(&build.keys[index])
                })
            },
        )?);
        Ok(Some(Selection { include, ledger }))
    }

    fn submit_options<'a>(
        &self,
        checkout: &'a str,
        reattach: Option<String>,
        detach: bool,
        retried: bool,
    ) -> SubmitOptions<'a> {
        let execution = self.specs.options;
        SubmitOptions {
            kind: SubmitKind::Build(BuildRequest {
                checkout,
                fail_fast: execution.fail_fast,
                priority: self.options.priority,
                speculative_loading: self.options.speculative_loading,
                probe: self.options.probe.unwrap_or(
                    execution.checkpoints != CheckpointMode::Skip && !detach && !retried,
                ),
            }),
            max_heap: execution.max_heap.map(std::num::NonZeroU32::get),
            wait_unreachable: self.options.remote_only || detach,
            reattach,
            detach,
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
            if let Err(error) = self.restore_completed_logs(batch) {
                return self.fallback(build, workers, status, summary, &error.to_string());
            }
            eprintln!("holbuild: remote execution: {progress}");
            let options = build.options.for_remote_restore(self.options.remote_only);
            let restored = Build {
                options: &options,
                ..*build
            };
            return self.restore(&restored, workers, status, summary);
        }
        let reason = batch.verdict_message(verdict);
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
}

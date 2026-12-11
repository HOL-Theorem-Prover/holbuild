mod deferred;
mod failure;
mod generated;
mod logs;
mod options;
mod prefetch;
mod recovery;
mod settled;

pub(crate) use generated::GENERATED_REASON;
pub(crate) use options::{RemoteMode, RemoteOptions};

use std::collections::BTreeSet;
use std::path::Path;

use anyhow::Result;
use holbuild_core::{ActionState, BatchState, CacheClient};

use crate::command_summary::{FleetSummary, Summary};
use crate::execution_options::CheckpointMode;
use crate::plan::{Node, Sigobj};
use crate::project::Graph;
use crate::remote::{BuildRequest, Coordinator, SubmitKind, SubmitOptions};
use crate::run_action::NeedsRemote;
use crate::scheduler::Build;
use crate::status::Status;
use crate::theory_specs::{Ledger, SpecExport, SpecUpload};
use deferred::Settlement;
use options::checkout_id;
use recovery::Recovery;
use settled::Followed;

pub(crate) struct RemoteBuild<'a> {
    pub(crate) coordinator: &'a Coordinator,
    pub(crate) graph: &'a Graph<'a>,
    pub(crate) sigobj: &'a Sigobj<'a>,
    pub(crate) cache: &'a CacheClient,
    pub(crate) specs: &'a SpecExport<'a>,
    pub(crate) options: &'a RemoteOptions,
    pub(crate) later_wave: bool,
    pub(crate) probes: usize,
    pub(crate) prefetch_width: usize,
    pub(crate) quiet: bool,
}

struct Selection {
    include: BTreeSet<usize>,
    deferred: BTreeSet<usize>,
    ledger: Ledger,
}

impl RemoteBuild<'_> {
    fn node_for_key(&self, key: &str) -> Option<&Node<'_>> {
        self.specs
            .keys
            .iter()
            .position(|candidate| candidate == key)
            .map(|index| &self.specs.plan.nodes[index])
    }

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
                .map(|batch| Some(Followed::new(batch, BTreeSet::new())));
        }
        let checkout = checkout_id(&self.specs.project.root);
        let detach = matches!(self.options.mode, RemoteMode::Detach);
        let stage = tempfile::tempdir()?;
        let mut recovery = Recovery::default();
        let mut known = Settlement::default();
        let mut earlier_logs = logs::EarlierLogs::default();
        loop {
            let Some(selection) = self.select(build, detach, recovery.theories(), &known)? else {
                eprintln!("holbuild: remote execution: nothing to build remotely");
                break;
            };
            let deferred = &selection.deferred;
            if selection.include.is_empty() {
                if deferred.is_empty() {
                    break;
                }
                known.finish_deferred(build, self.specs, deferred);
                continue;
            }
            let submit = self.submit_options(
                &checkout,
                reattach.clone(),
                detach,
                self.later_wave || recovery.retried() || known.resolved,
            );
            let mut outcome = self.submit_selection(
                build,
                &selection,
                stage.path(),
                &submit,
                summary,
                &mut write_record,
            )?;
            earlier_logs.collect(self.coordinator)?;
            if recovery.retry_batch(&outcome.batch, self.specs, build.cache)? {
                earlier_logs.retry(outcome.batch);
                selection.ledger.forget();
                continue;
            }
            let batch_state = outcome.batch.verdict.as_ref().map(|verdict| verdict.state);
            if matches!(
                batch_state,
                Some(BatchState::Failed | BatchState::Cancelled)
            ) {
                self.restore_carried_logs(&earlier_logs, Some(&outcome.batch));
            }
            outcome.earlier_logs = std::mem::take(&mut earlier_logs);
            let continue_after_failure =
                batch_state == Some(BatchState::Failed) && !self.specs.options.fail_fast;
            if deferred.is_empty()
                || !(batch_state == Some(BatchState::Done) || continue_after_failure)
            {
                return Ok(Some(known.combine(outcome)));
            }
            if batch_state == Some(BatchState::Done) {
                self.report_completed(&outcome)?;
                outcome.reported = true;
            }
            known.record(outcome, self.specs);
            known.finish_deferred(build, self.specs, deferred);
        }
        earlier_logs.collect(self.coordinator)?;
        self.restore_carried_logs(&earlier_logs, None);
        Ok(known.previous)
    }

    fn submit_selection(
        &self,
        build: &Build<'_>,
        selection: &Selection,
        stage: &Path,
        submit: &SubmitOptions<'_>,
        summary: &mut FleetSummary,
        write_record: &mut impl FnMut(),
    ) -> Result<Followed> {
        let upload = SpecUpload {
            ledger: Some(&selection.ledger),
            cache: self.cache,
            width: self.probes,
            quiet: self.quiet,
        };
        let batch = self.specs.batch(&selection.include, Some(upload), stage)?;
        self.submit_live(
            build,
            &batch,
            &selection.include,
            submit,
            summary,
            &mut || {
                selection.ledger.record();
                write_record();
            },
        )
        .map_err(|error| {
            if submit.detach && error.to_string() != "interrupted" {
                anyhow::anyhow!("remote execution: {error:#}")
            } else {
                error
            }
        })
    }

    fn select(
        &self,
        build: &Build<'_>,
        detach: bool,
        forced: &BTreeSet<String>,
        known: &Settlement,
    ) -> Result<Option<Selection>> {
        let mut built_here = if detach {
            BTreeSet::new()
        } else {
            self.specs.built_here(build, self.probes, forced)?
        };
        built_here.extend(&known.settled);
        built_here.extend(&known.blocked);
        let (mut include, deferred) = if !detach
            && !known.resolved
            && forced.is_empty()
            && !self
                .specs
                .plan
                .nodes
                .iter()
                .any(|node| self.specs.options.forces(node))
            && !self.specs.options.tracing.steps
        {
            self.specs.with_deferred_cutoff(
                self.cache,
                self.probes,
                self.quiet,
                build,
                &built_here,
            )?
        } else {
            (
                self.specs
                    .uncached(self.cache, self.probes, self.quiet, forced, &built_here)?,
                BTreeSet::new(),
            )
        };
        if include.is_empty() && deferred.is_empty() && known.reused.is_empty() {
            return Ok(None);
        }
        let ledger = Ledger::read(build.cache_root, self.cache);
        include.extend(self.specs.unpublished(build, &known.reused, self.probes)?);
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
        Ok(Some(Selection {
            include,
            deferred,
            ledger,
        }))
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
        let completed = self
            .specs
            .keys
            .iter()
            .enumerate()
            .filter(|(index, key)| {
                if build.check_only {
                    batch
                        .action(key)
                        .is_some_and(|action| action.state == ActionState::Done)
                } else {
                    self.required_log(&self.specs.plan.nodes[*index])
                        && followed.worker_log(key).is_some_and(|(_, ran)| ran)
                }
            })
            .map(|(_, key)| key.clone())
            .collect();
        let build = &Build {
            remote_checks: &completed,
            remote_settled: &followed.settled,
            ..*build
        };
        if followed.prior_failure.is_some() || verdict.state != BatchState::Done {
            return self.finish_failed(build, workers, status, summary, followed);
        }
        if let Err(error) = self.report_completed(followed) {
            return self.fallback(build, workers, status, summary, &error.to_string());
        }
        let options = build.options.for_remote_restore(self.options.remote_only);
        let restored = Build {
            options: &options,
            ..*build
        };
        self.restore(&restored, workers, status, summary)
    }

    fn report_completed(&self, followed: &Followed) -> Result<()> {
        if !followed.reported {
            self.restore_completed_logs(followed)?;
            eprintln!("holbuild: remote execution: {}", followed.batch.progress());
        }
        Ok(())
    }
}

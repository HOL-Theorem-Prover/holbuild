mod options;
mod recovery;

pub(crate) use options::{RemoteMode, RemoteOptions};

use anyhow::{Result, bail};
use holbuild_core::{ActionState, BatchState, CacheClient};

use crate::command_summary::Summary;
use crate::execution_options::CheckpointMode;
use crate::remote::{BatchOutcome, BuildRequest, Coordinator, SubmitKind, SubmitOptions};
use crate::run_action::NeedsRemote;
use crate::scheduler::Build;
use crate::status::Status;
use crate::theory_specs::SpecExport;
use options::checkout_id;
use recovery::Recovery;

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
    ) -> Result<u64> {
        let detach = matches!(self.options.mode, RemoteMode::Detach);
        match self.submit() {
            Ok(()) if detach => Ok(0),
            Ok(()) => build.restore_only(workers, status, summary),
            Err(error)
                if self.options.remote_only || detach || error.to_string() == "interrupted" =>
            {
                Err(error)
            }
            Err(error) => {
                eprintln!("holbuild: warning: {error:#}; building locally");
                build.run(workers, status, summary)
            }
        }
    }

    fn submit(&self) -> Result<()> {
        if let RemoteMode::Attach(batch) = &self.options.mode {
            let outcome = self.coordinator.attach(batch).map_err(needs_remote)?;
            return self.check_outcome(&outcome);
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
                return Ok(());
            }
            let batch = self.specs.batch(&include, Some(self.cache), stage.path())?;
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
                detach,
            };
            let outcome = self
                .coordinator
                .run_batch(&batch, &submit)
                .map_err(needs_remote)?;
            if let Some(reason) = outcome
                .verdict
                .as_ref()
                .and_then(|verdict| verdict.failure.as_deref())
                && recovery.note(reason)
            {
                eprintln!("holbuild: remote execution: {reason}; resubmitting");
                continue;
            }
            return self.check_outcome(&outcome);
        }
    }

    fn check_outcome(&self, outcome: &BatchOutcome) -> Result<()> {
        let Some(verdict) = &outcome.verdict else {
            return Ok(());
        };
        match verdict.state {
            BatchState::Done => Ok(()),
            BatchState::Cancelled => bail!("remote execution: batch cancelled"),
            BatchState::Failed | BatchState::Running => {
                let reason = verdict.failure.as_deref().unwrap_or("batch failed");
                for key in self.specs.keys {
                    if let Some(event) = outcome.action(key)
                        && event.state == ActionState::Failed
                        && let Some(message) = event
                            .failure_detail
                            .as_deref()
                            .or(event.last_failure.as_deref())
                    {
                        eprintln!("{} failed:\n{message}", event.theory);
                    }
                }
                bail!("remote execution: {reason}");
            }
        }
    }
}

fn needs_remote(error: anyhow::Error) -> anyhow::Error {
    if error.to_string() == "interrupted" {
        return error;
    }
    NeedsRemote(format!("remote execution: {error:#}")).into()
}

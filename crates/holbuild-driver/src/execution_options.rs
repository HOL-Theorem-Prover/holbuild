use std::num::NonZeroU32;
use std::path::PathBuf;

use anyhow::{Result, anyhow, bail};

use crate::cli::Invocation;

use crate::machine_memory::Cooperation;
use crate::plan::Node;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum CheckpointMode {
    Save,
    ReadOnly,
    Skip,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum HeapStore {
    Enabled,
    Disabled,
}

#[derive(Clone, Copy)]
enum ProofScope {
    Plain,
    Root,
    All,
}

#[derive(Clone, Copy)]
enum Force {
    None,
    Targets,
    Project,
    All,
}

#[derive(Clone, Copy)]
pub(crate) struct TacticBudget {
    pub(crate) step: Option<f64>,
    pub(crate) heavy: Option<f64>,
}

#[derive(Clone, Copy)]
enum TimeoutOverride {
    Inherit,
    Set(Option<f64>),
}

impl TimeoutOverride {
    fn parse(invocation: &Invocation, flag: &str) -> Result<Self> {
        Ok(seconds(invocation, flag)?.map_or(Self::Inherit, |value| {
            Self::Set((value > 0.0).then_some(value))
        }))
    }

    fn or(self, default: Option<f64>) -> Option<f64> {
        match self {
            Self::Inherit => default,
            Self::Set(value) => value,
        }
    }
}

pub(crate) struct ExecutionOptions {
    pub(crate) cooperation: Option<Cooperation>,
    pub(crate) max_heap: Option<NonZeroU32>,
    pub(crate) heap_store: HeapStore,
    pub(crate) checkpoints: CheckpointMode,
    scope: ProofScope,
    force: Force,
    pub(crate) all_checkpoints: bool,
    pub(crate) trace_steps: bool,
    pub(crate) fail_fast: bool,
    pub(crate) checkpoint_seconds: f64,
    tactic_timeout: TimeoutOverride,
    heavy_tactic_timeout: TimeoutOverride,
}

impl ExecutionOptions {
    pub(crate) fn for_action(
        cooperation: Option<Cooperation>,
        max_heap: Option<NonZeroU32>,
        checkpoints: CheckpointMode,
        checkpoint_seconds: f64,
        trace_steps: bool,
    ) -> Self {
        Self {
            cooperation,
            max_heap,
            heap_store: HeapStore::Disabled,
            checkpoints,
            scope: ProofScope::Plain,
            force: Force::None,
            all_checkpoints: false,
            trace_steps,
            fail_fast: false,
            checkpoint_seconds,
            tactic_timeout: TimeoutOverride::Inherit,
            heavy_tactic_timeout: TimeoutOverride::Inherit,
        }
    }

    pub(crate) fn tactic_budget(&self, node: &Node<'_>, manifest: Option<f64>) -> TacticBudget {
        let step = if self.proof_enabled(node) {
            self.tactic_timeout.or(manifest)
        } else {
            None
        };
        let heavy = step.and_then(|seconds| {
            let doubled = seconds * 2.0;
            self.heavy_tactic_timeout
                .or(doubled.is_finite().then_some(doubled))
        });
        TacticBudget { step, heavy }
    }

    pub(crate) fn uses_proof_steps(&self) -> bool {
        !matches!(self.scope, ProofScope::Plain)
    }

    pub(crate) fn includes_package(&self, node: &Node<'_>) -> bool {
        matches!(self.scope, ProofScope::All) || node.source.package.is_project_root
    }

    pub(crate) fn proof_enabled(&self, node: &Node<'_>) -> bool {
        self.uses_proof_steps() && self.includes_package(node)
    }

    pub(crate) fn forces(&self, node: &Node<'_>) -> bool {
        match self.force {
            Force::None => false,
            Force::Targets => node.target,
            Force::Project => node.source.package.is_project_root,
            Force::All => true,
        }
    }

    pub(crate) fn read(invocation: &Invocation) -> Result<Self> {
        let max_heap = positive(invocation, "max-heap")?;
        let cooperation = Cooperation::configure(
            invocation.value("cooperate-dir").map(PathBuf::from),
            positive(invocation, "machine-max-mem")?,
            positive(invocation, "child-charge")?,
            max_heap,
        )?;
        Ok(Self {
            cooperation,
            max_heap,
            heap_store: if invocation.flag("no-cache") {
                HeapStore::Disabled
            } else {
                HeapStore::Enabled
            },
            checkpoints: if invocation.flag("skip-checkpoints") {
                CheckpointMode::Skip
            } else if invocation.flag("no-checkpoint-saves") {
                CheckpointMode::ReadOnly
            } else {
                CheckpointMode::Save
            },
            scope: if invocation.flag("skip-proof-steps") {
                ProofScope::Plain
            } else if invocation
                .value("proof-scope")
                .is_some_and(|scope| scope == "all")
            {
                ProofScope::All
            } else {
                ProofScope::Root
            },
            force: Force::read(invocation)?,
            all_checkpoints: invocation.flag("all-checkpoints"),
            trace_steps: invocation.flag("trace-steps"),
            fail_fast: invocation.flag("fail-fast"),
            checkpoint_seconds: seconds(invocation, "checkpoint-seconds")?.unwrap_or(2.0),
            tactic_timeout: TimeoutOverride::parse(invocation, "tactic-timeout")?,
            heavy_tactic_timeout: TimeoutOverride::parse(invocation, "heavy-tactic-timeout")?,
        })
    }
}

impl Force {
    fn read(invocation: &Invocation) -> Result<Self> {
        let force = match invocation.value("force").map(String::as_str) {
            Some("none") => Self::None,
            Some("target" | "theory") => Self::Targets,
            Some("project") => Self::Project,
            Some("all" | "full") => Self::All,
            Some(_) => bail!("--force must be one of: theory, project, full"),
            None if invocation.flag("force-theory") => Self::Targets,
            None if invocation.flag("force-project") => Self::Project,
            None if invocation.flag("force-full") => Self::All,
            None => Self::None,
        };
        Ok(force)
    }
}

fn positive(invocation: &Invocation, flag: &str) -> Result<Option<NonZeroU32>> {
    invocation
        .value(flag)
        .map(|text| {
            text.parse()
                .map_err(|_| anyhow!("--{flag} must be a positive integer"))
        })
        .transpose()
}

fn seconds(invocation: &Invocation, flag: &str) -> Result<Option<f64>> {
    let Some(text) = invocation.value(flag) else {
        return Ok(None);
    };
    match text.parse::<f64>() {
        Ok(seconds) if seconds.is_finite() && seconds >= 0.0 => Ok(Some(seconds)),
        _ => bail!("--{flag} must be a non-negative number, got {text:?}"),
    }
}

pub(crate) fn real_text(value: f64) -> String {
    format!("{value:?}")
}

pub(crate) fn timeout_text(timeout: Option<f64>) -> String {
    timeout.map_or_else(|| "none".to_owned(), real_text)
}

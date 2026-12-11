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

#[derive(Clone, Copy)]
enum ProofScope {
    Plain,
    Root,
    All,
}

pub(crate) struct ExecutionOptions {
    pub(crate) cooperation: Option<Cooperation>,
    pub(crate) max_heap: Option<NonZeroU32>,
    pub(crate) checkpoints: CheckpointMode,
    scope: ProofScope,
    pub(crate) all_checkpoints: bool,
    pub(crate) trace_steps: bool,
    pub(crate) fail_fast: bool,
    pub(crate) checkpoint_seconds: f64,
    pub(crate) tactic_timeout: Option<f64>,
    pub(crate) heavy_tactic_timeout: Option<f64>,
}

impl ExecutionOptions {
    pub(crate) fn proof_timeout(&self, node: &Node<'_>) -> Option<f64> {
        if self.proof_enabled(node) {
            self.tactic_timeout
        } else {
            None
        }
    }

    pub(crate) fn includes_package(&self, node: &Node<'_>) -> bool {
        matches!(self.scope, ProofScope::All) || node.source.package.tier == 1
    }

    pub(crate) fn proof_enabled(&self, node: &Node<'_>) -> bool {
        !matches!(self.scope, ProofScope::Plain) && self.includes_package(node)
    }

    pub(crate) fn read(invocation: &Invocation) -> Result<Self> {
        let max_heap = positive(invocation, "max-heap")?;
        let cooperation = Cooperation::configure(
            invocation.value("cooperate-dir").map(PathBuf::from),
            positive(invocation, "machine-max-mem")?,
            positive(invocation, "child-charge")?,
            max_heap,
        )?;
        let tactic_timeout = seconds(invocation, "tactic-timeout")?.unwrap_or(2.5);
        let heavy_tactic_timeout =
            seconds(invocation, "heavy-tactic-timeout")?.unwrap_or(tactic_timeout * 2.0);
        Ok(Self {
            cooperation,
            max_heap,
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
            all_checkpoints: invocation.flag("all-checkpoints"),
            trace_steps: invocation.flag("trace-steps"),
            fail_fast: invocation.flag("fail-fast"),
            checkpoint_seconds: seconds(invocation, "checkpoint-seconds")?.unwrap_or(2.0),
            tactic_timeout: (tactic_timeout > 0.0).then_some(tactic_timeout),
            heavy_tactic_timeout: (tactic_timeout > 0.0
                && heavy_tactic_timeout > 0.0
                && heavy_tactic_timeout.is_finite())
            .then_some(heavy_tactic_timeout),
        })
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

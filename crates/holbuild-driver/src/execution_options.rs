use std::num::NonZeroU32;
use std::path::PathBuf;

use anyhow::{Result, anyhow, bail};

use crate::cli::Invocation;

use crate::machine_memory::Cooperation;
use crate::plan::Node;
use crate::status::Mode;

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
    pub(crate) mode: Mode,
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
        let scope = proof_scope(invocation)?;
        let force = Force::read(invocation)?;
        if matches!(scope, ProofScope::All)
            && (!matches!(force, Force::All) || !invocation.flag("no-cache"))
        {
            eprintln!(
                "holbuild: warning: proof-scope=all only checks actions that execute; up-to-date and cache-restored actions are not checked; use --force=full --no-cache for a full audit"
            );
        }
        let max_heap = positive(invocation, "max-heap")?;
        Ok(Self {
            cooperation: cooperation(invocation, max_heap)?,
            mode: Mode::for_matches(&invocation.options),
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
            scope,
            force,
            all_checkpoints: invocation.flag("all-checkpoints"),
            trace_steps: invocation.flag("trace-steps"),
            fail_fast: invocation.flag("fail-fast"),
            checkpoint_seconds: seconds(invocation, "checkpoint-seconds")?.unwrap_or(2.0),
            tactic_timeout: TimeoutOverride::parse(invocation, "tactic-timeout")?,
            heavy_tactic_timeout: TimeoutOverride::parse(invocation, "heavy-tactic-timeout")?,
        })
    }
}

fn proof_scope(invocation: &Invocation) -> Result<ProofScope> {
    let scope = match invocation.value("proof-scope").map(String::as_str) {
        None | Some("root") => ProofScope::Root,
        Some("all") => ProofScope::All,
        Some(text) => bail!("--proof-scope must be root or all, got {text:?}"),
    };
    if !invocation.flag("skip-proof-steps") {
        return Ok(scope);
    }
    let conflicting = [
        (
            invocation.value("tactic-timeout").is_some(),
            "tactic-timeout",
        ),
        (
            invocation.value("heavy-tactic-timeout").is_some(),
            "heavy-tactic-timeout",
        ),
        (matches!(scope, ProofScope::All), "proof-scope=all"),
        (invocation.flag("trace-steps"), "trace-steps"),
    ];
    if let Some((_, flag)) = conflicting.into_iter().find(|(set, _)| *set) {
        bail!("--{flag} requires proof steps; remove --skip-proof-steps");
    }
    Ok(ProofScope::Plain)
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

pub(crate) fn cooperation(
    invocation: &Invocation,
    max_heap: Option<NonZeroU32>,
) -> Result<Option<Cooperation>> {
    Cooperation::configure(
        invocation.value("cooperate-dir").map(PathBuf::from),
        positive(invocation, "machine-max-mem")?,
        positive(invocation, "child-charge")?,
        max_heap,
    )
}

pub(crate) fn timeout_satisfies(requested: Option<f64>, metadata: &str) -> bool {
    let mut fields = metadata
        .lines()
        .filter(|line| line.starts_with("proof_timeout"));
    match (fields.next(), fields.next()) {
        (None, _) => requested.is_none_or(|seconds| 2.5 <= seconds),
        (Some("proof_timeout=none"), None) => requested.is_none(),
        (Some(line), None) => line.strip_prefix("proof_timeout=").is_some_and(|text| {
            text.parse::<f64>().is_ok_and(|built| {
                built.is_finite() && built > 0.0 && requested.is_none_or(|seconds| built <= seconds)
            })
        }),
        (_, Some(_)) => false,
    }
}

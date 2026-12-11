use std::num::NonZeroU32;
use std::path::PathBuf;

use anyhow::{Result, anyhow, bail};

use crate::action_environment::ActionEnvironment;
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
pub(crate) enum PreloadMode {
    Plain,
    Promote,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum HeapStore {
    Enabled,
    Disabled,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum OutputHashes {
    Omit,
    Emit,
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

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum ExecutionKind {
    Build,
    CheckOnly,
    ReplOnFailure,
}

#[derive(Clone, Copy)]
pub(crate) struct OutputTracing {
    pub(crate) steps: bool,
    pub(crate) theories: bool,
}

#[derive(Clone)]
pub(crate) struct ExecutionOptions {
    pub(crate) cooperation: Option<Cooperation>,
    pub(crate) environment: ActionEnvironment,
    pub(crate) mode: Mode,
    pub(crate) max_heap: Option<NonZeroU32>,
    pub(crate) heap_store: HeapStore,
    pub(crate) checkpoints: CheckpointMode,
    pub(crate) preload: PreloadMode,
    scope: ProofScope,
    force: Force,
    pub(crate) all_checkpoints: bool,
    pub(crate) tracing: OutputTracing,
    pub(crate) output_hashes: OutputHashes,
    pub(crate) kind: ExecutionKind,
    pub(crate) retain_debug_artifacts: bool,
    pub(crate) fail_fast: bool,
    pub(crate) checkpoint_seconds: f64,
    tactic_timeout: TimeoutOverride,
    heavy_tactic_timeout: TimeoutOverride,
}

impl ExecutionOptions {
    pub(crate) fn for_remote_restore(&self, restore_only: bool) -> Self {
        let mut options = self.clone();
        options.force = Force::None;
        options.tracing.steps = false;
        options.fail_fast &= !restore_only;
        options
    }

    pub(crate) fn for_action(
        cooperation: Option<Cooperation>,
        max_heap: Option<NonZeroU32>,
        checkpoints: CheckpointMode,
        checkpoint_seconds: f64,
        trace_steps: bool,
        preload: PreloadMode,
    ) -> Self {
        Self {
            cooperation,
            environment: ActionEnvironment::default(),
            mode: Mode::Normal,
            max_heap,
            heap_store: HeapStore::Disabled,
            checkpoints,
            preload,
            scope: ProofScope::Plain,
            force: Force::None,
            all_checkpoints: false,
            tracing: OutputTracing {
                steps: trace_steps,
                theories: false,
            },
            output_hashes: OutputHashes::Omit,
            kind: ExecutionKind::Build,
            retain_debug_artifacts: true,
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

    pub(crate) fn checkpoint_target(&self, node: &Node<'_>, check_only: bool) -> bool {
        !check_only
            && (node.target || self.all_checkpoints || self.kind == ExecutionKind::ReplOnFailure)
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
        let mut scope = proof_scope(invocation)?;
        let traces = invocation.flag("trknl");
        let repl_on_failure = invocation.flag("repl-on-failure");
        if traces
            && !(repl_on_failure
                || invocation.flag("trace-steps")
                || invocation.value("tactic-timeout").is_some()
                || invocation.value("heavy-tactic-timeout").is_some()
                || matches!(scope, ProofScope::All))
        {
            scope = ProofScope::Plain;
        }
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
            environment: ActionEnvironment::read(invocation)?,
            mode: Mode::for_matches(&invocation.options),
            max_heap,
            heap_store: if invocation.flag("no-cache") {
                HeapStore::Disabled
            } else {
                HeapStore::Enabled
            },
            checkpoints: if invocation.command == "check"
                || invocation.flag("skip-checkpoints")
                || (traces && !repl_on_failure)
            {
                CheckpointMode::Skip
            } else if invocation.flag("no-checkpoint-saves") {
                CheckpointMode::ReadOnly
            } else {
                CheckpointMode::Save
            },
            preload: if invocation.command == "check" {
                PreloadMode::Promote
            } else {
                PreloadMode::Plain
            },
            scope,
            force,
            all_checkpoints: invocation.flag("all-checkpoints"),
            tracing: OutputTracing {
                steps: invocation.flag("trace-steps"),
                theories: traces,
            },
            output_hashes: if invocation.flag("emit-output-hashes") {
                OutputHashes::Emit
            } else {
                OutputHashes::Omit
            },
            kind: if repl_on_failure {
                ExecutionKind::ReplOnFailure
            } else if invocation.flag("check-only") {
                ExecutionKind::CheckOnly
            } else {
                ExecutionKind::Build
            },
            retain_debug_artifacts: invocation.flag("retain-debug-artifacts"),
            fail_fast: invocation.flag("fail-fast"),
            checkpoint_seconds: seconds(invocation, "checkpoint-seconds")?.unwrap_or(2.0),
            tactic_timeout: TimeoutOverride::parse(invocation, "tactic-timeout")?,
            heavy_tactic_timeout: TimeoutOverride::parse(invocation, "heavy-tactic-timeout")?,
        })
    }
}

fn proof_scope(invocation: &Invocation) -> Result<ProofScope> {
    if !matches!(
        invocation.command.as_str(),
        "build" | "action-spec" | "export"
    ) {
        return Ok(ProofScope::Plain);
    }
    let scope = match invocation.value("proof-scope").map(String::as_str) {
        None | Some("root") => ProofScope::Root,
        Some("all") => ProofScope::All,
        Some(text) => bail!("--proof-scope must be root or all, got {text:?}"),
    };
    if !invocation.flag("skip-proof-steps") {
        return Ok(scope);
    }
    if invocation.flag("new-ir") {
        bail!("proof steps are required for proof IR; remove --skip-proof-steps");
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
        (invocation.flag("repl-on-failure"), "repl-on-failure"),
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
    metadata_timeout(metadata)
        .is_ok_and(|built| requested.is_none_or(|want| built.is_some_and(|built| built <= want)))
}

pub(crate) fn metadata_timeout(metadata: &str) -> Result<Option<f64>> {
    let mut fields = metadata
        .lines()
        .filter(|line| line.starts_with("proof_timeout"));
    match (fields.next(), fields.next()) {
        (None, _) => Ok(Some(2.5)),
        (Some("proof_timeout=none"), None) => Ok(None),
        (Some(line), None) => line
            .strip_prefix("proof_timeout=")
            .and_then(|value| value.parse::<f64>().ok())
            .filter(|value| value.is_finite() && *value > 0.0)
            .map(Some)
            .ok_or_else(|| anyhow::anyhow!("metadata invalid proof_timeout")),
        (_, Some(_)) => bail!("metadata invalid proof_timeout"),
    }
}

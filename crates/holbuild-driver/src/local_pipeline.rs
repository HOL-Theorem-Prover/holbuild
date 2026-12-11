use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::io::Write as _;
use std::path::{Path, PathBuf};
use std::sync::Arc;

use anyhow::{Result, bail};

use crate::execution_options::{CheckpointMode, ExecutionKind, ExecutionOptions};
use crate::outline::{Outline, OutlineView};
use crate::plan::Plan;
use crate::sources::Kind;
use crate::theory::Theory;
use crate::toolchain::Toolchain;

pub(crate) struct Pipeline {
    pub(crate) enabled: bool,
    pub(crate) threads: usize,
    pub(crate) pruning: bool,
    trace: bool,
    available: Vec<bool>,
    skips: BTreeSet<String>,
    skip_path: PathBuf,
    counts: Counts,
}

#[derive(Default)]
struct Counts {
    outlines: usize,
    outline_failures: usize,
    gate_failures: usize,
    attempt_failures: usize,
    withheld: usize,
}

impl Pipeline {
    pub(crate) fn new(
        plan: &Plan<'_>,
        options: &ExecutionOptions,
        toolchain: &Toolchain,
        holbuild: &Path,
        jobs: usize,
    ) -> Result<Self> {
        let enabled = jobs > 1
            && std::env::var("HOLBUILD_PIPELINE").as_deref() != Ok("off")
            && !options.tracing.steps
            && !toolchain.tracing()
            && fs::read_to_string(toolchain.holdir.join("src/1/Tactical.sig"))
                .is_ok_and(|text| text.contains("val TAC_PROOF_in"));
        let threads = std::env::var("HOLBUILD_PROOF_THREADS")
            .ok()
            .and_then(|text| text.parse::<isize>().ok())
            .map_or_else(
                || Ok(jobs.min(4)),
                |n| {
                    let Ok(threads) = usize::try_from(n) else {
                        bail!("HOLBUILD_PROOF_THREADS must be a positive integer, not {n}");
                    };
                    if threads == 0 {
                        bail!("HOLBUILD_PROOF_THREADS must be a positive integer, not {n}");
                    }
                    Ok(threads)
                },
            )?;
        let pruning = enabled
            && fs::read_to_string(toolchain.holdir.join("src/marker/markerLib.sml"))
                .is_ok_and(|text| text.contains("susp_uptodate"));
        let skip_path = holbuild.join("plan/outline-skip");
        let skips = fs::read_to_string(&skip_path)
            .unwrap_or_default()
            .split_ascii_whitespace()
            .map(str::to_owned)
            .collect();
        let available = plan
            .nodes
            .iter()
            .map(|node| {
                enabled
                    && node.source.kind == Kind::TheoryScript
                    && !node.policy.always_reexecute
                    && node.extra_outputs.is_empty()
                    && !(options.checkpoints != CheckpointMode::Skip
                        && options.includes_package(node)
                        && (node.target
                            || options.all_checkpoints
                            || options.kind == ExecutionKind::ReplOnFailure))
            })
            .collect();
        Ok(Self {
            enabled,
            threads,
            pruning,
            trace: jobs > 1
                && std::env::var("HOLBUILD_PIPELINE").as_deref() != Ok("off")
                && std::env::var("HOLBUILD_CACHE_TRACE").as_deref() == Ok("1"),
            available,
            skips,
            skip_path,
            counts: Counts::default(),
        })
    }

    pub(crate) fn allows(&self, index: usize, key: &str) -> bool {
        self.available[index] && !self.skips.contains(key)
    }

    pub(crate) fn trace(&self, message: impl std::fmt::Display) {
        if self.trace {
            eprintln!("holbuild: pipeline: {message}");
        }
    }

    pub(crate) fn outline(&mut self, node: &str) {
        self.counts.outlines += 1;
        self.trace(format_args!("outline ready: {node}"));
    }

    pub(crate) fn outline_failure(&mut self, node: &str, error: &str) {
        self.counts.outline_failures += 1;
        self.trace(format_args!("outline failed: {node}\n{error}"));
    }

    pub(crate) fn attempt_failed(&mut self, node: &str, key: &str, error: &str) -> Result<()> {
        self.counts.attempt_failures += 1;
        self.trace(format_args!("attempt failed: {node}\n{error}"));
        self.skip(key)
    }

    pub(crate) fn gate_failed(&mut self, node: &str, key: &str, error: &str) -> Result<()> {
        self.counts.gate_failures += 1;
        self.trace(format_args!("gate failed: {node} ({error})"));
        self.skip(key)
    }

    pub(crate) fn withheld(&mut self, node: &str, reason: &str) {
        self.counts.withheld += 1;
        self.trace(format_args!("outline withheld: {node} ({reason})"));
    }

    pub(crate) fn summary(&self) {
        let Counts {
            outlines,
            outline_failures,
            gate_failures,
            attempt_failures,
            withheld,
        } = self.counts;
        self.trace(format_args!(
            "summary: outlines={outlines} outline_failures={outline_failures} gate_failures={gate_failures} attempt_failures={attempt_failures} withheld={withheld}",
        ));
    }

    fn skip(&mut self, key: &str) -> Result<()> {
        if self.skips.insert(key.to_owned()) {
            if let Some(parent) = self.skip_path.parent() {
                fs::create_dir_all(parent)?;
            }
            let mut file = fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(&self.skip_path)?;
            writeln!(file, "{key}")?;
        }
        Ok(())
    }
}

pub(crate) enum Saved<'a> {
    Pending,
    Running(Option<OutlineView>),
    Awaiting {
        stage: Box<Theory<'a>>,
        loaded: OutlineView,
    },
    Installed,
    Failed,
}

pub(crate) struct Slot<'a> {
    pub(crate) saved: Saved<'a>,
    pub(crate) outline: Option<Arc<Outline>>,
    pub(crate) no_ahead: bool,
    pub(crate) cache_candidate: bool,
    pub(crate) invalidated: bool,
}

impl Slot<'_> {
    pub(crate) fn new() -> Self {
        Self {
            saved: Saved::Pending,
            outline: None,
            no_ahead: false,
            cache_candidate: false,
            invalidated: false,
        }
    }

    pub(crate) fn used(&self, parent: usize) -> bool {
        match &self.saved {
            Saved::Running(Some(loaded)) | Saved::Awaiting { loaded, .. } => {
                loaded.contains_key(&parent)
            }
            _ => false,
        }
    }

    pub(crate) fn loads(&self) -> OutlineView {
        match &self.saved {
            Saved::Running(Some(loaded)) | Saved::Awaiting { loaded, .. } => loaded.clone(),
            _ => BTreeMap::new(),
        }
    }
}

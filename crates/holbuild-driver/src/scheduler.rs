use std::collections::{BTreeMap, BTreeSet};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;
use std::sync::mpsc;
use std::thread;

use anyhow::{Result, anyhow};

use crate::analysis::Analysis;
use crate::cache_cli::BuildCache;
use crate::cancellation::Cancellation;
use crate::command_summary::Summary;
use crate::diagnostics::Failure;
use crate::execution_options::{CheckpointMode, ExecutionOptions, HeapStore, TacticBudget};
use crate::kv;
use crate::local_heap::LocalHeap;
use crate::outputs::{Outputs, TheoryPaths, ordered_load_names};
use crate::plan::Node;
use crate::project::TacticTimeouts;
use crate::sources::Kind;
use crate::status::{Outcome, Status};
use crate::theory::{Theory, TheoryCheckpoint, TheoryRequest, install_load_objects};
use crate::theory_cache::{ExtraOutput, TheoryCache, TheoryFiles, TheoryPolicy};
use crate::theory_keys::TheoryKeys;
use crate::toolchain::Toolchain;

pub(crate) struct Build<'a> {
    pub(crate) holbuild: &'a Path,
    pub(crate) toolchain: &'a Toolchain,
    pub(crate) keys: &'a [String],
    pub(crate) context: &'a TheoryKeys<'a>,
    pub(crate) analysis: &'a Analysis<'a>,
    pub(crate) options: &'a ExecutionOptions,
    pub(crate) cache: &'a TheoryCache<'a>,
    pub(crate) cache_policy: &'a BuildCache,
    pub(crate) tactic_timeouts: &'a TacticTimeouts,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Build,
    Restore,
}

#[derive(Debug)]
pub(crate) struct RestoreMiss(String);

impl std::fmt::Display for RestoreMiss {
    fn fmt(&self, out: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        write!(
            out,
            "{} is not in the remote cache, and --remote-only builds nothing locally",
            self.0
        )
    }
}

impl std::error::Error for RestoreMiss {}

impl Build<'_> {
    pub(crate) fn run(
        &self,
        jobs: usize,
        status: &mut Status,
        summary: &mut Summary,
    ) -> Result<u64> {
        if !self.cache.has_remote() || self.cache_policy.disabled {
            return self.schedule(jobs, status, summary, Mode::Build);
        }
        let width = self
            .cache_policy
            .prefetch
            .unwrap_or_else(|| (2 * jobs).max(50));
        let candidates: Vec<usize> = (0..self.keys.len()).collect();
        self.cache.prefetch_started(width.min(candidates.len()));
        crate::cache_prefetch::while_running(
            &candidates,
            width,
            |index| self.prefetch(index),
            || self.schedule(jobs, status, summary, Mode::Build),
        )
    }

    fn prefetch(&self, index: usize) {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        if node.source.kind != Kind::TheoryScript || !self.cache_enabled(node) || self.forced(node)
        {
            return;
        }
        let key = &self.keys[index];
        let files = Outputs::new(self.holbuild, self.toolchain).of(plan, node);
        if files
            .metadata()
            .is_some_and(|text| kv::find(&text, "input_key") == Some(key))
        {
            return;
        }
        self.cache
            .prefetch(key, &self.policy(self.budget(node).step));
    }

    pub(crate) fn restore_only(
        &self,
        jobs: usize,
        status: &mut Status,
        summary: &mut Summary,
    ) -> Result<u64> {
        self.schedule(jobs, status, summary, Mode::Restore)
    }

    fn schedule(
        &self,
        jobs: usize,
        status: &mut Status,
        summary: &mut Summary,
        mode: Mode,
    ) -> Result<u64> {
        let nodes = &self.context.plan.nodes;
        let mut started = BTreeMap::new();
        let cancel = &Cancellation::default();
        let mut pending = DependencyQueue::new(nodes);
        let mut failure = None;
        let mut active = 0;
        let mut work = 0;
        let (sender, receiver) = mpsc::channel();
        thread::scope(|scope| {
            loop {
                while active < jobs && (failure.is_none() || !self.options.fail_fast) {
                    let Some(index) = pending.ready.pop_first() else {
                        break;
                    };
                    started.insert(index, status.start_node(nodes[index].source)?);
                    let report = sender.clone();
                    scope.spawn(move || {
                        let outcome =
                            catch_unwind(AssertUnwindSafe(|| self.run_node(index, cancel, mode)))
                                .unwrap_or_else(|_| Err(anyhow!("theory build thread panicked")));
                        report.send((index, outcome)).ok();
                    });
                    active += 1;
                }
                if active == 0 {
                    break;
                }
                let (index, outcome) = receiver.recv()?;
                active -= 1;
                match outcome {
                    Ok(outcome) => {
                        let source = nodes[index].source;
                        status.finish_node(source, started[&index], outcome)?;
                        summary.outcome(outcome);
                        if source.kind == Kind::TheoryScript && outcome != Outcome::Unchanged {
                            work += 1;
                        }
                        pending.complete(index);
                    }
                    Err(error) => {
                        if self.options.fail_fast {
                            if failure.is_some() {
                                continue;
                            }
                            cancel.stop();
                        }
                        if let Some(detail) = error.downcast_ref::<Failure>() {
                            eprintln!("{} failed:\n{}", nodes[index].source.logical, detail.detail);
                        }
                        if failure.is_none() {
                            failure = Some(error);
                        } else {
                            eprintln!("holbuild: {error:#}");
                        }
                    }
                }
            }
            if mode == Mode::Build {
                self.sweep_local_heaps();
            }
            failure.map_or(Ok(work), Err)
        })
    }

    fn run_node(&self, index: usize, cancel: &Cancellation, mode: Mode) -> Result<Outcome> {
        cancel.check()?;
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        let key = &self.keys[index];
        let outputs = Outputs::new(self.holbuild, self.toolchain);
        let files = outputs.of(plan, node);
        let theory = node.source.kind == Kind::TheoryScript;
        let budget = self.budget(node);
        let timeout = budget.step;
        let existing = files.metadata().filter(|text| {
            (mode == Mode::Restore && !self.options.trace_steps || !self.forced(node))
                && !node.policy.always_reexecute
                && (!theory
                    || ((self.cache_policy.allow_timeout_discrepancy
                        || timeout_satisfies(timeout, text))
                        && self.context.outputs_match(node, text)))
        });
        if let Some(text) = existing
            .as_deref()
            .filter(|text| kv::find(text, "input_key") == Some(key))
        {
            if theory
                && (kv::find(text, "parent_hashes") != Some("v1")
                    || kv::find(text, "theory_dat").is_none())
            {
                let metadata = self.context.metadata(node, self.keys, timeout)?;
                outputs.record(&files, node, key, metadata)?;
            }
            return Ok(Outcome::Unchanged);
        }
        let cutoff = mode == Mode::Build
            && theory
            && existing
                .as_deref()
                .is_some_and(|text| self.unchanged_inputs(node, text));
        let (outcome, metadata) = if theory {
            let (outcome, built_timeout) = if cutoff {
                (Outcome::Unchanged, timeout)
            } else {
                self.run_theory(node, key, budget, cancel, mode)?
            };
            (
                outcome,
                self.context.metadata(node, self.keys, built_timeout)?,
            )
        } else {
            files.write_objects()?;
            (Outcome::Built, Vec::new())
        };
        outputs.record(&files, node, key, metadata)?;
        if cutoff && std::env::var("HOLBUILD_CACHE_TRACE").as_deref() == Ok("1") {
            eprintln!(
                "holbuild: early cutoff: {} (dependency outputs unchanged)",
                node.source.logical
            );
        }
        Ok(outcome)
    }

    fn run_theory(
        &self,
        node: &Node<'_>,
        key: &str,
        budget: TacticBudget,
        cancel: &Cancellation,
        mode: Mode,
    ) -> Result<(Outcome, Option<f64>)> {
        let plan = self.context.plan;
        let subject = &node.source.logical;
        let paths = TheoryPaths::new(node);
        let extra_dir = node.extra_output_dir();
        let extra_paths: Vec<_> = node
            .extra_outputs
            .iter()
            .map(|name| extra_dir.join(name))
            .collect();
        let extra: Vec<_> = node
            .extra_outputs
            .iter()
            .zip(&extra_paths)
            .map(|(declaration, path)| ExtraOutput { declaration, path })
            .collect();
        let files = TheoryFiles {
            sig: &paths.sig,
            sml: &paths.sml,
            dat: &paths.dat,
            trace: &paths.trace,
            extra: Some(&extra),
        };
        let policy = TheoryPolicy {
            required: mode == Mode::Restore,
            require_trace: mode == Mode::Restore && self.options.trace_steps,
            ..self.policy(budget.step)
        };
        let enabled = self.cache_enabled(node);
        if enabled
            && (mode == Mode::Restore || !self.forced(node))
            && let Some(metadata) = self.cache.restore(key, subject, &policy, &files, |dat| {
                self.context.check_cache_parents(node, dat)
            })?
        {
            install_load_objects(plan, node, &paths, &metadata)?;
            let outcome = if self.cache.was_hydrated(key) {
                Outcome::RestoredRemote
            } else {
                Outcome::RestoredLocal
            };
            return Ok((outcome, metadata.proof_timeout));
        }
        cancel.check()?;
        if mode == Mode::Restore {
            return Err(RestoreMiss(subject.clone()).into());
        }
        let context = self.context.output_context(node, self.keys);
        let heap = self.local_heap(node);
        let request = TheoryRequest {
            loads: &ordered_load_names(plan, node),
            toolchain: self.toolchain,
            analysis: self.analysis,
            context: &context,
            options: self.options,
            instrument: self.options.proof_enabled(node),
            checkpoint: TheoryCheckpoint::for_node(self.options, node),
        };
        let metadata = Theory::new(self.holbuild, node.source, key, cancel, budget).build(
            plan,
            node,
            &request,
            heap.as_ref(),
        )?;
        if enabled {
            let subject = format!("{subject} ({})", node.source.path.display());
            self.cache.publish(key, &subject, &files, &metadata)?;
        }
        Ok((Outcome::Built, metadata.proof_timeout))
    }

    fn forced(&self, node: &Node<'_>) -> bool {
        self.options.forces(node)
            || (node.source.kind == Kind::TheoryScript && self.options.trace_steps)
    }

    fn budget(&self, node: &Node<'_>) -> TacticBudget {
        let manifest = self
            .tactic_timeouts
            .of(node.source, node.source.package.is_project_root);
        self.options.tactic_budget(node, manifest)
    }

    fn sweep_local_heaps(&self) {
        if self.options.heap_store == HeapStore::Enabled
            && self.options.checkpoints == CheckpointMode::Save
            && let Err(error) = LocalHeap::sweep()
        {
            eprintln!("holbuild: warning: could not sweep the host deps heap store: {error:#}");
        }
    }

    fn cache_enabled(&self, node: &Node<'_>) -> bool {
        !self.cache_policy.disabled && !node.policy.always_reexecute && node.policy.cache
    }

    fn policy(&self, timeout: Option<f64>) -> TheoryPolicy {
        TheoryPolicy {
            timeout,
            allow_timeout_discrepancy: self.cache_policy.allow_timeout_discrepancy,
            require_trace: false,
            required: false,
        }
    }

    fn local_heap(&self, node: &Node<'_>) -> Option<LocalHeap> {
        if self.options.heap_store == HeapStore::Disabled
            || !node.policy.cache
            || !self.options.includes_package(node)
            || self.options.checkpoints != CheckpointMode::Save
        {
            return None;
        }
        LocalHeap::for_node(
            self.holbuild.parent().unwrap_or(Path::new(".")),
            node,
            self.keys,
            self.context,
            self.toolchain,
        )
        .inspect_err(|error| {
            eprintln!("holbuild: warning: could not find the host store's deps heap: {error:#}");
        })
        .ok()
    }

    fn unchanged_inputs(&self, node: &Node<'_>, text: &str) -> bool {
        let key = self.context.plan.self_key(node, self.context.toolchain);
        kv::find(text, "self_input_key") == Some(key.as_str())
            && self
                .context
                .dependency_outputs(node)
                .is_ok_and(|digest| kv::find(text, "deps_output_key") == Some(digest.as_str()))
    }
}

struct DependencyQueue {
    ready: BTreeSet<usize>,
    remaining: Vec<usize>,
    dependents: Vec<Vec<usize>>,
}

impl DependencyQueue {
    fn new(nodes: &[Node<'_>]) -> Self {
        let mut queue = Self {
            ready: BTreeSet::new(),
            remaining: nodes.iter().map(|node| node.dependencies().len()).collect(),
            dependents: vec![Vec::new(); nodes.len()],
        };
        for (index, node) in nodes.iter().enumerate() {
            if node.dependencies().is_empty() {
                queue.ready.insert(index);
            }
            for &dep in node.dependencies() {
                queue.dependents[dep].push(index);
            }
        }
        queue
    }

    fn complete(&mut self, node: usize) {
        for &dependent in &self.dependents[node] {
            self.remaining[dependent] -= 1;
            if self.remaining[dependent] == 0 {
                self.ready.insert(dependent);
            }
        }
    }
}

fn timeout_satisfies(requested: Option<f64>, metadata: &str) -> bool {
    match kv::find(metadata, "proof_timeout") {
        None => requested.is_none_or(|seconds| 2.5 <= seconds),
        Some("none") => requested.is_none(),
        Some(text) => text.parse::<f64>().is_ok_and(|built| {
            built.is_finite() && built > 0.0 && requested.is_none_or(|seconds| built <= seconds)
        }),
    }
}

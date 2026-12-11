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
use crate::execution_options::{
    CheckpointMode, ExecutionOptions, HeapStore, OutputHashes, TacticBudget, metadata_timeout,
};
use crate::kv;
use crate::local_heap::LocalHeap;
use crate::module_store::ModuleStore;
use crate::outputs::{NodeOutputs, Outputs, TheoryPaths, preload_names};
use crate::plan::Node;
use crate::project::TacticTimeouts;
use crate::sources::Kind;
use crate::status::{Outcome, Status};
use crate::theory::{Theory, TheoryCheckpoint, TheoryRequest, install_load_objects};
use crate::theory_cache::{ExtraOutput, TheoryCache, TheoryFiles, TheoryPolicy};
use crate::theory_keys::TheoryKeys;
use crate::toolchain::Toolchain;

#[derive(Clone, Copy)]
pub(crate) struct Build<'a> {
    pub(crate) holbuild: &'a Path,
    pub(crate) cache_root: &'a Path,
    pub(crate) toolchain: &'a Toolchain,
    pub(crate) keys: &'a [String],
    pub(crate) context: &'a TheoryKeys<'a>,
    pub(crate) analysis: &'a Analysis<'a>,
    pub(crate) options: &'a ExecutionOptions,
    pub(crate) cache: &'a TheoryCache<'a>,
    pub(crate) cache_policy: &'a BuildCache,
    pub(crate) tactic_timeouts: &'a TacticTimeouts,
    pub(crate) check_only: bool,
    pub(crate) remote_settled: &'a BTreeSet<usize>,
    pub(crate) remote_checks: &'a BTreeSet<String>,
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
            .metadata(self.options.tracing.theories)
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
        let mut pending = DependencyQueue::new(nodes);
        for (index, node) in nodes.iter().enumerate() {
            if !node.extra_outputs.is_empty() && !self.check_only(node, &pending.dependents[index])
            {
                crate::extra_outputs::Registry::new(self.holbuild, node.source).claim(node)?;
            }
        }
        let mut started = BTreeMap::new();
        let cancel = &Cancellation::default();
        let mut failures = Vec::new();
        let mut active = 0;
        let mut work = 0;
        let (sender, receiver) = mpsc::channel();
        thread::scope(|scope| {
            loop {
                while active < jobs && (failures.is_empty() || !self.options.fail_fast) {
                    let Some(index) = pending.ready.pop_first() else {
                        break;
                    };
                    started.insert(index, status.start_node(nodes[index].source)?);
                    let report = sender.clone();
                    let check_only = self.check_only(&nodes[index], &pending.dependents[index]);
                    scope.spawn(move || {
                        let outcome = catch_unwind(AssertUnwindSafe(|| {
                            self.run_node(index, cancel, mode, check_only)
                        }))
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
                            if !failures.is_empty() {
                                continue;
                            }
                            cancel.stop();
                        }
                        self.report_failure(status, nodes, &mut pending, index, &error)?;
                        failures.push((nodes[index].source.logical.as_str(), error));
                    }
                }
            }
            if mode == Mode::Build {
                self.sweep_local_heaps();
            }
            if failures.is_empty() {
                Ok(work)
            } else {
                Err(build_failures(failures))
            }
        })
    }

    fn report_failure(
        &self,
        status: &mut Status,
        nodes: &[Node<'_>],
        pending: &mut DependencyQueue,
        index: usize,
        error: &anyhow::Error,
    ) -> Result<()> {
        let source = nodes[index].source;
        let detail = error.downcast_ref::<Failure>();
        let message = detail.map_or_else(|| format!("{error:#}"), |failure| failure.detail.clone());
        let log = detail.and_then(|failure| failure.retained_log.as_deref());
        self.options.mode.node_failed(source, &message, log)?;
        if !self.options.fail_fast {
            for blocked in pending.block_dependents(index) {
                status.skip(nodes[blocked].source, &source.logical)?;
            }
        }
        Ok(())
    }

    fn check_only(&self, node: &Node<'_>, dependents: &[usize]) -> bool {
        self.check_only
            && node.target
            && node.source.kind == Kind::TheoryScript
            && dependents.is_empty()
    }

    pub(crate) fn settled(&self, index: usize) -> bool {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        let files = Outputs::new(self.holbuild, self.toolchain).of(plan, node);
        let theory = node.source.kind == Kind::TheoryScript;
        self.usable_metadata(node, &files, Mode::Restore, self.budget(node).step)
            .is_some_and(|text| {
                kv::find(&text, "input_key") == Some(self.keys[index].as_str())
                    && !self.outputs_need_metadata(theory, &text)
            })
    }

    fn usable_metadata(
        &self,
        node: &Node<'_>,
        files: &NodeOutputs,
        mode: Mode,
        timeout: Option<f64>,
    ) -> Option<String> {
        files
            .metadata(self.options.tracing.theories)
            .filter(|text| {
                (mode == Mode::Restore && !self.options.tracing.steps || !self.forced(node))
                    && !node.policy.always_reexecute
                    && (node.source.kind != Kind::TheoryScript
                        || (self.cache_policy.accepts_build_timeout(text, timeout)
                            && self.context.outputs_match(node, text)))
            })
    }

    fn run_node(
        &self,
        index: usize,
        cancel: &Cancellation,
        mode: Mode,
        check_only: bool,
    ) -> Result<Outcome> {
        cancel.check()?;
        if self.remote_settled.contains(&index) {
            return Ok(Outcome::Unchanged);
        }
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        let key = &self.keys[index];
        let outputs = Outputs::new(self.holbuild, self.toolchain);
        let files = outputs.of(plan, node);
        let theory = node.source.kind == Kind::TheoryScript;
        let budget = self.budget(node);
        let timeout = budget.step;
        let existing = self.usable_metadata(node, &files, mode, timeout);
        if let Some(text) = existing
            .as_deref()
            .filter(|text| kv::find(text, "input_key") == Some(key))
        {
            if !check_only && self.outputs_need_metadata(theory, text) {
                let metadata = if theory {
                    self.context
                        .metadata(node, self.keys, self.reused_timeout(text, timeout)?)?
                } else {
                    Vec::new()
                };
                outputs.record(&files, node, key, metadata, self.options.output_hashes)?;
            }
            return Ok(Outcome::Unchanged);
        }
        let cutoff = existing
            .as_deref()
            .filter(|text| mode == Mode::Build && theory && self.unchanged_inputs(node, text));
        if check_only {
            if self.remote_checks.contains(key) {
                return Ok(Outcome::RestoredRemote);
            }
            if cutoff.is_some() {
                return Ok(Outcome::Unchanged);
            }
            return self
                .run_theory(node, key, budget, cancel, mode, true)
                .map(|(outcome, _)| outcome);
        }
        if cutoff.is_none() {
            files.invalidate()?;
        }
        let (outcome, metadata) = if theory {
            let (outcome, built_timeout) = if let Some(text) = cutoff {
                self.reuse_cutoff(node, key, text);
                (Outcome::Unchanged, self.reused_timeout(text, timeout)?)
            } else {
                self.run_theory(node, key, budget, cancel, mode, false)?
            };
            (
                outcome,
                self.context.metadata(node, self.keys, built_timeout)?,
            )
        } else {
            files.write_objects()?;
            (Outcome::Built, Vec::new())
        };
        outputs.record(&files, node, key, metadata, self.options.output_hashes)?;
        Ok(outcome)
    }

    fn reuse_cutoff(&self, node: &Node<'_>, key: &str, text: &str) {
        if self.cache_enabled(node)
            && let Some(old_key) = kv::find(text, "input_key")
        {
            self.cache.alias(old_key, key);
        }
        if self.cache.tracing() {
            eprintln!(
                "holbuild: early cutoff: {} (dependency outputs unchanged)",
                node.source.logical
            );
        }
    }

    fn outputs_need_metadata(&self, theory: bool, text: &str) -> bool {
        self.options.output_hashes == OutputHashes::Emit
            || kv::find(text, "output-sha256").is_some()
            || (theory
                && (kv::find(text, "parent_hashes") != Some("v1")
                    || kv::find(text, "theory_dat").is_none()))
    }

    fn reused_timeout(&self, metadata: &str, requested: Option<f64>) -> Result<Option<f64>> {
        if self.cache_policy.allow_timeout_discrepancy {
            metadata_timeout(metadata)
        } else {
            Ok(requested)
        }
    }

    fn run_theory(
        &self,
        node: &Node<'_>,
        key: &str,
        budget: TacticBudget,
        cancel: &Cancellation,
        mode: Mode,
        check_only: bool,
    ) -> Result<(Outcome, Option<f64>)> {
        let plan = self.context.plan;
        let subject = &node.source.logical;
        let paths = TheoryPaths::new(node);
        let extra_paths: Vec<_> = crate::extra_outputs::paths(node).collect();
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
            require_trace: self.options.tracing.theories
                || mode == Mode::Restore && self.options.tracing.steps,
            ..self.policy(budget.step)
        };
        let enabled = self.cache_enabled(node);
        let validate = |dat: &Path| self.context.check_cache_parents(node, dat);
        let can_restore = enabled && (mode == Mode::Restore || !self.forced(node));
        if check_only && can_restore && self.cache.local_verdict(key, &policy, &files, validate) {
            return Ok((Outcome::RestoredLocal, budget.step));
        }
        if !check_only
            && can_restore
            && let Some(metadata) = self
                .cache
                .restore(key, subject, &policy, &files, validate)?
        {
            install_load_objects(plan, node, &paths, &metadata)?;
            crate::extra_outputs::Registry::new(self.holbuild, node.source).record_install(node)?;
            let outcome = if self.cache.was_hydrated(key) {
                Outcome::RestoredRemote
            } else {
                Outcome::RestoredLocal
            };
            let timeout = if policy.allow_timeout_discrepancy {
                metadata.proof_timeout
            } else {
                policy.timeout
            };
            return Ok((outcome, timeout));
        }
        cancel.check()?;
        if mode == Mode::Restore {
            return Err(RestoreMiss(subject.clone()).into());
        }
        let metadata = self.evaluate_theory(node, key, budget, cancel, check_only)?;
        let Some(metadata) = metadata else {
            return Ok((Outcome::Built, budget.step));
        };
        if enabled {
            let subject = format!("{subject} ({})", node.source.path.display());
            crate::timing::detail("build.exec.publish_cache", || {
                self.cache.publish(key, &subject, &files, &metadata)
            })?;
        }
        Ok((Outcome::Built, metadata.proof_timeout))
    }

    fn evaluate_theory(
        &self,
        node: &Node<'_>,
        key: &str,
        budget: TacticBudget,
        cancel: &Cancellation,
        check_only: bool,
    ) -> Result<Option<crate::theory_manifest::TheoryMetadata>> {
        let plan = self.context.plan;
        let context = self.context.output_context(node, self.keys);
        let heap = (!check_only).then(|| self.local_heap(node)).flatten();
        let modules = ModuleStore::new(
            self.cache_root,
            &self.toolchain.holdir,
            self.context.toolchain,
        );
        let request = TheoryRequest {
            loads: &preload_names(plan, node),
            source_name: node.source_name.as_deref(),
            toolchain: self.toolchain,
            analysis: self.analysis,
            context: &context,
            options: self.options,
            instrument: self.options.proof_enabled(node),
            checkpoint: TheoryCheckpoint::for_node(self.options, node, check_only),
            extra_inputs_key: node.extra_inputs_key.as_deref(),
            has_extra_outputs: !node.extra_outputs.is_empty(),
        };
        Theory::new(
            self.holbuild,
            node.source,
            key,
            cancel,
            budget,
            &modules,
            check_only,
        )
        .build(plan, node, &request, heap.as_ref())
    }

    fn forced(&self, node: &Node<'_>) -> bool {
        self.options.forces(node)
            || (node.source.kind == Kind::TheoryScript && self.options.tracing.steps)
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
            && let Err(error) = LocalHeap::sweep(self.cache_root)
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
            require_trace: self.options.tracing.theories,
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
            self.cache_root,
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

fn build_failures(mut failures: Vec<(&str, anyhow::Error)>) -> anyhow::Error {
    if failures.len() == 1 {
        return failures.remove(0).1;
    }
    let causes = failures
        .into_iter()
        .map(|(name, error)| format!("{name}: {error:#}"))
        .collect::<Vec<_>>();
    anyhow!(
        "{} build failures:\n\n{}",
        causes.len(),
        causes.join("\n\n")
    )
}

struct DependencyQueue {
    ready: BTreeSet<usize>,
    remaining: Vec<usize>,
    dependents: Vec<Vec<usize>>,
    blocked: BTreeSet<usize>,
}

impl DependencyQueue {
    fn new(nodes: &[Node<'_>]) -> Self {
        let mut queue = Self {
            ready: BTreeSet::new(),
            remaining: nodes.iter().map(|node| node.dependencies().len()).collect(),
            dependents: vec![Vec::new(); nodes.len()],
            blocked: BTreeSet::new(),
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

    fn block_dependents(&mut self, failed: usize) -> Vec<usize> {
        let mut pending = self.dependents[failed].clone();
        let mut blocked = Vec::new();
        while let Some(node) = pending.pop() {
            if self.blocked.insert(node) {
                blocked.push(node);
                pending.extend(&self.dependents[node]);
            }
        }
        blocked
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

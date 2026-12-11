use std::cmp::Reverse;
use std::collections::{BTreeMap, BTreeSet};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::Instant;

use holbuild_core::CacheClient;

use anyhow::{Result, anyhow};

use crate::ahead::{Abandoned, AheadWork, Arrival};
use crate::analysis::Analysis;
use crate::cache_cli::BuildCache;
use crate::cache_gc::Budget;
use crate::cancellation::Cancellation;
use crate::command_summary::Summary;
use crate::deps_checkpoint::{DepsCheckpoint, checkpoint_family};
use crate::diagnostics::Failure;
use crate::execution_options::{
    CheckpointMode, ExecutionOptions, HeapStore, OutputHashes, TacticBudget, metadata_timeout,
};
use crate::kv;
use crate::local_heap::LocalHeap;
use crate::local_pipeline::{Pipeline, Saved, Slot};
use crate::module_store::ModuleStore;
use crate::outline::{Export, Outline, OutlineView};
use crate::outputs::{Outputs, TheoryPaths, preload_names};
use crate::plan::Node;
use crate::project::TacticTimeouts;
use crate::sources::Kind;
use crate::status::{Outcome, Status};
use crate::theory::{
    PipelineRun, SourceLoadScope, Theory, TheoryCheckpoint, TheoryRequest, install_load_objects,
};
use crate::theory_cache::{ExtraOutput, TheoryCache, TheoryFiles, TheoryPolicy};
use crate::theory_keys::TheoryKeys;
use crate::theory_manifest::TheoryMetadata;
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
    pub(crate) checkpoint_limit_gb: u64,
    pub(crate) check_only: bool,
    pub(crate) remote_settled: &'a BTreeSet<usize>,
    pub(crate) remote_checks: &'a BTreeSet<String>,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Mode {
    Build,
    Restore,
    Settle,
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

impl<'a> Build<'a> {
    pub(crate) fn run(
        &self,
        jobs: usize,
        status: &mut Status,
        summary: &mut Summary,
    ) -> Result<u64> {
        if !self.cache.has_remote() || self.cache_policy.disabled {
            return self.schedule(jobs, status, summary, Mode::Build, None);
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
            |index| self.prefetch(index, None),
            || self.schedule(jobs, status, summary, Mode::Build, None),
        )
    }

    pub(crate) fn prefetch(&self, index: usize, transport: Option<&CacheClient>) {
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
            .prefetch(key, &self.policy(self.budget(node).step), transport);
    }

    pub(crate) fn restore_only(
        &self,
        jobs: usize,
        status: &mut Status,
        summary: &mut Summary,
    ) -> Result<u64> {
        self.schedule(jobs, status, summary, Mode::Restore, None)
    }

    pub(crate) fn restore_after_failure(
        &self,
        jobs: usize,
        status: &mut Status,
        summary: &mut Summary,
        blocked: &BTreeSet<usize>,
    ) -> Result<u64> {
        self.schedule(jobs, status, summary, Mode::Restore, Some(blocked))
    }

    fn schedule(
        &self,
        jobs: usize,
        status: &mut Status,
        summary: &mut Summary,
        mode: Mode,
        blocked: Option<&BTreeSet<usize>>,
    ) -> Result<u64> {
        let cancel = &Cancellation::default();
        let mut schedule = Schedule::new(self, jobs, status, summary, mode, blocked)?;
        let (sender, receiver) = mpsc::channel();
        let execute = || {
            thread::scope(|scope| {
                loop {
                    while let Some(work) = schedule.next_work() {
                        if work.view.is_none()
                            && let Err(error) = schedule.start_status(work.index)
                        {
                            cancel.stop();
                            return Err(error);
                        }
                        let report = sender.clone();
                        let proof_threads = schedule.pipeline.threads;
                        let pruning = schedule.pipeline.pruning;
                        scope.spawn(move || {
                            let index = work.index;
                            let outcome =
                                self.work(work, mode, proof_threads, pruning, cancel, &report);
                            report.send((index, outcome)).ok();
                        });
                    }
                    if schedule.active == 0 {
                        break;
                    }
                    let (index, report) = receiver.recv()?;
                    if let Err(error) = schedule.report(index, report, cancel) {
                        cancel.stop();
                        return Err(error);
                    }
                }
                schedule.pipeline.summary();
                if schedule.failures.is_empty() {
                    Ok(schedule.work)
                } else {
                    Err(build_failures(std::mem::take(&mut schedule.failures)))
                }
            })
        };
        let result = crate::timing::phase("build.execute", execute);
        if let Some(budget) = schedule.checkpoint_budget {
            budget.finish(result.is_err());
        }
        if mode == Mode::Build {
            self.sweep_local_heaps();
        }
        result
    }

    fn work<'run>(
        &self,
        work: Work,
        mode: Mode,
        threads: usize,
        pruning: bool,
        cancel: &'run Cancellation,
        sender: &mpsc::Sender<(usize, Report<'run>)>,
    ) -> Report<'run>
    where
        'a: 'run,
    {
        let index = work.index;
        if let Some(view) = work.view {
            let waiting = |parent| {
                sender.send((index, Report::Waiting(parent))).ok();
            };
            let ahead = work.ahead.map(|ahead| AheadWork {
                parents: ahead.parents,
                arrivals: Mutex::new(ahead.arrivals),
                waiting: &waiting,
            });
            let plan = self.context.plan;
            let pipeline = PipelineRun {
                plan,
                node: &plan.nodes[index],
                ahead: ahead.as_ref(),
                threads,
                pruning,
                view: &view,
                on_outline: &|outline| {
                    sender.send((index, Report::Outline(outline))).ok();
                },
            };
            let result = catch_unwind(AssertUnwindSafe(|| {
                self.speculate(index, cancel, &pipeline)
            }))
            .unwrap_or_else(|_| Err(anyhow!("theory build thread panicked")));
            Report::Speculated(result)
        } else {
            Report::Built(
                catch_unwind(AssertUnwindSafe(|| {
                    self.run_node(index, cancel, mode, work.check_only)
                }))
                .unwrap_or_else(|_| Err(anyhow!("theory build thread panicked"))),
            )
        }
    }

    fn speculate<'run>(
        &self,
        index: usize,
        cancel: &'run Cancellation,
        pipeline: &PipelineRun<'_>,
    ) -> Result<Option<Theory<'run>>>
    where
        'a: 'run,
    {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        let budget = self.budget(node);
        cancel.check()?;
        if self.cache_enabled(node)
            && !self.forced(node)
            && self.cache.available(
                &self.keys[index],
                &self.policy(budget.step),
                &cache_files(&TheoryPaths::new(node), &[]),
            )
        {
            return Ok(None);
        }
        let context = self.context.output_context(node, self.keys);
        let loads = preload_names(plan, node);
        Theory::new(
            self.holbuild,
            node.source,
            &self.speculative_key(index),
            cancel,
            budget,
            self.modules(),
            false,
        )
        .speculative(&self.request(node, &context, &loads, false), pipeline)
        .map(Some)
    }

    fn speculative_key(&self, index: usize) -> String {
        format!("{}.spec{index}", self.keys[index])
    }

    fn request<'b>(
        &'b self,
        node: &'b Node<'_>,
        context: &'b str,
        loads: &'b [String],
        check_only: bool,
    ) -> TheoryRequest<'b> {
        TheoryRequest {
            loads,
            source_name: node.source_name.as_deref(),
            toolchain: self.toolchain,
            analysis: self.analysis,
            context,
            options: self.options,
            instrument: self.options.proof_enabled(node),
            checkpoint: TheoryCheckpoint::for_node(self.options, node, check_only),
            source_load_scope: SourceLoadScope::for_local(self.options, node, check_only),
            extra_inputs_key: node.extra_inputs_key.as_deref(),
            has_extra_outputs: !node.extra_outputs.is_empty(),
        }
    }

    fn commit_attempt(&self, index: usize, stage: &Theory<'_>) -> Result<Outcome> {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        let manifest = stage.commit(plan, node, self.options)?;
        self.publish(
            node,
            &self.keys[index],
            &cache_files(&TheoryPaths::new(node), &[]),
            &manifest,
        )?;
        let outputs = Outputs::new(self.holbuild, self.toolchain);
        let files = outputs.of(plan, node);
        let metadata = self
            .context
            .metadata(node, self.keys, manifest.proof_timeout)?;
        outputs.record(
            &files,
            node,
            &self.keys[index],
            metadata,
            self.options.output_hashes,
        )?;
        Ok(Outcome::Built)
    }

    fn existing(&self, index: usize, mode: Mode) -> Option<String> {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        let theory = node.source.kind == Kind::TheoryScript;
        if (mode == Mode::Build || self.options.tracing.steps) && self.forced(node)
            || node.policy.always_reexecute
        {
            return None;
        }
        let outputs = Outputs::new(self.holbuild, self.toolchain);
        outputs
            .of(plan, node)
            .metadata(self.options.tracing.theories)
            .filter(|text| {
                !theory
                    || (self
                        .cache_policy
                        .accepts_build_timeout(text, self.budget(node).step)
                        && self.context.outputs_match(node, text))
            })
    }

    fn up_to_date(&self, index: usize) -> bool {
        self.existing(index, Mode::Build)
            .is_some_and(|text| kv::find(&text, "input_key") == Some(&self.keys[index]))
    }

    fn cuts_off(&self, index: usize) -> bool {
        self.existing(index, Mode::Build)
            .is_some_and(|text| self.unchanged_inputs(&self.context.plan.nodes[index], &text))
    }

    fn check_only(&self, node: &Node<'_>, dependents: &[usize]) -> bool {
        self.check_only
            && node.target
            && node.source.kind == Kind::TheoryScript
            && dependents.is_empty()
    }

    pub(crate) fn built_here(&self, index: usize, check_only: bool) -> bool {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        if self.up_to_date(index) {
            return true;
        }
        !check_only
            && self
                .cache
                .verified_local(
                    &self.keys[index],
                    &self.policy(self.budget(node).step),
                    |manifest| {
                        manifest.check_extra_outputs(node.extra_outputs.iter().map(String::as_str))
                    },
                )
                .is_some()
    }

    pub(crate) fn cutoff_candidate(&self, index: usize) -> bool {
        let node = &self.context.plan.nodes[index];
        self.cache_enabled(node)
            && self.existing(index, Mode::Build).is_some_and(|text| {
                let own = self.context.plan.self_key(node, self.context.toolchain);
                kv::find(&text, "self_input_key") == Some(own.as_str())
                    && kv::find(&text, "deps_output_key").is_some()
                    && kv::find(&text, "input_key").is_some_and(|old| {
                        self.cache
                            .verified_local(old, &self.policy(self.budget(node).step), |manifest| {
                                manifest.check_extra_outputs(
                                    node.extra_outputs.iter().map(String::as_str),
                                )
                            })
                            .is_some()
                    })
            })
    }

    pub(crate) fn settle_cutoff(
        &self,
        held: &BTreeSet<usize>,
        blocked: &BTreeSet<usize>,
        settled: &mut BTreeSet<usize>,
        check_only: impl Fn(usize) -> bool,
    ) {
        let nodes = &self.context.plan.nodes;
        let mut needed = held.clone();
        for (index, node) in nodes.iter().enumerate().rev() {
            if needed.contains(&index) {
                needed.extend(node.dependencies());
            }
        }
        let cancel = Cancellation::default();
        for index in needed {
            if blocked.contains(&index)
                || settled.contains(&index)
                || !nodes[index]
                    .dependencies()
                    .iter()
                    .all(|index| settled.contains(index))
            {
                continue;
            }
            // Settle may restore the current entry or alias it, but never start HOL.
            if let Ok(outcome) = self.run_node(index, &cancel, Mode::Settle, check_only(index)) {
                if matches!(outcome, Outcome::RestoredRemote | Outcome::RestoredLocal) {
                    println!("{} restored from cache", nodes[index].source.logical);
                }
                settled.insert(index);
            }
        }
    }

    pub(crate) fn settled(&self, index: usize) -> bool {
        let theory = self.context.plan.nodes[index].source.kind == Kind::TheoryScript;
        self.existing(index, Mode::Restore).is_some_and(|text| {
            kv::find(&text, "input_key") == Some(self.keys[index].as_str())
                && !self.outputs_need_metadata(theory, &text)
        })
    }

    fn modules(&self) -> ModuleStore {
        ModuleStore::new(
            self.cache_root,
            &self.toolchain.holdir,
            self.context.toolchain,
        )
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
        let existing = self.existing(index, mode);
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
            .filter(|text| mode != Mode::Restore && theory && self.unchanged_inputs(node, text));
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
        if cutoff.is_none() && mode != Mode::Settle {
            files.invalidate()?;
        }
        let (outcome, metadata) = if theory {
            let (outcome, built_timeout) = if let Some(text) = cutoff {
                self.reuse_cutoff(node, key, text, mode);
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

    fn reuse_cutoff(&self, node: &Node<'_>, key: &str, text: &str, mode: Mode) {
        if self.cache_enabled(node)
            && let Some(old_key) = kv::find(text, "input_key")
        {
            if mode == Mode::Settle {
                TheoryCache::new(self.cache_root, None).alias(old_key, key);
            } else {
                self.cache.alias(old_key, key);
            }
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
        let files = cache_files(&paths, &extra);
        let policy = TheoryPolicy {
            required: mode != Mode::Build,
            require_trace: self.options.tracing.theories
                || mode != Mode::Build && self.options.tracing.steps,
            ..self.policy(budget.step)
        };
        let enabled = self.cache_enabled(node);
        let validate = |dat: &Path| self.context.check_cache_parents(node, dat);
        let can_restore = enabled && (mode != Mode::Build || !self.forced(node));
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
        if mode != Mode::Build {
            return Err(RestoreMiss(subject.clone()).into());
        }
        let metadata = self.evaluate_theory(node, key, budget, cancel, check_only)?;
        let Some(metadata) = metadata else {
            return Ok((Outcome::Built, budget.step));
        };
        self.publish(node, key, &files, &metadata)?;
        Ok((Outcome::Built, metadata.proof_timeout))
    }

    fn evaluate_theory(
        &self,
        node: &Node<'_>,
        key: &str,
        budget: TacticBudget,
        cancel: &Cancellation,
        check_only: bool,
    ) -> Result<Option<TheoryMetadata>> {
        let plan = self.context.plan;
        let context = self.context.output_context(node, self.keys);
        let loads = preload_names(plan, node);
        let heap = (!check_only).then(|| self.local_heap(node)).flatten();
        Theory::new(
            self.holbuild,
            node.source,
            key,
            cancel,
            budget,
            self.modules(),
            check_only,
        )
        .build(
            plan,
            node,
            &self.request(node, &context, &loads, check_only),
            heap.as_ref(),
        )
    }

    fn publish(
        &self,
        node: &Node<'_>,
        key: &str,
        files: &TheoryFiles<'_>,
        metadata: &TheoryMetadata,
    ) -> Result<()> {
        if self.cache_enabled(node) {
            let source = node.source;
            let subject = format!("{} ({})", source.logical, source.path.display());
            crate::timing::detail("build.exec.publish_cache", || {
                self.cache.publish(key, &subject, files, metadata)
            })?;
        }
        Ok(())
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

pub(crate) fn build_failures(mut failures: Vec<(&str, anyhow::Error)>) -> anyhow::Error {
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

struct Work {
    index: usize,
    check_only: bool,
    view: Option<OutlineView>,
    ahead: Option<AheadDispatch>,
}

struct AheadDispatch {
    parents: Vec<usize>,
    arrivals: mpsc::Receiver<Arrival>,
}

struct LateParents {
    parents: BTreeSet<usize>,
    arrivals: mpsc::Sender<Arrival>,
}

struct Speculation {
    index: usize,
    view: OutlineView,
    late: Vec<usize>,
}

enum Report<'a> {
    Built(Result<Outcome>),
    Waiting(usize),
    Outline(Result<Arc<Outline>, String>),
    Speculated(Result<Option<Theory<'a>>>),
}

struct Schedule<'b, 'a, 'run> {
    build: &'b Build<'a>,
    status: &'b mut Status,
    summary: &'b mut Summary,
    started: BTreeMap<usize, Instant>,
    jobs: usize,
    active: usize,
    work: u64,
    failures: Vec<(&'a str, anyhow::Error)>,
    slots: Vec<Slot<'run>>,
    pending: DependencyQueue,
    pipeline: Pipeline,
    rank: Ranking,
    focus: FailureFocus,
    ahead: BTreeMap<usize, LateParents>,
    candidates: BTreeSet<usize>,
    mode: Mode,
    checkpoint_budget: Option<Budget>,
    recovering: bool,
}

impl<'b, 'a, 'run> Schedule<'b, 'a, 'run> {
    fn new(
        build: &'b Build<'a>,
        jobs: usize,
        status: &'b mut Status,
        summary: &'b mut Summary,
        mode: Mode,
        blocked: Option<&BTreeSet<usize>>,
    ) -> Result<Self> {
        let nodes = &build.context.plan.nodes;
        let pending = DependencyQueue::new(nodes, blocked.cloned().unwrap_or_default());
        for (index, node) in nodes.iter().enumerate() {
            if !node.extra_outputs.is_empty() && !build.check_only(node, &pending.dependents[index])
            {
                crate::extra_outputs::Registry::new(build.holbuild, node.source).claim(node)?;
            }
        }
        let rank = Ranking::new(&pending.dependents, jobs > 1);
        Ok(Self {
            build,
            status,
            summary,
            started: BTreeMap::new(),
            jobs,
            active: 0,
            work: 0,
            failures: Vec::new(),
            slots: nodes.iter().map(|_| Slot::new()).collect(),
            pending,
            pipeline: Pipeline::new(
                build.context.plan,
                build.options,
                build.toolchain,
                build.holbuild,
                jobs,
            )?,
            rank,
            focus: FailureFocus::new(build.holbuild, nodes),
            ahead: BTreeMap::new(),
            candidates: BTreeSet::new(),
            mode,
            checkpoint_budget: (mode == Mode::Build
                && build.options.checkpoints == CheckpointMode::Save)
                .then(|| Budget::start(build.holbuild, build.checkpoint_limit_gb))
                .transpose()?,
            recovering: blocked.is_some(),
        })
    }

    fn next_work(&mut self) -> Option<Work> {
        if self.active == self.jobs || self.stopping() {
            return None;
        }
        let focused = !self.focus.remaining.is_empty();
        let ready = self
            .pending
            .ready
            .iter()
            .copied()
            .filter(|&id| {
                matches!(self.slots[id].saved, Saved::Pending)
                    && (!focused || self.focus.remaining.contains(&id))
            })
            .max_by_key(|&id| self.rank.key(id));
        if (!focused || ready.is_none())
            && let Some(attempt) = self.best_attempt()
            && ready.is_none_or(|id| self.rank.depth[attempt.index] > self.rank.depth[id])
        {
            return Some(self.dispatch_attempt(attempt));
        }
        let index = ready?;
        let free = self.jobs - self.active;
        let ahead = self
            .pending
            .ready
            .iter()
            .filter(|&&id| {
                id != index
                    && matches!(self.slots[id].saved, Saved::Pending)
                    && self.rank.depth[id] >= self.rank.depth[index]
            })
            .count();
        let allows = self.can_speculate(index) && !self.build.cuts_off(index);
        let pipelined = allows
            && ahead + 1 < free
            && self.pending.dependents[index].iter().any(|&id| {
                self.build.context.plan.nodes[id]
                    .dependencies()
                    .iter()
                    .all(|&parent| {
                        parent == index || self.available(parent) || self.producing(parent)
                    })
            });
        if allows {
            let mode = if pipelined { "pipelined" } else { "plain" };
            self.pipeline.trace(format_args!(
                "dispatch {mode}: {} (ranked ahead {ahead}, free {free})",
                self.name(index),
            ));
        }
        if !pipelined {
            self.pending.ready.remove(&index);
        }
        Some(self.start(index, pipelined.then(OutlineView::new), None))
    }

    fn start(
        &mut self,
        index: usize,
        view: Option<OutlineView>,
        ahead: Option<AheadDispatch>,
    ) -> Work {
        self.slots[index].saved = Saved::Running(view.clone());
        self.active += 1;
        self.candidates.remove(&index);
        self.candidates
            .extend(self.pending.dependents[index].iter().copied());
        Work {
            index,
            check_only: self.check_only(index),
            view,
            ahead,
        }
    }

    fn start_status(&mut self, index: usize) -> Result<()> {
        let source = self.build.context.plan.nodes[index].source;
        let started = if self.recovering {
            Instant::now()
        } else {
            self.status.start_node(source)?
        };
        self.started.insert(index, started);
        Ok(())
    }

    fn stopping(&self) -> bool {
        !self.failures.is_empty() && self.build.options.fail_fast
    }

    fn best_attempt(&self) -> Option<Speculation> {
        if !self.pipeline.enabled {
            return None;
        }
        let allow_ahead = self.jobs - self.active > 1
            && self.build.options.cooperation.is_none()
            && self.ahead.len() < (self.jobs / 3).min(6);
        self.candidates
            .iter()
            .copied()
            .filter(|&index| {
                matches!(self.slots[index].saved, Saved::Pending)
                    && self.pending.remaining[index] > 0
            })
            .filter_map(|index| self.attempt(index, allow_ahead))
            .max_by_key(|attempt| {
                let (depth, paths, tie) = self.rank.key(attempt.index);
                (depth, attempt.late.is_empty(), paths, tie)
            })
    }

    fn attempt(&self, index: usize, allow_ahead: bool) -> Option<Speculation> {
        let node = &self.build.context.plan.nodes[index];
        let mut view = OutlineView::new();
        let mut late = Vec::new();
        for &parent in node.dependencies() {
            let slot = &self.slots[parent];
            if matches!(slot.saved, Saved::Installed) {
                continue;
            }
            if let Some(outline) = &slot.outline {
                view.insert(parent, outline.clone());
            } else if allow_ahead && !self.slots[index].no_ahead && self.late_parent(parent) {
                late.push(parent);
            } else {
                return None;
            }
            view.extend(slot.loads());
        }
        if !self.can_speculate(index)
            || (view.values().all(|outline| outline.matches_installed)
                && self.build.cuts_off(index))
        {
            return None;
        }
        Some(Speculation { index, view, late })
    }

    fn available(&self, index: usize) -> bool {
        let slot = &self.slots[index];
        matches!(slot.saved, Saved::Installed) || slot.outline.is_some()
    }

    fn producing(&self, index: usize) -> bool {
        let slot = &self.slots[index];
        !slot.invalidated && matches!(slot.saved, Saved::Running(_) | Saved::Awaiting { .. })
    }

    fn late_parent(&self, index: usize) -> bool {
        let node = &self.build.context.plan.nodes[index];
        node.source.kind == Kind::TheoryScript
            && self.producing(index)
            && !self.ahead.contains_key(&index)
            && node
                .dependencies()
                .iter()
                .all(|&parent| self.available(parent))
    }

    fn dispatch_attempt(&mut self, attempt: Speculation) -> Work {
        let Speculation { index, view, late } = attempt;
        if late.is_empty() {
            return self.start(index, Some(view), None);
        }
        let late_names = late
            .iter()
            .map(|&parent| self.name(parent))
            .collect::<Vec<_>>()
            .join(", ");
        self.pipeline.trace(format_args!(
            "dispatch ahead: {} (late {late_names})",
            self.name(index)
        ));
        let (sender, arrivals) = mpsc::channel();
        self.ahead.insert(
            index,
            LateParents {
                parents: late.iter().copied().collect(),
                arrivals: sender,
            },
        );
        self.slots[index].no_ahead = true;
        self.start(
            index,
            Some(view),
            Some(AheadDispatch {
                parents: late,
                arrivals,
            }),
        )
    }

    fn notify_arrivals(&mut self) {
        let mut waiting = std::mem::take(&mut self.ahead);
        waiting.retain(|&child, late| self.deliver_arrivals(child, late));
        self.ahead = waiting;
    }

    fn deliver_arrivals(&mut self, child: usize, late: &mut LateParents) -> bool {
        if self.stopping() || self.slots[child].invalidated {
            return false;
        }
        for &parent in &late.parents {
            let slot = &self.slots[parent];
            if self.producing(parent) || matches!(slot.saved, Saved::Installed) {
                continue;
            }
            let reason = format!(
                "the build of {} it started ahead of stopped",
                self.name(parent)
            );
            late.arrivals.send(Arrival::Dropped(reason)).ok();
            return false;
        }
        late.parents.retain(|&parent| {
            let slot = &self.slots[parent];
            if !self.available(parent) {
                return true;
            }
            let installed = matches!(slot.saved, Saved::Installed);
            let outline = if installed {
                None
            } else {
                slot.outline.clone()
            };
            let inherited = if installed {
                OutlineView::new()
            } else {
                slot.loads()
            };
            if let Saved::Running(Some(view)) = &mut self.slots[child].saved {
                view.extend(inherited.clone());
                view.extend(outline.clone().map(|o| (parent, o)));
            }
            self.pipeline.trace(format_args!(
                "ahead arrived: {} for {}",
                self.name(parent),
                self.name(child)
            ));
            late.arrivals
                .send(Arrival::Ready {
                    index: parent,
                    outline,
                    inherited,
                })
                .ok();
            false
        });
        !late.parents.is_empty()
    }

    fn check_only(&self, index: usize) -> bool {
        self.build.check_only(
            &self.build.context.plan.nodes[index],
            &self.pending.dependents[index],
        )
    }

    fn can_speculate(&self, index: usize) -> bool {
        self.mode == Mode::Build
            && self.pipeline.allows(index, &self.build.keys[index])
            && !self.check_only(index)
            && !self.pending.blocked.contains(&index)
            && !self.slots[index].cache_candidate
            && !self.focus.resuming.contains(&index)
            && !self.build.up_to_date(index)
    }

    fn report(&mut self, index: usize, report: Report<'run>, cancel: &Cancellation) -> Result<()> {
        match report {
            Report::Outline(Ok(outline)) => self.outline(index, outline),
            Report::Outline(Err(error)) => self
                .pipeline
                .outline_failure(&self.build.context.plan.nodes[index].source.logical, &error),
            Report::Waiting(parent) => {
                self.pipeline.trace(format_args!(
                    "ahead waiting: {} for {}",
                    self.name(index),
                    self.name(parent)
                ));
            }
            Report::Built(result) => {
                self.active -= 1;
                if result.is_ok() {
                    let plan = self.build.context.plan;
                    self.check_gate(
                        index,
                        || Ok(Export::installed(&TheoryPaths::new(&plan.nodes[index]))?),
                        cancel,
                    )?;
                } else {
                    self.drop_consumers(index, cancel);
                    self.slots[index].outline = None;
                }
                self.finish(index, result, cancel)?;
            }
            Report::Speculated(result) => {
                self.ahead.remove(&index);
                self.active -= 1;
                self.finish_attempt(index, result, cancel)?;
            }
        }
        self.notify_arrivals();
        self.commit_ready(cancel)?;
        self.notify_arrivals();
        Ok(())
    }

    fn outline(&mut self, index: usize, outline: Arc<Outline>) {
        if self.stopping() || self.slots[index].invalidated {
            return;
        }
        let name = &self.build.context.plan.nodes[index].source.logical;
        self.pipeline.outline(name);
        self.slots[index].outline = Some(outline);
        for &id in &self.pending.dependents[index] {
            let node = &self.build.context.plan.nodes[id];
            if self.can_speculate(id)
                && node.dependencies().iter().all(|&parent| {
                    let slot = &self.slots[parent];
                    matches!(slot.saved, Saved::Installed)
                        || slot
                            .outline
                            .as_ref()
                            .is_some_and(|outline| outline.matches_installed)
                })
                && self.build.cuts_off(id)
            {
                self.pipeline
                    .trace(format_args!("cutoff expected: {}", self.name(id)));
            }
        }
    }

    fn finish_attempt(
        &mut self,
        index: usize,
        result: Result<Option<Theory<'run>>>,
        cancel: &Cancellation,
    ) -> Result<()> {
        let name = &self.build.context.plan.nodes[index].source.logical;
        let key = &self.build.keys[index];
        if self.stopping() || self.slots[index].invalidated {
            if let Ok(Some(stage)) = result {
                stage.discard();
            }
            self.reset(index);
            return Ok(());
        }
        match result {
            Ok(Some(stage)) => {
                if let Some(reason) = stage.withheld_reason() {
                    self.pipeline.withheld(name, &reason);
                }
                self.pipeline.trace(format_args!("attempt done: {name}"));
                let slot = &mut self.slots[index];
                let loaded = slot.loads();
                slot.saved = Saved::Awaiting {
                    stage: Box::new(stage),
                    loaded,
                };
            }
            Ok(None) => {
                self.slots[index].cache_candidate = true;
                self.reset(index);
            }
            Err(error) if error.is::<Abandoned>() => {
                self.pipeline
                    .trace(format_args!("ahead abandoned: {name} ({error})"));
                self.drop_consumers(index, cancel);
                self.reset(index);
            }
            Err(error) => {
                let detail = error.downcast_ref::<Failure>().map_or_else(
                    || format!("{error:#}"),
                    |failure| failure.detail.trim_end().to_owned(),
                );
                self.pipeline.attempt_failed(name, key, &detail)?;
                let outline = self.slots[index].outline.take();
                self.reset(index);
                self.slots[index].outline = outline;
            }
        }
        Ok(())
    }

    fn commit_ready(&mut self, cancel: &Cancellation) -> Result<()> {
        while let Some(index) = self.ready_to_commit() {
            let Saved::Awaiting { stage, .. } =
                std::mem::replace(&mut self.slots[index].saved, Saved::Pending)
            else {
                continue;
            };
            self.pending.ready.remove(&index);
            let plan = self.build.context.plan;
            self.check_gate(index, || stage.finalized(plan), cancel)?;
            self.start_status(index)?;
            let result = self.build.commit_attempt(index, &stage);
            if result.is_ok() {
                self.pipeline
                    .trace(format_args!("committed: {}", self.name(index)));
            } else {
                self.drop_consumers(index, cancel);
            }
            self.finish(index, result, cancel)?;
        }
        if self.stopping() {
            for slot in &mut self.slots {
                if let Saved::Awaiting { stage, .. } = &slot.saved {
                    stage.discard();
                    slot.saved = Saved::Failed;
                }
            }
        }
        Ok(())
    }

    fn check_gate(
        &mut self,
        index: usize,
        export: impl FnOnce() -> Result<Export>,
        cancel: &Cancellation,
    ) -> Result<()> {
        let Some(outline) = self.slots[index].outline.take() else {
            return Ok(());
        };
        let name = &self.build.context.plan.nodes[index].source.logical;
        let gate = export()
            .map_err(|error| error.to_string())
            .and_then(|export| outline.check(&export));
        match gate {
            Ok(()) => self.pipeline.trace(format_args!("gate passed: {name}")),
            Err(error) => {
                self.pipeline
                    .gate_failed(name, &self.build.keys[index], &error)?;
                self.drop_consumers(index, cancel);
            }
        }
        Ok(())
    }

    fn ready_to_commit(&self) -> Option<usize> {
        if self.stopping() {
            return None;
        }
        self.pending
            .ready
            .iter()
            .copied()
            .filter(|&id| matches!(self.slots[id].saved, Saved::Awaiting { .. }))
            .max_by_key(|&id| self.rank.key(id))
    }

    fn maintain_checkpoints(&mut self, index: usize, outcome: Outcome) {
        let nodes = &self.build.context.plan.nodes;
        let node = &nodes[index];
        if outcome == Outcome::Built
            && self.build.options.includes_package(node)
            && let Some(budget) = &mut self.checkpoint_budget
        {
            let protected = self
                .slots
                .iter()
                .enumerate()
                .filter(|&(id, slot)| {
                    id != index && matches!(slot.saved, Saved::Running(_) | Saved::Awaiting { .. })
                })
                .map(|(id, _)| checkpoint_family(self.build.holbuild, nodes[id].source))
                .collect();
            budget.refresh(
                &checkpoint_family(self.build.holbuild, node.source),
                &protected,
            );
        }
    }

    fn finish(
        &mut self,
        index: usize,
        result: Result<Outcome>,
        cancel: &Cancellation,
    ) -> Result<()> {
        self.focus
            .finish(index, result.is_err(), &self.pending.dependents);
        match result {
            Ok(outcome) => {
                let source = self.build.context.plan.nodes[index].source;
                let built_remotely = self.build.remote_checks.contains(&self.build.keys[index]);
                self.status
                    .finish_node(source, self.started[&index], outcome, built_remotely)?;
                self.summary.outcome(outcome);
                if source.kind == Kind::TheoryScript && outcome != Outcome::Unchanged {
                    self.work += 1;
                    self.maintain_checkpoints(index, outcome);
                }
                self.slots[index].saved = Saved::Installed;
                self.pending.complete(index);
            }
            Err(error) => {
                self.slots[index].saved = Saved::Failed;
                if self.recovering {
                    self.pending.block_dependents(index);
                    return Ok(());
                }
                if self.stopping() {
                    return Ok(());
                }
                if self.build.options.fail_fast {
                    cancel.stop();
                }
                let nodes = &self.build.context.plan.nodes;
                let source = nodes[index].source;
                let detail = error.downcast_ref::<Failure>();
                let message =
                    detail.map_or_else(|| format!("{error:#}"), |failure| failure.detail.clone());
                let log = detail.and_then(|failure| failure.retained_log.as_deref());
                self.summary
                    .fleet
                    .diagnosed_failure(&source.logical, &message);
                self.build.options.mode.node_failed(source, &message, log)?;
                if !self.build.options.fail_fast {
                    for blocked in self.pending.block_dependents(index) {
                        self.status.skip(nodes[blocked].source, &source.logical)?;
                    }
                }
                self.failures.push((&source.logical, error));
            }
        }
        Ok(())
    }

    fn drop_consumers(&mut self, parent: usize, cancel: &Cancellation) {
        for index in 0..self.slots.len() {
            if self.slots[index].invalidated || !self.slots[index].used(parent) {
                continue;
            }
            self.pipeline
                .trace(format_args!("dropped attempt: {}", self.name(index)));
            match &self.slots[index].saved {
                Saved::Awaiting { stage, .. } => {
                    stage.discard();
                    self.reset(index);
                }
                Saved::Running(_) => {
                    self.slots[index].outline = None;
                    self.slots[index].invalidated = true;
                    cancel.stop_child(
                        &self
                            .build
                            .holbuild
                            .join("stage")
                            .join(self.build.speculative_key(index)),
                    );
                }
                _ => {}
            }
        }
    }

    fn reset(&mut self, index: usize) {
        let slot = &mut self.slots[index];
        slot.saved = Saved::Pending;
        slot.outline = None;
        slot.invalidated = false;
        if self.pending.remaining[index] == 0 {
            self.pending.ready.insert(index);
        } else {
            self.candidates.insert(index);
        }
    }

    fn name(&self, index: usize) -> &str {
        &self.build.context.plan.nodes[index].source.logical
    }
}

struct FailureFocus {
    resuming: BTreeSet<usize>,
    remaining: BTreeSet<usize>,
}

impl FailureFocus {
    fn new(holbuild: &Path, nodes: &[Node<'_>]) -> Self {
        let resuming: BTreeSet<_> = nodes
            .iter()
            .enumerate()
            .filter_map(|(id, node)| {
                (node.source.kind == Kind::TheoryScript
                    && DepsCheckpoint::retained_failure(holbuild, node.source))
                .then_some(id)
            })
            .collect();
        let mut remaining = resuming.clone();
        for (index, node) in nodes.iter().enumerate().rev() {
            if remaining.contains(&index) {
                remaining.extend(node.dependencies());
            }
        }
        Self {
            resuming,
            remaining,
        }
    }

    fn finish(&mut self, index: usize, failed: bool, dependents: &[Vec<usize>]) {
        if self.remaining.remove(&index) && failed {
            let mut blocked = dependents[index].clone();
            while let Some(node) = blocked.pop() {
                if self.remaining.remove(&node) {
                    blocked.extend(&dependents[node]);
                }
            }
        }
    }
}

struct Ranking {
    depth: Vec<usize>,
    descendants: Vec<u32>,
}

impl Ranking {
    fn new(dependents: &[Vec<usize>], enabled: bool) -> Self {
        let size = dependents.len();
        let mut depth = vec![0; size];
        let mut descendants = vec![0; size];
        if enabled {
            let mut below = vec![vec![0_u64; size.div_ceil(64)]; size];
            for index in (0..size).rev() {
                let (prefix, suffix) = below.split_at_mut(index + 1);
                let children = &mut prefix[index];
                for &child in &dependents[index] {
                    depth[index] = depth[index].max(depth[child] + 1);
                    children[child / 64] |= 1 << (child % 64);
                    for (here, &there) in children.iter_mut().zip(&suffix[child - index - 1]) {
                        *here |= there;
                    }
                }
                descendants[index] = children.iter().map(|bits| bits.count_ones()).sum();
            }
        }
        Self { depth, descendants }
    }

    fn key(&self, index: usize) -> (usize, u32, Reverse<usize>) {
        (self.depth[index], self.descendants[index], Reverse(index))
    }
}

struct DependencyQueue {
    ready: BTreeSet<usize>,
    remaining: Vec<usize>,
    dependents: Vec<Vec<usize>>,
    blocked: BTreeSet<usize>,
}

impl DependencyQueue {
    fn new(nodes: &[Node<'_>], blocked: BTreeSet<usize>) -> Self {
        let mut queue = Self {
            ready: BTreeSet::new(),
            remaining: nodes.iter().map(|node| node.dependencies().len()).collect(),
            dependents: vec![Vec::new(); nodes.len()],
            blocked,
        };
        for (index, node) in nodes.iter().enumerate() {
            if node.dependencies().is_empty() && !queue.blocked.contains(&index) {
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
            if self.remaining[dependent] == 0 && !self.blocked.contains(&dependent) {
                self.ready.insert(dependent);
            }
        }
    }
}

fn cache_files<'a>(paths: &'a TheoryPaths, extra: &'a [ExtraOutput<'a>]) -> TheoryFiles<'a> {
    TheoryFiles {
        sig: &paths.sig,
        sml: &paths.sml,
        dat: &paths.dat,
        trace: &paths.trace,
        extra: Some(extra),
    }
}

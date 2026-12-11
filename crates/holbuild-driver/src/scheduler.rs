use std::cmp::Reverse;
use std::collections::{BTreeMap, BTreeSet};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;
use std::sync::{Arc, Mutex, mpsc};
use std::thread;
use std::time::Instant;

use anyhow::{Result, anyhow};

use crate::ahead::{Abandoned, AheadWork, Arrival};
use crate::analysis::Analysis;
use crate::cancellation::Cancellation;
use crate::command_summary::Summary;
use crate::deps_checkpoint::DepsCheckpoint;
use crate::diagnostics::Failure;
use crate::execution_options::{CheckpointMode, ExecutionOptions, HeapStore, TacticBudget};
use crate::kv;
use crate::local_heap::LocalHeap;
use crate::local_pipeline::{Pipeline, Saved, Slot};
use crate::outline::{Export, Outline, OutlineView};
use crate::outputs::{Outputs, TheoryPaths};
use crate::plan::Node;
use crate::project::TacticTimeouts;
use crate::sources::Kind;
use crate::status::{Outcome, Status};
use crate::theory::{PipelineRun, Theory, TheoryInput};
use crate::theory_keys::TheoryKeys;
use crate::toolchain::Toolchain;

pub(crate) struct Build<'a> {
    pub(crate) holbuild: &'a Path,
    pub(crate) toolchain: &'a Toolchain,
    pub(crate) keys: &'a [String],
    pub(crate) context: &'a TheoryKeys<'a>,
    pub(crate) analysis: &'a Analysis<'a>,
    pub(crate) options: &'a ExecutionOptions,
    pub(crate) tactic_timeouts: &'a TacticTimeouts,
}

impl<'a> Build<'a> {
    pub(crate) fn run(
        &self,
        jobs: usize,
        status: &mut Status,
        summary: &mut Summary,
    ) -> Result<()> {
        let cancel = &Cancellation::default();
        let mut schedule = Schedule::new(self, jobs, status, summary)?;
        let (sender, receiver) = mpsc::channel();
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
                        let outcome = self.work(work, proof_threads, pruning, cancel, &report);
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
            if self.options.heap_store == HeapStore::Enabled
                && self.options.checkpoints == CheckpointMode::Save
                && let Err(error) = LocalHeap::sweep()
            {
                eprintln!("holbuild: warning: could not sweep the host deps heap store: {error:#}");
            }
            schedule.pipeline.summary();
            schedule.failure.map_or(Ok(()), Err)
        })
    }

    fn work<'run>(
        &self,
        work: Work,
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
            let pipeline = PipelineRun {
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
                catch_unwind(AssertUnwindSafe(|| self.run_node(index, cancel)))
                    .unwrap_or_else(|_| Err(anyhow!("theory build thread panicked"))),
            )
        }
    }

    fn speculate<'run>(
        &self,
        index: usize,
        cancel: &'run Cancellation,
        pipeline: &PipelineRun<'_>,
    ) -> Result<Theory<'run>>
    where
        'a: 'run,
    {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        let context = self.context.output_context(node, self.keys);
        let input = self.input(&context);
        Theory::new(
            self.holbuild,
            node,
            &self.speculative_key(index),
            cancel,
            self.budget(node),
        )
        .speculative(&input, pipeline)
    }

    fn speculative_key(&self, index: usize) -> String {
        format!("{}.spec{index}", self.keys[index])
    }

    fn input<'b>(&'b self, context: &'b str) -> TheoryInput<'b> {
        TheoryInput {
            plan: self.context.plan,
            toolchain: self.toolchain,
            analysis: self.analysis,
            options: self.options,
            context,
        }
    }

    fn commit_attempt(&self, index: usize, stage: &Theory<'_>) -> Result<Outcome> {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        stage.commit(plan)?;
        let outputs = Outputs::new(self.holbuild, self.toolchain);
        let files = outputs.of(plan, node);
        let metadata = self
            .context
            .metadata(node, self.keys, self.budget(node).step)?;
        outputs.record(&files, node, &self.keys[index], metadata)?;
        Ok(Outcome::Built)
    }

    fn existing(&self, index: usize) -> Option<String> {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        let theory = node.source.kind == Kind::TheoryScript;
        if self.options.forces(node)
            || node.policy.always_reexecute
            || theory && self.options.trace_steps
        {
            return None;
        }
        let outputs = Outputs::new(self.holbuild, self.toolchain);
        outputs.of(plan, node).metadata().filter(|text| {
            !theory
                || (timeout_satisfies(self.budget(node).step, text)
                    && self.context.outputs_match(node, text))
        })
    }

    fn up_to_date(&self, index: usize) -> bool {
        self.existing(index)
            .is_some_and(|text| kv::find(&text, "input_key") == Some(&self.keys[index]))
    }

    fn cuts_off(&self, index: usize) -> bool {
        self.existing(index)
            .is_some_and(|text| self.unchanged_inputs(&self.context.plan.nodes[index], &text))
    }

    fn run_node(&self, index: usize, cancel: &Cancellation) -> Result<Outcome> {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        let key = &self.keys[index];
        let outputs = Outputs::new(self.holbuild, self.toolchain);
        let files = outputs.of(plan, node);
        let theory = node.source.kind == Kind::TheoryScript;
        let budget = self.budget(node);
        let timeout = budget.step;
        let existing = self.existing(index);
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
        let cutoff = theory
            && existing
                .as_deref()
                .is_some_and(|text| self.unchanged_inputs(node, text));
        let metadata = if theory {
            if !cutoff {
                let context = self.context.output_context(node, self.keys);
                let heap = self.local_heap(node);
                Theory::new(self.holbuild, node, key, cancel, budget)
                    .build(&self.input(&context), heap.as_ref())?;
            }
            self.context.metadata(node, self.keys, timeout)?
        } else {
            files.write_objects()?;
            Vec::new()
        };
        outputs.record(&files, node, key, metadata)?;
        if cutoff && std::env::var("HOLBUILD_CACHE_TRACE").as_deref() == Ok("1") {
            eprintln!(
                "holbuild: early cutoff: {} (dependency outputs unchanged)",
                node.source.logical
            );
        }
        Ok(if cutoff {
            Outcome::Unchanged
        } else {
            Outcome::Built
        })
    }

    fn budget(&self, node: &Node<'_>) -> TacticBudget {
        let manifest_timeout = self
            .tactic_timeouts
            .of(node.source, node.source.package.is_project_root);
        self.options.tactic_budget(node, manifest_timeout)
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

struct Work {
    index: usize,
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
    Speculated(Result<Theory<'a>>),
}

struct Schedule<'b, 'a, 'run> {
    build: &'b Build<'a>,
    status: &'b mut Status,
    summary: &'b mut Summary,
    started: BTreeMap<usize, Instant>,
    jobs: usize,
    active: usize,
    failure: Option<anyhow::Error>,
    slots: Vec<Slot<'run>>,
    pending: DependencyQueue,
    pipeline: Pipeline,
    rank: Ranking,
    focus: FailureFocus,
    ahead: BTreeMap<usize, LateParents>,
    candidates: BTreeSet<usize>,
}

impl<'b, 'a, 'run> Schedule<'b, 'a, 'run> {
    fn new(
        build: &'b Build<'a>,
        jobs: usize,
        status: &'b mut Status,
        summary: &'b mut Summary,
    ) -> Result<Self> {
        let nodes = &build.context.plan.nodes;
        let pending = DependencyQueue::new(nodes);
        let rank = Ranking::new(&pending.dependents, jobs > 1);
        Ok(Self {
            build,
            status,
            summary,
            started: BTreeMap::new(),
            jobs,
            active: 0,
            failure: None,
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
        Work { index, view, ahead }
    }

    fn start_status(&mut self, index: usize) -> Result<()> {
        let source = self.build.context.plan.nodes[index].source;
        self.started.insert(index, self.status.start_node(source)?);
        Ok(())
    }

    fn stopping(&self) -> bool {
        self.failure.is_some() && self.build.options.fail_fast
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

    fn can_speculate(&self, index: usize) -> bool {
        self.pipeline.allows(index, &self.build.keys[index])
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
        result: Result<Theory<'run>>,
        cancel: &Cancellation,
    ) -> Result<()> {
        let name = &self.build.context.plan.nodes[index].source.logical;
        let key = &self.build.keys[index];
        if self.stopping() || self.slots[index].invalidated {
            if let Ok(stage) = result {
                stage.discard();
            }
            self.reset(index);
            return Ok(());
        }
        match result {
            Ok(stage) => {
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
                self.status
                    .finish_node(source, self.started[&index], outcome)?;
                self.summary.outcome(outcome);
                self.slots[index].saved = Saved::Installed;
                self.pending.complete(index);
            }
            Err(error) => {
                self.slots[index].saved = Saved::Failed;
                if self.stopping() {
                    return Ok(());
                }
                if self.build.options.fail_fast {
                    cancel.stop();
                }
                if let Some(detail) = error.downcast_ref::<Failure>() {
                    eprintln!("{} failed:\n{}", self.name(index), detail.detail);
                }
                if self.failure.is_none() {
                    self.failure = Some(error);
                } else {
                    eprintln!("holbuild: {error:#}");
                }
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

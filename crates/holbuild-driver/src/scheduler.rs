use std::collections::{BTreeMap, BTreeSet};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::Path;
use std::sync::mpsc;
use std::thread;

use anyhow::{Result, anyhow};

use crate::analysis::Analysis;
use crate::cancellation::Cancellation;
use crate::command_summary::Summary;
use crate::diagnostics::Failure;
use crate::execution_options::{CheckpointMode, ExecutionOptions, HeapStore};
use crate::kv;
use crate::local_heap::LocalHeap;
use crate::outputs::Outputs;
use crate::plan::Node;
use crate::project::TacticTimeouts;
use crate::sources::Kind;
use crate::status::{Outcome, Status};
use crate::theory::Theory;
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

impl Build<'_> {
    pub(crate) fn run(
        &self,
        jobs: usize,
        status: &mut Status,
        summary: &mut Summary,
    ) -> Result<()> {
        let nodes = &self.context.plan.nodes;
        let mut started = BTreeMap::new();
        let cancel = &Cancellation::default();
        let mut pending = DependencyQueue::new(nodes);
        let mut failure = None;
        let mut active = 0;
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
                            catch_unwind(AssertUnwindSafe(|| self.run_node(index, cancel)))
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
                        status.finish_node(nodes[index].source, started[&index], outcome)?;
                        summary.outcome(outcome);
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
            if self.options.heap_store == HeapStore::Enabled
                && self.options.checkpoints == CheckpointMode::Save
                && let Err(error) = LocalHeap::sweep()
            {
                eprintln!("holbuild: warning: could not sweep the host deps heap store: {error:#}");
            }
            failure.map_or(Ok(()), Err)
        })
    }

    fn run_node(&self, index: usize, cancel: &Cancellation) -> Result<Outcome> {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        let key = &self.keys[index];
        let outputs = Outputs::new(self.holbuild, self.toolchain);
        let files = outputs.of(plan, node);
        let theory = node.source.kind == Kind::TheoryScript;
        let manifest_timeout = self
            .tactic_timeouts
            .of(node.source, node.source.package.is_project_root);
        let budget = self.options.tactic_budget(node, manifest_timeout);
        let timeout = budget.step;
        let existing = files.metadata().filter(|text| {
            !(self.options.forces(node)
                || node.policy.always_reexecute
                || theory && self.options.trace_steps)
                && (!theory
                    || (timeout_satisfies(timeout, text) && self.context.outputs_match(node, text)))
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
        let cutoff = theory
            && existing
                .as_deref()
                .is_some_and(|text| self.unchanged_inputs(node, text));
        let metadata = if theory {
            if !cutoff {
                let context = self.context.output_context(node, self.keys);
                let heap = self.local_heap(node);
                Theory::new(self.holbuild, node, key, cancel, budget).build(
                    plan,
                    self.toolchain,
                    self.analysis,
                    &context,
                    self.options,
                    heap.as_ref(),
                )?;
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

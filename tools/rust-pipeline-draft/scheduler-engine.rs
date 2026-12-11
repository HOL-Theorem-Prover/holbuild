use std::cmp::Reverse;
use std::sync::Arc;

use crate::local_pipeline::{Pipeline, Saved, Slot};
use crate::outline::{Outline, OutlineView};
use crate::plan::Node;

struct Work {
    index: usize,
    view: Option<OutlineView>,
}

enum Report<'a> {
    Built(Result<bool>),
    Outline(Result<Arc<Outline>, String>),
    Speculated(Result<Theory<'a>>),
}

struct Schedule<'b, 'a> {
    build: &'b Build<'a>,
    jobs: usize,
    active: usize,
    failure: Option<anyhow::Error>,
    slots: Vec<Slot<'a>>,
    pending: DependencyQueue,
    pipeline: Pipeline,
    rank: Ranking,
}

impl<'b, 'a> Schedule<'b, 'a> {
    fn new(build: &'b Build<'a>, jobs: usize) -> Result<Self> {
        let nodes = &build.context.plan.nodes;
        let pending = DependencyQueue::new(nodes);
        let rank = Ranking::new(&pending.dependents, jobs > 1);
        Ok(Self {
            build,
            jobs,
            active: 0,
            failure: None,
            slots: nodes.iter().map(|_| Slot::new()).collect(),
            pending,
            pipeline: Pipeline::new(build, jobs)?,
            rank,
        })
    }

    fn next_work(&mut self) -> Option<Work> {
        if self.active == self.jobs || self.stopping() {
            return None;
        }
        let ready = self.pending.ready.iter().copied().max_by_key(|&id| self.rank.key(id));
        if let Some((index, view)) = self.best_attempt()
            && ready.is_none_or(|id| self.rank.depth[index] > self.rank.depth[id])
        {
            return Some(self.start(index, Some(view)));
        }
        let index = ready?;
        self.pending.ready.remove(&index);
        let free = self.jobs - self.active;
        let ahead = self.pending.ready.iter().filter(|&&id| self.rank.depth[id] >= self.rank.depth[index]).count();
        let allows = self.can_speculate(index);
        let pipelined = allows && ahead + 1 < free
            && self.pending.dependents[index].iter().any(|&id| self.can_speculate(id));
        if allows {
            let mode = if pipelined { "pipelined" } else { "plain" };
            self.pipeline.trace(format_args!(
                "dispatch {mode}: {} (ranked ahead {ahead}, free {free})", self.name(index),
            ));
        }
        Some(self.start(index, pipelined.then(OutlineView::new)))
    }

    fn start(&mut self, index: usize, view: Option<OutlineView>) -> Work {
        self.slots[index].saved = Saved::Running(view.clone());
        self.active += 1;
        Work { index, view }
    }

    fn stopping(&self) -> bool {
        self.failure.is_some() && self.build.options.fail_fast
    }

    fn best_attempt(&self) -> Option<(usize, OutlineView)> {
        if !self.pipeline.enabled {
            return None;
        }
        self.slots.iter().enumerate()
            .filter(|(index, slot)| matches!(slot.saved, Saved::Pending)
                && self.pending.remaining[*index] > 0 && self.can_speculate(*index))
            .filter_map(|(index, _)| Some((index, self.outline_view(index)?)))
            .max_by_key(|(index, _)| self.rank.key(*index))
    }

    fn outline_view(&self, index: usize) -> Option<OutlineView> {
        let node = &self.build.context.plan.nodes[index];
        let mut view = OutlineView::new();
        for &parent in node.dependencies() {
            let slot = &self.slots[parent];
            if !matches!(slot.saved, Saved::Installed) {
                view.insert(parent, slot.outline.clone()?);
                view.extend(slot.loads());
            }
        }
        if view.values().all(|outline| outline.matches_installed) && self.build.cuts_off(index) {
            return None;
        }
        Some(view)
    }

    fn can_speculate(&self, index: usize) -> bool {
        !self.slots[index].no_speculation
            && self.pipeline.allows(index, &self.build.keys[index])
            && !self.build.up_to_date(index)
    }

    fn report(&mut self, index: usize, report: Report<'a>, cancel: &Cancellation) -> Result<()> {
        match report {
            Report::Outline(Ok(outline)) => self.outline(index, outline),
            Report::Outline(Err(error)) => self.pipeline.outline_failure(
                &self.build.context.plan.nodes[index].source.logical, &error,
            ),
            Report::Built(result) => {
                self.active -= 1;
                self.finish(index, result, cancel);
            }
            Report::Speculated(result) => {
                self.active -= 1;
                self.finish_attempt(index, result, cancel)?;
            }
        }
        self.commit_ready(cancel)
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
                        || slot.outline.as_ref().is_some_and(|outline| outline.matches_installed)
                })
                && self.build.cuts_off(id)
            {
                self.pipeline.trace(format_args!("cutoff expected: {}", self.name(id)));
            }
        }
    }

    fn finish_attempt(
        &mut self,
        index: usize,
        result: Result<Theory<'a>>,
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
                slot.saved = Saved::Awaiting { stage: Box::new(stage), loaded };
            }
            Err(error) => {
                self.pipeline.attempt_failed(name, key, &format!("{error:#}"))?;
                self.drop_consumers(index, cancel);
                self.reset(index);
            }
        }
        Ok(())
    }

    fn commit_ready(&mut self, cancel: &Cancellation) -> Result<()> {
        while let Some(index) = self.ready_to_commit() {
            let Saved::Awaiting { stage, .. } = std::mem::replace(&mut self.slots[index].saved, Saved::Pending) else {
                continue;
            };
            self.pending.ready.remove(&index);
            let name = &self.build.context.plan.nodes[index].source.logical;
            let key = &self.build.keys[index];
            if let Some(outline) = self.slots[index].outline.take() {
                let export = stage.finalized(self.build.context.plan);
                let gate = export.map_err(|error| error.to_string())
                    .and_then(|export| outline.check(&export));
                match gate {
                    Ok(()) => self.pipeline.trace(format_args!("gate passed: {name}")),
                    Err(error) => {
                        self.pipeline.gate_failed(name, key, &error)?;
                        self.drop_consumers(index, cancel);
                    }
                }
            }
            let result = self.build.commit_attempt(index, &stage);
            if result.is_ok() {
                self.pipeline.trace(format_args!("committed: {name}"));
            }
            self.finish(index, result, cancel);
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

    fn ready_to_commit(&self) -> Option<usize> {
        if self.stopping() {
            return None;
        }
        self.pending.ready.iter().copied()
            .filter(|&id| matches!(self.slots[id].saved, Saved::Awaiting { .. }))
            .max_by_key(|&id| self.rank.key(id))
    }

    fn finish(&mut self, index: usize, result: Result<bool>, cancel: &Cancellation) {
        match result {
            Ok(built) => {
                if built {
                    println!("{} built", self.name(index));
                }
                self.slots[index].saved = Saved::Installed;
                self.pending.complete(index, &self.slots);
            }
            Err(error) => {
                self.slots[index].saved = Saved::Failed;
                if self.stopping() {
                    return;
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
    }

    fn drop_consumers(&mut self, parent: usize, cancel: &Cancellation) {
        for index in 0..self.slots.len() {
            if !self.slots[index].used(parent) {
                continue;
            }
            self.pipeline.trace(format_args!("dropped attempt: {}", self.name(index)));
            match &self.slots[index].saved {
                Saved::Awaiting { stage, .. } => {
                    stage.discard();
                    self.reset(index);
                }
                Saved::Running(_) => {
                    self.slots[index].outline = None;
                    self.slots[index].invalidated = true;
                    cancel.stop_child(&self.build.holbuild.join("stage").join(self.build.speculative_key(index)));
                }
                _ => {}
            }
        }
    }

    fn reset(&mut self, index: usize) {
        let slot = &mut self.slots[index];
        slot.saved = Saved::Pending;
        slot.outline = None;
        slot.no_speculation = true;
        slot.invalidated = false;
        if self.pending.remaining[index] == 0 {
            self.pending.ready.insert(index);
        }
    }

    fn name(&self, index: usize) -> &str {
        &self.build.context.plan.nodes[index].source.logical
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

from pathlib import Path
import shutil

scratch = Path(__file__).parent
root = Path('crates/holbuild-driver/src')
shutil.copyfile(scratch / 'local_pipeline.rs', root / 'local_pipeline.rs')
p = root / 'main.rs'
s = p.read_text().replace('mod lock;', 'mod local_pipeline;\nmod lock;')
p.write_text(s)

p = root / 'scheduler.rs'
s = p.read_text()
s = s.replace('use std::collections::BTreeSet;', 'use std::cmp::Reverse;\nuse std::collections::BTreeSet;')
s = s.replace('use std::sync::mpsc;', 'use std::sync::{Arc, mpsc};')
s = s.replace('use crate::kv;', 'use crate::kv;\nuse crate::local_pipeline::{Pipeline, Saved, Slot};\nuse crate::outline::{Outline, OutlineView};')
s = s.replace('use crate::theory::Theory;', 'use crate::theory::{PipelineRun, Theory, TheoryInput};')
a = s.index("impl Build<'_> {")
b = s.index('    fn run_node(', a)
s = s[:a] + '''impl<'a> Build<'a> {
    pub(crate) fn run(&self, jobs: usize) -> Result<()> {
        let cancel = &Cancellation::default();
        let mut schedule = Schedule::new(self, jobs)?;
        let (sender, receiver) = mpsc::channel();
        thread::scope(|scope| {
            loop {
                while let Some(work) = schedule.next_work() {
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
            schedule.pipeline.summary();
            schedule.failure.map_or(Ok(()), Err)
        })
    }

    fn work(
        &self,
        work: Work,
        threads: usize,
        pruning: bool,
        cancel: &'a Cancellation,
        sender: &mpsc::Sender<(usize, Report<'a>)>,
    ) -> Report<'a> {
        let index = work.index;
        if let Some(view) = work.view {
            let pipeline = PipelineRun {
                threads,
                pruning,
                view: &view,
                on_outline: &|outline| { sender.send((index, Report::Outline(outline))).ok(); },
            };
            let result = catch_unwind(AssertUnwindSafe(|| {
                self.speculate(index, cancel, &pipeline)
            })).unwrap_or_else(|_| Err(anyhow!("theory build thread panicked")));
            Report::Speculated(result)
        } else {
            Report::Built(catch_unwind(AssertUnwindSafe(|| self.run_node(index, cancel))).unwrap_or_else(|_| Err(anyhow!("theory build thread panicked"))))
        }
    }

    fn speculate(&self, index: usize, cancel: &'a Cancellation, pipeline: &PipelineRun<'_>) -> Result<Theory<'a>> {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        let context = self.context.output_context(node, self.keys);
        let input = self.input(&context);
        Theory::new(self.holbuild, node, &self.speculative_key(index), cancel).speculative(&input, pipeline)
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

    fn commit_attempt(&self, index: usize, stage: &Theory<'_>) -> Result<bool> {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        stage.commit(plan)?;
        let outputs = Outputs::new(self.holbuild, self.toolchain);
        let files = outputs.of(plan, node);
        let metadata = self.context.metadata(node, self.keys, self.options.proof_timeout(node))?;
        outputs.record(&files, node, &self.keys[index], metadata)?;
        Ok(true)
    }

    fn existing(&self, index: usize) -> Option<String> {
        let plan = self.context.plan;
        let node = &plan.nodes[index];
        let theory = node.source.kind == Kind::TheoryScript;
        if self.options.forces(node) || node.policy.always_reexecute || theory && self.options.trace_steps {
            return None;
        }
        let outputs = Outputs::new(self.holbuild, self.toolchain);
        outputs.of(plan, node).metadata().filter(|text| {
            !theory || (timeout_satisfies(self.options.proof_timeout(node), text)
                && self.context.outputs_match(node, text))
        })
    }

    fn up_to_date(&self, index: usize) -> bool {
        self.existing(index).is_some_and(|text| kv::find(&text, "input_key") == Some(&self.keys[index]))
    }

    fn cuts_off(&self, index: usize) -> bool {
        self.existing(index).is_some_and(|text| self.unchanged_inputs(&self.context.plan.nodes[index], &text))
    }

''' + s[b:]
a=s.index('        let existing = files.metadata().filter(')
b=s.index('        if let Some(text)',a)
s=s[:a]+'''        let existing = self.existing(index);
'''+s[b:]
a=s.index('                Theory::new(self.holbuild, node, key, cancel).build(')
b=s.index('            }',a)
s=s[:a]+'''                Theory::new(self.holbuild, node, key, cancel).build(&self.input(&context))?;
'''+s[b:]
engine = (scratch / 'scheduler-engine.rs').read_text()
a=engine.index('struct Work')
engine=engine[a:].replace('self.pending.complete(index, &self.slots);','self.pending.complete(index);')
engine=engine.replace('let ready = self.pending.ready.iter().copied().max_by_key', 'let ready = self.pending.ready.iter().copied()\n            .filter(|&id| matches!(self.slots[id].saved, Saved::Pending)).max_by_key')
engine=engine.replace('self.pending.ready.iter().filter(|&&id| self.rank.depth[id] >= self.rank.depth[index])', 'self.pending.ready.iter().filter(|&&id| matches!(self.slots[id].saved, Saved::Pending)\n            && self.rank.depth[id] >= self.rank.depth[index])')
pos=s.index('struct DependencyQueue')
s=s[:pos]+engine+'\n'+s[pos:]
# The child holds the build cancellation through this run, not the longer lifetime
# of the plan that happens to be borrowed by the same Theory.  The shared borrow
# can be shortened for the worker results in the scoped channel.
s=s.replace("impl<'b, 'a> Schedule<'b, 'a> {", "impl<'b, 'a> Schedule<'b, 'a> {")
s=s.replace("    fn work(\n", "    fn work<'run>(\n",1)
s=s.replace("cancel: &'a Cancellation,\n        sender: &mpsc::Sender<(usize, Report<'a>)>,\n    ) -> Report<'a>", "cancel: &'run Cancellation,\n        sender: &mpsc::Sender<(usize, Report<'run>)>,\n    ) -> Report<'run>\n    where\n        'a: 'run,")
s=s.replace("    fn speculate(&self, index: usize, cancel: &'a Cancellation, pipeline: &PipelineRun<'_>) -> Result<Theory<'a>>", "    fn speculate<'run>(&self, index: usize, cancel: &'run Cancellation, pipeline: &PipelineRun<'_>) -> Result<Theory<'run>>\n    where\n        'a: 'run,")
s=s.replace("struct Schedule<'b, 'a> {", "struct Schedule<'b, 'a, 'run> {").replace("slots: Vec<Slot<'a>>", "slots: Vec<Slot<'run>>")
s=s.replace("impl<'b, 'a> Schedule<'b, 'a>", "impl<'b, 'a, 'run> Schedule<'b, 'a, 'run>")
a=s.index("struct Schedule<'b, 'a, 'run>")
s=s[:a]+s[a:].replace("report: Report<'a>", "report: Report<'run>").replace("result: Result<Theory<'a>>", "result: Result<Theory<'run>>")
p.write_text(s)

p = root / 'cancellation.rs'
s = p.read_text()
a = s.index('    pub(crate) fn stopped(')
s = s[:a] + '''    pub(crate) fn stop_child(&self, path: &Path) {
        let children = self.children.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(child) = children.get(path) {
            child.cancel();
        }
    }

''' + s[a:]
p.write_text(s)

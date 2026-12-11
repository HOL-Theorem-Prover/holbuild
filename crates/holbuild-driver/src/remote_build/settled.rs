use std::collections::BTreeSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;

use anyhow::Result;
use holbuild_core::BatchSubmission;

use crate::command_summary::FleetSummary;
use crate::remote::{BatchOutcome, SubmitOptions};
use crate::scheduler::Build;

use super::RemoteBuild;

pub(super) struct Followed {
    pub(super) batch: BatchOutcome,
    pub(super) settled: BTreeSet<usize>,
}

impl RemoteBuild<'_> {
    pub(super) fn submit_live(
        &self,
        build: &Build<'_>,
        batch: &BatchSubmission,
        include: &BTreeSet<usize>,
        options: &SubmitOptions<'_>,
        summary: &mut FleetSummary,
        record: &mut impl FnMut(),
    ) -> Result<Followed> {
        let stopped = AtomicBool::new(false);
        thread::scope(|scope| {
            let mut settled = None;
            let response = self.coordinator.run_batch(batch, options, summary, || {
                if !options.detach {
                    settled = Some(scope.spawn(|| check(build, include, &stopped)));
                }
                record();
            });
            stopped.store(true, Ordering::Release);
            let settled = settled.map_or_else(BTreeSet::new, |job| {
                job.join().expect("settled check thread panicked")
            });
            Ok(Followed {
                batch: response?,
                settled,
            })
        })
    }
}

fn check(build: &Build<'_>, include: &BTreeSet<usize>, stopped: &AtomicBool) -> BTreeSet<usize> {
    let nodes = &build.context.plan.nodes;
    let mut cone = vec![false; nodes.len()];
    let mut outside = 0;
    let mut passed = BTreeSet::new();
    for (index, node) in nodes.iter().enumerate() {
        let deps = node.dependencies();
        cone[index] = include.contains(&index) || deps.iter().any(|&parent| cone[parent]);
        if cone[index] {
            continue;
        }
        outside += 1;
        if !stopped.load(Ordering::Acquire)
            && deps.iter().all(|parent| passed.contains(parent))
            && build.settled(index)
        {
            passed.insert(index);
        }
    }
    if build.cache.tracing() {
        let count = passed.len();
        eprintln!("holbuild: up to date during the batch: {count} of {outside} nodes outside it");
    }
    passed
}

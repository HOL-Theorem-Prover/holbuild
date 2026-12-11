use std::collections::BTreeSet;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;

use anyhow::Result;
use holbuild_core::{ActionState, BatchSubmission};

use crate::command_summary::FleetSummary;
use crate::remote::{BatchOutcome, SubmitOptions};
use crate::scheduler::Build;

use super::{RemoteBuild, prefetch::Prefetch};

pub(super) struct Followed {
    pub(super) batch: BatchOutcome,
    pub(super) earlier_logs: super::logs::EarlierLogs,
    pub(super) settled: BTreeSet<usize>,
    pub(super) reported: bool,
    pub(super) prior_failure: Option<BatchOutcome>,
}

impl Followed {
    pub(super) fn new(batch: BatchOutcome, settled: BTreeSet<usize>) -> Self {
        Self {
            batch,
            earlier_logs: super::logs::EarlierLogs::default(),
            settled,
            reported: false,
            prior_failure: None,
        }
    }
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
        if options.detach {
            let batch =
                self.coordinator
                    .run_batch(batch, options, summary, record, |_, _, _| {})?;
            return Ok(Followed::new(batch, BTreeSet::new()));
        }
        let stopped = AtomicBool::new(false);
        let (prefetch, work) = Prefetch::channel(self.cache);
        let restore_options = build.options.for_remote_restore(true);
        let prefetch_build = Build {
            options: &restore_options,
            ..*build
        };
        let index: std::collections::BTreeMap<_, _> = build
            .keys
            .iter()
            .enumerate()
            .map(|(index, key)| (key.as_str(), index))
            .collect();
        thread::scope(|scope| {
            let mut settled = None;
            let prefetch = prefetch;
            let work = &work;
            let prefetch_build = &prefetch_build;
            let stopped = &stopped;
            let response = self.coordinator.run_batch(
                batch,
                options,
                summary,
                || {
                    settled = Some(scope.spawn(|| check(build, include, stopped)));
                    let width = self.prefetch_width.min(build.keys.len());
                    build.cache.prefetch_started(width);
                    for _ in 0..width {
                        scope.spawn(move || work.run(prefetch_build, stopped));
                    }
                    for index in 0..build.keys.len() {
                        if self.specs.prefetches(index) && !include.contains(&index) {
                            prefetch.add(index);
                        }
                    }
                    record();
                },
                |action, summary, transport| {
                    if action.state == ActionState::Done
                        && let Some(&index) = index.get(action.input_key.as_str())
                        && self.specs.prefetches(index)
                    {
                        prefetch.add(index);
                    }
                    self.observe_proof_failure(build, action, summary, transport);
                },
            );
            stopped.store(true, Ordering::Release);
            drop(prefetch);
            let settled = settled.map_or_else(BTreeSet::new, |job| {
                job.join().expect("settled check thread panicked")
            });
            Ok(Followed::new(response?, settled))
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

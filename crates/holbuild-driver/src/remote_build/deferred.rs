use std::collections::BTreeSet;

use holbuild_core::{ActionState, BatchState};

use crate::remote::BatchOutcome;
use crate::scheduler::Build;
use crate::theory_specs::SpecExport;

use super::Followed;

#[derive(Default)]
pub(super) struct Settlement {
    pub(super) previous: Option<Followed>,
    pub(super) settled: BTreeSet<usize>,
    pub(super) blocked: BTreeSet<usize>,
    pub(super) reused: BTreeSet<usize>,
    pub(super) resolved: bool,
}

impl Settlement {
    pub(super) fn record(&mut self, followed: Followed, specs: &SpecExport<'_>) {
        self.blocked = failed_cone(specs, &followed.batch);
        self.settled
            .extend(specs.keys.iter().enumerate().filter_map(|(index, key)| {
                (specs.check_only(index)
                    && followed
                        .batch
                        .action(key)
                        .is_some_and(|action| action.state == ActionState::Done))
                .then_some(index)
            }));
        self.settled.extend(&followed.settled);
        self.previous = Some(followed);
    }

    pub(super) fn finish_deferred(
        &mut self,
        build: &Build<'_>,
        specs: &SpecExport<'_>,
        deferred: &BTreeSet<usize>,
    ) {
        let options = build.options.for_remote_restore(true);
        let restore = Build {
            options: &options,
            ..*build
        };
        crate::timing::value("early_cutoff.settle", || {
            restore.settle_cutoff(deferred, &self.blocked, &mut self.settled, |index| {
                specs.check_only(index)
            });
        });
        self.reused = self.settled.intersection(deferred).copied().collect();
        eprintln!(
            "holbuild: remote execution: early cutoff reused {} of {} deferred theories",
            self.reused.len(),
            deferred.len(),
        );
        if let Some(previous) = &mut self.previous {
            previous.settled.extend(&self.settled);
        }
        self.resolved = true;
    }

    pub(super) fn combine(self, mut followed: Followed) -> Followed {
        followed.settled.extend(&self.settled);
        followed.prior_failure = self
            .previous
            .map(|previous| previous.batch)
            .filter(|batch| {
                batch
                    .verdict
                    .as_ref()
                    .is_some_and(|verdict| verdict.state == BatchState::Failed)
            });
        followed
    }
}

pub(super) fn failed_cone(specs: &SpecExport<'_>, batch: &BatchOutcome) -> BTreeSet<usize> {
    let failed = specs
        .keys
        .iter()
        .enumerate()
        .filter_map(|(index, key)| {
            batch
                .action(key)
                .is_some_and(|action| {
                    matches!(
                        action.state,
                        ActionState::Failed | ActionState::Skipped | ActionState::Cancelled
                    )
                })
                .then_some(index)
        })
        .collect();
    specs.dependent_cone(&failed)
}

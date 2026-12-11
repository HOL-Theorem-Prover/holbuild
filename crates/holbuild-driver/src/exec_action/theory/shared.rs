use crate::deps_checkpoint::DepsCheckpoint;
use crate::shared_heap::{Capture, HeapPublication, SharedHeap};
use crate::shared_prefix::SharedPrefix;
use crate::sources::Source;
use crate::theory::TheoryCheckpoint;
use crate::toolchain::Toolchain;

use super::super::inputs::WorkerFiles;
use super::policy::WorkerPolicy;
use super::spec::TheorySpec;

pub(super) struct Run<'a> {
    heap: SharedHeap<'a>,
    checkpoint: Option<DepsCheckpoint>,
    replace: Option<String>,
}

impl<'a> Run<'a> {
    pub(super) fn new(
        plan: &TheorySpec<'a>,
        inputs: &'a WorkerFiles<'_>,
        toolchain: &Toolchain,
        loads: &[String],
        context: &str,
    ) -> Option<Self> {
        let heap = SharedHeap::new(
            inputs.cache,
            inputs.local.root,
            plan.target,
            inputs.root,
            toolchain,
            context,
            loads,
        )
        .inspect_err(|error| eprintln!("holbuild: warning: not sharing heaps: {error:#}"))
        .ok()?;
        Some(Self {
            heap,
            checkpoint: None,
            replace: None,
        })
    }

    pub(super) fn restore(
        &mut self,
        inputs: &WorkerFiles<'_>,
        toolchain: &Toolchain,
        source: &Source,
        context: &str,
        policy: &WorkerPolicy,
    ) -> Option<Capture> {
        let checkpoint = DepsCheckpoint::new(inputs.local.root, source, context);
        let base = toolchain.holdir.join("bin/hol.state");
        self.replace = self
            .heap
            .restore(&checkpoint, &base, inputs.cancel)
            .inspect_err(|error| {
                eprintln!(
                    "holbuild: warning: could not restore the shared deps-loaded heap: {error:#}"
                );
            })
            .ok()
            .flatten();
        let capture = policy
            .checkpoint
            .saves_deps()
            .then(|| Capture::new(&checkpoint, base));
        self.checkpoint = Some(checkpoint);
        capture
    }

    pub(super) fn prefix(
        &self,
        inputs: &WorkerFiles<'_>,
        plan: &TheorySpec<'_>,
    ) -> SharedPrefix<'_> {
        self.heap.prefix(
            inputs.local.root.join("checkpoints"),
            plan.package,
            &plan.source.path,
        )
    }

    pub(super) fn captured(
        &self,
        capture: Option<&Capture>,
        policy: &WorkerPolicy,
    ) -> Option<HeapPublication> {
        let checkpoint = self.checkpoint.as_ref()?;
        if policy.check_only || policy.checkpoint == TheoryCheckpoint::Existing {
            return None;
        }
        self.heap.captured(
            checkpoint,
            capture.and_then(Capture::digest),
            self.replace.clone(),
            policy.checkpoint.saves_deps(),
        )
    }
}

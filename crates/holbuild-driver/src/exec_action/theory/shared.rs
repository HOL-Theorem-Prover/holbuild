use crate::deps_checkpoint::DepsCheckpoint;
use crate::shared_heap::{Capture, HeapLookup, HeapPublication, SharedHeap};
use crate::shared_prefix::{Resident, SharedPrefix};
use crate::shared_restore::RestorePhases;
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
    resident: Option<Resident>,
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
            resident: None,
        })
    }

    pub(super) fn restore(
        &mut self,
        inputs: &WorkerFiles<'_>,
        toolchain: &Toolchain,
        source: &Source,
        context: &str,
        policy: &WorkerPolicy,
        phases: &RestorePhases,
    ) -> Option<Capture> {
        let checkpoint = DepsCheckpoint::new(inputs.local.root, source, context);
        let base = toolchain.holdir.join("bin/hol.state");
        match self.heap.restore(&checkpoint, &base, inputs.cancel, phases) {
            Ok(HeapLookup::Hit(resident)) => self.resident = Some(resident),
            Ok(HeapLookup::Stale(hash)) => self.replace = Some(hash),
            Ok(HeapLookup::Missing) => (),
            Err(error) => eprintln!(
                "holbuild: warning: could not restore the shared deps-loaded heap: {error:#}"
            ),
        }
        let capture = policy
            .checkpoint
            .saves_deps()
            .then(|| Capture::new(&checkpoint, base));
        self.checkpoint = Some(checkpoint);
        capture
    }

    pub(super) fn prefix<'r>(
        &'r self,
        inputs: &WorkerFiles<'_>,
        plan: &TheorySpec<'_>,
        phases: &'r RestorePhases,
    ) -> SharedPrefix<'r> {
        let prefix = self.heap.prefix(
            inputs.local.root.join("checkpoints"),
            plan.package,
            &plan.source.path,
            phases,
        );
        if let Some(resident) = &self.resident {
            prefix.on_heap(resident.clone())
        } else {
            prefix
        }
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
            capture.and_then(Capture::digest).or_else(|| {
                self.resident
                    .as_ref()
                    .map(|resident| resident.blob.digest().to_owned())
            }),
            self.replace.clone(),
            policy.checkpoint.saves_deps(),
        )
    }
}

use std::fs::{self, OpenOptions};
use std::io::Write as _;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, ensure};
use holbuild_core::{ActionFailure, ActionResult, sha256_hex};

use crate::files::{copy_atomic, write_atomic};
use crate::outputs::relocate_dat;
use crate::theory::{Theory, TheoryRequest, WorkerPipeline};
use crate::theory_cache::{TheoryCache, TheoryFiles};
use crate::theory_manifest::TheoryMetadata;

use super::super::{Failure, Options, RUN_LOG};
use super::{TheorySpec, WorkerFiles, WorkerPolicy, evaluate};

pub(super) struct Evaluation<'a> {
    pub(super) theory: &'a Theory<'a>,
    pub(super) request: &'a TheoryRequest<'a>,
    pub(super) inputs: &'a WorkerFiles<'a>,
    pub(super) plan: &'a TheorySpec<'a>,
    pub(super) log: PathBuf,
}

impl<'a> Evaluation<'a> {
    pub(super) fn new(
        theory: &'a Theory<'a>,
        request: &'a TheoryRequest<'a>,
        inputs: &'a WorkerFiles<'a>,
        plan: &'a TheorySpec<'a>,
    ) -> Self {
        Self {
            theory,
            request,
            inputs,
            plan,
            log: inputs.root.join(RUN_LOG),
        }
    }

    pub(super) fn run(
        &self,
        cache: &TheoryCache<'_>,
        policy: &WorkerPolicy,
        options: &Options,
        result: &mut ActionResult,
    ) -> Result<Option<TheoryMetadata>> {
        let holdir = &self.request.toolchain.holdir;
        let enabled = policy.build == super::policy::Build::Pipelined
            && !policy.force
            && !policy.execution.tracing.steps
            && !policy.check_only
            && self.plan.extra_outputs.is_empty()
            && has_text(&holdir.join("src/1/Tactical.sig"), "val TAC_PROOF_in");
        let publish = |stage: &Path, metadata: &TheoryMetadata| {
            self.publish_outline(cache, stage, metadata, options.result.as_deref())
        };
        let pipeline = enabled.then(|| WorkerPipeline {
            pruning: has_text(&holdir.join("src/marker/markerLib.sml"), "susp_uptodate"),
            publish: &publish,
        });
        match evaluate(self, pipeline.as_ref(), result) {
            Err(error) if enabled && fallback(&error) => self.plain(result, &error),
            outcome => outcome,
        }
    }

    fn plain(
        &self,
        result: &mut ActionResult,
        error: &anyhow::Error,
    ) -> Result<Option<TheoryMetadata>> {
        let reason = error.to_string();
        let note = format!("holbuild: pipeline: building plain: {reason}");
        eprintln!("{note}");
        result.phases_ms.insert("fallback".to_owned(), 1);
        if error
            .downcast_ref::<Failure>()
            .and_then(|error| error.memory_cause)
            == Some("poly-out-of-store")
        {
            result.phases_ms.insert("fallbackmemory".to_owned(), 1);
        }
        self.theory.discard();
        let outcome = evaluate(self, None, result);
        if self.log.is_file() {
            let mut log = OpenOptions::new().append(true).open(&self.log)?;
            writeln!(log, "\n{note}")?;
        }
        if outcome.is_ok() {
            result.detail = Some(format!("pipelined attempt failed, built plain: {reason}"));
        }
        outcome
    }

    fn publish_outline(
        &self,
        cache: &TheoryCache<'_>,
        stage: &Path,
        metadata: &TheoryMetadata,
        result: Option<&Path>,
    ) -> Result<()> {
        let logical = self
            .plan
            .target
            .split_once(':')
            .context("unqualified theory")?
            .1;
        let outline = stage.join("holbuild-outline");
        let snapshot = tempfile::tempdir_in(self.inputs.root)?;
        let path = |ext| snapshot.path().join(format!("{logical}.{ext}"));
        ensure!(
            fs::symlink_metadata(&outline)?.is_dir(),
            "could not copy the outline"
        );
        for ext in ["dat", "sig", "sml"] {
            let source = outline.join(format!("{logical}.{ext}"));
            ensure!(
                fs::symlink_metadata(&source)?.is_file(),
                "could not copy the outline"
            );
            copy_atomic(&source, &path(ext))?;
        }
        let dat = stage.join(format!("{logical}.dat"));
        let sml = path("sml");
        let text = relocate_dat(fs::read_to_string(&sml)?, &dat, &path("dat"));
        write_atomic(&sml, &text)?;
        let files = TheoryFiles {
            sig: &path("sig"),
            sml: &sml,
            dat: &path("dat"),
            trace: &path("tr.gz"),
            extra: None,
        };
        let key = sha256_hex(format!("holbuild-outline-v1\n{}\n", self.plan.key).as_bytes());
        cache.publish_worker_outline(
            &key,
            self.plan.target,
            &files,
            metadata,
            self.inputs.cache,
        )?;
        eprintln!("holbuild: pipeline: published the outline");
        if let Some(result) = result {
            let mut marker = result.as_os_str().to_os_string();
            marker.push(".outline");
            write_atomic(Path::new(&marker), "")?;
        }
        Ok(())
    }
}

fn has_text(path: &Path, needle: &str) -> bool {
    fs::read_to_string(path).is_ok_and(|text| text.contains(needle))
}

fn fallback(error: &anyhow::Error) -> bool {
    error.downcast_ref::<Failure>().is_some_and(|failure| {
        matches!(
            failure.kind,
            ActionFailure::Proof | ActionFailure::TacticTimeout | ActionFailure::Script
        ) || failure.memory_cause == Some("poly-out-of-store")
    })
}

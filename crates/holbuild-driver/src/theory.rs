use std::ffi::OsString;
use std::fs;
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, LazyLock};
use std::thread;
use std::time::{Duration, Instant, SystemTime};

use anyhow::{Context, Result, bail};
use holbuild_core::{ChildOutput, ChildSpec, Supervised};

use crate::ahead::{Abandoned, Ahead, AheadWork, PredictionContext};
use crate::analysis::Analysis;
use crate::cancellation::Cancellation;
use crate::deps_checkpoint::DepsCheckpoint;
use crate::diagnostics;
use crate::execution_options::{
    CheckpointMode, ExecutionKind, ExecutionOptions, TacticBudget, real_text,
};
use crate::failure_repl;
use crate::files::{copy_atomic, remove_if_present, remove_tree, write_atomic};
use crate::kv;
use crate::local_heap::{FileStamp, LocalHeap};
use crate::module_store::ModuleStore;
use crate::outline::{Export, Outline, OutlineView, map_loads};
use crate::outputs::{
    TheoryPaths, hol_objs_copy, ordered_generated_loads, ordered_load_names, relocate_dat,
};
use crate::plan::{Node, Plan};
use crate::prelude;
use crate::proof_analysis::ProofAnalysis;
use crate::proof_checkpoints::{ProofCheckpoints, remove_checkpoint, remove_incomplete_residue};
use crate::proof_deferrals::Deferrals;
use crate::proof_script::{ProofScript, ScriptPolicy};
use crate::saved_state::supports_module_heaps;
use crate::shared_heap::Capture;
use crate::shared_prefix::SharedPrefix;
use crate::shared_restore::RestorePhases;
use crate::sources::Source;
use crate::statement_diagnostic;
use crate::status::Mode;
use crate::theory_manifest::TheoryMetadata;
use crate::toolchain::{Toolchain, hol_run_args};
use crate::worker_phases::WorkerPhases;

pub(crate) struct Theory<'a> {
    stage_root: PathBuf,
    stage: PathBuf,
    log: PathBuf,
    holbuild_dir: PathBuf,
    source: &'a Source,
    cancel: &'a Cancellation,
    budget: TacticBudget,
    worker: Option<&'a WorkerChild<'a>>,
    module_store: ModuleStore,
    check_only: bool,
}

pub(crate) struct PipelineRun<'a> {
    pub(crate) plan: &'a Plan<'a>,
    pub(crate) node: &'a Node<'a>,
    pub(crate) threads: usize,
    pub(crate) view: &'a OutlineView,
    pub(crate) ahead: Option<&'a AheadWork<'a>>,
    pub(crate) pruning: bool,
    pub(crate) on_outline: &'a (dyn Fn(Result<Arc<Outline>, String>) + Sync),
}

pub(crate) struct WorkerPipeline<'a> {
    pub(crate) pruning: bool,
    pub(crate) publish: &'a (dyn Fn(&Path, &TheoryMetadata) -> Result<()> + Sync),
}

#[derive(Clone, Copy)]
enum Speculation<'a> {
    Local(&'a PipelineRun<'a>),
    Worker(&'a WorkerPipeline<'a>),
}

impl Speculation<'_> {
    fn settings(self) -> (usize, bool) {
        match self {
            Self::Local(run) => (run.threads, run.pruning),
            Self::Worker(run) => (1, run.pruning),
        }
    }
}

pub(crate) struct WorkerChild<'a> {
    pub(crate) env: Vec<(OsString, OsString)>,
    pub(crate) checkpoint_root: PathBuf,
    pub(crate) capture: Option<Capture>,
    pub(crate) prefix: Option<&'a SharedPrefix<'a>>,
    pub(crate) restore: &'a RestorePhases,
    pub(crate) hydrate: &'a (dyn Fn() -> Result<()> + Sync),
    pub(crate) phases: &'a WorkerPhases,
}

pub(crate) struct TheoryRequest<'a> {
    pub(crate) loads: &'a [String],
    pub(crate) source_name: Option<&'a str>,
    pub(crate) toolchain: &'a Toolchain,
    pub(crate) analysis: &'a Analysis<'a>,
    pub(crate) context: &'a str,
    pub(crate) options: &'a ExecutionOptions,
    pub(crate) instrument: bool,
    pub(crate) checkpoint: TheoryCheckpoint,
    pub(crate) source_load_scope: Option<SourceLoadScope>,
    pub(crate) extra_inputs_key: Option<&'a str>,
    pub(crate) has_extra_outputs: bool,
}

#[derive(Clone, Copy)]
pub(crate) enum SourceLoadScope {
    Target,
    Nontarget,
}

impl SourceLoadScope {
    pub(crate) fn for_local(
        options: &ExecutionOptions,
        node: &Node<'_>,
        check_only: bool,
    ) -> Option<Self> {
        static ENABLED: LazyLock<bool> = LazyLock::new(|| {
            std::env::var_os("HOLBUILD_TIMING_SOURCE_LOADS").as_deref()
                == Some(std::ffi::OsStr::new("1"))
        });
        (*ENABLED).then(|| {
            if options.checkpoint_target(node, check_only) {
                Self::Target
            } else {
                Self::Nontarget
            }
        })
    }

    fn for_launch(self, preload: bool, deps_loaded: bool, pipelined: bool) -> String {
        let scope = if matches!(self, Self::Target) && !pipelined {
            "target"
        } else {
            "nontarget"
        };
        let start = if preload {
            "cold"
        } else if deps_loaded {
            "deps"
        } else {
            "prefix"
        };
        format!("{scope}-{start}")
    }
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum TheoryCheckpoint {
    None,
    Existing,
    SaveDeps,
    SaveTheorems,
    SaveContext,
}

impl TheoryCheckpoint {
    pub(crate) fn for_node(options: &ExecutionOptions, node: &Node<'_>, check_only: bool) -> Self {
        match options.checkpoints {
            _ if !options.includes_package(node)
                || node.source.rules().is_some_and(|rules| rules.impure) =>
            {
                Self::None
            }
            CheckpointMode::Skip => Self::None,
            CheckpointMode::ReadOnly => Self::Existing,
            CheckpointMode::Save if options.checkpoint_target(node, check_only) => {
                Self::SaveContext
            }
            CheckpointMode::Save => Self::SaveTheorems,
        }
    }

    fn saves(self) -> bool {
        matches!(self, Self::SaveTheorems | Self::SaveContext)
    }

    pub(crate) fn saves_deps(self) -> bool {
        matches!(self, Self::SaveDeps | Self::SaveContext)
    }
}

struct TheoryRun<'a> {
    loads: &'a [String],
    toolchain: &'a Toolchain,
    options: &'a ExecutionOptions,
    pipeline: Option<Speculation<'a>>,
    source_name: String,
    toolchain_source_name: Option<&'a str>,
    source_text: String,
    checkpoint: DepsCheckpoint,
    base_state: PathBuf,
    timeout_marker: PathBuf,
    extra_inputs_key: Option<&'a str>,
    has_extra_outputs: bool,
    checkpoint_mode: TheoryCheckpoint,
    source_load_scope: Option<SourceLoadScope>,
}

impl<'a> Theory<'a> {
    pub(crate) fn new(
        holbuild_dir: &Path,
        source: &'a Source,
        key: &str,
        cancel: &'a Cancellation,
        budget: TacticBudget,
        module_store: ModuleStore,
        check_only: bool,
    ) -> Self {
        let stage_root = holbuild_dir.join("stage").join(key);
        let relative = source.relative_dir();
        let stage = if relative.is_empty() {
            stage_root.clone()
        } else {
            stage_root.join(relative)
        };
        let log = build_log(holbuild_dir, source);
        Self {
            stage_root,
            stage,
            log,
            holbuild_dir: holbuild_dir.to_owned(),
            source,
            cancel,
            budget,
            worker: None,
            module_store,
            check_only,
        }
    }

    pub(crate) fn on_worker(mut self, worker: &'a WorkerChild<'a>, log: &Path) -> Self {
        self.worker = Some(worker);
        log.clone_into(&mut self.log);
        self
    }

    pub(crate) fn stage_root(&self) -> &Path {
        &self.stage_root
    }

    pub(crate) fn peak_rss_mb(&self) -> Option<u64> {
        let report = fs::read_to_string(self.stage.join("holbuild-peak-rss.txt")).ok()?;
        let fields: Vec<_> = report.split_whitespace().collect();
        if let ["VmHWM:", kb, "kB"] = fields.as_slice() {
            return kb.parse::<u64>().ok().map(|kb| kb / 1024);
        }
        None
    }

    pub(crate) fn build(
        &self,
        plan: &Plan<'_>,
        node: &Node<'_>,
        request: &TheoryRequest<'_>,
        heap: Option<&LocalHeap>,
    ) -> Result<Option<TheoryMetadata>> {
        self.execute(request, None, heap, |root| self.install_inputs(node, root))?;
        if self.check_only {
            self.success_log(request.options, request.instrument)?;
            self.cancel.check()?;
            self.cleanup(request.options, &self.log)?;
            Ok(None)
        } else {
            self.commit(plan, node, request.options).map(Some)
        }
    }

    pub(crate) fn evaluate(
        &self,
        request: &TheoryRequest<'_>,
        pipeline: Option<&WorkerPipeline<'_>>,
        install_inputs: impl FnOnce(&Path) -> Result<()>,
    ) -> Result<Option<TheoryMetadata>> {
        self.execute(
            request,
            pipeline.map(Speculation::Worker),
            None,
            install_inputs,
        )?;
        if pipeline.is_some() && !self.stage.join("holbuild-outline/finalized").is_file() {
            return Err(diagnostics::Failure {
                detail: "the pipelined build ended before its deferred proofs were finalized"
                    .to_owned(),
                child_signal: false,
                retained_log: None,
            }
            .into());
        }
        if self.check_only {
            return Ok(None);
        }
        self.export_metadata().map(Some)
    }

    pub(crate) fn speculative(
        mut self,
        request: &TheoryRequest<'_>,
        pipeline: &PipelineRun<'_>,
    ) -> Result<Self> {
        self.log = self.stage_root.join("attempt.log");
        let result = self.execute(request, Some(Speculation::Local(pipeline)), None, |root| {
            self.install_inputs(pipeline.node, root)
        });
        if result.is_err() {
            self.discard();
        }
        result?;
        if !self.stage.join("holbuild-outline/finalized").is_file() {
            self.discard();
            bail!(
                "{}: the pipelined build ended before its deferred proofs were finalized",
                self.source.logical
            );
        }
        Ok(self)
    }

    fn install_inputs(&self, node: &Node<'_>, root: &Path) -> Result<()> {
        for input in &node.staged_inputs {
            if let Some(relative) = &input.relative {
                copy_atomic(&input.from, &root.join(relative))?;
            }
        }
        for output in &node.extra_outputs {
            let staged = self.stage.join(output);
            fs::create_dir_all(staged.parent().expect("a staged output has a parent"))?;
        }
        Ok(())
    }

    fn execute(
        &self,
        request: &TheoryRequest<'_>,
        pipeline: Option<Speculation<'_>>,
        heap: Option<&LocalHeap>,
        install_inputs: impl FnOnce(&Path) -> Result<()>,
    ) -> Result<()> {
        let source = self.source;
        let TheoryRequest {
            loads,
            source_name,
            toolchain,
            analysis,
            context,
            options,
            instrument,
            checkpoint,
            source_load_scope,
            extra_inputs_key,
            has_extra_outputs,
        } = *request;
        let base_state = toolchain.holdir.join("bin/hol.state");
        self.prepare(
            &base_state,
            pipeline.map(|run| run.settings().0),
            source_load_scope.is_some(),
            install_inputs,
        )?;
        let source_text = fs::read_to_string(&source.path)?;
        write_atomic(
            &self.stage.join(source.path.file_name().unwrap_or_default()),
            &source_text,
        )?;
        let run = TheoryRun {
            loads,
            toolchain,
            options,
            pipeline,
            extra_inputs_key,
            has_extra_outputs,
            source_load_scope,
            checkpoint_mode: if pipeline.is_some() {
                TheoryCheckpoint::None
            } else {
                checkpoint
            },
            source_name: source_name.map_or_else(
                || format!("$({})/{}", source.package.name, source.relative_path),
                str::to_owned,
            ),
            toolchain_source_name: source_name,
            source_text,
            checkpoint: DepsCheckpoint::new(self.checkpoint_root(), source, context),
            base_state,
            timeout_marker: self.stage.join("holbuild-tactic-timeout.txt"),
        };
        let mut scan = instrument
            .then(|| self.proof_analysis(analysis, &run.source_text))
            .transpose()?;
        let placed = heap.and_then(|heap| {
            heap.restore(&run.checkpoint, &run.base_state).inspect_err(|error| {
                eprintln!("holbuild: warning: could not restore a deps heap from the host store: {error:#}");
            }).ok().flatten()
        });
        let prior = heap.and_then(|_| FileStamp::read(&run.checkpoint.path));
        let status = self.run_proofs(&run, scan.as_ref(), analysis, context);
        if let Some(heap) = heap
            && let Err(error) = heap.publish(&run.checkpoint, &run.base_state, prior, placed)
        {
            eprintln!("holbuild: warning: could not add a deps heap to the host store: {error:#}");
        }
        let status = status?;
        if status != 0 {
            if scan.is_none()
                && fs::read_to_string(&self.log)
                    .is_ok_and(|log| statement_diagnostic::has_terminal_marker(&log))
            {
                scan = ProofAnalysis::scan(analysis, &source.path, self.cancel).ok();
            }
            let failure = self.failure(&run, scan.as_ref(), status)?;
            if pipeline.is_none() && options.mode == Mode::Json {
                self.cleanup(options, &self.log)?;
            }
            return Err(failure.into());
        }
        Ok(())
    }

    pub(crate) fn commit(
        &self,
        plan: &Plan<'_>,
        node: &Node<'_>,
        options: &ExecutionOptions,
    ) -> Result<TheoryMetadata> {
        self.success_log(options, options.proof_enabled(node))?;
        self.cancel.check()?;
        crate::extra_outputs::Registry::new(&self.holbuild_dir, self.source)
            .install(node, &self.stage)?;
        let metadata = self.export_metadata()?;
        self.install(plan, node, &metadata, options.tracing.theories)?;
        let log = build_log(&self.holbuild_dir, self.source);
        if self.log != log {
            copy_atomic(&self.log, &log)?;
        }
        drop(fs::remove_file(
            log.with_file_name("instrumented-failure.log"),
        ));
        self.cleanup(options, &log)?;
        Ok(metadata)
    }

    fn success_log(&self, options: &ExecutionOptions, instrument: bool) -> Result<()> {
        if std::env::var("HOLBUILD_ECHO_CHILD_LOGS").as_deref() == Ok("1") {
            io::stdout().write_all(&fs::read(&self.log)?)?;
        }
        if options.tracing.steps && instrument {
            let trace_log = self.log.with_file_name("proof-trace.log");
            fs::copy(&self.log, &trace_log)?;
            println!("proof step trace log: {}", trace_log.display());
        }
        Ok(())
    }

    fn cleanup(&self, options: &ExecutionOptions, log: &Path) -> Result<()> {
        remove_tree(&self.stage_root)?;
        if options.mode == Mode::Json && !options.retain_debug_artifacts {
            remove_if_present(log)?;
            remove_if_present(&log.with_file_name("instrumented-failure.log"))?;
            for dir in log.ancestors().skip(1).take(4) {
                if fs::remove_dir(dir).is_err() {
                    break;
                }
            }
        }
        Ok(())
    }

    pub(crate) fn discard(&self) {
        drop(fs::remove_dir_all(&self.stage_root));
    }

    pub(crate) fn withheld_reason(&self) -> Option<String> {
        fs::read_to_string(self.stage.join("holbuild-outline/withheld"))
            .ok()
            .map(|text| text.trim().to_owned())
    }

    pub(crate) fn finalized(&self, plan: &Plan<'_>) -> Result<Export> {
        Ok(Export {
            sig: self.staged("sig"),
            sml: self.staged("sml"),
            dat: self.staged("dat"),
            loads: generated_loads(plan, &self.export_metadata()?)?,
        })
    }

    fn publish_outline(
        &self,
        pipeline: &PipelineRun<'_>,
        view: &OutlineView,
    ) -> Result<Arc<Outline>> {
        let published = self.stage.join("holbuild-outline");
        let logical = &self.source.logical;
        let installed = TheoryPaths::new(pipeline.node);
        let emitted = Export {
            sig: published.join(format!("{logical}.sig")),
            sml: published.join(format!("{logical}.sml")),
            dat: published.join(format!("{logical}.dat")),
            loads: generated_loads(pipeline.plan, &self.export_metadata()?)?,
        };
        let outline = Outline::publish(
            &self.holbuild_dir.join("outline"),
            logical,
            &installed,
            &self.stage,
            emitted,
            view,
        )?;
        Ok(Arc::new(outline))
    }

    fn run_proofs(
        &self,
        run: &TheoryRun<'_>,
        scan: Option<&ProofAnalysis>,
        analysis: &Analysis<'_>,
        context: &str,
    ) -> Result<i32> {
        if let Some(scan) = scan {
            let source = self.source;
            let checkpoints = ProofCheckpoints::new(
                self.checkpoint_root(),
                source,
                context,
                run.extra_inputs_key,
                run.toolchain_source_name,
                self.budget.step,
            )?;
            let staged = fs::read_to_string(
                run.toolchain
                    .holdir
                    .join("src/num/termination/TotalDefn.sig"),
            )
            .is_ok_and(|text| text.contains("val complete_definition"));
            let script = ProofScript::new(
                &run.source_text,
                &run.source_name,
                scan,
                &checkpoints,
                staged,
            );
            let prefix = self.worker.and_then(|worker| {
                if run.pipeline.is_some() {
                    None
                } else {
                    worker.prefix
                }
            });
            if let Some(prefix) = prefix.filter(|_| !run.has_extra_outputs)
                && let Err(error) = prefix.restore(&script, &run.base_state)
            {
                eprintln!("holbuild: warning: could not restore shared checkpoint: {error:#}");
            }
            if run.checkpoint_mode.saves() {
                script.prepare_for_save()?;
            }
            let deferrals = run.pipeline.map(|pipeline| {
                let proofs: Vec<_> = scan.proofs.iter().map(|step| &step.declaration).collect();
                Deferrals::new(&run.source_text, &proofs, pipeline.settings().1)
            });
            let status = self.run_selected(run, Some(&script), deferrals.as_ref());
            if run.checkpoint_mode.saves() {
                let succeeded = status.as_ref().is_ok_and(|status| *status == 0);
                if let Some(prefix) =
                    prefix.filter(|_| !succeeded || run.checkpoint_mode.saves_deps())
                {
                    let saved = self
                        .worker
                        .and_then(|worker| worker.capture.as_ref())
                        .and_then(Capture::resident);
                    prefix.capture(&script, &run.base_state, saved.as_ref());
                }
                if succeeded {
                    script.clear_failed_prefixes()?;
                }
            }
            status
        } else if let Some(pipeline) = run.pipeline {
            let proofs = ProofAnalysis::boundaries(analysis, &self.source.path, self.cancel)?;
            let definitions = Deferrals::new(
                &run.source_text,
                &proofs.iter().collect::<Vec<_>>(),
                pipeline.settings().1,
            );
            let rewritten = definitions.splice(&run.source_text, &proofs);
            let text = prelude::script_source(&run.source_name, &rewritten);
            write_atomic(&self.stage.join(".hol/holbuild-script.sml"), &text)?;
            self.run_fresh(run)
        } else {
            self.run_selected(run, None, None)
        }
    }

    fn run_selected(
        &self,
        run: &TheoryRun<'_>,
        script: Option<&ProofScript<'_>>,
        deferrals: Option<&Deferrals>,
    ) -> Result<i32> {
        let resume = run.checkpoint_mode != TheoryCheckpoint::None;
        let policy = ScriptPolicy {
            options: run.options,
            budget: self.budget,
            save: run.checkpoint_mode.saves(),
            contexts: run.checkpoint_mode == TheoryCheckpoint::SaveContext,
            share: false,
            deferrals,
            timeout_marker: &run.timeout_marker,
        };
        if resume {
            if run.checkpoint_mode.saves() {
                remove_incomplete_residue(&run.checkpoint.path)?;
                if let Some(script) = script {
                    script.remove_incomplete_residue()?;
                }
            }
            if let Some((loaded, status)) = self.resume(run, script, &policy)? {
                return self.finish_run(run, script, Some(&loaded), status);
            }
            if run.checkpoint_mode.saves() {
                run.checkpoint.remove_descendants()?;
                if let Some(script) = script {
                    script.prepare_for_save()?;
                }
            }
        }
        let policy = ScriptPolicy {
            share: run.checkpoint_mode.saves()
                && (run.checkpoint_mode != TheoryCheckpoint::SaveContext),
            ..policy
        };
        if let Some(worker) = self.worker {
            worker.restore.resumed_at(None);
        }
        self.write_script(script, &policy, &run.source_name, &run.source_text, 0)?;
        let status = self.run_fresh(run)?;
        self.finish_run(run, script, None, status)
    }

    fn finish_run(
        &self,
        run: &TheoryRun<'_>,
        script: Option<&ProofScript<'_>>,
        loaded: Option<&Path>,
        status: i32,
    ) -> Result<i32> {
        if status != 0 && run.options.kind == ExecutionKind::ReplOnFailure {
            let bytes = fs::read(&self.log)?;
            let termination = failure_repl::termination_heap(&run.timeout_marker);
            let proof = script.and_then(|script| {
                script.failure_repl(&String::from_utf8_lossy(&bytes), &termination)
            });
            failure_repl::open(
                run.toolchain,
                run.options,
                proof,
                &run.checkpoint,
                &self.stage,
                loaded,
            )?;
        }
        Ok(status)
    }

    fn resume(
        &self,
        run: &TheoryRun<'_>,
        script: Option<&ProofScript<'_>>,
        policy: &ScriptPolicy<'_>,
    ) -> Result<Option<(PathBuf, i32)>> {
        let action = if run.checkpoint_mode.saves() {
            "discarding"
        } else {
            "not resuming from"
        };
        if run.checkpoint.marked() && !run.checkpoint.replayable(&run.base_state) {
            let path = &run.checkpoint.path;
            eprintln!(
                "holbuild: warning: {action} invalid checkpoint after HOL state load failure: {}",
                path.display()
            );
            if run.checkpoint_mode.saves() {
                remove_checkpoint(path)?;
                run.checkpoint.remove_descendants()?;
            }
        }
        loop {
            let deps = (run.checkpoint.marked() && run.checkpoint.replayable(&run.base_state))
                .then_some(run.checkpoint.path.as_path());
            let Some((path, status)) = self.try_replay(run, script, deps, policy)? else {
                break;
            };
            if status == 0 {
                return Ok(Some((path, status)));
            }
            let failed_prefix = path
                .parent()
                .and_then(Path::file_name)
                .is_some_and(|name| name == ".failed");
            let Some(failure) = self.checkpoint_load_failure(failed_prefix)? else {
                return Ok(Some((path, status)));
            };
            if run.checkpoint_mode.saves() {
                remove_checkpoint(&path)?;
                if !failed_prefix {
                    run.checkpoint.remove_descendants()?;
                }
                if let Some(script) = script {
                    script.prepare_for_save()?;
                }
            }
            eprintln!("holbuild: warning: {action} {failure}: {}", path.display());
            if !run.checkpoint_mode.saves() {
                break;
            }
        }
        Ok(None)
    }

    fn try_replay(
        &self,
        run: &TheoryRun<'_>,
        script: Option<&ProofScript<'_>>,
        deps: Option<&Path>,
        policy: &ScriptPolicy<'_>,
    ) -> Result<Option<(PathBuf, i32)>> {
        let source = self.source;
        if let Some(worker) = self.worker {
            worker.restore.resumed_at(None);
        }
        if let Some(script) =
            script.filter(|_| !run.options.tracing.steps && !run.has_extra_outputs)
        {
            let contexts = deps.map_or_else(Vec::new, |_| script.context_replays());
            let context = contexts.last();
            let failed = script
                .failed_replays()
                .into_iter()
                .next_back()
                .filter(|failed| {
                    context.is_none_or(|context| failed.boundary() >= context.boundary)
                });
            if let Some(failed) = failed {
                if let Some(worker) = self.worker {
                    worker.restore.resumed_prefix(
                        failed.boundary(),
                        failed.leaves,
                        failed.first_changed_byte(),
                    );
                }
                let policy = ScriptPolicy {
                    contexts: policy.contexts && deps.is_some(),
                    ..*policy
                };
                let text = script.render_failed(&policy, &failed)?;
                write_atomic(&self.stage.join(".hol/holbuild-script.sml"), &text)?;
                run.options.mode.resume(format_args!(
                    "resuming {}\n  from: failed-prefix checkpoint in {}\n  restoring proof-ir prefix with {} successful leaf steps\n",
                    source.logical,
                    failed.label(),
                    failed.leaves
                ))?;
                return self.run_replay(run, failed.path());
            }
            if let Some(context) = context {
                if let Some(worker) = self.worker {
                    worker.restore.resumed_at(Some(context.boundary));
                }
                self.write_script(
                    Some(script),
                    policy,
                    &run.source_name,
                    &run.source_text,
                    context.boundary,
                )?;
                let position = script.location_text(&source.path, context.boundary);
                run.options.mode.resume(format_args!(
                    "resuming {}\n  from: {} checkpoint after {}\n  continuing at: {position}\n",
                    source.logical,
                    context.kind.resume_label(),
                    context.label
                ))?;
                return self.run_replay(run, context.path);
            }
        }
        let Some(deps) = deps else { return Ok(None) };
        self.write_script(script, policy, &run.source_name, &run.source_text, 0)?;
        run.options.mode.resume(format_args!(
            "resuming {}\n  from: deps-loaded checkpoint\n",
            source.logical
        ))?;
        self.run_replay(run, deps)
    }

    fn run_replay(&self, run: &TheoryRun<'_>, path: &Path) -> Result<Option<(PathBuf, i32)>> {
        let code = self.run(run, path, false, None)?;
        Ok(Some((path.to_owned(), code)))
    }

    fn prepare(
        &self,
        base: &Path,
        proof_threads: Option<usize>,
        time_source_loads: bool,
        install_inputs: impl FnOnce(&Path) -> Result<()>,
    ) -> Result<()> {
        remove_tree(&self.stage_root)?;
        let mut child_policy = prelude::child_policy(&self.stage);
        if proof_threads.is_none() {
            child_policy.push_str(&self.module_store.child_policy(base));
        }
        if time_source_loads {
            child_policy.push('\n');
            child_policy.push_str(&prelude::if_structure_has(
                "HolbuildRuntime",
                &["timing_source_loads"],
                "val _ = HolbuildRuntime.timing_source_loads ();",
            ));
        }
        let source = self.source;
        let basename = source
            .path
            .file_name()
            .unwrap_or_default()
            .to_string_lossy();
        let files = [
            ("holbuild-child-policy.sml", child_policy),
            (
                "holbuild-script-start.sml",
                prelude::script_start(&basename),
            ),
            (
                "holbuild-export-theory.sml",
                prelude::export(
                    &self.stage,
                    &self.staged("sig"),
                    proof_threads,
                    self.check_only,
                ),
            ),
        ];
        fs::create_dir_all(self.stage.join(".hol/objs"))?;
        install_inputs(&self.stage_root)?;
        copy_atomic(&source.path, &self.stage.join(basename.as_ref()))?;
        for (name, text) in files {
            write_atomic(&self.stage.join(name), &text)?;
        }
        Ok(())
    }

    fn checkpoint_root(&self) -> &Path {
        self.worker
            .map_or(&self.holbuild_dir, |worker| &worker.checkpoint_root)
    }

    fn run_fresh(&self, run: &TheoryRun<'_>) -> Result<i32> {
        if let Some(worker) = self.worker {
            (worker.hydrate)()?;
        }
        let checkpoint = if run.checkpoint_mode.saves_deps() {
            Some([
                run.checkpoint.path.display().to_string(),
                run.checkpoint.prepare_for_save()?.to_owned(),
            ])
        } else {
            None
        };
        let ahead = run
            .pipeline
            .and_then(|pipeline| match pipeline {
                Speculation::Local(pipeline) => pipeline.ahead.map(|work| {
                    Ahead::new(work, pipeline.plan, &self.holbuild_dir.join("outline"))
                }),
                Speculation::Worker(_) => None,
            })
            .transpose()?;
        let capture = if run.pipeline.is_some() {
            None
        } else {
            self.worker.and_then(|worker| worker.capture.as_ref())
        };
        let modules = capture.is_none()
            && (run.checkpoint_mode == TheoryCheckpoint::SaveContext || ahead.is_some())
            && supports_module_heaps(&run.base_state)?;
        let mut loads = run.loads.to_vec();
        if let Some(Speculation::Local(pipeline)) = run.pipeline {
            loads = match &ahead {
                Some(ahead) => ahead.loads(pipeline.view, loads),
                None => map_loads(pipeline.view, loads),
            };
        }
        let mut text = prelude::preload(
            &loads,
            checkpoint.as_ref(),
            modules,
            run.pipeline.is_some(),
            ahead.as_ref().map(Ahead::dir),
            run.options.preload == crate::execution_options::PreloadMode::Promote
                && run.checkpoint_mode == TheoryCheckpoint::None,
        );
        if let Some(capture) = capture {
            text.push_str(&capture.script());
        }
        write_atomic(&self.stage.join("holbuild-preload.sml"), &text)?;
        let run_child = || self.run(run, &run.base_state, true, ahead.as_ref());
        if let Some(capture) = capture {
            capture.run(self.cancel, run_child)
        } else {
            run_child()
        }
    }

    fn proof_analysis(&self, analysis: &Analysis<'_>, text: &str) -> Result<ProofAnalysis> {
        let logical = &self.source.logical;
        let started = self.worker.map(|_| Instant::now());
        let analysed = ProofAnalysis::scan(analysis, &self.source.path, self.cancel);
        if let Some((worker, started)) = self.worker.zip(started) {
            worker.phases.analysed(started.elapsed());
        }
        let mut result = match analysed {
            Ok(scan) => scan,
            Err(error) => {
                self.cancel.check()?;
                if let Some(seconds) = self.budget.step {
                    bail!(
                        "cannot enforce requested tactic timeout of {}s while building {logical} because theorem instrumentation is unavailable\n{error}",
                        real_text(seconds)
                    );
                }
                eprintln!(
                    "holbuild: warning: could not safely instrument theorem boundaries for {logical}; \
                    building without proof steps/checkpoints for this theory\n{error}"
                );
                return Ok(ProofAnalysis::default());
            }
        };
        if let Some(error) = &mut result.termination_error {
            diagnostics::annotate_analysed_error(&self.source.path, text, error);
            eprintln!(
                "holbuild: warning: could not safely instrument termination diagnostics for {logical}; \
                building without termination goal diagnostics for this theory\n{error}"
            );
            result.terminations.clear();
        }
        for error in &mut result.errors {
            diagnostics::annotate_analysed_error(&self.source.path, text, error);
        }
        if !result.errors.is_empty() {
            eprintln!(
                "holbuild: warning: HOL source parser recovered while instrumenting theorem boundaries for {logical}; \
                using recovered theorem boundaries\n{}",
                result.errors.join("\n")
            );
        }
        Ok(result)
    }

    fn write_script(
        &self,
        script: Option<&ProofScript<'_>>,
        policy: &ScriptPolicy<'_>,
        source_name: &str,
        source_text: &str,
        boundary: usize,
    ) -> io::Result<()> {
        let text = script.map_or_else(
            || prelude::script_source(source_name, source_text),
            |script| script.render(policy, boundary),
        );
        write_atomic(&self.stage.join(".hol/holbuild-script.sml"), &text)
    }

    fn checkpoint_load_failure(&self, failed_prefix: bool) -> io::Result<Option<&'static str>> {
        let contents = fs::read(&self.log)?;
        let log = String::from_utf8_lossy(&contents);
        let load_failed = [
            "Couldn't load HOL base-state",
            "selected HOL base-state checkpoint is missing",
            "Structure (HolbuildRuntime) has not been declared",
            "Required module missing or changed",
        ]
        .iter()
        .any(|marker| log.contains(marker));
        if load_failed {
            return Ok(Some("invalid checkpoint after HOL state load failure"));
        }
        let resume_failed = failed_prefix
            && (log.is_empty()
                || [
                    "failed-prefix checkpoint cannot rewind",
                    "failed-prefix checkpoint history does not match metadata",
                    "failed-prefix proof path is not present in current proof-ir plan",
                    "invalid proof-ir failed-prefix metadata",
                    "termination checkpoint cannot complete in native scope",
                    "proof-ir dynamic replay mismatch",
                ]
                .iter()
                .any(|marker| log.contains(marker)));
        Ok(resume_failed.then_some("failed-prefix checkpoint after failed resume"))
    }

    fn run(
        &self,
        run: &TheoryRun<'_>,
        state: &Path,
        preload: bool,
        ahead: Option<&Ahead<'_>>,
    ) -> Result<i32> {
        let options = run.options;
        let mut args = hol_run_args(state, options.max_heap);
        args.push("holbuild-child-policy.sml".into());
        if preload {
            args.push("holbuild-preload.sml".into());
        }
        args.extend([
            "holbuild-script-start.sml".into(),
            "holbuild-export-theory.sml".into(),
        ]);
        let staged_log = self.stage.join("holbuild-build.log");
        if options.kind == ExecutionKind::ReplOnFailure {
            remove_checkpoint(&self.stage.join("holbuild-termination-repl.save"))?;
        }
        fs::create_dir_all(self.log.parent().unwrap_or(Path::new(".")))?;
        let admission_started = Instant::now();
        let reservation = options
            .cooperation
            .as_ref()
            .map(|cooperation| {
                cooperation.reserve_until(
                    || self.cancel.stopped(),
                    |detail| options.mode.waiting_for_memory(Some(self.source), detail),
                )
            })
            .transpose()?;
        if let Some(worker) = self.worker
            && reservation.is_some()
        {
            worker.phases.admitted(admission_started.elapsed());
        }
        self.cancel.check()?;
        let mut spec = ChildSpec {
            program: run.toolchain.holdir.join("bin/hol").into_os_string(),
            args,
            env: options.environment.child_variables(),
            dir: self.stage.clone(),
            output: ChildOutput::File(staged_log.clone()),
            oom_score: Some(if ahead.is_some() { 700 } else { 200 }),
            mutation_lease: None,
        };
        if let Some(scope) = run.source_load_scope {
            spec.env.extend([
                ("HOLBUILD_TIMING_SOURCE_LOADS".into(), "1".into()),
                (
                    "HOLBUILD_SOURCE_LOAD_CONTEXT".into(),
                    scope
                        .for_launch(
                            preload,
                            state == run.checkpoint.path,
                            run.pipeline.is_some(),
                        )
                        .into(),
                ),
            ]);
        }
        let started = self.worker.map(|_| SystemTime::now());
        let (child, guard) = self.cancel.launch(&self.stage_root, || {
            if let Some(worker) = self.worker {
                spec.env.extend(worker.env.iter().cloned());
                Supervised::spawn_isolated(&spec, reservation.as_ref())
            } else {
                Supervised::spawn_with_reservation(&spec, reservation.as_ref())
            }
        })?;
        drop(reservation);
        let status = crate::timing::detail("build.exec.node.child_run", || match run.pipeline {
            Some(Speculation::Local(pipeline)) => self.watch_pipeline(run, pipeline, ahead, child),
            Some(Speculation::Worker(pipeline)) => self.watch_worker_outline(pipeline, child),
            None => Ok(child.wait()?),
        });
        if let Some((worker, started)) = self.worker.zip(started) {
            worker.phases.child(&staged_log, started);
        }
        let status = status?.code;
        drop(guard);
        copy_atomic(&staged_log, &self.log)?;
        Ok(status)
    }

    fn watch_pipeline(
        &self,
        run: &TheoryRun<'_>,
        pipeline: &PipelineRun<'_>,
        ahead: Option<&Ahead<'_>>,
        child: Supervised,
    ) -> Result<holbuild_core::Finished> {
        let finished = AtomicBool::new(false);
        let cancel = child.canceller();
        thread::scope(|scope| {
            let observer = scope.spawn(|| {
                let mut view = pipeline.view.clone();
                if let Some(ahead) = ahead {
                    let context = PredictionContext {
                        plan: pipeline.plan,
                        stage: &self.stage,
                        holdir: &run.toolchain.holdir,
                    };
                    if let Err(error) = ahead.release(&context, &mut view, &finished) {
                        cancel.cancel();
                        return Err(error
                            .downcast::<Abandoned>()
                            .unwrap_or_else(|e| Abandoned(format!("{e:#}"))));
                    }
                }
                self.wait_for_outline(pipeline, &view, &finished);
                Ok(())
            });
            let status = child.wait();
            finished.store(true, Ordering::Release);
            observer
                .join()
                .map_err(|_| io::Error::other("outline watcher panicked"))??;
            Ok(status?)
        })
    }

    fn wait_for_outline(
        &self,
        pipeline: &PipelineRun<'_>,
        view: &OutlineView,
        finished: &AtomicBool,
    ) {
        if self.outline_ready(finished) {
            let result = self
                .publish_outline(pipeline, view)
                .map_err(|error| error.to_string());
            (pipeline.on_outline)(result);
        }
    }

    fn watch_worker_outline(
        &self,
        pipeline: &WorkerPipeline<'_>,
        child: Supervised,
    ) -> Result<holbuild_core::Finished> {
        let finished = AtomicBool::new(false);
        thread::scope(|scope| {
            let observer = scope.spawn(|| {
                if self.outline_ready(&finished)
                    && let Err(error) = self
                        .export_metadata()
                        .and_then(|metadata| (pipeline.publish)(&self.stage, &metadata))
                {
                    eprintln!("holbuild: warning: not publishing the outline: {error:#}");
                }
            });
            let status = child.wait();
            finished.store(true, Ordering::Release);
            observer
                .join()
                .map_err(|_| io::Error::other("outline watcher panicked"))?;
            Ok(status?)
        })
    }

    fn outline_ready(&self, finished: &AtomicBool) -> bool {
        let marker = self.stage.join("holbuild-outline/ready");
        while !finished.load(Ordering::Acquire) && !marker.is_file() {
            thread::sleep(Duration::from_millis(30));
        }
        marker.is_file()
    }

    fn failure(
        &self,
        run: &TheoryRun<'_>,
        scan: Option<&ProofAnalysis>,
        code: i32,
    ) -> Result<diagnostics::Failure> {
        let retain_log = self.worker.is_none()
            && (run.options.mode != Mode::Json || run.options.retain_debug_artifacts);
        let log = self.log.with_file_name("instrumented-failure.log");
        let contents = fs::read(&self.log)?;
        let text = String::from_utf8_lossy(&contents);
        let timeout = fs::read_to_string(&run.timeout_marker).ok();
        let child_log =
            (self.worker.is_none() && run.options.mode != Mode::Json).then_some(self.log.as_path());
        let failure = diagnostics::FailureReport {
            source: self.source,
            source_text: &run.source_text,
            source_name: &run.source_name,
            path: &log,
            retain_log,
            log: &text,
            timeout: timeout.as_deref(),
            scan,
            trace_steps: run.options.tracing.steps,
            code,
        }
        .render(child_log);
        if failure.retained_log.as_deref() == Some(log.as_path()) {
            copy_atomic(&self.log, &log)?;
        }
        Ok(failure)
    }

    pub(crate) fn staged(&self, suffix: &str) -> PathBuf {
        self.stage
            .join(".hol/objs")
            .join(format!("{}.{suffix}", self.source.logical))
    }

    fn install(
        &self,
        plan: &Plan<'_>,
        node: &Node<'_>,
        metadata: &TheoryMetadata,
        traces: bool,
    ) -> Result<()> {
        let paths = TheoryPaths::new(node);
        if traces {
            let trace = self.staged("tr.gz");
            if !trace.is_file() {
                bail!(
                    "tracing kernel did not produce expected proof trace: {}",
                    trace.display()
                );
            }
            copy_atomic(&trace, &paths.trace)?;
        }
        copy_atomic(&self.staged("dat"), &paths.dat)?;
        copy_atomic(&self.staged("sig"), &paths.sig)?;
        self.install_sml(&paths.sml, &paths.dat)?;
        let files = crate::theory_cache::TheoryFiles {
            dat: &paths.dat,
            sig: &paths.sig,
            sml: &paths.sml,
            trace: &paths.trace,
            extra: None,
        };
        files.mirror()?;
        install_load_objects(plan, node, &paths, metadata)
    }

    pub(crate) fn install_sml(&self, sml: &Path, dat: &Path) -> Result<()> {
        let text = fs::read_to_string(self.staged("sml"))?;
        let stage_dat = self.stage.join(format!("{}.dat", self.source.logical));
        write_atomic(sml, &relocate_dat(text, &stage_dat, dat))?;
        Ok(())
    }

    fn export_metadata(&self) -> Result<TheoryMetadata> {
        Ok(TheoryMetadata {
            parents: report_lines(&self.stage, "holbuild-theory-parents.txt")?,
            mldeps: report_lines(&self.stage, "holbuild-theory-mldeps.txt")?,
            proof_timeout: self.budget.step,
        })
    }
}

fn build_log(holbuild_dir: &Path, source: &Source) -> PathBuf {
    holbuild_dir
        .join("logs/current")
        .join(&source.package.name)
        .join(&source.logical)
        .join("build.log")
}

pub(crate) fn install_load_objects(
    plan: &Plan<'_>,
    node: &Node<'_>,
    paths: &TheoryPaths,
    metadata: &TheoryMetadata,
) -> Result<()> {
    let mut theory_loads = generated_loads(plan, metadata)?;
    theory_loads.push(paths.sml.display().to_string());
    let mut script_loads = ordered_load_names(plan, node);
    script_loads.push(node.source.path.display().to_string());
    write_manifest(&paths.theory_ui, &[paths.sig.display().to_string()])?;
    write_manifest(&paths.theory_uo, &theory_loads)?;
    write_manifest(&paths.script_uo, &script_loads)?;
    Ok(())
}

fn generated_loads(plan: &Plan<'_>, metadata: &TheoryMetadata) -> Result<Vec<String>> {
    ordered_generated_loads(plan, metadata.load_names())
}

fn report_lines(stage: &Path, name: &str) -> Result<Vec<String>> {
    let path = stage.join(name);
    let text =
        fs::read_to_string(&path).with_context(|| format!("could not read {}", path.display()))?;
    Ok(text
        .lines()
        .filter(|name| !name.is_empty() && !name.contains("/.holbuild/stage/"))
        .map(str::to_owned)
        .collect())
}

fn write_manifest(path: &Path, lines: &[String]) -> io::Result<()> {
    let text = kv::render(lines);
    write_atomic(path, &text)?;
    write_atomic(&hol_objs_copy(path), &text)
}

#[cfg(test)]
mod tests {
    use std::fs;

    use super::relocate_dat;

    #[test]
    fn relocates_adjacent_paths_in_a_large_theory_initializer() {
        let directory = tempfile::tempdir().unwrap();
        let root = directory.path();
        fs::write(root.join(".holpath"), "build-stage\n").unwrap();
        let stage = root.join("source/LargeTheory.dat");
        let installed = root.join("installed/LargeTheory.dat");
        let literal = stage.display();
        let alias = "$(build-stage)/source/LargeTheory.dat";
        let chunk = "x".repeat(8_000_000);
        let source = format!("{literal}{literal}{chunk}{alias}\n");
        let target = installed.display();
        assert_eq!(
            relocate_dat(source, &stage, &installed),
            format!("{target}{target}{chunk}{target}\n"),
        );
    }
}

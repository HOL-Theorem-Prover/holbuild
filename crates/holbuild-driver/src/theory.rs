use std::ffi::OsString;
use std::fs;
use std::io::{self, Write as _};
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use holbuild_core::{ChildOutput, ChildSpec, Supervised};

use crate::analysis::Analysis;
use crate::cancellation::Cancellation;
use crate::deps_checkpoint::DepsCheckpoint;
use crate::diagnostics;
use crate::execution_options::{CheckpointMode, ExecutionOptions, TacticBudget, real_text};
use crate::files::{copy_atomic, write_atomic};
use crate::kv;
use crate::local_heap::{FileStamp, LocalHeap};
use crate::machine_memory::Cooperation;
use crate::outputs::{TheoryPaths, hol_objs_copy, load_stem, ordered_load_names};
use crate::plan::{Node, Plan};
use crate::prelude;
use crate::proof_analysis::ProofAnalysis;
use crate::proof_checkpoints::{ProofCheckpoints, remove_checkpoint, remove_incomplete_residue};
use crate::proof_script::{ProofScript, ScriptPolicy};
use crate::saved_state::supports_module_heaps;
use crate::sources::Source;
use crate::theory_manifest::TheoryMetadata;
use crate::toolchain::Toolchain;

pub(crate) struct Theory<'a> {
    stage_root: PathBuf,
    stage: PathBuf,
    log: PathBuf,
    holbuild_dir: PathBuf,
    source: &'a Source,
    cancel: &'a Cancellation,
    budget: TacticBudget,
    worker: Option<&'a WorkerChild>,
}

pub(crate) struct WorkerChild {
    pub(crate) env: Vec<(OsString, OsString)>,
}

pub(crate) struct TheoryRequest<'a> {
    pub(crate) loads: &'a [String],
    pub(crate) toolchain: &'a Toolchain,
    pub(crate) analysis: &'a Analysis<'a>,
    pub(crate) context: &'a str,
    pub(crate) options: &'a ExecutionOptions,
    pub(crate) instrument: bool,
    pub(crate) checkpoint: TheoryCheckpoint,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum TheoryCheckpoint {
    None,
    Existing,
    SaveTheorems,
    SaveContext,
}

impl TheoryCheckpoint {
    pub(crate) fn for_node(options: &ExecutionOptions, node: &Node<'_>) -> Self {
        match options.checkpoints {
            _ if !options.includes_package(node) => Self::None,
            CheckpointMode::Skip => Self::None,
            CheckpointMode::ReadOnly => Self::Existing,
            CheckpointMode::Save if node.target || options.all_checkpoints => Self::SaveContext,
            CheckpointMode::Save => Self::SaveTheorems,
        }
    }

    fn saves(self) -> bool {
        matches!(self, Self::SaveTheorems | Self::SaveContext)
    }
}

struct TheoryRun<'a> {
    loads: &'a [String],
    toolchain: &'a Toolchain,
    options: &'a ExecutionOptions,
    source_name: String,
    source_text: String,
    checkpoint: DepsCheckpoint,
    base_state: PathBuf,
    timeout_marker: PathBuf,
    in_scope: bool,
    saves: bool,
    saves_contexts: bool,
}

impl<'a> Theory<'a> {
    pub(crate) fn new(
        holbuild_dir: &Path,
        source: &'a Source,
        key: &str,
        cancel: &'a Cancellation,
        budget: TacticBudget,
    ) -> Self {
        let stage_root = holbuild_dir.join("stage").join(key);
        let relative = source.relative_dir();
        let stage = if relative.is_empty() {
            stage_root.clone()
        } else {
            stage_root.join(relative)
        };
        let log = holbuild_dir
            .join("logs/current")
            .join(&source.package.name)
            .join(&source.logical)
            .join("build.log");
        Self {
            stage_root,
            stage,
            log,
            holbuild_dir: holbuild_dir.to_owned(),
            source,
            cancel,
            budget,
            worker: None,
        }
    }

    pub(crate) fn on_worker(mut self, worker: &'a WorkerChild, log: &Path) -> Self {
        self.worker = Some(worker);
        log.clone_into(&mut self.log);
        self
    }

    pub(crate) fn stage_root(&self) -> &Path {
        &self.stage_root
    }

    pub(crate) fn build(
        &self,
        plan: &Plan<'_>,
        node: &Node<'_>,
        request: &TheoryRequest<'_>,
        heap: Option<&LocalHeap>,
    ) -> Result<TheoryMetadata> {
        let metadata = self.evaluate(request, heap, |root| {
            for input in &node.extra_inputs {
                if !Path::new(&input.target).is_absolute() {
                    copy_atomic(&input.path, &root.join(&input.target))?;
                }
            }
            for output in &node.extra_outputs {
                let staged = self.stage.join(output);
                fs::create_dir_all(staged.parent().expect("a staged output has a parent"))?;
            }
            Ok(())
        })?;
        if std::env::var("HOLBUILD_ECHO_CHILD_LOGS").as_deref() == Ok("1") {
            io::stdout().write_all(&fs::read(&self.log)?)?;
        }
        self.cancel.check()?;
        self.install(plan, node, &metadata)?;
        drop(fs::remove_file(
            self.log.with_file_name("instrumented-failure.log"),
        ));
        fs::remove_dir_all(&self.stage_root)?;
        Ok(metadata)
    }

    pub(crate) fn evaluate(
        &self,
        request: &TheoryRequest<'_>,
        heap: Option<&LocalHeap>,
        install_inputs: impl FnOnce(&Path) -> Result<()>,
    ) -> Result<TheoryMetadata> {
        self.prepare(install_inputs)?;
        let source = self.source;
        let TheoryRequest {
            loads,
            toolchain,
            analysis,
            context,
            options,
            instrument,
            checkpoint,
        } = *request;
        let in_scope = checkpoint != TheoryCheckpoint::None;
        let saves = checkpoint.saves();
        let run = TheoryRun {
            loads,
            toolchain,
            options,
            in_scope,
            saves,
            saves_contexts: checkpoint == TheoryCheckpoint::SaveContext,
            source_name: format!("$({})/{}", source.package.name, source.relative_path),
            source_text: fs::read_to_string(&source.path)?,
            checkpoint: DepsCheckpoint::new(&self.holbuild_dir, source, context),
            base_state: toolchain.holdir.join("bin/hol.state"),
            timeout_marker: self.stage.join("holbuild-tactic-timeout.txt"),
        };
        let scan = instrument
            .then(|| self.proof_analysis(analysis))
            .transpose()?;
        let placed = heap.and_then(|heap| {
            heap.restore(&run.checkpoint, &run.base_state).inspect_err(|error| {
                eprintln!("holbuild: warning: could not restore a deps heap from the host store: {error:#}");
            }).ok().flatten()
        });
        let prior = FileStamp::read(&run.checkpoint.path);
        let status = self.run_proofs(&run, scan.as_ref(), context);
        if let Some(heap) = heap
            && let Err(error) = heap.publish(&run.checkpoint, &run.base_state, prior, placed)
        {
            eprintln!("holbuild: warning: could not add a deps heap to the host store: {error:#}");
        }
        let status = status?;
        if status != 0 {
            return Err(self.failure(&run, scan.as_ref(), status)?.into());
        }
        Ok(TheoryMetadata {
            parents: report_lines(&self.stage, "holbuild-theory-parents.txt")?,
            mldeps: report_lines(&self.stage, "holbuild-theory-mldeps.txt")?,
            proof_timeout: self.budget.step,
        })
    }

    fn run_proofs(
        &self,
        run: &TheoryRun<'_>,
        scan: Option<&ProofAnalysis>,
        context: &str,
    ) -> Result<i32> {
        if let Some(scan) = scan {
            let source = self.source;
            let checkpoints =
                ProofCheckpoints::new(&self.holbuild_dir, source, context, self.budget.step)?;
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
            if run.saves {
                script.prepare_for_save()?;
            }
            let status = self.run_selected(run, Some(&script))?;
            if status == 0 && run.saves {
                script.clear_failed_prefixes()?;
            }
            Ok(status)
        } else {
            self.run_selected(run, None)
        }
    }

    fn run_selected(&self, run: &TheoryRun<'_>, script: Option<&ProofScript<'_>>) -> Result<i32> {
        let resume = run.in_scope && run.options.checkpoints != CheckpointMode::Skip;
        let policy = ScriptPolicy {
            options: run.options,
            budget: self.budget,
            save: run.saves,
            contexts: run.saves_contexts,
            share: false,
            timeout_marker: &run.timeout_marker,
        };
        if resume {
            if run.saves {
                remove_incomplete_residue(&run.checkpoint.path)?;
                if let Some(script) = script {
                    script.remove_incomplete_residue()?;
                }
            }
            if let Some(status) = self.resume(run, script, &policy)? {
                return Ok(status);
            }
            if run.saves {
                run.checkpoint.remove_descendants()?;
                if let Some(script) = script {
                    script.prepare_for_save()?;
                }
            }
        }
        let policy = ScriptPolicy {
            share: run.saves && !run.saves_contexts,
            ..policy
        };
        self.write_script(script, &policy, &run.source_name, &run.source_text, 0)?;
        self.run_fresh(run)
    }

    fn resume(
        &self,
        run: &TheoryRun<'_>,
        script: Option<&ProofScript<'_>>,
        policy: &ScriptPolicy<'_>,
    ) -> Result<Option<i32>> {
        let action = if run.saves {
            "discarding"
        } else {
            "not resuming from"
        };
        if run.checkpoint.marked() && !run.checkpoint.matches_base(&run.base_state) {
            let path = &run.checkpoint.path;
            eprintln!(
                "holbuild: warning: {action} invalid checkpoint after HOL state load failure: {}",
                path.display()
            );
            if run.saves {
                remove_checkpoint(path)?;
                run.checkpoint.remove_descendants()?;
            }
        }
        loop {
            let deps = run
                .checkpoint
                .usable(&run.base_state)
                .then_some(run.checkpoint.path.as_path());
            let Some((path, status)) = self.try_replay(run, script, deps, policy)? else {
                break;
            };
            if status == 0 {
                return Ok(Some(status));
            }
            let failed_prefix = path
                .parent()
                .and_then(Path::file_name)
                .is_some_and(|name| name == ".failed");
            let Some(failure) = self.checkpoint_load_failure(failed_prefix)? else {
                return Ok(Some(status));
            };
            if run.saves {
                remove_checkpoint(&path)?;
                if !failed_prefix {
                    run.checkpoint.remove_descendants()?;
                }
                if let Some(script) = script {
                    script.prepare_for_save()?;
                }
            }
            eprintln!("holbuild: warning: {action} {failure}: {}", path.display());
            if !run.saves {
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
        if let Some(script) = script.filter(|_| !run.options.trace_steps) {
            let contexts = deps.map_or_else(Vec::new, |path| script.context_replays(path));
            let context = contexts.last();
            let failed = script
                .failed_replays(&run.base_state, deps, &contexts)
                .into_iter()
                .next_back()
                .filter(|failed| {
                    context.is_none_or(|context| failed.boundary() >= context.boundary)
                });
            if let Some(failed) = failed {
                let policy = ScriptPolicy {
                    contexts: policy.contexts && deps.is_some(),
                    ..*policy
                };
                let text = script.render_failed(&policy, &failed)?;
                write_atomic(&self.stage.join(".hol/holbuild-script.sml"), &text)?;
                println!(
                    "resuming {}\n  from: failed-prefix checkpoint in {}\n  restoring proof-ir prefix with {} successful leaf steps",
                    source.logical,
                    failed.label(),
                    failed.leaves
                );
                return self.run_replay(run, failed.path());
            }
            if let Some(context) = context {
                self.write_script(
                    Some(script),
                    policy,
                    &run.source_name,
                    &run.source_text,
                    context.boundary,
                )?;
                let position = script.location_text(&source.path, context.boundary);
                println!(
                    "resuming {}\n  from: {} checkpoint after {}\n  continuing at: {position}",
                    source.logical, context.kind, context.label
                );
                return self.run_replay(run, context.path);
            }
        }
        let Some(deps) = deps else { return Ok(None) };
        self.write_script(script, policy, &run.source_name, &run.source_text, 0)?;
        println!(
            "resuming {}\n  from: deps-loaded checkpoint",
            source.logical
        );
        self.run_replay(run, deps)
    }

    fn run_replay(&self, run: &TheoryRun<'_>, path: &Path) -> Result<Option<(PathBuf, i32)>> {
        let code = self.run(run.toolchain, run.options, path, false)?;
        Ok(Some((path.to_owned(), code)))
    }

    fn prepare(&self, install_inputs: impl FnOnce(&Path) -> Result<()>) -> Result<()> {
        match fs::remove_dir_all(&self.stage_root) {
            Ok(()) => (),
            Err(error) if error.kind() == io::ErrorKind::NotFound => (),
            Err(error) => return Err(error.into()),
        }
        let source = self.source;
        let basename = source
            .path
            .file_name()
            .unwrap_or_default()
            .to_string_lossy();
        let files = [
            (
                "holbuild-child-policy.sml",
                prelude::child_policy(&self.stage),
            ),
            (
                "holbuild-script-start.sml",
                prelude::script_start(&basename),
            ),
            (
                "holbuild-export-theory.sml",
                prelude::export(&self.stage, &self.staged("sig")),
            ),
        ];
        fs::create_dir_all(self.stage.join(".hol/objs"))?;
        install_inputs(&self.stage_root)?;
        for (name, text) in files {
            write_atomic(&self.stage.join(name), &text)?;
        }
        Ok(())
    }

    fn run_fresh(&self, run: &TheoryRun<'_>) -> Result<i32> {
        let checkpoint = if run.saves_contexts {
            Some([
                run.checkpoint.path.display().to_string(),
                run.checkpoint.prepare_for_save()?.to_owned(),
            ])
        } else {
            None
        };
        let modules = run.saves_contexts && supports_module_heaps(&run.base_state)?;
        let text = prelude::preload(run.loads, checkpoint.as_ref(), modules);
        write_atomic(&self.stage.join("holbuild-preload.sml"), &text)?;
        self.run(run.toolchain, run.options, &run.base_state, true)
    }

    fn proof_analysis(&self, analysis: &Analysis<'_>) -> Result<ProofAnalysis> {
        let logical = &self.source.logical;
        let mut result = match ProofAnalysis::scan(analysis, &self.source.path) {
            Ok(scan) => scan,
            Err(error) => {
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
        if let Some(error) = &result.termination_error {
            eprintln!(
                "holbuild: warning: could not safely instrument termination diagnostics for {logical}; \
                building without termination goal diagnostics for this theory\n{error}"
            );
            result.terminations.clear();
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
        toolchain: &Toolchain,
        options: &ExecutionOptions,
        state: &Path,
        preload: bool,
    ) -> Result<i32> {
        let mut args = vec![OsString::from("--gcthreads=1")];
        if let Some(heap) = options.max_heap {
            args.extend(["--maxheap".into(), heap.to_string().into()]);
        }
        args.extend([
            "run".into(),
            "--noconfig".into(),
            "--holstate".into(),
            state.into(),
            "holbuild-child-policy.sml".into(),
        ]);
        if preload {
            args.push("holbuild-preload.sml".into());
        }
        args.extend([
            "holbuild-script-start.sml".into(),
            "holbuild-export-theory.sml".into(),
        ]);
        let staged_log = self.stage.join("holbuild-build.log");
        fs::create_dir_all(self.log.parent().unwrap_or(Path::new(".")))?;
        let reservation = options
            .cooperation
            .as_ref()
            .map(|cooperation| {
                if options.fail_fast {
                    cooperation.reserve_until(|| self.cancel.stopped())
                } else {
                    Cooperation::reserve(cooperation)
                }
            })
            .transpose()?;
        self.cancel.check()?;
        let mut spec = ChildSpec {
            program: toolchain.holdir.join("bin/hol").into_os_string(),
            args,
            env: vec![("HOLBUILD_STATEMENT_ERROR".into(), "1".into())],
            dir: self.stage.clone(),
            output: ChildOutput::File(staged_log.clone()),
            oom_score: Some(200),
            mutation_lease: None,
        };
        let child = if let Some(worker) = self.worker {
            spec.env.extend(worker.env.iter().cloned());
            Supervised::spawn_isolated(&spec, reservation.as_ref())?
        } else {
            Supervised::spawn_with_reservation(&spec, reservation.as_ref())?
        };
        drop(reservation);
        let guard = self.cancel.register(&self.stage_root, child.canceller());
        let status = child.wait()?.code;
        drop(guard);
        copy_atomic(&staged_log, &self.log)?;
        Ok(status)
    }

    fn failure(
        &self,
        run: &TheoryRun<'_>,
        scan: Option<&ProofAnalysis>,
        code: i32,
    ) -> Result<diagnostics::Failure> {
        let log = self.log.with_file_name("instrumented-failure.log");
        copy_atomic(&self.log, &log)?;
        let contents = fs::read(&log)?;
        let text = String::from_utf8_lossy(&contents);
        let timeout = fs::read_to_string(&run.timeout_marker).ok();
        Ok(diagnostics::FailureReport {
            source: self.source,
            source_text: &run.source_text,
            path: &log,
            log: &text,
            timeout: timeout.as_deref(),
            scan,
            code,
        }
        .render())
    }

    pub(crate) fn staged(&self, suffix: &str) -> PathBuf {
        self.stage
            .join(".hol/objs")
            .join(format!("{}.{suffix}", self.source.logical))
    }

    fn install(&self, plan: &Plan<'_>, node: &Node<'_>, metadata: &TheoryMetadata) -> Result<()> {
        let paths = TheoryPaths::new(node);
        copy_atomic(&self.staged("dat"), &paths.dat)?;
        copy_atomic(&self.staged("sig"), &paths.sig)?;
        self.install_sml(&paths.sml, &paths.dat)?;
        let extra_dir = node.extra_output_dir();
        for output in &node.extra_outputs {
            let from = self.stage.join(output);
            let to = extra_dir.join(output);
            if !to
                .symlink_metadata()
                .is_ok_and(|metadata| metadata.is_file())
                || holbuild_core::file_sha256(&from)? != holbuild_core::file_sha256(&to)?
            {
                copy_atomic(&from, &to)?;
            }
        }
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
}

fn relocate_dat(mut sml: String, stage: &Path, installed: &Path) -> String {
    let installed = installed.to_string_lossy();
    sml = sml.replace(stage.to_string_lossy().as_ref(), &installed);
    for ancestor in stage.ancestors().skip(1) {
        if let Ok(marker) = fs::read_to_string(ancestor.join(".holpath")) {
            let name = marker.trim_end_matches('\n');
            if !name.is_empty()
                && !name.chars().any(char::is_whitespace)
                && let Ok(relative) = stage.strip_prefix(ancestor)
            {
                let name = format!("$({name})/{}", relative.display());
                sml = sml.replace(&name, &installed);
            }
        }
    }
    sml
}

pub(crate) fn install_load_objects(
    plan: &Plan<'_>,
    node: &Node<'_>,
    paths: &TheoryPaths,
    metadata: &TheoryMetadata,
) -> Result<()> {
    let mut theory_loads = generated_loads(plan, metadata);
    theory_loads.push(paths.sml.display().to_string());
    let mut script_loads = ordered_load_names(plan, node);
    script_loads.push(node.source.path.display().to_string());
    write_manifest(&paths.theory_ui, &[paths.sig.display().to_string()])?;
    write_manifest(&paths.theory_uo, &theory_loads)?;
    write_manifest(&paths.script_uo, &script_loads)?;
    Ok(())
}

fn generated_loads(plan: &Plan<'_>, metadata: &TheoryMetadata) -> Vec<String> {
    let mut loads = metadata
        .parents
        .iter()
        .map(|name| format!("{name}Theory"))
        .chain(metadata.mldeps.iter().cloned())
        .map(|name| {
            let node = plan.nodes.iter().find(|node| node.source.logical == name);
            node.map_or_else(
                || {
                    (
                        (0, String::new(), "sigobj".to_owned(), name.clone()),
                        name.clone(),
                    )
                },
                |node| {
                    let source = node.source;
                    (
                        crate::plan::source_order(source),
                        load_stem(source).display().to_string(),
                    )
                },
            )
        })
        .collect::<Vec<_>>();
    loads.sort();
    loads.dedup();
    loads.into_iter().map(|(_, stem)| stem).collect()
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

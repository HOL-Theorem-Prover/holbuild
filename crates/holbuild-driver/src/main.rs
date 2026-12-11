mod action_environment;
mod analysis;
mod archive;
mod archive_cli;
mod archive_export;
mod artifact;
mod cache_cli;
mod cache_config;
mod cache_gc;
mod cache_prefetch;
mod cancellation;
mod check;
mod cli;
mod command_summary;
mod delimiters;
mod deps_checkpoint;
mod diagnostics;
mod exec_action;
mod execution_options;
mod execution_plan;
mod extra_outputs;
mod failure_repl;
mod files;
mod fs_cache;
mod goal_diagnostic;
mod kv;
mod local_heap;
mod lock;
mod machine_memory;
mod module_store;
mod outputs;
mod plan;
mod prelude;
mod project;
mod project_inputs;
mod proof_analysis;
mod proof_checkpoints;
mod proof_script;
mod remote;
mod remote_build;
mod run_action;
mod runtime;
mod saved_state;
mod scheduler;
mod session;
mod source_directives;
mod sources;
mod statement_diagnostic;
mod status;
mod targets;
mod theory;
mod theory_cache;
mod theory_keys;
mod theory_manifest;
mod theory_specs;
mod toolchain;
mod toolchain_archive;
mod watch;

use std::env;
use std::fmt::Write as _;
use std::num::NonZeroUsize;
use std::path::Path;
use std::process::ExitCode;
use std::thread;
use std::time::Instant;

use anyhow::{Context, Result, bail};
use holbuild_core::CacheClient;

use crate::analysis::Analysis;
use crate::cache_cli::BuildCache;
use crate::cli::Invocation;
use crate::command_summary::Summary;
use crate::execution_options::{ExecutionKind, ExecutionOptions};
use crate::files::write_atomic;
use crate::fs_cache::FileCache;
use crate::lock::ProjectLock;
use crate::plan::{DraftPlan, Plan, Sigobj};
use crate::project::{GeneratorDiagnostics, Graph, Project, TacticTimeouts};
use crate::remote::Coordinator;
use crate::remote_build::{RemoteBuild, RemoteMode, RemoteOptions};
use crate::sources::Kind;
use crate::theory_cache::TheoryCache;
use crate::theory_keys::TheoryKeys;
use crate::theory_specs::SpecExport;
use crate::toolchain::Toolchain;

fn main() -> ExitCode {
    holbuild_core::run_supervisor_if_requested();
    let words: Vec<String> = env::args().skip(1).collect();
    let mode = status::Mode::for_args(&words);
    let mut summary = Summary::new();
    let result = cli::parse(&words).and_then(|invocation| {
        invocation
            .as_ref()
            .map_or(Ok(()), |invocation| dispatch(invocation, &mut summary))
    });
    let code = finish(&result, mode);
    summary.finish(code);
    ExitCode::from(code)
}

fn finish(result: &Result<()>, mode: status::Mode) -> u8 {
    match result {
        Ok(()) => 0,
        Err(error) if error.is::<check::CheckFailed>() => 1,
        Err(error) if error.is::<exec_action::ReportedFailure>() => error
            .downcast_ref::<exec_action::ReportedFailure>()
            .expect("matched error")
            .code(),
        Err(error)
            if error.is::<run_action::NeedsRemote>()
                || error.is::<toolchain::NotRestored>()
                || error.is::<scheduler::RestoreMiss>() =>
        {
            let _ = mode.error(error);
            75
        }
        Err(error) if broken_pipe(error) && mode != status::Mode::Json => 0,
        Err(error) => {
            let _ = mode.error(error);
            1
        }
    }
}

fn broken_pipe(error: &anyhow::Error) -> bool {
    error
        .downcast_ref::<std::io::Error>()
        .is_some_and(|error| error.kind() == std::io::ErrorKind::BrokenPipe)
}

fn dispatch(invocation: &Invocation, summary: &mut Summary) -> Result<()> {
    crate::project::configure_offline(invocation.flag("offline"));
    match invocation.command.as_str() {
        "exec-action" => crate::project::require_online("execute a remote action")?,
        "action-spec" if invocation.flag("upload") => {
            crate::project::require_online("upload action specs")?;
        }
        _ => {}
    }
    let root = invocation.cache_root()?;
    let result = dispatch_command(invocation, summary);
    FileCache { root: &root }.flush_growth().ok();
    result
}

fn dispatch_command(invocation: &Invocation, summary: &mut Summary) -> Result<()> {
    match invocation.command.as_str() {
        "build" if invocation.flag("watch") => {
            watch::build(invocation, |invocation| build(invocation, summary))
        }
        "build" | "action-spec" => build(invocation, summary),
        "exec-action" => exec_action::invoke(invocation),
        "run-action" => {
            run_action::run(run_action::Options::parse(invocation)?, &mut summary.fleet)
        }
        "sandbox-check" => exec_action::sandbox_check(),
        "context" => context(invocation),
        "buildhol" => buildhol(invocation),
        "heap" | "executable" | "clean" => artifact::run(invocation, summary),
        "run" | "repl" => session::run(invocation, summary),
        "check" => check::run(invocation, summary),
        "execution-plan" => execution_plan::run(invocation),
        "import" => archive_cli::import(invocation),
        "export" => archive_cli::export(invocation, summary),
        "cache" | "gc" => archive_cli::gc(invocation),
        command => bail!("holbuild {command}: not supported by this build yet"),
    }
}

fn context(invocation: &Invocation) -> Result<()> {
    if !invocation.targets.is_empty() {
        bail!("usage: holbuild context [--trknl]");
    }
    let project = Project::discover(invocation.source_dir.clone())?;
    Graph::resolve(&project, &invocation.cache_root()?, invocation.kernel())?.write_context()
}

fn buildhol(invocation: &Invocation) -> Result<()> {
    if !invocation.targets.is_empty() {
        bail!("usage: holbuild buildhol [--trknl]");
    }
    let project = Project::discover(invocation.source_dir.clone())?;
    let cache_root = invocation.cache_root()?;
    println!(
        "{}",
        Resolved::new(invocation, &project, &cache_root)?
            .toolchain
            .holdir
            .display()
    );
    Ok(())
}

pub(crate) fn build(invocation: &Invocation, summary: &mut Summary) -> Result<()> {
    build_and_inspect(invocation, &invocation.targets, summary, |_, _, _| Ok(()))
}

/// The project's dependency graph and its HOL toolchain, built if missing.
pub(crate) struct Resolved<'a> {
    pub(crate) graph: Graph<'a>,
    pub(crate) toolchain: Toolchain,
    pub(crate) jobs: Option<usize>,
    pub(crate) remote: Option<CacheClient>,
}

impl<'a> Resolved<'a> {
    pub(crate) fn new(
        invocation: &Invocation,
        project: &'a Project,
        cache_root: &'a Path,
    ) -> Result<Self> {
        let kernel = invocation.kernel();
        let graph = Graph::resolve(project, cache_root, kernel)?
            .with_generator_diagnostics(GeneratorDiagnostics::read(invocation));
        let jobs = invocation.jobs.or(project.jobs).map(NonZeroUsize::get);
        let remote = project.remote_cache.client(
            invocation.value("remote-cache").map(String::as_str),
            crate::project::offline(),
        )?;
        let hol = graph.hol()?;
        let toolchain = if invocation.flag("remote-only") && invocation.command == "build" {
            Toolchain::restore(hol, cache_root, kernel, remote.as_ref())?
        } else {
            Toolchain::ensure(hol, cache_root, kernel, jobs, remote.as_ref())?
        };
        Ok(Self {
            graph,
            toolchain,
            jobs,
            remote,
        })
    }
}

/// Builds REQUESTED, then hands the built plan to INSPECT.
pub(crate) fn build_and_inspect(
    invocation: &Invocation,
    requested: &[String],
    summary: &mut Summary,
    inspect: impl FnOnce(&Project, &Plan<'_>, &Toolchain) -> Result<()>,
) -> Result<()> {
    let execution = ExecutionOptions::read(invocation)?;
    goal_diagnostic::validate_limits()?;
    let started = Instant::now();
    let project = Project::discover(invocation.source_dir.clone())?;
    let cache_root = invocation.cache_root()?;
    let Resolved {
        graph,
        toolchain,
        jobs,
        remote,
    } = Resolved::new(invocation, &project, &cache_root)?;
    let holbuild_dir = project.holbuild_dir();
    let dry_run = invocation.flag("dry-run");
    let export = invocation.command == "action-spec";
    let operation = if export {
        "action-spec"
    } else if dry_run {
        "dry-run"
    } else {
        "build"
    };
    let lock = ProjectLock::acquire(&holbuild_dir, operation)?;
    graph.reset_extra_output_roots(&toolchain)?;
    let workers = if execution.kind == ExecutionKind::ReplOnFailure {
        1
    } else {
        jobs.unwrap_or_else(default_jobs)
    };
    let analysis = Analysis::new(&toolchain, &cache_root, workers);
    let sigobj_dir = toolchain.holdir.join("sigobj");
    let sigobj = Sigobj(&sigobj_dir);
    let run = LocalExecution {
        invocation,
        hol: graph.hol()?,
        remote: remote.as_ref(),
        project: &project,
        holbuild: &holbuild_dir,
        cache_root: &cache_root,
        toolchain: &toolchain,
        exact_toolchain_key: toolchain.exact_key()?,
        heap_runtime: &plan::heap_runtime_key()?,
        analysis: &analysis,
        sigobj: &sigobj,
        options: &execution,
        cache: TheoryCache::new(&cache_root, remote.as_ref()),
        cache_policy: BuildCache::read(invocation),
        workers,
        started,
    };
    let targets = LocalTargets {
        requested,
        first_word: invocation.first_word.as_deref(),
        warn_unreachable: requested.is_empty() && invocation.flag("warn-unreachable"),
        dry_run,
    };
    if let Some(work) = run.build(&graph, &targets, summary, inspect)? {
        cache_gc::automatic(&project, lock, &cache_root, work);
    }
    Ok(())
}

struct LocalTargets<'a> {
    requested: &'a [String],
    first_word: Option<&'a str>,
    warn_unreachable: bool,
    dry_run: bool,
}

struct LocalExecution<'a> {
    invocation: &'a Invocation,
    hol: &'a project::GitDependency,
    remote: Option<&'a CacheClient>,
    project: &'a Project,
    holbuild: &'a Path,
    cache_root: &'a Path,
    toolchain: &'a Toolchain,
    exact_toolchain_key: &'a str,
    heap_runtime: &'a str,
    analysis: &'a Analysis<'a>,
    sigobj: &'a Sigobj<'a>,
    options: &'a ExecutionOptions,
    cache: TheoryCache<'a>,
    cache_policy: BuildCache,
    workers: usize,
    started: Instant,
}

impl LocalExecution<'_> {
    fn build(
        &self,
        graph: &Graph<'_>,
        request: &LocalTargets<'_>,
        summary: &mut Summary,
        inspect: impl FnOnce(&Project, &Plan<'_>, &Toolchain) -> Result<()>,
    ) -> Result<Option<u64>> {
        let discover = || {
            let sources = graph.sources(self.toolchain)?;
            let targets = graph.targets(&sources, request.requested, request.first_word)?;
            Ok::<_, anyhow::Error>((sources, targets))
        };
        let (mut sources, targets) = discover()?;
        let draft = DraftPlan::new(&sources, &targets, self.analysis, self.sigobj)?;
        let owners = if request.dry_run {
            Vec::new()
        } else {
            draft.owners()
        };
        let plan = if owners.is_empty() {
            draft.finish()?
        } else {
            drop(draft);
            {
                let owners = Plan::new(&sources, &owners, self.analysis, self.sigobj)?;
                self.execute(&sources, &owners, None, summary)?;
            }
            let targets;
            (sources, targets) = discover()?;
            Plan::new(&sources, &targets, self.analysis, self.sigobj)?
        };
        if request.warn_unreachable {
            graph.warn_unreachable(&sources, &plan);
        }
        if request.dry_run {
            plan.describe(&plan.input_keys(&self.toolchain.action_key));
            return Ok(None);
        }
        let work = self.execute(&sources, &plan, Some(request), summary)?;
        if work.is_some() {
            inspect(self.project, &plan, self.toolchain)?;
        }
        Ok(work)
    }

    fn execute(
        &self,
        sources: &[crate::sources::Source],
        plan: &Plan<'_>,
        request: Option<&LocalTargets<'_>>,
        summary: &mut Summary,
    ) -> Result<Option<u64>> {
        let keys = plan.input_keys(&self.toolchain.action_key);
        let theory_keys = TheoryKeys {
            plan,
            toolchain: self.exact_toolchain_key,
            heap_runtime: self.heap_runtime,
        };
        if request.is_some() {
            dump_keys_if_requested(&theory_keys, &keys)?;
        }
        summary.observe(self.project, plan, sources.len());
        let tactic_timeouts = TacticTimeouts::for_project(
            self.project,
            sources,
            self.analysis,
            self.sigobj,
            self.options.uses_proof_steps(),
        )?;
        let build = scheduler::Build {
            holbuild: self.holbuild,
            cache_root: self.cache_root,
            toolchain: self.toolchain,
            keys: &keys,
            context: &theory_keys,
            analysis: self.analysis,
            options: self.options,
            cache: &self.cache,
            cache_policy: &self.cache_policy,
            tactic_timeouts: &tactic_timeouts,
            check_only: request.is_some() && self.options.kind == ExecutionKind::CheckOnly,
        };
        if let Some(request) = request {
            let specs = SpecExport::for_build(
                self.project,
                self.hol,
                &build,
                !request.requested.is_empty(),
            );
            run_planned(
                self.invocation,
                &build,
                summary,
                &specs,
                self.remote,
                self.workers,
                self.started,
            )
        } else {
            let mut status = status::Status::new(
                self.options.mode,
                self.started,
                plan.nodes.len(),
                self.workers,
            );
            let result = self
                .cache
                .with_cpu_pressure(|| build.run(self.workers, &mut status, summary));
            status.finish()?;
            result.map(Some)
        }
    }
}

fn run_planned(
    invocation: &Invocation,
    build: &scheduler::Build<'_>,
    summary: &mut Summary,
    specs: &SpecExport<'_>,
    remote: Option<&CacheClient>,
    workers: usize,
    started: Instant,
) -> Result<Option<u64>> {
    let probes = build.cache_policy.prefetch.unwrap_or(16);
    let status_mode = status::Mode::for_matches(&invocation.options);
    let quiet = status_mode == status::Mode::Quiet;
    if invocation.command == "action-spec" {
        SpecExport::check_export(invocation.kernel(), build.cache_policy.disabled)?;
        specs.print(remote, invocation.flag("upload"), probes, quiet)?;
        return Ok(None);
    }
    let remote_options = RemoteOptions::read(invocation)?;
    let mut status = status::Status::new(
        status_mode,
        started,
        build.context.plan.nodes.len(),
        workers,
    );
    let result = build.cache.with_cpu_pressure(|| {
        let Some(options) = &remote_options else {
            return build.run(workers, &mut status, summary);
        };
        let cache =
            remote.context("--remote-exec needs a remote cache: pass --remote-cache URL")?;
        let coordinator = Coordinator::new(&options.coordinator)?;
        SpecExport::check_export(invocation.kernel(), build.cache_policy.disabled)?;
        RemoteBuild {
            coordinator: &coordinator,
            cache,
            specs,
            options,
            probes,
            quiet,
        }
        .run(build, workers, &mut status, summary)
    });
    if remote_options
        .as_ref()
        .is_some_and(|options| matches!(options.mode, RemoteMode::Detach))
    {
        return result.map(|_| None);
    }
    status.finish()?;
    result.map(Some)
}

fn default_jobs() -> usize {
    thread::available_parallelism().map_or(1, |cores| (cores.get() / 2).max(1))
}

/// Writes every planned node's input key to `HOLBUILD_DUMP_KEYS`, under the
/// toolchain key `HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY` names if set, so tests can
/// compare keys across machines.
fn dump_keys_if_requested(context: &TheoryKeys<'_>, keys: &[String]) -> Result<()> {
    let plan = context.plan;
    let Some(path) = env::var_os("HOLBUILD_DUMP_KEYS") else {
        return Ok(());
    };
    let fixed = env::var("HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY")
        .ok()
        .filter(|key| !key.is_empty());
    let override_keys = fixed.as_ref().map(|key| plan.input_keys(key));
    let toolchain_key = match fixed {
        Some(key) => key,
        None => context.toolchain.to_owned(),
    };
    let dump_keys = override_keys.as_deref().unwrap_or(keys);
    let mut rows: Vec<(String, String)> = plan
        .nodes
        .iter()
        .zip(dump_keys)
        .map(|(node, key)| {
            let row = if node.source.kind == Kind::TheoryScript {
                let deps =
                    plan.dependency_key(node, dump_keys, &toolchain_key, context.heap_runtime);
                format!("{key}\t{deps}")
            } else {
                key.clone()
            };
            (node.source.key(), row)
        })
        .collect();
    rows.sort();
    let text = rows.iter().fold(String::new(), |mut text, (label, key)| {
        writeln!(text, "{}\t{key}", label.replace('\0', "\\0")).ok();
        text
    });
    write_atomic(path.as_ref(), &text)?;
    Ok(())
}

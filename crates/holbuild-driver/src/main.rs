mod action_environment;
mod ahead;
mod ahead_prediction;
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
mod local_pipeline;
mod lock;
mod machine_memory;
mod module_store;
mod outline;
mod outputs;
mod plan;
mod prelude;
mod project;
mod project_inputs;
mod proof_analysis;
mod proof_checkpoints;
mod proof_deferrals;
mod proof_script;
mod remote;
mod remote_build;
mod run_action;
mod runtime;
mod saved_state;
mod scheduler;
mod session;
mod shared_heap;
mod shared_prefix;
mod shared_restore;
mod source_directives;
mod sources;
mod statement_diagnostic;
mod status;
mod targets;
mod theory;
mod theory_cache;
mod theory_keys;
mod theory_manifest;
mod theory_numbering;
mod theory_specs;
mod timing;
mod toolchain;
mod toolchain_archive;
mod watch;
mod worker_phases;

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
use crate::plan::{DraftPlan, Plan, PlanRecord, PlanningInputs, Sigobj};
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
        bail!(cli::CONTEXT_USAGE);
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
    let gc = if invocation.flag("no-checkpoint-saves")
        || invocation.flag("watch")
        || invocation.flag("detach")
    {
        AutomaticGc::Skip
    } else {
        AutomaticGc::Run
    };
    build_and_inspect(
        invocation,
        RequestedTargets::Build(&invocation.targets),
        gc,
        summary,
        |_, _, _| Ok(()),
    )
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
        let toolchain = if invocation.flag("remote-only") {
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

pub(crate) enum AutomaticGc {
    Run,
    Skip,
}

/// Builds REQUESTED, then hands the built plan to INSPECT.
pub(crate) fn build_and_inspect(
    invocation: &Invocation,
    requested: RequestedTargets<'_>,
    gc: AutomaticGc,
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
    let remote_options = if dry_run || export {
        None
    } else {
        RemoteOptions::read(invocation)?
    };
    let route = if export {
        BuildRoute::Export
    } else {
        remote_options
            .as_ref()
            .map_or(BuildRoute::Local, BuildRoute::Remote)
    };
    let run = LocalExecution {
        invocation,
        graph: &graph,
        route,
        hol: graph.hol()?,
        remote: remote.as_ref(),
        project: &project,
        holbuild: &holbuild_dir,
        cache_root: &cache_root,
        toolchain: &toolchain,
        heap_runtime: &plan::heap_runtime_key()?,
        analysis: &analysis,
        sigobj: &sigobj,
        options: &execution,
        cache: TheoryCache::new(&cache_root, remote.as_ref()).with_mode(execution.mode),
        cache_policy: BuildCache::read(invocation),
        workers,
        started,
    };
    let targets = LocalTargets {
        requested,
        first_word: invocation.first_word.as_deref(),
        warn_unreachable: requested.names().is_empty() && invocation.flag("warn-unreachable"),
        dry_run,
    };
    if let (Some(work), AutomaticGc::Run) = (run.build(&targets, summary, inspect)?, gc) {
        let collection = cache_gc::ProjectWork::build(&project, lock, work);
        cache_gc::automatic(&cache_root, execution.mode, Some(collection));
    }
    Ok(())
}

#[derive(Clone, Copy)]
pub(crate) enum RequestedTargets<'a> {
    Build(&'a [String]),
    Check(&'a [String]),
}

impl<'a> RequestedTargets<'a> {
    fn names(self) -> &'a [String] {
        match self {
            Self::Build(names) | Self::Check(names) => names,
        }
    }
}

struct LocalTargets<'a> {
    requested: RequestedTargets<'a>,
    first_word: Option<&'a str>,
    warn_unreachable: bool,
    dry_run: bool,
}

impl LocalTargets<'_> {
    fn resolve(&self, graph: &Graph<'_>, sources: &[sources::Source]) -> Result<Vec<usize>> {
        match self.requested {
            RequestedTargets::Build(names) => graph.targets(sources, names, self.first_word),
            RequestedTargets::Check(names) => names
                .iter()
                .map(|name| targets::find_theory("check", sources, name))
                .collect(),
        }
    }
}

#[derive(Clone, Copy)]
enum BuildRoute<'a> {
    Local,
    Restore,
    Export,
    Remote(&'a RemoteOptions),
}

#[derive(Clone, Copy)]
struct PlanUse<'a> {
    targets: Option<&'a LocalTargets<'a>>,
    route: BuildRoute<'a>,
    rebuilt_sources: bool,
}

struct GeneratedSources<'a> {
    route: BuildRoute<'a>,
    rebuilt: bool,
}

struct LocalExecution<'a> {
    invocation: &'a Invocation,
    graph: &'a Graph<'a>,
    route: BuildRoute<'a>,
    hol: &'a project::GitDependency,
    remote: Option<&'a CacheClient>,
    project: &'a Project,
    holbuild: &'a Path,
    cache_root: &'a Path,
    toolchain: &'a Toolchain,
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
        request: &LocalTargets<'_>,
        summary: &mut Summary,
        inspect: impl FnOnce(&Project, &Plan<'_>, &Toolchain) -> Result<()>,
    ) -> Result<Option<u64>> {
        let graph = self.graph;
        let start = files::start_observations();
        let fingerprint = graph.planning_inputs(self.toolchain)?;
        let inventory = graph.inventory(self.toolchain)?;
        let resolve = |sources: &[sources::Source]| request.resolve(graph, sources);
        let discover = |record: &mut PlanRecord| {
            let sources = record.discover(&inventory)?;
            let targets = resolve(&sources).inspect_err(|_| record.explain_full())?;
            Ok::<_, anyhow::Error>((sources, targets))
        };
        let mut record = PlanRecord::new(
            self.holbuild,
            self.options.mode,
            &fingerprint,
            request.requested.names(),
            start,
        )?;
        let (mut sources, mut targets) = record
            .restore(&inventory, resolve)
            .map_or_else(|| discover(&mut record), Ok)?;
        let draft = self.draft(&sources, &targets, &mut record)?;
        let GeneratedSources { route, rebuilt } =
            self.build_source_owners(&sources, draft.owners(), request, &mut record, summary)?;
        let plan = if rebuilt {
            drop(draft);
            record.restart("theories that write SML sources ran");
            (sources, targets) = discover(&mut record)?;
            self.full_plan(&sources, &targets, &mut record)?
        } else {
            draft.finish_recorded(Some(&mut record))?
        };
        let rediscovered =
            if let Some(reason) = self.record_fallback_reason(&plan, &sources, &record)? {
                record.restart(&reason);
                Some(discover(&mut record)?)
            } else {
                None
            };
        let (sources, targets, plan) = if let Some((sources, targets)) = &rediscovered {
            (
                sources,
                targets,
                self.full_plan(sources, targets, &mut record)?,
            )
        } else {
            (&sources, &targets, plan)
        };
        let inputs = PlanningInputs {
            sources,
            targets,
            target_args: request.requested.names(),
        };
        let keys = timing::value("build.keys", || record.keys(&plan, self.toolchain));
        record.explain(&plan, &keys);
        if record.check() {
            record.say("full (checking the plan record)");
            self.verify_record(&inventory, sources, &plan, &keys, resolve)?;
        }
        record.remember_toolchain(self.toolchain);
        let record = record.prepare(&plan, &keys, self.toolchain, &inputs);
        if request.warn_unreachable {
            graph.warn_unreachable(sources, &plan);
        }
        if request.dry_run {
            record();
            plan.describe(&keys)?;
            return Ok(None);
        }
        let purpose = PlanUse {
            targets: Some(request),
            route,
            rebuilt_sources: rebuilt,
        };
        let work = self.execute(sources, &plan, &keys, purpose, summary, record)?;
        if work.is_some() {
            inspect(self.project, &plan, self.toolchain)?;
        }
        Ok(work)
    }

    fn build_source_owners(
        &self,
        sources: &[sources::Source],
        candidates: Vec<usize>,
        request: &LocalTargets<'_>,
        record: &mut PlanRecord,
        summary: &mut Summary,
    ) -> Result<GeneratedSources<'_>> {
        let route = if candidates.is_empty() || request.dry_run {
            self.route
        } else {
            self.route_after_generated(summary)?
        };
        let owners = self.stale_source_owners(sources, candidates)?;
        if owners.is_empty() || request.dry_run {
            if let Some(&owner) = owners.first() {
                record.skip_source_owner(&sources[owner].logical);
            }
            return Ok(GeneratedSources {
                route,
                rebuilt: false,
            });
        }
        record.announce_source_owner(&sources[owners[0]].logical);
        let plan = Plan::new(sources, &owners, self.analysis, self.sigobj)?;
        let keys = plan.input_keys(&self.toolchain.action_key);
        let purpose = PlanUse {
            targets: None,
            route: match route {
                BuildRoute::Export => BuildRoute::Local,
                other => other,
            },
            rebuilt_sources: false,
        };
        self.execute(sources, &plan, &keys, purpose, summary, || {})?;
        Ok(GeneratedSources {
            route,
            rebuilt: true,
        })
    }

    fn route_after_generated(&self, summary: &mut Summary) -> Result<BuildRoute<'_>> {
        let BuildRoute::Remote(options) = self.route else {
            return Ok(self.route);
        };
        match &options.mode {
            RemoteMode::Build => Ok(self.route),
            RemoteMode::Detach => bail!(
                "remote execution: {}",
                crate::remote_build::GENERATED_REASON
            ),
            RemoteMode::Attach(batch) => {
                let cache = self
                    .remote
                    .context("--remote-exec needs a remote cache: pass --remote-cache URL")?;
                let coordinator = Coordinator::new(&options.coordinator)?;
                options.follow_generated(
                    &coordinator,
                    batch,
                    cache,
                    self.holbuild,
                    &mut summary.fleet,
                )?;
                Ok(if options.remote_only {
                    BuildRoute::Restore
                } else {
                    BuildRoute::Local
                })
            }
        }
    }

    fn verify_record(
        &self,
        inventory: &project::Inventory,
        sources: &[sources::Source],
        plan: &Plan<'_>,
        keys: &[String],
        resolve: impl Fn(&[sources::Source]) -> Result<Vec<usize>>,
    ) -> Result<()> {
        let full_sources = timing::detail("build.inventory.construct", || {
            inventory.scan(&mut sources::Observations::new(None))
        })?;
        let same = sources.len() == full_sources.len()
            && sources.iter().zip(&full_sources).all(|(a, b)| {
                a.path == b.path
                    && a.package.name == b.package.name
                    && a.relative_path == b.relative_path
                    && a.logical == b.logical
                    && a.kind == b.kind
            });
        if !same {
            bail!("plan record check failed: source inventory differs");
        }
        let full_targets = resolve(&full_sources)?;
        let full = timing::phase("build.plan", || {
            Plan::new(&full_sources, &full_targets, self.analysis, self.sigobj)
        })?;
        plan.compare_record(&full, keys, &self.toolchain.action_key)
    }

    fn record_fallback_reason(
        &self,
        plan: &Plan<'_>,
        sources: &[sources::Source],
        record: &PlanRecord,
    ) -> Result<Option<String>> {
        if let Some(reason) = record.fallback_reason(plan) {
            return Ok(Some(reason));
        }
        if record.restoring()
            && self.options.uses_proof_steps()
            && !TacticTimeouts::covers_roots(self.project, sources, plan)?
        {
            return Ok(Some(
                "a root with its own tactic timeout is not selected".to_owned(),
            ));
        }
        Ok(None)
    }

    fn draft<'a>(
        &self,
        sources: &'a [sources::Source],
        targets: &[usize],
        record: &mut PlanRecord,
    ) -> Result<DraftPlan<'a>> {
        let restored = record.restoring();
        let mut draft =
            || DraftPlan::with_record(sources, targets, self.analysis, self.sigobj, Some(record));
        if restored {
            draft()
        } else {
            timing::phase("build.plan", draft)
        }
    }

    fn full_plan<'a>(
        &self,
        sources: &'a [crate::sources::Source],
        targets: &[usize],
        record: &mut PlanRecord,
    ) -> Result<Plan<'a>> {
        timing::phase("build.plan", || {
            DraftPlan::with_record(sources, targets, self.analysis, self.sigobj, Some(record))?
                .finish_recorded(Some(record))
        })
    }

    fn stale_source_owners(
        &self,
        sources: &[crate::sources::Source],
        owners: Vec<usize>,
    ) -> Result<Vec<usize>> {
        if owners.is_empty() {
            return Ok(owners);
        }
        let plan = Plan::new(sources, &owners, self.analysis, self.sigobj)?;
        let keys = plan.input_keys(&self.toolchain.action_key);
        let tactic_timeouts = TacticTimeouts::for_project(
            self.project,
            sources,
            self.analysis,
            self.sigobj,
            self.options.uses_proof_steps(),
        )?;
        let context = TheoryKeys {
            plan: &plan,
            toolchain: self.toolchain.exact_key()?,
            heap_runtime: self.heap_runtime,
        };
        let outputs = crate::outputs::Outputs::new(self.holbuild, self.toolchain);
        let mut stale = Vec::new();
        for (node, key) in plan.nodes.iter().zip(&keys).filter(|(node, _)| node.target) {
            let manifest = tactic_timeouts.of(node.source, node.source.package.is_project_root);
            let timeout = self.options.tactic_budget(node, manifest).step;
            let metadata = outputs
                .of(&plan, node)
                .metadata(self.options.tracing.theories);
            let current = metadata.as_deref().is_some_and(|text| {
                kv::find(text, "input_key") == Some(key)
                    && self.cache_policy.accepts_build_timeout(text, timeout)
                    && context.outputs_match(node, text)
            });
            if !current
                || self.options.forces(node)
                || node.policy.always_reexecute
                || self.options.tracing.steps
            {
                stale.push(node.source_index());
            }
        }
        Ok(stale)
    }

    fn execute(
        &self,
        sources: &[crate::sources::Source],
        plan: &Plan<'_>,
        keys: &[String],
        purpose: PlanUse<'_>,
        summary: &mut Summary,
        record: impl FnOnce(),
    ) -> Result<Option<u64>> {
        let targets = purpose.targets;
        let theory_keys = TheoryKeys {
            plan,
            toolchain: self.toolchain.exact_key()?,
            heap_runtime: self.heap_runtime,
        };
        let tactic_timeouts = TacticTimeouts::for_project(
            self.project,
            sources,
            self.analysis,
            self.sigobj,
            self.options.uses_proof_steps(),
        )?;
        if targets.is_some() && self.invocation.command != "action-spec" {
            summary.observe(self.project, plan, sources.len());
            dump_keys_if_requested(&theory_keys, keys)?;
        }
        let build = scheduler::Build {
            holbuild: self.holbuild,
            cache_root: self.cache_root,
            toolchain: self.toolchain,
            keys,
            context: &theory_keys,
            analysis: self.analysis,
            options: self.options,
            cache: &self.cache,
            cache_policy: &self.cache_policy,
            tactic_timeouts: &tactic_timeouts,
            checkpoint_limit_gb: self.project.checkpoint_limit_gb,
            check_only: targets.is_some_and(|request| !request.requested.names().is_empty())
                && self.options.kind == ExecutionKind::CheckOnly,
            remote_settled: &std::collections::BTreeSet::new(),
            remote_checks: &std::collections::BTreeSet::new(),
        };
        let named = targets.is_some_and(|request| !request.requested.names().is_empty());
        let specs = SpecExport::for_build(self.project, self.hol, &build, named);
        self.run_planned(&build, summary, &specs, purpose, record)
    }

    fn run_planned(
        &self,
        build: &scheduler::Build<'_>,
        summary: &mut Summary,
        specs: &SpecExport<'_>,
        purpose: PlanUse<'_>,
        record: impl FnOnce(),
    ) -> Result<Option<u64>> {
        let route = purpose.route;
        let probes = build.cache_policy.prefetch.unwrap_or(16);
        let status_mode = self.options.mode;
        let invocation = self.invocation;
        let quiet = status_mode == status::Mode::Quiet;
        if matches!(route, BuildRoute::Export) {
            record();
            SpecExport::check_export(invocation.kernel(), build.cache_policy.disabled)?;
            specs.print(self.remote, invocation.flag("upload"), probes, quiet)?;
            return Ok(None);
        }
        let mut status = status::Status::new(
            status_mode,
            self.started,
            build.context.plan.nodes.len(),
            self.workers,
        );
        let result = build.cache.with_cpu_pressure(|| {
            let BuildRoute::Remote(options) = route else {
                record();
                return if matches!(route, BuildRoute::Restore) {
                    build.restore_only(self.workers, &mut status, summary)
                } else {
                    build.run(self.workers, &mut status, summary)
                };
            };
            let cache = self
                .remote
                .context("--remote-exec needs a remote cache: pass --remote-cache URL")?;
            let coordinator = Coordinator::new(&options.coordinator)?;
            SpecExport::check_export(invocation.kernel(), build.cache_policy.disabled)?;
            RemoteBuild {
                coordinator: &coordinator,
                graph: self.graph,
                sigobj: self.sigobj,
                cache,
                specs,
                options,
                later_wave: purpose.rebuilt_sources,
                probes,
                prefetch_width: build
                    .cache_policy
                    .prefetch
                    .unwrap_or_else(|| (2 * self.workers).max(50)),
                quiet,
            }
            .run(build, self.workers, &mut status, summary, record)
        });
        if matches!(route, BuildRoute::Remote(options) if matches!(options.mode, RemoteMode::Detach))
        {
            return result.map(|_| None);
        }
        if result.is_ok() || !matches!(route, BuildRoute::Remote(_)) {
            status.finish()?;
        }
        result.map(Some)
    }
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

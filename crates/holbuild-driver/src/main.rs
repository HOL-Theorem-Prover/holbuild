mod analysis;
mod archive;
mod archive_export;
mod cache_cli;
mod cache_config;
mod cache_gc;
mod cache_prefetch;
mod cancellation;
mod cli;
mod deps_checkpoint;
mod diagnostics;
mod execution_options;
mod files;
mod fs_cache;
mod kv;
mod local_heap;
mod lock;
mod machine_memory;
mod outputs;
mod plan;
mod prelude;
mod project;
mod proof_analysis;
mod proof_checkpoints;
mod proof_script;
mod runtime;
mod saved_state;
mod scheduler;
mod sources;
mod targets;
mod theory;
mod theory_cache;
mod theory_keys;
mod theory_manifest;
mod toolchain;
mod toolchain_archive;

use std::env;
use std::fmt::Write as _;
use std::num::NonZeroUsize;
use std::path::Path;
use std::process::ExitCode;
use std::thread;
use std::time::Instant;

use anyhow::{Result, bail};

use crate::analysis::Analysis;
use crate::cache_cli::{CommandKind, GcScope};
use crate::cache_gc::Collection;
use crate::cli::Invocation;
use crate::files::write_atomic;
use crate::fs_cache::FileCache;
use crate::lock::ProjectLock;
use crate::plan::{Plan, Sigobj};
use crate::project::{Graph, Project, TacticTimeouts};
use crate::sources::Kind;
use crate::theory_cache::TheoryCache;
use crate::theory_keys::TheoryKeys;
use crate::toolchain::Toolchain;

fn main() -> ExitCode {
    holbuild_core::run_supervisor_if_requested();
    match cli::parse().and_then(run) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("holbuild: {error:#}");
            ExitCode::FAILURE
        }
    }
}

fn run(invocation: Invocation) -> Result<()> {
    crate::project::configure_offline(invocation.offline);
    if invocation.holdir.is_some() {
        bail!("--holdir is no longer supported; declare dependencies.hol");
    }
    let root = invocation
        .cache_dir
        .as_ref()
        .map_or_else(toolchain::cache_root, |dir| Ok(std::path::absolute(dir)?))?;
    let result = run_at(invocation, &root);
    FileCache { root: &root }.flush_growth().ok();
    result
}

fn run_at(invocation: Invocation, root: &std::path::Path) -> Result<()> {
    match &invocation.kind {
        CommandKind::Build => build(&invocation, root),
        CommandKind::BuildHol | CommandKind::Context => project_command(&invocation, root),
        CommandKind::Gc(options) => {
            let collection = Collection::new(options.days, options.quiet);
            if matches!(options.scope, GcScope::All | GcScope::Project) {
                collection.project(
                    &Project::discover(invocation.source_dir)?,
                    root,
                    options.max_checkpoints_gb,
                )?;
            }
            if options.scope != GcScope::Project {
                collection.cache(root, options.scope)?;
            }
            Ok(())
        }
        CommandKind::Import(path) => archive::import(path, root),
        CommandKind::Export(options) => {
            if options.build {
                build(&invocation, root)?;
            }
            export(&invocation, root, options)
        }
    }
}

fn project_command(invocation: &Invocation, root: &Path) -> Result<()> {
    let context = matches!(invocation.kind, CommandKind::Context);
    if !invocation.targets.is_empty() {
        let name = if context { "context" } else { "buildhol" };
        bail!("usage: holbuild {name} [--trknl]");
    }
    let project = Project::discover(invocation.source_dir.clone())?;
    let graph = Graph::resolve(&project, root, invocation.kernel)?;
    if context {
        return graph.write_context();
    }
    let remote = project
        .remote_cache
        .client(invocation.remote_cache.as_deref(), invocation.offline)?;
    let jobs = invocation.jobs.or(project.jobs).map(NonZeroUsize::get);
    let toolchain =
        Toolchain::ensure(graph.hol()?, root, invocation.kernel, jobs, remote.as_ref())?;
    println!("{}", toolchain.holdir.display());
    Ok(())
}

fn build(invocation: &Invocation, cache_root: &Path) -> Result<()> {
    let started = Instant::now();
    let project = Project::discover(invocation.source_dir.clone())?;
    let graph = Graph::resolve(&project, cache_root, invocation.kernel)?;
    let remote = project
        .remote_cache
        .client(invocation.remote_cache.as_deref(), invocation.offline)?;
    let jobs = invocation.jobs.or(project.jobs).map(NonZeroUsize::get);
    let toolchain = Toolchain::ensure(
        graph.hol()?,
        cache_root,
        invocation.kernel,
        jobs,
        remote.as_ref(),
    )?;
    let cache = TheoryCache::new(cache_root, remote.as_ref());
    let holbuild_dir = project.holbuild_dir();
    let operation = if invocation.dry_run {
        "dry-run"
    } else {
        "build"
    };
    let lock = ProjectLock::acquire(&holbuild_dir, operation)?;
    let sources = graph.sources(&toolchain)?;
    let targets = graph.targets(
        &sources,
        &invocation.targets,
        invocation.first_word.as_deref(),
    )?;
    let workers = jobs.unwrap_or_else(default_jobs);
    let analysis = Analysis::new(&toolchain, cache_root, workers);
    let sigobj_dir = toolchain.holdir.join("sigobj");
    let sigobj = Sigobj(&sigobj_dir);
    let plan = Plan::new(&sources, &targets, &analysis, &sigobj)?;
    let keys = plan.input_keys(&toolchain.action_key);
    let heap_runtime = plan::heap_runtime_key()?;
    let theory_keys = TheoryKeys {
        plan: &plan,
        toolchain: toolchain.exact_key()?,
        heap_runtime: &heap_runtime,
    };
    let tactic_timeouts = TacticTimeouts::for_project(
        &project,
        &sources,
        &analysis,
        &sigobj,
        invocation.execution.uses_proof_steps(),
    )?;
    dump_keys_if_requested(&theory_keys, &keys)?;
    if invocation.dry_run {
        plan.describe(&keys);
        return Ok(());
    }
    let result = cache.with_cpu_pressure(|| {
        scheduler::Build {
            tactic_timeouts: &tactic_timeouts,
            holbuild: &holbuild_dir,
            toolchain: &toolchain,
            keys: &keys,
            context: &theory_keys,
            analysis: &analysis,
            options: &invocation.execution,
            cache: &cache,
            cache_policy: &invocation.cache_policy,
            verbose: invocation.verbose,
        }
        .run(workers)
    });
    println!(
        "holbuild finished in {:.3}s",
        started.elapsed().as_secs_f64()
    );
    if let Ok(work) = result.as_ref() {
        cache_gc::automatic(&project, lock, cache_root, *work);
    }
    result.map(|_| ())
}

fn export(invocation: &Invocation, root: &Path, options: &cache_cli::Export) -> Result<()> {
    let project = Project::discover(invocation.source_dir.clone())?;
    let graph = Graph::resolve(&project, root, invocation.kernel)?;
    let hol = graph.hol()?;
    let remote = project
        .remote_cache
        .client(invocation.remote_cache.as_deref(), invocation.offline)?;
    let jobs = invocation.jobs.or(project.jobs).map(NonZeroUsize::get);
    let toolchain = Toolchain::ensure(hol, root, invocation.kernel, jobs, remote.as_ref())?;
    let export = archive_export::Export {
        path: &options.path,
        sidecar: options.sidecar.as_deref(),
        project: &project,
        hol,
        toolchain_key: &toolchain.action_key,
        targets: &invocation.targets,
        closure: options.closure,
        sources_only: options.sources_only,
    };
    let cache = TheoryCache::new(root, remote.as_ref());
    if options.sources_only {
        return export.write(&cache, &[]);
    }
    let sources = graph.sources(&toolchain)?;
    let indices = graph.targets(&sources, &invocation.targets, None)?;
    let analysis = Analysis::new(&toolchain, root, jobs.unwrap_or_else(default_jobs));
    let plan = Plan::new(
        &sources,
        &indices,
        &analysis,
        &Sigobj(&toolchain.holdir.join("sigobj")),
    )?;
    let keys = plan.input_keys(&toolchain.action_key);
    let actions = archive_export::selected_actions(
        plan.nodes
            .iter()
            .zip(&keys)
            .filter(|(node, _)| options.closure || node.source.package.name == project.name)
            .map(|(node, key)| (node.source, key.as_str())),
    );
    export.write(&cache, &actions)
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

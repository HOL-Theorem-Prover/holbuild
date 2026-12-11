mod analysis;
mod archive;
mod archive_export;
mod cache_cli;
mod cache_config;
mod cache_gc;
mod cache_prefetch;
mod cli;
mod deps_checkpoint;
mod diagnostics;
mod execution_options;
mod files;
mod fs_cache;
mod kv;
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

use anyhow::Result;

use crate::analysis::Analysis;
use crate::cache_cli::{CommandKind, GcScope};
use crate::cache_gc::Collection;
use crate::cli::Invocation;
use crate::files::write_atomic;
use crate::fs_cache::FileCache;
use crate::lock::ProjectLock;
use crate::plan::{Plan, Sigobj};
use crate::project::Project;
use crate::sources::{Kind, Package};
use crate::targets::Selection;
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
        CommandKind::Gc(options) => {
            let collection = Collection::new(options.days, options.quiet);
            if matches!(options.scope, GcScope::All | GcScope::Project) {
                collection.project(&Project::discover(invocation.source_dir)?)?;
            }
            if options.scope != GcScope::Project {
                collection.cache(root, options.scope == GcScope::Toolchains)?;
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

fn build(invocation: &Invocation, cache_root: &Path) -> Result<()> {
    let started = Instant::now();
    let project = Project::discover(invocation.source_dir.clone())?;
    let holbuild_dir = project.holbuild_dir();
    let lock = ProjectLock::acquire(&holbuild_dir, "build")?;
    let remote = project
        .remote_cache
        .client(invocation.remote_cache.as_deref(), invocation.offline)?;
    let toolchain = Toolchain::cached(
        &project.hol,
        cache_root,
        remote.as_ref(),
        invocation.offline,
    )?;
    let cache = TheoryCache::new(cache_root, remote.as_ref());
    let package = Package::of_project(&project);
    let sources = sources::discover(&project, &package)?;
    let targets = Selection {
        sources: &sources,
        package: &package,
        roots: &project.sources.roots,
    }
    .resolve(&invocation.targets, invocation.first_word.as_deref())?;
    let jobs = invocation
        .jobs
        .or(project.jobs)
        .map_or_else(default_jobs, NonZeroUsize::get);
    let analysis = Analysis::new(&toolchain, cache_root, jobs);
    let sigobj = toolchain.holdir.join("sigobj");
    let plan = Plan::new(&sources, &targets, &analysis, &Sigobj(&sigobj))?;
    let keys = plan.input_keys(&toolchain.action_key);
    let heap_runtime = plan::heap_runtime_key()?;
    let theory_keys = TheoryKeys {
        plan: &plan,
        toolchain: toolchain.exact_key()?,
        heap_runtime: &heap_runtime,
    };
    dump_keys_if_requested(&theory_keys, &keys)?;
    let result = cache.with_cpu_pressure(|| {
        scheduler::Build {
            holbuild: &holbuild_dir,
            toolchain: &toolchain,
            keys: &keys,
            context: &theory_keys,
            analysis: &analysis,
            options: &invocation.execution,
            cache: &cache,
            cache_policy: &invocation.cache_policy,
        }
        .run(jobs)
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

fn cached_toolchain(
    project: &Project,
    invocation: &Invocation,
    cache_root: &Path,
) -> Result<Toolchain> {
    let remote = project
        .remote_cache
        .client(invocation.remote_cache.as_deref(), invocation.offline)?;
    Toolchain::cached(
        &project.hol,
        cache_root,
        remote.as_ref(),
        invocation.offline,
    )
}

fn export(invocation: &Invocation, root: &Path, options: &cache_cli::Export) -> Result<()> {
    let project = Project::discover(invocation.source_dir.clone())?;
    let toolchain = cached_toolchain(&project, invocation, root)?;
    let package = Package::of_project(&project);
    let sources = sources::discover(&project, &package)?;
    let export = archive_export::Export {
        path: &options.path,
        sidecar: options.sidecar.as_deref(),
        project: &project,
        sources: &sources,
        toolchain_key: &toolchain.action_key,
        targets: &invocation.targets,
        closure: options.closure,
        sources_only: options.sources_only,
    };
    let remote = project
        .remote_cache
        .client(invocation.remote_cache.as_deref(), invocation.offline)?;
    let cache = TheoryCache::new(root, remote.as_ref());
    if options.sources_only {
        return export.write(&cache, &[]);
    }
    let indices = Selection {
        sources: &sources,
        package: &package,
        roots: &project.sources.roots,
    }
    .resolve(&invocation.targets, None)?;
    let jobs = invocation
        .jobs
        .or(project.jobs)
        .map_or_else(default_jobs, NonZeroUsize::get);
    let analysis = Analysis::new(&toolchain, root, jobs);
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

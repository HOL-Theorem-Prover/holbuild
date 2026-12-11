mod analysis;
mod cancellation;
mod cli;
mod deps_checkpoint;
mod diagnostics;
mod exec_action;
mod execution_options;
mod files;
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
mod remote;
mod run_action;
mod runtime;
mod saved_state;
mod scheduler;
mod sources;
mod tactic_timeouts;
mod targets;
mod theory;
mod theory_keys;
mod theory_specs;
mod toolchain;

use std::env;
use std::fmt::Write as _;
use std::num::NonZeroUsize;
use std::process::ExitCode;
use std::thread;
use std::time::Instant;

use anyhow::{Result, bail};

use crate::analysis::Analysis;
use crate::cli::{BuildInvocation, BuildMode, Invocation};
use crate::files::write_atomic;
use crate::lock::ProjectLock;
use crate::plan::{Plan, Sigobj};
use crate::project::{Graph, Project};
use crate::sources::Kind;
use crate::theory_keys::TheoryKeys;
use crate::toolchain::Toolchain;

fn main() -> ExitCode {
    holbuild_core::run_supervisor_if_requested();
    let result = cli::parse().and_then(|command| match command {
        Invocation::Build(build_args) => build(build_args).map(|()| ExitCode::SUCCESS),
        Invocation::Run(run_args) => run_action::run(run_args).map(|()| ExitCode::SUCCESS),
        Invocation::Exec(action_args) => exec_action::run(action_args),
        Invocation::SandboxCheck => exec_action::sandbox_check().map(|()| ExitCode::SUCCESS),
    });
    match result {
        Ok(code) => code,
        Err(error) => {
            eprintln!("holbuild: {error:#}");
            if error.is::<run_action::NeedsRemote>() {
                ExitCode::from(75)
            } else {
                ExitCode::FAILURE
            }
        }
    }
}

fn build(mut invocation: BuildInvocation) -> Result<()> {
    let started = Instant::now();
    let project = Project::discover(invocation.source_dir.take())?;
    if invocation.holdir.is_some() {
        bail!("--holdir is no longer supported; declare dependencies.hol");
    }
    let cache_root = invocation
        .cache_dir
        .as_ref()
        .map_or_else(toolchain::cache_root, |path| Ok(std::path::absolute(path)?))?;
    let graph = Graph::resolve(&project, &cache_root, invocation.kernel)?;
    if matches!(invocation.mode, BuildMode::Context) {
        if !invocation.targets.is_empty() {
            bail!("usage: holbuild context [--trknl]");
        }
        return graph.write_context();
    }
    let jobs = invocation.jobs.or(project.jobs).map(NonZeroUsize::get);
    let hol = graph.hol()?;
    let toolchain = Toolchain::ensure(hol, &cache_root, invocation.kernel, jobs)?;
    if matches!(invocation.mode, BuildMode::BuildHol) {
        if !invocation.targets.is_empty() {
            bail!("usage: holbuild buildhol [--trknl]");
        }
        println!("{}", toolchain.holdir.display());
        return Ok(());
    }
    build_plan(
        invocation,
        &project,
        &graph,
        &toolchain,
        &cache_root,
        jobs.unwrap_or_else(default_jobs),
        started,
    )
}

fn build_plan(
    invocation: BuildInvocation,
    project: &Project,
    graph: &Graph<'_>,
    toolchain: &Toolchain,
    cache_root: &std::path::Path,
    workers: usize,
    started: Instant,
) -> Result<()> {
    let holbuild_dir = project.holbuild_dir();
    let operation = if invocation.dry_run {
        "dry-run"
    } else if matches!(invocation.mode, BuildMode::ActionSpec(_)) {
        "action-spec"
    } else {
        "build"
    };
    let _lock = ProjectLock::acquire(&holbuild_dir, operation)?;
    let sources = graph.sources(toolchain)?;
    let targets = graph.targets(
        &sources,
        &invocation.targets,
        invocation.first_word.as_deref(),
    )?;
    let analysis = Analysis::new(toolchain, cache_root, workers);
    let sigobj = toolchain.holdir.join("sigobj");
    let sigobj = Sigobj(&sigobj);
    let plan = Plan::new(&sources, &targets, &analysis, &sigobj)?;
    let timeouts = manifest_timeouts(project, &sources, &analysis, &sigobj)?;
    let execution = invocation.execution.with_manifest(&project.name, timeouts);
    let keys = plan.input_keys(&toolchain.action_key);
    let heap_runtime = plan::heap_runtime_key()?;
    if let BuildMode::ActionSpec(options) = invocation.mode {
        return theory_specs::SpecExport {
            project,
            hol: graph.hol()?,
            plan: &plan,
            keys: &keys,
            toolchain_key: &toolchain.action_key,
            heap_runtime: &heap_runtime,
            options: &execution,
            named_targets: !invocation.targets.is_empty(),
        }
        .print(&options);
    }
    let theory_keys = TheoryKeys {
        plan: &plan,
        toolchain: toolchain.exact_key()?,
        heap_runtime: &heap_runtime,
    };
    dump_keys_if_requested(&theory_keys, &keys)?;
    if invocation.dry_run {
        plan.describe(&keys);
        return Ok(());
    }
    let result = scheduler::Build {
        holbuild: &holbuild_dir,
        toolchain,
        keys: &keys,
        context: &theory_keys,
        analysis: &analysis,
        options: &execution,
        verbose: invocation.verbose,
    }
    .run(workers);
    println!(
        "holbuild finished in {:.3}s",
        started.elapsed().as_secs_f64()
    );
    result
}

fn manifest_timeouts(
    project: &Project,
    sources: &[sources::Source],
    analysis: &Analysis<'_>,
    sigobj: &Sigobj<'_>,
) -> Result<tactic_timeouts::ManifestTimeouts> {
    let roots: Vec<_> = sources
        .iter()
        .enumerate()
        .filter(|(_, source)| {
            source.package.name == project.name
                && project
                    .root_tactic_timeouts()
                    .contains_key(&source.relative_path)
        })
        .map(|(index, _)| index)
        .collect();
    let entry_plan = (!roots.is_empty())
        .then(|| Plan::new(sources, &roots, analysis, sigobj))
        .transpose()?;
    tactic_timeouts::ManifestTimeouts::read(project, sources, entry_plan.as_ref())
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

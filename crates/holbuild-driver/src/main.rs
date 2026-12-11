mod ahead;
mod ahead_prediction;
mod analysis;
mod cancellation;
mod cli;
mod delimiters;
mod deps_checkpoint;
mod diagnostics;
mod execution_options;
mod files;
mod kv;
mod local_heap;
mod local_pipeline;
mod lock;
mod machine_memory;
mod outline;
mod outputs;
mod plan;
mod prelude;
mod project;
mod proof_analysis;
mod proof_checkpoints;
mod proof_deferrals;
mod proof_script;
mod runtime;
mod saved_state;
mod scheduler;
mod sources;
mod targets;
mod theory;
mod theory_keys;
mod theory_numbering;
mod toolchain;

use std::env;
use std::fmt::Write as _;
use std::num::NonZeroUsize;
use std::process::ExitCode;
use std::thread;
use std::time::Instant;

use anyhow::{Result, bail};

use crate::analysis::Analysis;
use crate::cli::{Invocation, Mode};
use crate::files::write_atomic;
use crate::lock::ProjectLock;
use crate::plan::{Plan, Sigobj};
use crate::project::{Graph, Project, TacticTimeouts};
use crate::sources::Kind;
use crate::theory_keys::TheoryKeys;
use crate::toolchain::Toolchain;

fn main() -> ExitCode {
    holbuild_core::run_supervisor_if_requested();
    match cli::parse().and_then(build) {
        Ok(()) => ExitCode::SUCCESS,
        Err(error) => {
            eprintln!("holbuild: {error:#}");
            ExitCode::FAILURE
        }
    }
}

fn build(invocation: Invocation) -> Result<()> {
    let started = Instant::now();
    let project = Project::discover(invocation.source_dir)?;
    if invocation.holdir.is_some() {
        bail!("--holdir is no longer supported; declare dependencies.hol");
    }
    let cache_root = invocation
        .cache_dir
        .map_or_else(toolchain::cache_root, |path| Ok(std::path::absolute(path)?))?;
    let graph = Graph::resolve(&project, &cache_root, invocation.kernel)?;
    if matches!(invocation.mode, Mode::Context) {
        if !invocation.targets.is_empty() {
            bail!("usage: holbuild context [--trknl]");
        }
        return graph.write_context();
    }
    let jobs = invocation.jobs.or(project.jobs).map(NonZeroUsize::get);
    let toolchain = Toolchain::ensure(graph.hol()?, &cache_root, invocation.kernel, jobs)?;
    if matches!(invocation.mode, Mode::BuildHol) {
        if !invocation.targets.is_empty() {
            bail!("usage: holbuild buildhol [--trknl]");
        }
        println!("{}", toolchain.holdir.display());
        return Ok(());
    }
    let holbuild_dir = project.holbuild_dir();
    let operation = if invocation.dry_run {
        "dry-run"
    } else {
        "build"
    };
    let _lock = ProjectLock::acquire(&holbuild_dir, operation)?;
    let sources = graph.sources(&toolchain)?;
    let targets = graph.targets(
        &sources,
        &invocation.targets,
        invocation.first_word.as_deref(),
    )?;
    let workers = jobs.unwrap_or_else(default_jobs);
    let analysis = Analysis::new(&toolchain, &cache_root, workers);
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
    let result = scheduler::Build {
        tactic_timeouts: &tactic_timeouts,
        holbuild: &holbuild_dir,
        toolchain: &toolchain,
        keys: &keys,
        context: &theory_keys,
        analysis: &analysis,
        options: &invocation.execution,
        verbose: invocation.verbose,
    }
    .run(workers);
    println!(
        "holbuild finished in {:.3}s",
        started.elapsed().as_secs_f64()
    );
    result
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

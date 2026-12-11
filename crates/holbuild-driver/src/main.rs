mod analysis;
mod cli;
mod files;
mod kv;
mod lock;
mod outputs;
mod plan;
mod project;
mod runtime;
mod sources;
mod targets;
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
use crate::outputs::Outputs;
use crate::plan::{Plan, Sigobj};
use crate::project::{Graph, Project};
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
    let analysis = Analysis::new(&toolchain, &cache_root, jobs.unwrap_or_else(default_jobs));
    let sigobj = toolchain.holdir.join("sigobj");
    let plan = Plan::new(&sources, &targets, &analysis, &Sigobj(&sigobj))?;
    let keys = plan.input_keys(&toolchain.action_key);
    dump_keys_if_requested(&plan, &keys)?;
    if invocation.dry_run {
        plan.describe(&keys);
        return Ok(());
    }
    let outputs = Outputs::new(&holbuild_dir, &toolchain);
    for (node, key) in plan.nodes.iter().zip(&keys) {
        let node_outputs = outputs.of(&plan, node);
        if !node.policy.always_reexecute && node_outputs.current(key) {
            if invocation.verbose {
                println!("{} is up to date", node.source.logical);
            }
            continue;
        }
        node_outputs.write_objects()?;
        outputs.record(&node_outputs, node, key)?;
        println!("{} built", node.source.logical);
    }
    println!(
        "holbuild finished in {:.3}s",
        started.elapsed().as_secs_f64()
    );
    Ok(())
}

fn default_jobs() -> usize {
    thread::available_parallelism().map_or(1, |cores| (cores.get() / 2).max(1))
}

/// Writes every planned node's input key to `HOLBUILD_DUMP_KEYS`, under the
/// toolchain key `HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY` names if set, so tests can
/// compare keys across machines.
fn dump_keys_if_requested(plan: &Plan<'_>, keys: &[String]) -> Result<()> {
    let Some(path) = env::var_os("HOLBUILD_DUMP_KEYS") else {
        return Ok(());
    };
    let override_keys = env::var("HOLBUILD_DUMP_KEYS_TOOLCHAIN_KEY")
        .ok()
        .filter(|key| !key.is_empty())
        .map(|key| plan.input_keys(&key));
    let mut rows: Vec<(String, &String)> = plan
        .nodes
        .iter()
        .zip(override_keys.as_deref().unwrap_or(keys))
        .map(|(node, key)| {
            let source = node.source;
            (
                format!(
                    "{}\0{}\0{}",
                    source.package.name, source.relative_path, source.logical
                ),
                key,
            )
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

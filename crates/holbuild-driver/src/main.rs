mod analysis;
mod archive_cli;
mod artifact;
mod build_report;
mod check;
mod cli;
mod command_summary;
mod execution_plan;
mod files;
mod kv;
mod lock;
mod outputs;
mod plan;
mod project;
mod project_inputs;
mod runtime;
mod session;
mod source_directives;
mod sources;
mod status;
mod targets;
mod toolchain;
mod watch;

use std::env;
use std::fmt::Write as _;
use std::num::NonZeroUsize;
use std::process::ExitCode;
use std::thread;
use std::time::Instant;

use anyhow::{Result, bail};

use crate::analysis::Analysis;
use crate::cli::Invocation;
use crate::command_summary::Summary;
use crate::files::write_atomic;
use crate::lock::ProjectLock;
use crate::outputs::Outputs;
use crate::plan::{Plan, Sigobj};
use crate::project::Project;
use crate::sources::Package;
use crate::targets::Selection;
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
    match invocation.command.as_str() {
        "build" if invocation.options.get_flag("watch") => {
            watch::build(invocation, |invocation| build(invocation, summary))
        }
        "build" => build(invocation, summary),
        "buildhol" => artifact::buildhol(invocation),
        "heap" | "executable" | "clean" => artifact::run(invocation, summary),
        "run" | "repl" => session::run(invocation, summary),
        "check" => check::run(invocation, summary),
        "execution-plan" => execution_plan::run(invocation),
        "import" => archive_cli::import(invocation),
        "export" => archive_cli::export(invocation),
        "cache" => match invocation.options.subcommand() {
            None => bail!("cache command requires subcommand: gc"),
            Some(_) => bail!("holbuild cache gc: not supported by this build yet"),
        },
        command => bail!("holbuild {command}: not supported by this build yet"),
    }
}

fn build(invocation: &Invocation, summary: &mut Summary) -> Result<()> {
    if invocation
        .options
        .get_one::<String>("remote-exec")
        .is_some()
    {
        bail!("holbuild build --remote-exec: not supported by this build yet");
    }
    build_and_inspect(invocation, &invocation.targets, summary, |_, _| Ok(()))
}

fn build_and_inspect(
    invocation: &Invocation,
    requested: &[String],
    summary: &mut Summary,
    inspect: impl FnOnce(&Project, &Plan<'_>) -> Result<()>,
) -> Result<()> {
    let started = Instant::now();
    let project = Project::discover(invocation.source_dir.clone())?;
    let holbuild_dir = project.holbuild_dir();
    let dry_run = invocation
        .options
        .try_get_one::<bool>("dry-run")
        .is_ok_and(|value| value == Some(&true));
    let operation = if dry_run { "dry-run" } else { "build" };
    let _lock = ProjectLock::acquire(&holbuild_dir, operation)?;
    let cache_root = invocation.cache_root()?;
    let toolchain = Toolchain::cached(&project.hol, &cache_root)?;
    let package = Package::of_project(&project);
    let sources = sources::discover(&project, &package)?;
    let targets = Selection {
        sources: &sources,
        package: &package,
        roots: &project.sources.roots,
    }
    .resolve(requested, invocation.first_word.as_deref())?;
    let jobs = invocation
        .jobs
        .or(project.jobs)
        .map_or_else(default_jobs, NonZeroUsize::get);
    let analysis = Analysis::new(&toolchain, &cache_root, jobs);
    let sigobj = toolchain.holdir.join("sigobj");
    let plan = Plan::new(&sources, &targets, &analysis, &Sigobj(&sigobj))?;
    let keys = plan.input_keys(&toolchain.action_key);
    if dry_run {
        build_report::describe(&plan, &keys);
        return Ok(());
    }
    summary.observe(&project, &plan, sources.len());
    dump_keys_if_requested(&plan, &keys)?;
    let outputs = Outputs::new(&holbuild_dir, &toolchain);
    let mode = status::Mode::for_matches(&invocation.options);
    let mut status = status::Status::new(mode, started, plan.nodes.len(), jobs);
    let forced = invocation
        .options
        .try_get_one::<String>("force")
        .is_ok_and(|value| value.is_some())
        || ["force-theory", "force-project", "force-full"]
            .iter()
            .any(|flag| {
                invocation
                    .options
                    .try_get_one::<bool>(flag)
                    .is_ok_and(|value| value == Some(&true))
            });
    for (node, key) in plan.nodes.iter().zip(&keys) {
        let start = status.start_node(node.source)?;
        let node_outputs = outputs.of(&plan, node);
        let outcome = if !forced && node_outputs.current(key) {
            status::Outcome::Unchanged
        } else {
            node_outputs.write_objects()?;
            outputs.record(&node_outputs, node, key)?;
            status::Outcome::Built
        };
        summary.outcome(outcome);
        status.finish_node(node.source, start, outcome)?;
    }
    status.finish()?;
    inspect(&project, &plan)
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

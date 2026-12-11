use std::num::NonZeroUsize;
use std::path::PathBuf;

use anyhow::{Result, bail};
use clap::{Arg, ArgAction, Command, value_parser};

use crate::execution_options::ExecutionOptions;
use crate::targets::COMMANDS;
use crate::theory_specs::ExportOptions;

pub(crate) enum Invocation {
    Build(BuildInvocation),
    Run(crate::run_action::Options),
    Exec(crate::exec_action::Options),
    SandboxCheck,
}

/// A parsed `build` command line.
pub(crate) struct BuildInvocation {
    pub(crate) jobs: Option<NonZeroUsize>,
    pub(crate) source_dir: Option<PathBuf>,
    pub(crate) targets: Vec<String>,
    pub(crate) execution: ExecutionOptions,
    pub(crate) mode: BuildMode,
    /// The first word, when `build` was left out and it may be a mistyped command.
    pub(crate) first_word: Option<String>,
}

pub(crate) enum BuildMode {
    Local,
    ActionSpec(ExportOptions),
}

pub(crate) fn parse() -> Result<Invocation> {
    let command = Command::new("holbuild")
        .version(env!("CARGO_PKG_VERSION"))
        .about("Build HOL4 projects")
        .arg(
            Arg::new("jobs")
                .short('j')
                .long("jobs")
                .value_name("N")
                .value_parser(value_parser!(NonZeroUsize))
                .help("Run up to N jobs at once"),
        )
        .arg(
            Arg::new("source-dir")
                .long("source-dir")
                .global(true)
                .value_name("DIR")
                .value_parser(value_parser!(PathBuf))
                .help("Find the project from DIR instead of the current directory"),
        )
        .arg(Arg::new("remote-cache").long("remote-cache").global(true))
        .arg(
            Arg::new("quiet")
                .long("quiet")
                .global(true)
                .action(ArgAction::SetTrue),
        )
        .arg(
            Arg::new("prefetch-concurrency")
                .long("prefetch-concurrency")
                .global(true)
                .value_parser(value_parser!(NonZeroUsize)),
        )
        .arg(
            Arg::new("args")
                .value_name("TARGET")
                .action(ArgAction::Append)
                .help("[build] followed by logical names or source paths"),
        )
        .subcommand(crate::run_action::command())
        .subcommand(crate::exec_action::command())
        .subcommand(action_spec())
        .subcommand(Command::new("sandbox-check").hide(true))
        .disable_help_subcommand(true);
    let matches = ExecutionOptions::args(ExecutionOptions::global_args(command)).get_matches();
    if let Some(command) = matches.subcommand_matches("run-action") {
        return crate::run_action::Options::parse(command).map(Invocation::Run);
    }
    if let Some(command) = matches.subcommand_matches("exec-action") {
        return crate::exec_action::Options::parse(command).map(Invocation::Exec);
    }
    if let Some(command) = matches.subcommand_matches("action-spec") {
        return export_invocation(&matches, command);
    }
    if matches.subcommand_matches("sandbox-check").is_some() {
        return Ok(Invocation::SandboxCheck);
    }
    let mut targets: Vec<String> = matches
        .get_many::<String>("args")
        .into_iter()
        .flatten()
        .cloned()
        .collect();
    let first_word = match targets.first().map(String::as_str) {
        Some("build") => {
            targets.remove(0);
            None
        }
        Some(command) if COMMANDS.contains(&command) => {
            bail!("holbuild {command}: not supported by this build yet")
        }
        _ => targets.first().cloned(),
    };
    invocation(&matches, &matches, targets, first_word, BuildMode::Local)
}

fn export_invocation(outer: &clap::ArgMatches, command: &clap::ArgMatches) -> Result<Invocation> {
    if ["dry-run", "watch", "repl-on-failure"]
        .iter()
        .any(|flag| command.get_flag(flag))
    {
        bail!("action-spec does not run builds: remove --dry-run, --watch and --repl-on-failure");
    }
    if command.get_flag("no-cache") {
        bail!(
            "action-spec: a remote action's result is its cache entry, so --no-cache can't apply"
        );
    }
    let action = BuildMode::ActionSpec(ExportOptions {
        upload: command.get_flag("upload"),
        cache: command.get_one::<String>("remote-cache").cloned(),
        quiet: command.get_flag("quiet"),
        probes: command
            .get_one::<NonZeroUsize>("prefetch-concurrency")
            .map_or(16, |n| n.get()),
    });
    let targets = command
        .get_many::<String>("targets")
        .into_iter()
        .flatten()
        .cloned()
        .collect();
    invocation(outer, command, targets, None, action)
}

fn invocation(
    outer: &clap::ArgMatches,
    options: &clap::ArgMatches,
    targets: Vec<String>,
    first_word: Option<String>,
    mode: BuildMode,
) -> Result<Invocation> {
    Ok(Invocation::Build(BuildInvocation {
        jobs: outer.get_one::<NonZeroUsize>("jobs").copied(),
        source_dir: options.get_one::<PathBuf>("source-dir").cloned(),
        targets,
        execution: ExecutionOptions::read(options)?,
        first_word,
        mode,
    }))
}

fn action_spec() -> Command {
    ExecutionOptions::args(
        Command::new("action-spec")
            .about("Export the action specifications of a build without running it")
            .args(
                [
                    "upload",
                    "remote-only",
                    "dry-run",
                    "watch",
                    "repl-on-failure",
                    "no-cache",
                ]
                .into_iter()
                .map(|name| Arg::new(name).long(name).action(ArgAction::SetTrue)),
            )
            .arg(
                Arg::new("targets")
                    .value_name("TARGET")
                    .action(ArgAction::Append),
            ),
    )
}

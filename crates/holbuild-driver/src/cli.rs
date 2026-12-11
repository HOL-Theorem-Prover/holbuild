use std::num::NonZeroUsize;
use std::path::PathBuf;

use anyhow::{Result, bail};
use clap::{Arg, ArgAction, Command, value_parser};

use crate::execution_options::ExecutionOptions;
use crate::targets::COMMANDS;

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
    ActionSpec { upload: bool, cache: Option<String> },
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
        let action = BuildMode::ActionSpec {
            upload: command.get_flag("upload"),
            cache: command.get_one::<String>("remote-cache").cloned(),
        };
        let targets = command
            .get_many::<String>("targets")
            .into_iter()
            .flatten()
            .cloned()
            .collect();
        return invocation(&matches, command, targets, None, action);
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
            .arg(Arg::new("upload").long("upload").action(ArgAction::SetTrue))
            .arg(
                Arg::new("remote-only")
                    .long("remote-only")
                    .action(ArgAction::SetTrue),
            )
            .arg(
                Arg::new("targets")
                    .value_name("TARGET")
                    .action(ArgAction::Append),
            ),
    )
}

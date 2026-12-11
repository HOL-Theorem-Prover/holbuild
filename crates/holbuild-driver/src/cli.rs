use std::num::NonZeroUsize;
use std::path::PathBuf;

use anyhow::{Result, bail};
use clap::{Arg, ArgAction, Command, value_parser};

use crate::execution_options::ExecutionOptions;
use crate::targets::COMMANDS;

/// A parsed `build` command line.
pub(crate) struct Invocation {
    pub(crate) jobs: Option<NonZeroUsize>,
    pub(crate) source_dir: Option<PathBuf>,
    pub(crate) targets: Vec<String>,
    pub(crate) execution: ExecutionOptions,
    /// The first word, when `build` was left out and it may be a mistyped command.
    pub(crate) first_word: Option<String>,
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
                .value_name("DIR")
                .value_parser(value_parser!(PathBuf))
                .help("Find the project from DIR instead of the current directory"),
        )
        .arg(
            Arg::new("args")
                .value_name("TARGET")
                .action(ArgAction::Append)
                .help("[build] followed by logical names or source paths"),
        );
    let matches = ExecutionOptions::args(command).get_matches();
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
    Ok(Invocation {
        jobs: matches.get_one::<NonZeroUsize>("jobs").copied(),
        source_dir: matches.get_one::<PathBuf>("source-dir").cloned(),
        targets,
        execution: ExecutionOptions::read(&matches)?,
        first_word,
    })
}

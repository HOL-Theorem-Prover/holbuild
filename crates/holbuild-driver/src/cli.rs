use std::num::NonZeroUsize;
use std::path::PathBuf;

use anyhow::{Result, bail};
use clap::{Arg, ArgAction, Command, value_parser};

use crate::cache_cli::{self, CommandKind};
use crate::execution_options::ExecutionOptions;
use crate::targets::COMMANDS;

/// A parsed `build` command line.
pub(crate) struct Invocation {
    pub(crate) kind: CommandKind,
    pub(crate) jobs: Option<NonZeroUsize>,
    pub(crate) cache_dir: Option<PathBuf>,
    pub(crate) remote_cache: Option<String>,
    pub(crate) offline: bool,
    pub(crate) source_dir: Option<PathBuf>,
    pub(crate) targets: Vec<String>,
    pub(crate) execution: ExecutionOptions,
    pub(crate) cache_policy: cache_cli::BuildCache,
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
    let matches = cache_cli::options(ExecutionOptions::args(command)).get_matches();
    let mut targets: Vec<String> = matches
        .get_many::<String>("args")
        .into_iter()
        .flatten()
        .cloned()
        .collect();
    let cache_command = cache_cli::command(&matches, &mut targets)?;
    let first_word = if cache_command.is_some() {
        None
    } else {
        match targets.first().map(String::as_str) {
            Some("build") => {
                targets.remove(0);
                None
            }
            Some(command) if COMMANDS.contains(&command) => {
                bail!("holbuild {command}: not supported by this build yet")
            }
            _ => targets.first().cloned(),
        }
    };
    let offline =
        matches.get_flag("offline") || std::env::var("HOLBUILD_OFFLINE").as_deref() == Ok("1");
    let remote_cache = matches.get_one::<String>("remote-cache").cloned();
    if offline && remote_cache.is_some() {
        bail!("--offline conflicts with explicit --remote-cache");
    }
    Ok(Invocation {
        kind: cache_command.unwrap_or(CommandKind::Build),
        cache_dir: matches.get_one("cache-dir").cloned(),
        remote_cache,
        offline,
        jobs: matches.get_one::<NonZeroUsize>("jobs").copied(),
        source_dir: matches.get_one::<PathBuf>("source-dir").cloned(),
        targets,
        execution: ExecutionOptions::read(&matches)?,
        cache_policy: cache_cli::BuildCache::read(&matches)?,
        first_word,
    })
}

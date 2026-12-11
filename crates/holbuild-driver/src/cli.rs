use std::num::NonZeroUsize;
use std::path::PathBuf;

use anyhow::{Result, bail};
use clap::{Arg, ArgAction, Command, value_parser};

use crate::cache_cli::{self, BuildCache, CommandKind};
use crate::execution_options::ExecutionOptions;
use crate::targets::COMMANDS;
use crate::toolchain::Kernel;

/// The flags shared by build and project commands.
pub(crate) struct Invocation {
    pub(crate) kind: CommandKind,
    pub(crate) kernel: Kernel,
    pub(crate) dry_run: bool,
    pub(crate) holdir: Option<PathBuf>,
    pub(crate) jobs: Option<NonZeroUsize>,
    pub(crate) source_dir: Option<PathBuf>,
    pub(crate) cache_dir: Option<PathBuf>,
    pub(crate) remote_cache: Option<String>,
    pub(crate) offline: bool,
    pub(crate) verbose: bool,
    pub(crate) targets: Vec<String>,
    pub(crate) execution: ExecutionOptions,
    pub(crate) cache_policy: BuildCache,
    /// The first word, when `build` was left out and it may be a mistyped command.
    pub(crate) first_word: Option<String>,
}

fn command() -> Command {
    Command::new("holbuild")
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
            Arg::new("verbose")
                .long("verbose")
                .short('v')
                .action(ArgAction::SetTrue),
        )
        .arg(
            Arg::new("dry-run")
                .long("dry-run")
                .action(ArgAction::SetTrue),
        )
        .arg(Arg::new("trknl").long("trknl").action(ArgAction::SetTrue))
        .arg(
            Arg::new("holdir")
                .long("holdir")
                .hide(true)
                .value_parser(value_parser!(PathBuf)),
        )
        .arg(
            Arg::new("args")
                .value_name("TARGET")
                .action(ArgAction::Append)
                .help("[build] followed by logical names or source paths"),
        )
}

pub(crate) fn parse() -> Result<Invocation> {
    let matches = cache_cli::options(ExecutionOptions::args(command())).get_matches();
    let mut targets: Vec<String> = matches
        .get_many::<String>("args")
        .into_iter()
        .flatten()
        .cloned()
        .collect();
    let holdir = matches.get_one::<PathBuf>("holdir").cloned();
    let kind = cache_cli::command(&matches, &mut targets)?;
    let first_word = if kind.is_some() {
        None
    } else {
        match targets.first().map(String::as_str) {
            Some("build") => {
                targets.remove(0);
                None
            }
            Some(command) if holdir.is_none() && COMMANDS.contains(&command) => {
                bail!("holbuild {command}: not supported by this build yet")
            }
            _ => targets.first().cloned(),
        }
    };
    let offline = matches.get_flag("offline") || crate::project::offline();
    let remote_cache = matches.get_one::<String>("remote-cache").cloned();
    if offline && remote_cache.is_some() {
        bail!("--offline conflicts with explicit --remote-cache");
    }
    Ok(Invocation {
        kind: kind.unwrap_or(CommandKind::Build),
        kernel: if matches.get_flag("trknl") {
            Kernel::Tracing
        } else {
            Kernel::Standard
        },
        dry_run: matches.get_flag("dry-run"),
        holdir,
        remote_cache,
        offline,
        jobs: matches.get_one::<NonZeroUsize>("jobs").copied(),
        source_dir: matches.get_one::<PathBuf>("source-dir").cloned(),
        cache_dir: matches.get_one::<PathBuf>("cache-dir").cloned(),
        verbose: matches.get_flag("verbose"),
        targets,
        execution: ExecutionOptions::read(&matches)?,
        cache_policy: BuildCache::read(&matches)?,
        first_word,
    })
}

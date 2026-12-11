use std::num::NonZeroUsize;
use std::path::PathBuf;
use std::thread;

use clap::{Arg, ArgAction, Command, value_parser};

/// A parsed command line.
pub(crate) struct Invocation {
    pub(crate) jobs: usize,
    pub(crate) source_dir: Option<PathBuf>,
    pub(crate) targets: Vec<String>,
}

pub(crate) fn parse() -> Invocation {
    let matches = Command::new("holbuild")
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
        )
        .get_matches();
    let mut targets: Vec<String> = matches
        .get_many::<String>("args")
        .into_iter()
        .flatten()
        .cloned()
        .collect();
    if targets.first().is_some_and(|word| word == "build") {
        targets.remove(0);
    }
    Invocation {
        jobs: matches
            .get_one::<NonZeroUsize>("jobs")
            .map_or_else(default_jobs, |jobs| jobs.get()),
        source_dir: matches.get_one::<PathBuf>("source-dir").cloned(),
        targets,
    }
}

fn default_jobs() -> usize {
    thread::available_parallelism().map_or(1, |cores| (cores.get() / 2).max(1))
}

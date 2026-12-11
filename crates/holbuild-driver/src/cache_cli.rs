use std::path::PathBuf;

use anyhow::{Result, bail};
use clap::{Arg, ArgAction, ArgMatches, Command, value_parser};

use crate::cache_gc::DEFAULT_DAYS;

pub(crate) struct BuildCache {
    pub(crate) disabled: bool,
    pub(crate) force: bool,
    pub(crate) allow_timeout_discrepancy: bool,
    pub(crate) prefetch: Option<usize>,
}

impl BuildCache {
    pub(crate) fn read(matches: &ArgMatches) -> Result<Self> {
        let prefetch = matches
            .get_one::<String>("prefetch-concurrency")
            .map(|text| {
                text.parse::<std::num::NonZeroUsize>()
                    .map(std::num::NonZeroUsize::get)
                    .map_err(|_| {
                        anyhow::anyhow!("--prefetch-concurrency must be a positive integer")
                    })
            })
            .transpose()?;
        Ok(Self {
            disabled: matches.get_flag("no-cache"),
            force: matches.get_flag("force"),
            allow_timeout_discrepancy: matches.get_flag("allow-cache-timeout-discrepancy"),
            prefetch,
        })
    }
}

pub(crate) enum CommandKind {
    Build,
    BuildHol,
    Context,
    Gc(Gc),
    Import(PathBuf),
    Export(Export),
}

pub(crate) struct Export {
    pub(crate) path: PathBuf,
    pub(crate) sidecar: Option<PathBuf>,
    pub(crate) build: bool,
    pub(crate) closure: bool,
    pub(crate) sources_only: bool,
}

pub(crate) struct Gc {
    pub(crate) days: u64,
    pub(crate) scope: GcScope,
    pub(crate) quiet: bool,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum GcScope {
    All,
    Project,
    Cache,
    Toolchains,
}

pub(crate) fn options(command: Command) -> Command {
    command
        .arg(
            Arg::new("cache-dir")
                .long("cache-dir")
                .value_name("DIR")
                .value_parser(value_parser!(PathBuf)),
        )
        .arg(
            Arg::new("remote-cache")
                .long("remote-cache")
                .value_name("URL"),
        )
        .arg(
            Arg::new("offline")
                .long("offline")
                .action(ArgAction::SetTrue),
        )
        .arg(
            Arg::new("days")
                .long("days")
                .alias("retention-days")
                .value_name("N")
                .value_parser(value_parser!(u64)),
        )
        .arg(
            Arg::new("output")
                .short('o')
                .long("output")
                .value_name("FILE")
                .value_parser(value_parser!(PathBuf)),
        )
        .arg(
            Arg::new("metadata-out")
                .long("metadata-out")
                .value_name("FILE")
                .value_parser(value_parser!(PathBuf)),
        )
        .args([
            flag("clean-only"),
            flag("cache-only"),
            flag("toolchains-only"),
            flag("quiet").short('q'),
            flag("no-cache"),
            flag("force"),
            flag("verify-cache"),
            flag("allow-cache-timeout-discrepancy"),
            Arg::new("prefetch-concurrency")
                .long("prefetch-concurrency")
                .value_name("N"),
            flag("build"),
            flag("closure"),
            flag("sources-only"),
        ])
}

fn flag(name: &'static str) -> Arg {
    Arg::new(name).long(name).action(ArgAction::SetTrue)
}

pub(crate) fn command(
    matches: &ArgMatches,
    arguments: &mut Vec<String>,
) -> Result<Option<CommandKind>> {
    let kind = match arguments.first().map(String::as_str) {
        Some("buildhol") => CommandKind::BuildHol,
        Some("context") => CommandKind::Context,
        Some("gc") => CommandKind::Gc(gc(matches, None)?),
        Some("cache") => {
            match arguments.get(1).map(String::as_str) {
                Some("gc") => {}
                Some(other) => bail!("unknown cache command: {other}"),
                None => bail!("cache command requires subcommand: gc"),
            }
            arguments.remove(1);
            CommandKind::Gc(gc(matches, Some(GcScope::Cache))?)
        }
        Some("import") => {
            if arguments.len() != 2 {
                bail!("usage: holbuild import FILE");
            }
            CommandKind::Import(PathBuf::from(arguments.remove(1)))
        }
        Some("export") => CommandKind::Export(export(matches, arguments.len() > 1)?),
        _ => return Ok(None),
    };
    arguments.remove(0);
    Ok(Some(kind))
}

fn gc(matches: &ArgMatches, initial: Option<GcScope>) -> Result<Gc> {
    let mut scope = initial;
    let mut previous = "--cache-only";
    for (flag, value) in [
        ("--clean-only", GcScope::Project),
        ("--cache-only", GcScope::Cache),
        ("--toolchains-only", GcScope::Toolchains),
    ] {
        if matches.get_flag(&flag[2..]) {
            if scope.is_some_and(|scope| scope != value) {
                bail!("{previous} and {flag} are mutually exclusive");
            }
            scope = Some(value);
            previous = flag;
        }
    }
    Ok(Gc {
        days: matches.get_one("days").copied().unwrap_or(DEFAULT_DAYS),
        scope: scope.unwrap_or(GcScope::All),
        quiet: matches.get_flag("quiet"),
    })
}

fn export(matches: &ArgMatches, targets: bool) -> Result<Export> {
    let sources_only = matches.get_flag("sources-only");
    let closure = matches.get_flag("closure");
    let build = matches.get_flag("build");
    if sources_only && closure {
        bail!("export --closure and --sources-only are exclusive");
    }
    if sources_only && build {
        bail!("export --sources-only does not build; drop --build");
    }
    if sources_only && targets {
        bail!("export --sources-only takes no targets");
    }
    let Some(path) = matches.get_one::<PathBuf>("output").cloned() else {
        bail!(
            "usage: holbuild export [--build] [--closure | --sources-only] -o FILE [--metadata-out FILE] [TARGET ...]"
        );
    };
    Ok(Export {
        path,
        sidecar: matches.get_one("metadata-out").cloned(),
        build,
        closure,
        sources_only,
    })
}

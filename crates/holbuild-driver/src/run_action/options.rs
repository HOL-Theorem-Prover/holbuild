use std::num::NonZeroU32;
use std::path::PathBuf;

use anyhow::{Result, bail};
use clap::{Arg, ArgAction, ArgMatches, Command, value_parser};

pub(super) enum Mode {
    Export,
    Fetch,
    Run {
        coordinator: String,
        profile: Option<String>,
    },
}

pub(crate) struct Options {
    pub(super) source_dir: Option<PathBuf>,
    pub(super) cache_url: Option<String>,
    pub(super) max_heap: Option<u32>,
    pub(super) mode: Mode,
    pub(super) script: PathBuf,
    pub(super) support: Vec<PathBuf>,
    pub(super) loads: Vec<String>,
    pub(super) outputs: Vec<String>,
    pub(super) output_dir: Option<PathBuf>,
    pub(super) held: Option<PathBuf>,
    pub(super) targets: Vec<String>,
    pub(super) timeout: Option<u64>,
}

pub(crate) fn command() -> Command {
    Command::new("run-action")
        .about("Run a script on the remote workers")
        .args(
            ["export-only", "fetch-only", "remote-only", "closure"]
                .into_iter()
                .map(|name| Arg::new(name).long(name).action(ArgAction::SetTrue)),
        )
        .args(
            ["remote-exec", "profile", "option"]
                .into_iter()
                .map(|name| Arg::new(name).long(name)),
        )
        .args(["script", "outputs-dir", "held"].into_iter().map(|name| {
            Arg::new(name)
                .long(name)
                .value_parser(value_parser!(PathBuf))
        }))
        .arg(
            Arg::new("support")
                .long("support")
                .value_parser(value_parser!(PathBuf))
                .action(ArgAction::Append),
        )
        .args(
            ["load", "output"]
                .into_iter()
                .map(|name| Arg::new(name).long(name).action(ArgAction::Append)),
        )
        .arg(
            Arg::new("targets")
                .value_name("TARGET")
                .action(ArgAction::Append),
        )
}

impl Options {
    pub(crate) fn parse(matches: &ArgMatches) -> Result<Self> {
        let mode = mode(matches)?;
        let script = matches
            .get_one::<PathBuf>("script")
            .cloned()
            .ok_or_else(|| usage("run-action needs --script"))?;
        let mut outputs = values::<String>(matches, "output");
        let targets = values(matches, "targets");
        if targets.is_empty() {
            bail!("run-action: name at least one TARGET");
        }
        if outputs.is_empty() {
            bail!("run-action: declare at least one --output");
        }
        outputs.iter().try_for_each(|name| output_name(name))?;
        outputs.sort_unstable();
        if outputs.windows(2).any(|pair| pair[0] == pair[1]) {
            bail!("run-action: an --output is declared twice");
        }
        Ok(Self {
            source_dir: matches.get_one::<PathBuf>("source-dir").cloned(),
            cache_url: matches.get_one::<String>("remote-cache").cloned(),
            max_heap: matches
                .get_one::<NonZeroU32>("max-heap")
                .map(|heap| heap.get()),
            mode,
            script,
            support: values(matches, "support"),
            loads: values(matches, "load"),
            outputs,
            output_dir: matches.get_one::<PathBuf>("outputs-dir").cloned(),
            held: matches.get_one::<PathBuf>("held").cloned(),
            targets,
            timeout: matches
                .get_one::<String>("option")
                .map(|text| timeout(text))
                .transpose()?,
        })
    }
}

fn mode(matches: &ArgMatches) -> Result<Mode> {
    let remote = matches.get_one::<String>("remote-exec");
    let profile = matches.get_one::<String>("profile");
    let output_dir = matches.get_one::<PathBuf>("outputs-dir");
    let held = matches.get_one::<PathBuf>("held");
    let export = matches.get_flag("export-only");
    let fetch = matches.get_flag("fetch-only");
    let remote_only = matches.get_flag("remote-only");
    if export {
        if fetch
            || remote_only
            || remote.is_some()
            || profile.is_some()
            || output_dir.is_some()
            || held.is_some()
        {
            bail!(
                "run-action --export-only takes none of --fetch-only, --remote-exec, --remote-only, --outputs-dir, --profile and --held"
            );
        }
        return Ok(Mode::Export);
    }
    if !fetch && remote.is_none() {
        if remote_only {
            return Err(super::NeedsRemote(
                "run-action --remote-only: no coordinator to run on; pass --remote-exec URL"
                    .to_owned(),
            )
            .into());
        }
        return Err(usage(
            "run-action runs scripts only on remote workers: pass --remote-exec URL",
        ));
    }
    if output_dir.is_none() {
        return Err(usage("run-action needs --outputs-dir"));
    }
    if let Some(profile) = profile
        && (profile.is_empty() || !profile.bytes().all(name_byte))
    {
        bail!("run-action: --profile takes letters, digits, '.', '_' and '-', got {profile:?}");
    }
    if fetch {
        return Ok(Mode::Fetch);
    }
    Ok(Mode::Run {
        coordinator: remote.cloned().expect("checked coordinator argument"),
        profile: profile.cloned(),
    })
}

fn values<T: Clone + Send + Sync + 'static>(matches: &ArgMatches, id: &str) -> Vec<T> {
    matches
        .get_many::<T>(id)
        .into_iter()
        .flatten()
        .cloned()
        .collect()
}

fn timeout(text: &str) -> Result<u64> {
    let number = text.strip_prefix("timeout=").and_then(|seconds| {
        seconds
            .parse::<u64>()
            .ok()
            .filter(|n| *n > 0 && n.to_string() == seconds)
    });
    number.ok_or_else(|| {
        anyhow::anyhow!(
            "run-action: expected --option timeout=SECONDS, a positive integer, got {text}"
        )
    })
}

fn name_byte(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-')
}

pub(crate) fn output_name(name: &str) -> Result<()> {
    if matches!(name, "KEY" | "CONTEXT" | "LOG") {
        bail!(
            "run-action: KEY, CONTEXT and LOG are not output names: a fetched run's directory holds them"
        );
    }
    if name.is_empty() || name.starts_with('.') || !name.bytes().all(name_byte) {
        bail!(
            "run-action: output name {name:?} must be letters, digits, '.', '_' and '-', not starting with '.'"
        );
    }
    Ok(())
}

fn usage(message: &str) -> anyhow::Error {
    anyhow::anyhow!(
        "{message}\nusage: holbuild run-action --script FILE --output NAME ... TARGET ..."
    )
}

use std::num::NonZeroU32;
use std::path::PathBuf;

use crate::cli::Invocation;
use anyhow::{Result, bail};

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
    pub(super) cache_root: PathBuf,
    pub(super) cache_url: Option<String>,
    pub(super) max_heap: Option<u32>,
    pub(super) mode: Mode,
    pub(super) script: PathBuf,
    pub(super) support: Vec<PathBuf>,
    pub(super) loads: Vec<String>,
    pub(super) outputs: Vec<String>,
    pub(super) output_dir: Option<PathBuf>,
    pub(super) held: Option<PathBuf>,
    pub(super) closure: bool,
    pub(super) targets: Vec<String>,
    pub(super) timeout: Option<u64>,
}

impl Options {
    pub(crate) fn parse(invocation: &Invocation) -> Result<Self> {
        if invocation.flag("trace-steps") || invocation.flag("check-only") {
            bail!(
                "run-action does not run builds: remove --dry-run, --watch, --trace-steps, --repl-on-failure and --check-only"
            );
        }
        if invocation.flag("no-cache") {
            bail!("run-action: a run's context comes from the cache, so --no-cache can't apply");
        }
        if invocation.value("tactic-timeout").is_some()
            || invocation.value("heavy-tactic-timeout").is_some()
            || invocation
                .value("proof-scope")
                .is_some_and(|scope| scope == "all")
            || invocation.flag("new-ir")
        {
            bail!(
                "run-action does not check proof steps: remove --tactic-timeout, --heavy-tactic-timeout, --proof-scope=all and --new-ir"
            );
        }
        if invocation.flag("trknl") {
            bail!(
                "run-action: tracing-kernel actions key on the exact HOL executable and stay local"
            );
        }
        let mode = mode(invocation)?;
        let script = invocation
            .value("script")
            .map(PathBuf::from)
            .ok_or_else(|| usage("run-action needs --script"))?;
        let mut outputs = values(invocation, "output");
        let targets = invocation.targets.clone();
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
            source_dir: invocation.source_dir.clone(),
            cache_root: invocation.cache_root()?,
            cache_url: invocation.value("remote-cache").cloned(),
            max_heap: invocation
                .value("max-heap")
                .map(|heap| heap.parse::<NonZeroU32>().map(NonZeroU32::get))
                .transpose()
                .map_err(|_| anyhow::anyhow!("--max-heap must be a positive integer"))?,
            mode,
            script,
            support: values(invocation, "support")
                .into_iter()
                .map(PathBuf::from)
                .collect(),
            loads: values(invocation, "load"),
            outputs,
            output_dir: invocation.value("outputs-dir").map(PathBuf::from),
            held: invocation.value("held").map(PathBuf::from),
            closure: invocation.flag("closure"),
            targets,
            timeout: invocation
                .options
                .get_many::<String>("option")
                .and_then(Iterator::last)
                .map(|text| timeout(text))
                .transpose()?,
        })
    }
}

fn mode(invocation: &Invocation) -> Result<Mode> {
    let remote = invocation.value("remote-exec");
    let profile = invocation.value("profile");
    let output_dir = invocation.value("outputs-dir");
    let held = invocation.value("held");
    let export = invocation.flag("export-only");
    let fetch = invocation.flag("fetch-only");
    let remote_only = invocation.flag("remote-only");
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

fn values(invocation: &Invocation, id: &str) -> Vec<String> {
    invocation
        .options
        .get_many::<String>(id)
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

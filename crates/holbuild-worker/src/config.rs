use std::collections::BTreeMap;
use std::env;
use std::path::PathBuf;
use std::time::Duration;

use anyhow::{Context, Result, ensure};
use clap::builder::{PossibleValuesParser, ValueParser};
use clap::{Arg, ArgAction, ArgGroup, ArgMatches, Command, value_parser};
use holbuild_core::{CacheNode, ReleaseVersion};

pub(super) const DEFAULT_HEAP_MB: u64 = 12000;

pub(super) struct Config {
    pub(super) coordinator: String,
    pub(super) token: String,
    pub(super) cache: PathBuf,
    pub(super) remote_cache: String,
    pub(super) releases: PathBuf,
    pub(super) baked: PathBuf,
    pub(super) source_url: String,
    pub(super) minimum: ReleaseVersion,
    pub(super) name: String,
    pub(super) tiers: Vec<String>,
    pub(super) rank: u16,
    pub(super) host_workers: Option<u32>,
    pub(super) checks_only: bool,
    pub(super) protection: Option<Vec<String>>,
    pub(super) drain: Duration,
    pub(super) claim_wait: Duration,
    pub(super) action: ActionConfig,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Sharing {
    Off,
    Heaps,
    Dependencies,
}

pub(super) struct ActionConfig {
    pub(super) cache_limit: u64,
    pub(super) min_free: u64,
    pub(super) max_heap: u64,
    pub(super) cooperate: Option<PathBuf>,
    pub(super) margin_gib: Option<u64>,
    pub(super) sharing: Sharing,
    pub(super) upload_before_result: bool,
    pub(super) cone_records: bool,
    pub(super) load_ahead: bool,
    pub(super) ahead_wait: Option<u64>,
}

impl Config {
    pub(super) fn read() -> Result<Self> {
        let args = command().get_matches();
        let token = env::var("REMOTE_EXEC_WORKER_TOKEN")
            .ok()
            .filter(|value| !value.is_empty())
            .context("REMOTE_EXEC_WORKER_TOKEN is not set")?;
        ensure!(
            !token.contains(['\n', '\r']),
            "worker token contains a newline"
        );
        let cache = env::var_os("HOLBUILD_CACHE")
            .filter(|value| !value.is_empty())
            .context("HOLBUILD_CACHE is not set; give each worker its own cache root")?;
        let remote_cache = required::<String>(&args, "remote-cache");
        CacheNode::parse_list(&remote_cache)?;
        let checks_only = args.get_flag("checks-only");
        let action = ActionConfig::from_args(&args, checks_only);
        let host_workers = args
            .get_one("host-workers")
            .or_else(|| args.get_one("host-workers-by-vcpu"))
            .copied();
        ensure!(
            !checks_only || host_workers.is_some() && action.cooperate.is_some(),
            "--checks-only requires a host worker count and --cooperate-dir"
        );
        let protection = args.get_one::<Vec<String>>("protection-cmd").cloned();
        let mut tiers = vec![required::<String>(&args, "tier")];
        for tier in args.get_many::<String>("also-claim").into_iter().flatten() {
            if !tiers.contains(tier) {
                tiers.push(tier.clone());
            }
        }
        Ok(Self {
            coordinator: required::<String>(&args, "coordinator")
                .trim_end_matches('/')
                .into(),
            token,
            cache: cache.into(),
            remote_cache,
            releases: required(&args, "holbuild-releases-dir"),
            baked: required(&args, "baked-releases"),
            source_url: required(&args, "holbuild-source-url"),
            minimum: required(&args, "min-release"),
            name: args.get_one("name").cloned().unwrap_or_else(worker_name),
            tiers,
            rank: required(&args, "host-rank"),
            host_workers,
            checks_only,
            protection,
            drain: required(&args, "drain-seconds"),
            claim_wait: required(&args, "claim-wait-seconds"),
            action,
        })
    }
}

impl ActionConfig {
    fn from_args(args: &ArgMatches, checks_only: bool) -> Self {
        Self {
            cache_limit: required(args, "cache-limit-gb"),
            min_free: required(args, "cache-min-free-gb"),
            max_heap: required(args, "max-heap"),
            cooperate: args.get_one("cooperate-dir").cloned(),
            margin_gib: args.get_one("cooperate-margin-gib").copied(),
            sharing: if args.get_flag("share-heaps") {
                Sharing::Heaps
            } else if args.get_flag("share-deps-heap") {
                Sharing::Dependencies
            } else {
                Sharing::Off
            },
            upload_before_result: boolean(
                args,
                "upload-before-result",
                "no-upload-before-result",
                "REMOTE_EXEC_UPLOAD_BEFORE_RESULT",
            ),
            cone_records: boolean(
                args,
                "cone-records",
                "no-cone-records",
                "REMOTE_EXEC_CONE_RECORDS",
            ),
            load_ahead: !checks_only && args.get_flag("load-ahead"),
            ahead_wait: args.get_one("ahead-wait-seconds").copied(),
        }
    }
}

fn command() -> Command {
    let source =
        "https://github.com/HOL-Theorem-Prover/holbuild/archive/refs/tags/v{version}.tar.gz";
    Command::new("holbuild-remote-exec-worker")
        .version(env!("CARGO_PKG_VERSION"))
        .about("Claim and run holbuild actions from the remote-execution coordinator")
        .arg(option("coordinator").required(true))
        .arg(
            option("remote-cache")
                .env("HOLBUILD_REMOTE_CACHE_URL")
                .hide_env_values(true)
                .required(true),
        )
        .arg(number("cache-limit-gb").required(true))
        .arg(number("cache-min-free-gb").default_value("16"))
        .arg(
            option("tier")
                .value_parser(tier())
                .default_value("standard"),
        )
        .arg(
            option("also-claim")
                .value_parser(tier())
                .value_delimiter(',')
                .action(ArgAction::Append),
        )
        .arg(
            option("host-rank")
                .value_parser(value_parser!(u16).range(0..=1000))
                .default_value("0"),
        )
        .arg(number("max-heap").default_value("12000"))
        .arg(option("cooperate-dir").value_parser(value_parser!(PathBuf)))
        .arg(positive("cooperate-margin-gib").requires("cooperate-dir"))
        .arg(flag("checks-only"))
        .arg(option("host-workers").value_parser(value_parser!(u32).range(1..=2_147_483_647)))
        .arg(option("host-workers-by-vcpu").value_parser(ValueParser::new(worker_count)))
        .group(ArgGroup::new("host-size").args(["host-workers", "host-workers-by-vcpu"]))
        .arg(flag("share-heaps"))
        .arg(flag("share-deps-heap"))
        .group(ArgGroup::new("sharing").args(["share-heaps", "share-deps-heap"]))
        .arg(flag("upload-before-result").overrides_with("no-upload-before-result"))
        .arg(flag("no-upload-before-result").overrides_with("upload-before-result"))
        .arg(flag("cone-records").overrides_with("no-cone-records"))
        .arg(flag("no-cone-records").overrides_with("cone-records"))
        .arg(flag("load-ahead"))
        .arg(positive("ahead-wait-seconds"))
        .arg(path(
            "holbuild-releases-dir",
            "REMOTE_EXEC_HOLBUILD_RELEASES",
            "/opt/holbuild-releases",
        ))
        .arg(path(
            "baked-releases",
            "REMOTE_EXEC_BAKED_RELEASES",
            "/opt/holbuild-baked",
        ))
        .arg(
            option("min-release")
                .env("REMOTE_EXEC_MIN_RELEASE")
                .hide_env_values(true)
                .value_parser(ValueParser::new(minimum))
                .default_value("0.13.58"),
        )
        .arg(option("holbuild-source-url").default_value(source))
        .arg(option("protection-cmd").value_parser(ValueParser::new(protection_command)))
        .arg(option("name"))
        .arg(
            option("drain-seconds")
                .value_parser(ValueParser::new(seconds))
                .default_value("20"),
        )
        .arg(
            option("claim-wait-seconds")
                .value_parser(ValueParser::new(claim_seconds))
                .default_value("20"),
        )
}

fn option(name: &'static str) -> Arg {
    Arg::new(name).long(name)
}

fn flag(name: &'static str) -> Arg {
    option(name).action(ArgAction::SetTrue)
}

fn path(name: &'static str, variable: &'static str, default: &'static str) -> Arg {
    option(name)
        .env(variable)
        .hide_env_values(true)
        .value_parser(value_parser!(PathBuf))
        .default_value(default)
}

fn number(name: &'static str) -> Arg {
    option(name).value_parser(value_parser!(u64))
}

fn positive(name: &'static str) -> Arg {
    option(name).value_parser(value_parser!(u64).range(1..))
}

fn tier() -> PossibleValuesParser {
    PossibleValuesParser::new(["standard", "high"])
}

fn required<T: Clone + Send + Sync + 'static>(args: &ArgMatches, name: &str) -> T {
    args.get_one::<T>(name)
        .expect("required or defaulted option")
        .clone()
}

fn boolean(args: &ArgMatches, on: &str, off: &str, variable: &str) -> bool {
    args.get_flag(on)
        || !args.get_flag(off)
            && env::var(variable).is_ok_and(|value| {
                matches!(value.to_ascii_lowercase().as_str(), "1" | "yes" | "true")
            })
}

pub(super) const MIN_CONE_RECORD_RELEASE: ReleaseVersion = ReleaseVersion::new(0, 15, 53);
const MIN_SANDBOX_RELEASE: ReleaseVersion = ReleaseVersion::new(0, 13, 58);

fn minimum(value: &str) -> Result<ReleaseVersion> {
    let version = value.parse().map_err(anyhow::Error::msg)?;
    ensure!(
        version >= MIN_SANDBOX_RELEASE,
        "{value} predates mandatory action isolation (0.13.58)"
    );
    Ok(version)
}

fn seconds(value: &str) -> Result<Duration> {
    Ok(Duration::try_from_secs_f64(value.parse()?)?)
}

fn claim_seconds(value: &str) -> Result<Duration> {
    let duration = seconds(value)?;
    ensure!(
        duration <= Duration::from_secs(50),
        "{value} is outside 0 to 50 seconds"
    );
    Ok(duration)
}

fn protection_command(value: &str) -> Result<Vec<String>> {
    shlex::split(value)
        .filter(|parts| !parts.is_empty())
        .context("invalid protection command")
}

fn worker_count(value: &str) -> Result<u32> {
    let mut counts = BTreeMap::new();
    for pair in value.split(',') {
        let (cpus, workers) = pair.split_once(':').context("expected VCPU:WORKERS")?;
        let cpus = cpus.parse::<usize>()?;
        let workers = workers.parse::<i32>()?;
        ensure!(
            cpus > 0 && workers > 0,
            "worker and vCPU counts must be positive"
        );
        ensure!(
            counts.insert(cpus, u32::try_from(workers)?).is_none(),
            "{cpus} is listed twice"
        );
    }
    let online = std::fs::read_to_string("/proc/stat")?
        .lines()
        .filter(|line| {
            line.strip_prefix("cpu")
                .is_some_and(|s| s.starts_with(|c: char| c.is_ascii_digit()))
        })
        .count();
    counts
        .get(&online)
        .copied()
        .with_context(|| format!("no ordinary worker count for {online} vCPUs"))
}

pub(super) fn boot_id() -> std::io::Result<String> {
    Ok(std::fs::read_to_string("/proc/sys/kernel/random/boot_id")?
        .trim()
        .to_owned())
}

fn worker_name() -> String {
    let uname = rustix::system::uname();
    let mut name = format!(
        "{}:{}",
        uname.nodename().to_string_lossy(),
        std::process::id()
    );
    if let Ok(boot) = boot_id() {
        name = format!("{}/{name}", boot.chars().take(8).collect::<String>());
    }
    if let Ok(image) = env::var("REMOTE_EXEC_IMAGE")
        && let Some((_, digest)) = image.split_once("@sha256:")
        && !digest.is_empty()
    {
        name.push('@');
        name.extend(digest.chars().take(12));
    }
    name
}

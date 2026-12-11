use std::ffi::OsString;
use std::num::NonZeroU32;
use std::path::PathBuf;

use anyhow::{Result, bail};

use clap::{Arg, ArgAction, ArgMatches, Command, value_parser};

use crate::machine_memory::Cooperation;
use crate::plan::Node;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum CheckpointMode {
    Save,
    ReadOnly,
    Skip,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum HeapStore {
    Enabled,
    Disabled,
}

#[derive(Clone, Copy)]
enum ProofScope {
    Plain,
    Root,
    All,
}

#[derive(Clone, Copy)]
enum Force {
    None,
    Targets,
    Project,
    All,
}

pub(crate) struct ExecutionOptions {
    pub(crate) cooperation: Option<Cooperation>,
    pub(crate) max_heap: Option<NonZeroU32>,
    pub(crate) heap_store: HeapStore,
    pub(crate) checkpoints: CheckpointMode,
    scope: ProofScope,
    force: Force,
    pub(crate) all_checkpoints: bool,
    pub(crate) trace_steps: bool,
    pub(crate) fail_fast: bool,
    pub(crate) checkpoint_seconds: f64,
    pub(crate) tactic_timeout: Option<f64>,
    pub(crate) heavy_tactic_timeout: Option<f64>,
}

impl ExecutionOptions {
    pub(crate) fn args(command: Command) -> Command {
        Force::args(command)
            .arg(
                Arg::new("no-cache")
                    .long("no-cache")
                    .action(ArgAction::SetTrue),
            )
            .arg(
                Arg::new("cooperate-dir")
                    .long("cooperate-dir")
                    .value_name("DIR")
                    .value_parser(value_parser!(OsString)),
            )
            .arg(
                Arg::new("machine-max-mem")
                    .long("machine-max-mem")
                    .value_name("MB")
                    .value_parser(value_parser!(NonZeroU32)),
            )
            .arg(
                Arg::new("child-charge")
                    .long("child-charge")
                    .value_name("MB")
                    .value_parser(value_parser!(NonZeroU32)),
            )
            .arg(
                Arg::new("max-heap")
                    .long("max-heap")
                    .value_name("MB")
                    .value_parser(value_parser!(NonZeroU32)),
            )
            .arg(
                Arg::new("skip-checkpoints")
                    .long("skip-checkpoints")
                    .action(ArgAction::SetTrue),
            )
            .arg(
                Arg::new("no-checkpoint-saves")
                    .long("no-checkpoint-saves")
                    .action(ArgAction::SetTrue),
            )
            .arg(
                Arg::new("fail-fast")
                    .long("fail-fast")
                    .action(ArgAction::SetTrue),
            )
            .arg(
                Arg::new("trace-steps")
                    .long("trace-steps")
                    .action(ArgAction::SetTrue),
            )
            .arg(
                Arg::new("all-checkpoints")
                    .long("all-checkpoints")
                    .action(ArgAction::SetTrue),
            )
            .arg(
                Arg::new("proof-scope")
                    .long("proof-scope")
                    .value_parser(["root", "all"]),
            )
            .arg(
                Arg::new("checkpoint-seconds")
                    .long("checkpoint-seconds")
                    .value_name("SECONDS"),
            )
            .arg(
                Arg::new("tactic-timeout")
                    .long("tactic-timeout")
                    .value_name("SECONDS"),
            )
            .arg(
                Arg::new("heavy-tactic-timeout")
                    .long("heavy-tactic-timeout")
                    .value_name("SECONDS"),
            )
            .arg(
                Arg::new("skip-proof-steps")
                    .long("skip-proof-steps")
                    .action(ArgAction::SetTrue),
            )
    }

    pub(crate) fn proof_timeout(&self, node: &Node<'_>) -> Option<f64> {
        if self.proof_enabled(node) {
            self.tactic_timeout
        } else {
            None
        }
    }

    pub(crate) fn includes_package(&self, node: &Node<'_>) -> bool {
        matches!(self.scope, ProofScope::All) || node.source.package.tier == 1
    }

    pub(crate) fn proof_enabled(&self, node: &Node<'_>) -> bool {
        !matches!(self.scope, ProofScope::Plain) && self.includes_package(node)
    }

    pub(crate) fn forces(&self, node: &Node<'_>) -> bool {
        match self.force {
            Force::None => false,
            Force::Targets => node.target,
            Force::Project => node.source.package.tier == 1,
            Force::All => true,
        }
    }

    pub(crate) fn read(matches: &ArgMatches) -> Result<Self> {
        let max_heap = matches.get_one::<NonZeroU32>("max-heap").copied();
        let cooperation = Cooperation::configure(
            matches
                .get_one::<OsString>("cooperate-dir")
                .map(PathBuf::from),
            matches.get_one("machine-max-mem").copied(),
            matches.get_one("child-charge").copied(),
            max_heap,
        )?;
        let tactic_timeout = seconds(matches, "tactic-timeout")?.unwrap_or(2.5);
        let heavy_tactic_timeout =
            seconds(matches, "heavy-tactic-timeout")?.unwrap_or(tactic_timeout * 2.0);
        Ok(Self {
            cooperation,
            max_heap,
            heap_store: if matches.get_flag("no-cache") {
                HeapStore::Disabled
            } else {
                HeapStore::Enabled
            },
            checkpoints: if matches.get_flag("skip-checkpoints") {
                CheckpointMode::Skip
            } else if matches.get_flag("no-checkpoint-saves") {
                CheckpointMode::ReadOnly
            } else {
                CheckpointMode::Save
            },
            scope: if matches.get_flag("skip-proof-steps") {
                ProofScope::Plain
            } else if matches
                .get_one::<String>("proof-scope")
                .is_some_and(|scope| scope == "all")
            {
                ProofScope::All
            } else {
                ProofScope::Root
            },
            force: Force::read(matches)?,
            all_checkpoints: matches.get_flag("all-checkpoints"),
            trace_steps: matches.get_flag("trace-steps"),
            fail_fast: matches.get_flag("fail-fast"),
            checkpoint_seconds: seconds(matches, "checkpoint-seconds")?.unwrap_or(2.0),
            tactic_timeout: (tactic_timeout > 0.0).then_some(tactic_timeout),
            heavy_tactic_timeout: (tactic_timeout > 0.0
                && heavy_tactic_timeout > 0.0
                && heavy_tactic_timeout.is_finite())
            .then_some(heavy_tactic_timeout),
        })
    }
}

fn force_alias(name: &'static str, overrides: [&'static str; 3]) -> Arg {
    Arg::new(name)
        .long(name)
        .hide(true)
        .action(ArgAction::SetTrue)
        .overrides_with_all(overrides)
}

impl Force {
    fn args(command: Command) -> Command {
        command
            .arg(
                Arg::new("force")
                    .long("force")
                    .num_args(0..=1)
                    .require_equals(true)
                    .default_missing_value("full")
                    .value_name("LEVEL")
                    .overrides_with_all(["force-theory", "force-project", "force-full"]),
            )
            .arg(force_alias(
                "force-theory",
                ["force", "force-project", "force-full"],
            ))
            .arg(force_alias(
                "force-project",
                ["force", "force-theory", "force-full"],
            ))
            .arg(force_alias(
                "force-full",
                ["force", "force-theory", "force-project"],
            ))
    }

    fn read(matches: &ArgMatches) -> Result<Self> {
        let force = match matches.get_one::<String>("force").map(String::as_str) {
            Some("none") => Self::None,
            Some("target" | "theory") => Self::Targets,
            Some("project") => Self::Project,
            Some("all" | "full") => Self::All,
            Some(_) => bail!("--force must be one of: theory, project, full"),
            None if matches.get_flag("force-theory") => Self::Targets,
            None if matches.get_flag("force-project") => Self::Project,
            None if matches.get_flag("force-full") => Self::All,
            None => Self::None,
        };
        Ok(force)
    }
}

fn seconds(matches: &ArgMatches, flag: &str) -> Result<Option<f64>> {
    let Some(text) = matches.get_one::<String>(flag) else {
        return Ok(None);
    };
    match text.parse::<f64>() {
        Ok(seconds) if seconds.is_finite() && seconds >= 0.0 => Ok(Some(seconds)),
        _ => bail!("--{flag} must be a non-negative number, got {text:?}"),
    }
}

pub(crate) fn real_text(value: f64) -> String {
    format!("{value:?}")
}

pub(crate) fn timeout_text(timeout: Option<f64>) -> String {
    timeout.map_or_else(|| "none".to_owned(), real_text)
}

use std::fmt::Write as _;
use std::io::{self, IsTerminal, Write};
use std::path::Path;
use std::time::Instant;

use anyhow::Result;
use holbuild_core::sha256_hex;
use serde::Serialize;

use crate::project::GeneratorFailure;
use crate::sources::Source;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Mode {
    Normal,
    Quiet,
    Verbose,
    Redraw,
    Json,
}

impl Mode {
    pub(crate) fn message_stdout(self, message: impl std::fmt::Display) -> io::Result<()> {
        if self == Self::Json {
            emit(&OutputMessage {
                event: "message",
                stream: "stdout",
                message: format!("{message}\n"),
            })
        } else {
            output(format_args!("{message}\n"))
        }
    }

    pub(crate) fn for_args(args: &[String]) -> Self {
        if args.iter().any(|arg| arg == "--json") {
            Self::Json
        } else {
            Self::Normal
        }
    }

    pub(crate) fn for_matches(args: &clap::ArgMatches) -> Self {
        if args.get_flag("json") {
            return Self::Json;
        }
        let setting = std::env::var("HOLBUILD_STATUS").map(|value| value.to_ascii_lowercase());
        let terminal = std::env::var("TERM").is_ok_and(|term| !term.is_empty() && term != "dumb");
        let redraw = match setting.as_deref() {
            Ok("1" | "true" | "yes" | "on") => true,
            Ok("0" | "false" | "no" | "off") => false,
            _ => io::stdout().is_terminal() && terminal,
        };
        if redraw {
            return Self::Redraw;
        }
        let verbosity = args.get_one::<String>("verbosity").map(String::as_str);
        if args.get_flag("quiet") || verbosity == Some("quiet") {
            return Self::Quiet;
        }
        if args.get_flag("verbose") || verbosity == Some("verbose") {
            Self::Verbose
        } else {
            Self::Normal
        }
    }

    pub(crate) fn message_stderr(self, message: &str) -> io::Result<()> {
        if self == Self::Json {
            emit(&MessageEvent {
                event: "message",
                stream: "stderr",
                message,
            })
        } else {
            io::stderr().lock().write_all(message.as_bytes())
        }
    }

    pub(crate) fn error(self, error: &anyhow::Error) -> io::Result<()> {
        if self == Self::Json {
            let failure = error.downcast_ref::<crate::diagnostics::Failure>();
            let message = failure.map_or_else(
                || format!("{error:#}"),
                |failure| {
                    failure
                        .detail
                        .lines()
                        .take_while(|line| {
                            !line.starts_with("instrumented log") && !line.starts_with("child log:")
                        })
                        .collect::<Vec<_>>()
                        .join("\n")
                },
            );
            emit(&ErrorEvent {
                event: "error",
                message: &message,
                failure: Failure::read(&message, None),
                debug_artifacts: failure
                    .and_then(|failure| failure.retained_log.as_deref())
                    .or_else(|| {
                        error
                            .downcast_ref::<GeneratorFailure>()?
                            .retained_log
                            .as_deref()
                    })
                    .map(|log| DebugArtifacts { log }),
            })
        } else {
            writeln!(io::stderr().lock(), "holbuild: {error:#}")
        }
    }
    pub(crate) fn waiting_for_memory(
        self,
        source: Option<&Source>,
        detail: &str,
    ) -> io::Result<()> {
        match self {
            Self::Json => emit(&MemoryWait {
                event: "waiting_for_memory",
                identity: source.map(NodeIdentity::from),
                detail,
            }),
            Self::Quiet => Ok(()),
            _ => {
                let name = source.map_or("holbuild", |source| source.logical.as_str());
                output(format_args!(
                    "{name} waiting for machine memory: {detail}\n"
                ))
            }
        }
    }

    pub(crate) fn resume(self, args: std::fmt::Arguments<'_>) -> io::Result<()> {
        match self {
            Self::Json | Self::Quiet => Ok(()),
            Self::Redraw => output(format_args!("\r\x1b[0K{args}")),
            _ => output(args),
        }
    }

    pub(crate) fn stdout_message(self, message: &str) -> io::Result<()> {
        #[derive(Serialize)]
        struct Output<'a> {
            event: &'static str,
            stream: &'static str,
            message: &'a str,
        }
        if self == Self::Json {
            emit(&Output {
                event: "message",
                stream: "stdout",
                message,
            })
        } else {
            output(format_args!("{message}"))
        }
    }

    pub(crate) fn node_failed(
        self,
        source: &Source,
        detail: &str,
        log: Option<&Path>,
    ) -> io::Result<()> {
        if self == Self::Json {
            emit(&NodeFailure {
                event: "node_failed",
                identity: source.into(),
                failure: Failure::read(detail, Some(&source.relative_path)),
                debug_artifacts: log.map(|log| DebugArtifacts { log }),
            })
        } else {
            writeln!(io::stderr().lock(), "{} failed:\n{detail}", source.logical)
        }
    }
}

#[derive(Serialize)]
struct MessageEvent<'a> {
    event: &'static str,
    stream: &'static str,
    message: &'a str,
}

#[derive(Serialize)]
struct ErrorEvent<'a> {
    event: &'static str,
    message: &'a str,
    failure: Failure<'a>,
    #[serde(skip_serializing_if = "Option::is_none")]
    debug_artifacts: Option<DebugArtifacts<'a>>,
}

#[derive(Serialize)]
struct DebugArtifacts<'a> {
    log: &'a Path,
}

#[derive(Serialize)]
pub(crate) struct Failure<'a> {
    pub(crate) kind: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) theorem: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    source_file: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(crate) source_line: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    plan_position: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    input_goal_count: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    top_goal_truncated: Option<bool>,
    #[serde(skip_serializing_if = "Option::is_none")]
    top_goal_preview_bytes: Option<usize>,
    #[serde(skip_serializing_if = "Option::is_none")]
    evidence_mode: Option<&'static str>,
}

impl<'a> Failure<'a> {
    pub(crate) fn read(detail: &'a str, source: Option<&'a str>) -> Self {
        let lines = || {
            detail.lines().filter(|line| {
                let numbered = line
                    .strip_prefix("  ")
                    .or_else(|| line.strip_prefix("> "))
                    .and_then(|row| row.trim_start().split_once(" | "))
                    .is_some_and(|(number, _)| number.parse::<usize>().is_ok());
                !line.starts_with("  | ") && !numbered
            })
        };
        let field = |prefix| lines().find_map(|line| line.strip_prefix(prefix));
        let location = field("source: ").and_then(|location| {
            let (path, line) = location.split_once(':')?;
            Some((path, decimal_prefix(line)?))
        });
        let preview = detail
            .split_once("top goal truncated; showing first ")
            .and_then(|(_, count)| decimal_prefix(count));
        Self {
            kind: failure_kind(&lines().collect::<Vec<_>>().join("\n")),
            theorem: field("theorem: ").map(|theorem| {
                theorem
                    .split_once(" (line ")
                    .map_or(theorem, |(name, _)| name)
            }),
            source_file: source.or(location.map(|(path, _)| path)),
            source_line: location.map(|(_, line)| line),
            plan_position: field("plan position: "),
            input_goal_count: field("failed tactic input goals: ").and_then(decimal_prefix),
            top_goal_truncated: preview.map(|_| true),
            top_goal_preview_bytes: preview,
            evidence_mode: preview.map(|_| "preview_only"),
        }
    }
}

fn decimal_prefix(text: &str) -> Option<usize> {
    let end = text
        .bytes()
        .position(|byte| !byte.is_ascii_digit())
        .unwrap_or(text.len());
    text[..end].parse().ok()
}

#[derive(Serialize)]
struct NodeFailure<'a> {
    event: &'static str,
    #[serde(flatten)]
    identity: NodeIdentity<'a>,
    failure: Failure<'a>,
    #[serde(skip_serializing_if = "Option::is_none")]
    debug_artifacts: Option<DebugArtifacts<'a>>,
}

#[derive(Serialize)]
struct SkippedNode<'a> {
    event: &'static str,
    #[serde(flatten)]
    identity: NodeIdentity<'a>,
    reason: &'a str,
}

#[derive(Serialize)]
struct MemoryWait<'a> {
    event: &'static str,
    #[serde(flatten)]
    identity: Option<NodeIdentity<'a>>,
    detail: &'a str,
}

fn failure_kind(message: &str) -> &'static str {
    let labels: &[(&str, &[&str])] = &[
        ("memory", &[" failed on a remote worker: memory"]),
        ("tactic_timeout", &["tactic timed out"]),
        (
            "termination_failure",
            &["termination condition goal", "\ntermination: "],
        ),
        ("parse_error", &["HOL source parse error", ": parse error:"]),
        ("type_error", &["static error:", ": error:"]),
        (
            "proof_failure",
            &[
                "failed tactic top input goal:",
                "\nfragment: ",
                "\nplan position: ",
            ],
        ),
        ("type_error", &["Preterm.type-analysis"]),
        (
            "child_failure",
            &[
                "child failure:",
                "child log:",
                "Couldn't load HOL base-state",
                "Uncaught exception",
            ],
        ),
    ];
    labels
        .iter()
        .find_map(|(kind, cues)| {
            cues.iter()
                .any(|cue| message.contains(cue))
                .then_some(*kind)
        })
        .unwrap_or("unknown")
}

#[derive(Serialize)]
struct NodeIdentity<'a> {
    key: String,
    target: &'a str,
    package: &'a str,
    source: &'a str,
    source_path: &'a std::path::Path,
}

impl<'a> From<&'a Source> for NodeIdentity<'a> {
    fn from(source: &'a Source) -> Self {
        let target = &source.logical;
        let package = &source.package.name;
        let relative = &source.relative_path;
        let digest = sha256_hex(format!("{package}\0{relative}\0{target}"));
        Self {
            key: format!("{target}#{}", &digest[..12]),
            target,
            package,
            source: relative,
            source_path: &source.path,
        }
    }
}

#[derive(Serialize)]
struct NodeEvent<'a> {
    event: &'static str,
    #[serde(flatten)]
    identity: NodeIdentity<'a>,
    #[serde(flatten)]
    progress: Option<NodeProgress>,
}

#[derive(Serialize)]
struct NodeProgress {
    outcome: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    built_remotely: Option<bool>,
    finished: usize,
    total: usize,
}

#[derive(Serialize)]
struct BuildFinished {
    event: &'static str,
    elapsed_ms: u128,
    total: usize,
    built: usize,
    from_cache: usize,
    unchanged: usize,
    from_remote: usize,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Outcome {
    Built,
    RestoredLocal,
    RestoredRemote,
    Unchanged,
}

pub(crate) struct Status {
    mode: Mode,
    start: Instant,
    total: usize,
    jobs: usize,
    built: usize,
    unchanged: usize,
    from_cache: usize,
    from_remote: usize,
    skipped: usize,
}

impl Status {
    pub(crate) fn new(mode: Mode, start: Instant, total: usize, jobs: usize) -> Self {
        Self {
            mode,
            start,
            total,
            jobs,
            built: 0,
            unchanged: 0,
            from_cache: 0,
            from_remote: 0,
            skipped: 0,
        }
    }

    pub(crate) fn start_node(&self, source: &Source) -> Result<Instant> {
        match self.mode {
            Mode::Json => emit(&NodeEvent {
                event: "node_started",
                identity: source.into(),
                progress: None,
            })?,
            Mode::Redraw => self.redraw(Some(&source.logical), false)?,
            Mode::Verbose => output(format_args!("{} started\n", source.logical))?,
            _ => (),
        }
        Ok(Instant::now())
    }

    pub(crate) fn finish_node(
        &mut self,
        source: &Source,
        start: Instant,
        outcome: Outcome,
        built_remotely: bool,
    ) -> Result<()> {
        let description = match outcome {
            Outcome::Built => {
                self.built += 1;
                "built"
            }
            Outcome::RestoredLocal | Outcome::RestoredRemote => {
                self.from_cache += 1;
                self.from_remote += usize::from(outcome == Outcome::RestoredRemote);
                "restored from cache"
            }
            Outcome::Unchanged => {
                self.unchanged += 1;
                "is up to date"
            }
        };
        match self.mode {
            Mode::Json => emit(&NodeEvent {
                event: "node_finished",
                identity: source.into(),
                progress: Some(NodeProgress {
                    outcome: description,
                    built_remotely: built_remotely.then_some(true),
                    finished: self.done(),
                    total: self.total,
                }),
            })?,
            Mode::Redraw => self.redraw(None, false)?,
            Mode::Verbose => output(format_args!(
                "{} {description} in {:.3}s\n",
                source.logical,
                start.elapsed().as_secs_f64()
            ))?,
            Mode::Normal if outcome != Outcome::Unchanged => {
                output(format_args!("{} {description}\n", source.logical))?;
            }
            _ => (),
        }
        Ok(())
    }

    pub(crate) fn skip(&mut self, source: &Source, reason: &str) -> io::Result<()> {
        self.skipped += 1;
        if self.mode == Mode::Json {
            emit(&SkippedNode {
                event: "node_skipped",
                identity: source.into(),
                reason,
            })
        } else {
            writeln!(
                io::stderr().lock(),
                "{} skipped because of {reason}",
                source.logical
            )
        }
    }

    pub(crate) fn finish(&self) -> Result<()> {
        match self.mode {
            Mode::Json => emit(&BuildFinished {
                event: "build_finished",
                elapsed_ms: self.start.elapsed().as_millis(),
                total: self.total,
                built: self.built,
                unchanged: self.unchanged,
                from_cache: self.from_cache,
                from_remote: self.from_remote,
            })?,
            Mode::Redraw => self.redraw(None, true)?,
            _ => output(format_args!(
                "holbuild finished in {:.3}s\n",
                self.start.elapsed().as_secs_f64()
            ))?,
        }
        Ok(())
    }

    fn done(&self) -> usize {
        self.built + self.unchanged + self.from_cache + self.skipped
    }

    fn redraw(&self, target: Option<&str>, final_line: bool) -> io::Result<()> {
        let running = usize::from(target.is_some());
        let mut line = format!(
            "holbuild done={}/{total} running={running}/{jobs} built={built} from_cache={from_cache} unchanged={unchanged} from_remote={from_remote}",
            self.done(),
            total = self.total,
            jobs = self.jobs,
            built = self.built,
            unchanged = self.unchanged,
            from_cache = self.from_cache,
            from_remote = self.from_remote,
        );
        if let Some(target) = target {
            line.push_str(" :: ");
            line.push_str(target);
        }
        if final_line {
            let _ = write!(line, " elapsed={:.3}s", self.start.elapsed().as_secs_f64());
        }
        let suffix = if final_line { "\n" } else { "" };
        if let Some(width) = terminal_width()
            && line.chars().count() > width
        {
            let truncate = width.checked_sub(3).filter(|&width| width > 0);
            let fitted = truncate.map_or_else(String::new, |columns| {
                let end = line
                    .char_indices()
                    .nth(columns)
                    .map_or(line.len(), |(end, _)| end);
                format!("{}...", &line[..end])
            });
            return output(format_args!("\r{fitted}\x1b[0K{suffix}"));
        }
        output(format_args!("\r{line}\x1b[0K{suffix}"))
    }
}

fn terminal_width() -> Option<usize> {
    rustix::termios::tcgetwinsize(io::stdout())
        .map(|size| usize::from(size.ws_col))
        .ok()
        .filter(|&width| width > 0)
        .or_else(|| {
            std::env::var("COLUMNS")
                .ok()?
                .parse()
                .ok()
                .filter(|&width| width > 0)
        })
}

fn output(args: std::fmt::Arguments<'_>) -> io::Result<()> {
    let mut out = io::stdout().lock();
    out.write_fmt(args)?;
    out.flush()
}

#[derive(Serialize)]
struct OutputMessage {
    event: &'static str,
    stream: &'static str,
    message: String,
}

fn emit(value: &impl Serialize) -> io::Result<()> {
    let mut out = io::stdout().lock();
    serde_json::to_writer(&mut out, value)?;
    writeln!(out)?;
    out.flush()
}

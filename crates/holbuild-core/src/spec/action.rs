use std::fmt;
use std::str::FromStr;

use super::{record_body, valid_sha256};
use crate::{ReleaseVersion, sha256_hex};

const THEORY_HEADER: &str = "holbuild-action-spec-v1";
const RUN_HEADER: &str = "holbuild-run-spec-v1";

/// Fields a worker needs before selecting a release.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SpecHead {
    pub version: ReleaseVersion,
    pub deps_key: Option<String>,
    pub checkpoint_saves: bool,
    pub checkpoint_target: bool,
}

impl SpecHead {
    /// Reads the release and checkpoint metadata without decoding the action.
    ///
    /// # Errors
    /// Returns an error when the spec has no single supported release version.
    pub fn parse(text: &str) -> Result<Self, String> {
        let kind = SpecKind::from_header(text.lines().next().unwrap_or_default())?;
        let mut head = text.lines().take_while(|line| *line != kind.section());
        let version = single_value(head.clone(), "holbuild-version")?
            .ok_or("spec has no holbuild-version")?
            .parse()?;
        let deps_key = single_value(head.clone(), "deps-key")
            .ok()
            .flatten()
            .filter(|value| valid_sha256(value))
            .map(str::to_owned);
        let checkpoint_saves = !head.clone().any(|line| {
            matches!(
                line,
                "option no-checkpoint-saves=true" | "option skip-checkpoints=true"
            )
        });
        let checkpoint_target = head.any(|line| line == "option checkpoint-target=true");
        Ok(Self {
            version,
            deps_key,
            checkpoint_saves,
            checkpoint_target,
        })
    }
}

fn single_value<'a>(
    lines: impl Iterator<Item = &'a str>,
    name: &str,
) -> Result<Option<&'a str>, String> {
    let mut values = lines.filter_map(|line| {
        let (key, value) = line.split_once('=')?;
        (key == name).then_some(value)
    });
    let value = values.next();
    if values.next().is_some() {
        return Err(format!("spec has more than one {name}"));
    }
    Ok(value)
}

/// A toolchain as named by the submitting client.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SpecToolchain {
    pub git: String,
    pub rev: String,
    pub kernel: String,
}

impl FromStr for SpecToolchain {
    type Err = String;

    fn from_str(line: &str) -> Result<Self, String> {
        let words: Vec<_> = line.split_ascii_whitespace().collect();
        let [git, rev, kernel] = words.as_slice() else {
            return Err("malformed toolchain line".to_owned());
        };
        Ok(Self {
            git: git
                .strip_prefix("git=")
                .ok_or("malformed toolchain line")?
                .to_owned(),
            rev: rev
                .strip_prefix("rev=")
                .ok_or("malformed toolchain line")?
                .to_owned(),
            kernel: kernel
                .strip_prefix("kernel=")
                .ok_or("malformed toolchain line")?
                .to_owned(),
        })
    }
}

/// A staged dependency, input or script, addressed by content.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SpecFile {
    pub path: String,
    pub sha256: String,
    pub size: u64,
}

impl SpecFile {
    fn parse(path: &str, sha256: &str, size: &str) -> Result<Self, String> {
        Ok(Self {
            path: path.to_owned(),
            sha256: sha256.to_owned(),
            size: unsigned(size, "file size")?,
        })
    }
}

impl fmt::Display for SpecFile {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(out, "{} {} {}", self.path, self.sha256, self.size)
    }
}

tokens! {
    /// Why an action stages a file.
    SpecFileRole { Input = "input", Library = "library", Script = "context-script", Support = "support" }
}

tokens! {
    /// The namespaces a theory action may load from.
    SpecLoad { Theory = "theory", Library = "library", Object = "object" }
}

tokens! {
    /// Which of a theory's files an action produces.
    SpecOutput { Sig = "sig", Sml = "sml", Dat = "dat", Extra = "extra" }
}

tokens! {
    /// The manifest kind of a staged library.
    LibraryObject { Signature = ".ui", Implementation = ".uo" }
}

tokens! {
    /// Worker switches in the theory spec.
    SpecSwitch {
        ProofSteps = "proof-steps",
        NewIr = "new-ir",
        TheoremCheckpoints = "theorem-checkpoints",
        CheckpointTarget = "checkpoint-target",
        SkipCheckpoints = "skip-checkpoints",
        PromotePreload = "promote-preload",
        CheckOnly = "check-only",
        NoCheckpointSaves = "no-checkpoint-saves",
        Force = "force",
        TraceSteps = "trace-steps",
        Pipeline = "pipeline",
        InstallDependenciesFirst = "install-dependencies-first",
        SourceLoadTiming = "source-load-timing",
    }
}

/// The non-boolean execution settings of a theory or run.
#[derive(Clone, Debug, PartialEq)]
pub enum SpecOption {
    Switch(SpecSwitch, bool),
    TacticTimeout(Option<f64>),
    HeavyTacticTimeout(Option<f64>),
    CheckpointSeconds(f64),
    ToolCache(String),
    ScratchInput(String),
    RunTimeout(u64),
}

impl FromStr for SpecOption {
    type Err = String;

    fn from_str(text: &str) -> Result<Self, String> {
        let (name, value) = text
            .split_once('=')
            .ok_or_else(|| format!("malformed spec line: option {text}"))?;
        match name {
            "tactic-timeout" => Ok(Self::TacticTimeout(timeout(value, name)?)),
            "heavy-tactic-timeout" => Ok(Self::HeavyTacticTimeout(timeout(value, name)?)),
            "checkpoint-seconds" => Ok(Self::CheckpointSeconds(seconds(value, name)?)),
            "tool-cache" => Ok(Self::ToolCache(value.to_owned())),
            "scratch-input" => Ok(Self::ScratchInput(value.to_owned())),
            "timeout" => unsigned(value, "option timeout").and_then(|seconds| {
                if seconds > 0 {
                    Ok(Self::RunTimeout(seconds))
                } else {
                    Err(format!("malformed option timeout: {value}"))
                }
            }),
            "cached-proofs" => {
                Err("cached-proofs was removed; proofs must run through the kernel".to_owned())
            }
            _ => Ok(Self::Switch(
                name.parse()
                    .map_err(|_| format!("unknown spec option: {text}"))?,
                value
                    .parse()
                    .map_err(|_| format!("option {name} is not a boolean: {value}"))?,
            )),
        }
    }
}

impl fmt::Display for SpecOption {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Switch(name, value) => write!(out, "{name}={value}"),
            Self::TacticTimeout(value) => write_timeout(out, "tactic-timeout", *value),
            Self::HeavyTacticTimeout(value) => write_timeout(out, "heavy-tactic-timeout", *value),
            Self::CheckpointSeconds(value) => write!(out, "checkpoint-seconds={value:?}"),
            Self::ToolCache(name) => write!(out, "tool-cache={name}"),
            Self::ScratchInput(hash) => write!(out, "scratch-input={hash}"),
            Self::RunTimeout(value) => write!(out, "timeout={value}"),
        }
    }
}

fn write_timeout(out: &mut fmt::Formatter<'_>, name: &str, value: Option<f64>) -> fmt::Result {
    match value {
        Some(value) => write!(out, "{name}={value:?}"),
        None => write!(out, "{name}=none"),
    }
}

fn timeout(value: &str, name: &str) -> Result<Option<f64>, String> {
    if value == "none" {
        Ok(None)
    } else {
        seconds(value, name).map(Some)
    }
}

fn seconds(value: &str, name: &str) -> Result<f64, String> {
    value
        .parse::<f64>()
        .ok()
        .filter(|n| n.is_finite() && *n >= 0.0)
        .ok_or_else(|| format!("malformed option {name}: {value}"))
}

fn unsigned(value: &str, name: &str) -> Result<u64, String> {
    value
        .parse::<u64>()
        .ok()
        .filter(|n| n.to_string() == value)
        .ok_or_else(|| format!("malformed {name}: {value}"))
}

/// A cached theory placed in an action's staged tree.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SpecTheory {
    pub target: String,
    pub stem: String,
    pub key: String,
}

impl SpecTheory {
    fn new(target: &str, stem: &str, key: &str) -> Self {
        Self {
            target: target.to_owned(),
            stem: stem.to_owned(),
            key: key.to_owned(),
        }
    }
}

impl fmt::Display for SpecTheory {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(out, "{} {} {}", self.target, self.stem, self.key)
    }
}

/// The ordered manifest, staging and execution directives before the key text.
#[derive(Clone, Debug, PartialEq)]
pub enum SpecDirective {
    Target(String),
    Source {
        package: String,
        file: SpecFile,
    },
    File(SpecFileRole, SpecFile),
    Theory(SpecTheory),
    Library {
        target: String,
        stem: String,
        object: LibraryObject,
        loads: Vec<String>,
    },
    Order {
        target: String,
        tier: u64,
        package: String,
        dir: String,
    },
    Load(SpecLoad, String),
    DepsBundle(String),
    Output(SpecOutput, String),
    Option(SpecOption),
    HolContext(String),
    TheoryContext(SpecTheory),
    Script {
        sha256: String,
        size: u64,
    },
    RunLoad(String),
    RunOutput(String),
}

impl FromStr for SpecDirective {
    type Err = String;

    fn from_str(line: &str) -> Result<Self, String> {
        let words: Vec<_> = line.split_ascii_whitespace().collect();
        Ok(match words.as_slice() {
            ["target", target] => Self::Target((*target).to_owned()),
            ["source", package, path, sha, size] => Self::Source {
                package: (*package).to_owned(),
                file: SpecFile::parse(path, sha, size)?,
            },
            ["file", role, path, sha, size] => {
                Self::File(role.parse()?, SpecFile::parse(path, sha, size)?)
            }
            ["dep", "theory", target, stem, key] => {
                Self::Theory(SpecTheory::new(target, stem, key))
            }
            ["lib", target, stem, suffix, loads @ ..] => Self::Library {
                target: (*target).to_owned(),
                stem: (*stem).to_owned(),
                object: suffix.parse()?,
                loads: loads.iter().map(|load| (*load).to_owned()).collect(),
            },
            ["order", target, tier, package, dir] => Self::Order {
                target: (*target).to_owned(),
                tier: unsigned(tier, "load order tier")?,
                package: (*package).to_owned(),
                dir: (*dir).to_owned(),
            },
            ["load", kind, name] => Self::Load(kind.parse()?, (*name).to_owned()),
            ["deps-bundle", hash] if valid_sha256(hash) => Self::DepsBundle((*hash).to_owned()),
            ["deps-bundle", _] => return Err("deps-bundle is not a SHA-256".to_owned()),
            ["output", role, path] => Self::Output(role.parse()?, (*path).to_owned()),
            ["option", option] => Self::Option(option.parse()?),
            ["context", name] => Self::HolContext((*name).to_owned()),
            ["context", name, stem, key] => Self::TheoryContext(SpecTheory::new(name, stem, key)),
            ["script", sha, size] => Self::Script {
                sha256: (*sha).to_owned(),
                size: unsigned(size, "script size")?,
            },
            ["run-load", name] => Self::RunLoad((*name).to_owned()),
            ["output", name] => Self::RunOutput((*name).to_owned()),
            _ => return Err(format!("unknown spec line: {line}")),
        })
    }
}

impl fmt::Display for SpecDirective {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Target(target) => write!(out, "target {target}"),
            Self::Source { package, file } => write!(out, "source {package} {file}"),
            Self::File(role, file) => write!(out, "file {role} {file}"),
            Self::Theory(theory) => write!(out, "dep theory {theory}"),
            Self::Library {
                target,
                stem,
                object,
                loads,
            } => {
                write!(out, "lib {target} {stem} {object}")?;
                for load in loads {
                    write!(out, " {load}")?;
                }
                Ok(())
            }
            Self::Order {
                target,
                tier,
                package,
                dir,
            } => write!(out, "order {target} {tier} {package} {dir}"),
            Self::Load(kind, name) => write!(out, "load {kind} {name}"),
            Self::DepsBundle(hash) => write!(out, "deps-bundle {hash}"),
            Self::Output(role, path) => write!(out, "output {role} {path}"),
            Self::Option(option) => write!(out, "option {option}"),
            Self::HolContext(name) => write!(out, "context {name}"),
            Self::TheoryContext(theory) => write!(out, "context {theory}"),
            Self::Script { sha256, size } => write!(out, "script {sha256} {size}"),
            Self::RunLoad(name) => write!(out, "run-load {name}"),
            Self::RunOutput(name) => write!(out, "output {name}"),
        }
    }
}

/// A theory build has separate execution and dependency identities.
/// A run uses its context, script and declared outputs as its identity.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum SpecIdentity {
    Theory {
        input_key: String,
        action_text_sha256: String,
        deps_key: String,
    },
    Run {
        run_key: String,
    },
}

#[derive(Clone, Copy)]
enum SpecKind {
    Theory,
    Run,
}

impl SpecKind {
    fn from_header(header: &str) -> Result<Self, String> {
        match header {
            THEORY_HEADER => Ok(Self::Theory),
            RUN_HEADER => Ok(Self::Run),
            _ => Err(format!("unknown action spec format: {header:?}")),
        }
    }

    fn header(self) -> &'static str {
        match self {
            Self::Theory => THEORY_HEADER,
            Self::Run => RUN_HEADER,
        }
    }

    fn section(self) -> &'static str {
        match self {
            Self::Theory => "action-text",
            Self::Run => "run-text",
        }
    }
}

/// Worker action descriptor. Its key text is verbatim, including its final newline.
#[derive(Clone, Debug, PartialEq)]
pub struct ActionSpec {
    pub version: ReleaseVersion,
    pub runtime: String,
    pub toolchain: SpecToolchain,
    pub identity: SpecIdentity,
    pub directives: Vec<SpecDirective>,
    pub key_text: String,
}

impl ActionSpec {
    #[must_use]
    pub fn sha256(&self) -> String {
        sha256_hex(self.to_string())
    }

    fn kind(&self) -> SpecKind {
        match self.identity {
            SpecIdentity::Theory { .. } => SpecKind::Theory,
            SpecIdentity::Run { .. } => SpecKind::Run,
        }
    }
}

impl fmt::Display for ActionSpec {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        writeln!(out, "{}", self.kind().header())?;
        writeln!(out, "holbuild-version={}", self.version)?;
        writeln!(out, "holbuild-runtime={}", self.runtime)?;
        writeln!(
            out,
            "toolchain git={} rev={} kernel={}",
            self.toolchain.git, self.toolchain.rev, self.toolchain.kernel
        )?;
        match &self.identity {
            SpecIdentity::Theory {
                input_key,
                action_text_sha256,
                deps_key,
            } => {
                writeln!(out, "input-key={input_key}")?;
                writeln!(out, "action-text-sha256={action_text_sha256}")?;
                writeln!(out, "deps-key={deps_key}")?;
            }
            SpecIdentity::Run { run_key } => writeln!(out, "run-key={run_key}")?,
        }
        for directive in &self.directives {
            writeln!(out, "{directive}")?;
        }
        writeln!(out, "{}", self.kind().section())?;
        out.write_str(&self.key_text)
    }
}

impl FromStr for ActionSpec {
    type Err = String;

    fn from_str(text: &str) -> Result<Self, String> {
        let kind = SpecKind::from_header(text.lines().next().unwrap_or_default())?;
        let (head, key_text) = text
            .split_once(&format!("\n{}\n", kind.section()))
            .ok_or_else(|| format!("spec has no {} section", kind.section()))?;
        let lines = record_body(head, kind.header())?;
        let required =
            |key| single_value(lines.clone(), key)?.ok_or_else(|| format!("spec has no {key}"));
        let identity = match kind {
            SpecKind::Theory => SpecIdentity::Theory {
                input_key: required("input-key")?.to_owned(),
                action_text_sha256: required("action-text-sha256")?.to_owned(),
                deps_key: required("deps-key")?.to_owned(),
            },
            SpecKind::Run => SpecIdentity::Run {
                run_key: required("run-key")?.to_owned(),
            },
        };
        let mut toolchains = lines
            .clone()
            .filter_map(|line| line.strip_prefix("toolchain "));
        let toolchain = toolchains.next().ok_or("spec has no toolchain")?.parse()?;
        if toolchains.next().is_some() {
            return Err("spec has more than one toolchain".to_owned());
        }
        let directives = lines
            .clone()
            .filter(|line| !line.starts_with("toolchain ") && !header_field(line))
            .map(str::parse)
            .collect::<Result<_, _>>()?;
        Ok(Self {
            version: required("holbuild-version")?.parse()?,
            runtime: required("holbuild-runtime")?.to_owned(),
            toolchain,
            identity,
            directives,
            key_text: key_text.to_owned(),
        })
    }
}

fn header_field(line: &str) -> bool {
    line.split_once('=').is_some_and(|(key, _)| {
        matches!(
            key,
            "holbuild-version"
                | "holbuild-runtime"
                | "input-key"
                | "action-text-sha256"
                | "deps-key"
                | "run-key"
        )
    })
}

use std::collections::{BTreeMap, btree_map::Entry};
use std::fmt;
use std::str::FromStr;

use super::{InlineBlob, record_body, require_sha256};

const HEADER: &str = "holbuild-action-result-v1";

tokens! {
    /// Why an action failed, as classified by the driver or worker.
    ActionFailure {
        Proof = "proof", TacticTimeout = "tactic-timeout", Memory = "memory",
        InputMissing = "input-missing", Publish = "publish", Toolchain = "toolchain",
        Disk = "disk", SpecRejected = "spec-rejected", Internal = "internal",
        Script = "script", Timeout = "timeout", Unavailable = "unavailable",
        AheadAbandoned = "ahead-abandoned", MemoryRefused = "memory_refused",
        Declined = "declined",
    }
}

impl ActionFailure {
    #[must_use]
    pub fn is_final(self) -> bool {
        matches!(
            self,
            Self::Proof | Self::TacticTimeout | Self::Script | Self::Timeout
        )
    }
}

/// Whether the action ran, was already cached, or failed.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ResultStatus {
    Built,
    Cached,
    Failed(ActionFailure),
}

tokens! {
    /// An input unavailable when the worker tried to run the action.
    MissingKind { Theory = "theory", Blob = "blob" }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct MissingInput {
    pub kind: MissingKind,
    pub key: String,
}

impl FromStr for MissingInput {
    type Err = String;

    fn from_str(line: &str) -> Result<Self, String> {
        let (kind, key) = line
            .split_once(' ')
            .ok_or_else(|| format!("bad missing: {line:?}"))?;
        require_sha256(&format!("missing {kind}"), key)?;
        Ok(Self {
            kind: kind.parse()?,
            key: key.to_owned(),
        })
    }
}

impl fmt::Display for MissingInput {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(out, "{} {}", self.kind, self.key)
    }
}

/// Which saved state is still being published after the result is reported.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Publication {
    #[default]
    Complete,
    Prefix,
    Dependencies,
}

/// Address of the action log, with a byte count when the release supplies one.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ResultLog {
    pub sha256: String,
    pub size: Option<u64>,
    pub inline: Option<InlineBlob>,
}

/// Available host memory at action start, and the age of the reading.
#[derive(Clone, Copy, Debug, PartialEq)]
pub struct ResultStartMemory {
    pub available_bytes: u64,
    pub age_secs: f64,
}

/// The record exchanged by exec-action, the worker and the coordinator.
#[derive(Clone, Debug, PartialEq)]
pub struct ActionResult {
    pub spec_sha256: String,
    pub input_key: Option<String>,
    pub status: ResultStatus,
    pub publication: Publication,
    pub detail: Option<String>,
    pub missing: Vec<MissingInput>,
    pub memory_cause: Option<String>,
    pub peak_rss_mb: Option<u64>,
    pub wall_ms: Option<u64>,
    pub phases_ms: BTreeMap<String, u64>,
    pub log: Option<ResultLog>,
    pub deps_key: Option<String>,
    pub max_heap_mb: Option<u64>,
    pub checkpoint_saves: bool,
    pub checkpoint_target: bool,
    pub anon_cap_mb: Option<u64>,
    pub peak_anon_mb: Option<u64>,
    pub start_memory: Option<ResultStartMemory>,
}

impl ActionResult {
    #[must_use]
    pub fn new(spec_sha256: String, input_key: Option<String>, status: ResultStatus) -> Self {
        Self {
            spec_sha256,
            input_key,
            status,
            publication: Publication::Complete,
            detail: None,
            missing: Vec::new(),
            memory_cause: None,
            peak_rss_mb: None,
            wall_ms: None,
            phases_ms: BTreeMap::new(),
            log: None,
            deps_key: None,
            max_heap_mb: None,
            checkpoint_saves: true,
            checkpoint_target: false,
            anon_cap_mb: None,
            peak_anon_mb: None,
            start_memory: None,
        }
    }
}

struct Fields<'a>(BTreeMap<&'a str, &'a str>);

impl<'a> Fields<'a> {
    fn parse(text: &'a str) -> Result<Self, String> {
        let mut fields = BTreeMap::new();
        for line in record_body(text, HEADER)?.filter(|line| !line.is_empty()) {
            let (name, value) = line
                .split_once('=')
                .ok_or_else(|| format!("bad result line: {line:?}"))?;
            fields.insert(name, value);
        }
        Ok(Self(fields))
    }

    fn get(&self, name: &str) -> Option<&'a str> {
        self.0.get(name).copied()
    }

    fn sha256(&self, name: &str) -> Result<Option<String>, String> {
        self.get(name)
            .filter(|value| !value.is_empty())
            .map(|value| {
                require_sha256(name, value)?;
                Ok(value.to_owned())
            })
            .transpose()
    }

    fn number(&self, name: &str) -> Result<Option<u64>, String> {
        self.get(name)
            .map(|value| unsigned(name, value))
            .transpose()
    }

    fn boolean(&self, name: &str, default: bool) -> Result<bool, String> {
        self.get(name).map_or(Ok(default), |value| {
            value.parse().map_err(|_| format!("bad {name}: {value:?}"))
        })
    }

    fn status(&self) -> Result<ResultStatus, String> {
        let status = self.get("status");
        let failure = self.get("failure");
        match (status, failure) {
            (Some("built"), None) => Ok(ResultStatus::Built),
            (Some("cached"), None) => Ok(ResultStatus::Cached),
            (Some("failed"), Some(failure)) => failure.parse().map(ResultStatus::Failed),
            _ => Err(format!("status {status:?} with failure {failure:?}")),
        }
    }

    fn publication(&self) -> Result<Publication, String> {
        match (self.get("publication"), self.get("publication-scope")) {
            (None, None) => Ok(Publication::Complete),
            (Some("pending"), None) => Ok(Publication::Prefix),
            (Some("pending"), Some("deps")) => Ok(Publication::Dependencies),
            (publication, scope) => Err(format!(
                "bad publication {publication:?} with scope {scope:?}"
            )),
        }
    }

    fn missing(&self) -> Result<Vec<MissingInput>, String> {
        let more = self.get("missing-more").filter(|value| !value.is_empty());
        self.get("missing")
            .into_iter()
            .chain(more.into_iter().flat_map(|value| value.split(',')))
            .map(str::parse)
            .collect()
    }

    fn log(&self, status: ResultStatus) -> Result<Option<ResultLog>, String> {
        let inline = self.get("log-inline");
        let Some(log) = self.get("log").filter(|value| !value.is_empty()) else {
            return if inline.is_some() {
                Err("log-inline without a log".to_owned())
            } else {
                Ok(None)
            };
        };
        let (sha, size) = log
            .split_once(' ')
            .map_or((log, None), |(sha, size)| (sha, Some(size)));
        require_sha256("log", sha)?;
        let inline = inline
            .map(|hex| {
                if matches!(status, ResultStatus::Failed(failure) if failure.is_final()) {
                    InlineBlob::from_hex(sha, hex)
                } else {
                    Err(format!("log-inline with status {status:?}"))
                }
            })
            .transpose()?;
        Ok(Some(ResultLog {
            sha256: sha.to_owned(),
            size: size.map(|size| unsigned("log size", size)).transpose()?,
            inline,
        }))
    }
}

fn unsigned(name: &str, text: &str) -> Result<u64, String> {
    text.parse()
        .ok()
        .filter(|_| text.bytes().all(|byte| byte.is_ascii_digit()))
        .ok_or_else(|| format!("bad {name}: {text:?}"))
}

fn phases(text: Option<&str>, wall_ms: Option<u64>) -> Result<BTreeMap<String, u64>, String> {
    let mut phases = BTreeMap::new();
    for line in text.into_iter().flat_map(|text| text.split(',')) {
        let (name, millis) = phase(line)?;
        match phases.entry(name.to_owned()) {
            Entry::Vacant(entry) => {
                entry.insert(millis);
            }
            Entry::Occupied(mut entry) => {
                let old = *entry.get();
                let merged = if name.ends_with("start") {
                    old.min(millis)
                } else if name.ends_with("end") {
                    old.max(millis)
                } else {
                    old.checked_add(millis).ok_or("phase-ms overflow")?
                };
                entry.insert(merged);
            }
        }
    }
    if wall_ms.is_some() && phases.contains_key("wall") {
        return Err("result has both wall-ms and a wall phase".to_owned());
    }
    Ok(phases)
}

fn phase(text: &str) -> Result<(&str, u64), String> {
    let (name, value) = text
        .split_once(':')
        .ok_or_else(|| format!("bad phase-ms: {text:?}"))?;
    if name.is_empty() || !name.bytes().all(|byte| byte.is_ascii_lowercase()) {
        return Err(format!("bad phase-ms: {text:?}"));
    }
    Ok((name, unsigned("phase-ms", value)?))
}

fn memory(text: &str) -> Result<ResultStartMemory, String> {
    let (bytes, age) = text.split_once(',').ok_or("bad start-memory reading")?;
    let available_bytes = unsigned("start-memory reading", bytes)?;
    if i64::try_from(available_bytes).is_err() {
        return Err("bad start-memory reading".to_owned());
    }
    let age_secs = age
        .parse::<f64>()
        .ok()
        .filter(|age| (0.0..=1e9).contains(age))
        .ok_or("bad start-memory age")?;
    Ok(ResultStartMemory {
        available_bytes,
        age_secs,
    })
}

fn detail(text: &str) -> String {
    text.chars()
        .take(500)
        .map(|c| if (' '..='~').contains(&c) { c } else { ' ' })
        .collect()
}

impl FromStr for ActionResult {
    type Err = String;

    fn from_str(text: &str) -> Result<Self, String> {
        let fields = Fields::parse(text)?;
        let status = fields.status()?;
        let wall_ms = fields.number("wall-ms")?;
        Ok(Self {
            spec_sha256: fields.sha256("spec")?.ok_or("bad spec: empty digest")?,
            input_key: fields.sha256("input-key")?,
            status,
            publication: fields.publication()?,
            detail: fields
                .get("detail")
                .filter(|value| !value.is_empty())
                .map(detail),
            missing: fields.missing()?,
            memory_cause: fields.get("memory-cause").map(str::to_owned),
            peak_rss_mb: fields.number("peak-rss-mb")?,
            wall_ms,
            phases_ms: phases(fields.get("phase-ms"), wall_ms)?,
            log: fields.log(status)?,
            deps_key: fields.sha256("deps-key")?,
            max_heap_mb: fields.number("max-heap-mb")?,
            checkpoint_saves: fields.boolean("checkpoint-saves", true)?,
            checkpoint_target: fields.boolean("checkpoint-target", false)?,
            anon_cap_mb: fields.number("anon-cap-mb")?,
            peak_anon_mb: fields.number("peak-anon-mb")?,
            start_memory: fields.get("start-memory").map(memory).transpose()?,
        })
    }
}

impl fmt::Display for ActionResult {
    fn fmt(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        writeln!(out, "{HEADER}")?;
        writeln!(out, "spec={}", self.spec_sha256)?;
        writeln!(
            out,
            "input-key={}",
            self.input_key.as_deref().unwrap_or_default()
        )?;
        let status = match self.status {
            ResultStatus::Built => "built",
            ResultStatus::Cached => "cached",
            ResultStatus::Failed(_) => "failed",
        };
        writeln!(out, "status={status}")?;
        if self.publication != Publication::Complete {
            writeln!(out, "publication=pending")?;
        }
        if self.publication == Publication::Dependencies {
            writeln!(out, "publication-scope=deps")?;
        }
        if let ResultStatus::Failed(failure) = self.status {
            writeln!(out, "failure={failure}")?;
        }
        if let Some((first, rest)) = self.missing.split_first() {
            writeln!(out, "missing={first}")?;
            if !rest.is_empty() {
                let more: Vec<_> = rest.iter().map(ToString::to_string).collect();
                writeln!(out, "missing-more={}", more.join(","))?;
            }
        }
        optional(out, "memory-cause", self.memory_cause.as_deref())?;
        optional(out, "detail", self.detail.as_deref().map(detail))?;
        optional(out, "peak-rss-mb", self.peak_rss_mb)?;
        optional(out, "wall-ms", self.wall_ms)?;
        write_phases(out, &self.phases_ms)?;
        if let Some(log) = &self.log {
            write!(out, "log={}", log.sha256)?;
            if let Some(size) = log.size {
                write!(out, " {size}")?;
            }
            writeln!(out)?;
            if let Some(inline) = &log.inline {
                writeln!(out, "log-inline={}", hex::encode(inline.bytes()))?;
            }
        }
        self.fmt_worker(out)
    }
}

impl ActionResult {
    fn fmt_worker(&self, out: &mut fmt::Formatter<'_>) -> fmt::Result {
        optional(out, "deps-key", self.deps_key.as_deref())?;
        optional(out, "max-heap-mb", self.max_heap_mb)?;
        optional(out, "anon-cap-mb", self.anon_cap_mb)?;
        optional(out, "peak-anon-mb", self.peak_anon_mb)?;
        if !self.checkpoint_saves {
            writeln!(out, "checkpoint-saves=false")?;
        }
        if self.checkpoint_target {
            writeln!(out, "checkpoint-target=true")?;
        }
        if let Some(memory) = self.start_memory {
            writeln!(
                out,
                "start-memory={},{}",
                memory.available_bytes, memory.age_secs
            )?;
        }
        Ok(())
    }
}

fn write_phases(out: &mut fmt::Formatter<'_>, phases: &BTreeMap<String, u64>) -> fmt::Result {
    const HYDRATE: &[&str] = &[
        "hydrate",
        "hydclaim",
        "hydsetup",
        "hydprune",
        "hydprunen",
        "hydfiles",
        "hyddeps",
        "hydcheck",
        "hydinst",
        "hydinstn",
        "hydstale",
        "hydmisfit",
        "hydsave",
        "hydstatn",
        "hydlightn",
    ];
    if !phases.is_empty() {
        let ordered = HYDRATE
            .iter()
            .filter_map(|&name| phases.get(name).map(|time| format!("{name}:{time}")));
        let remaining = phases
            .iter()
            .filter(|(name, _)| !HYDRATE.contains(&name.as_str()))
            .map(|(name, time)| format!("{name}:{time}"));
        let values: Vec<_> = ordered.chain(remaining).collect();
        writeln!(out, "phase-ms={}", values.join(","))?;
    }
    Ok(())
}

fn optional(
    out: &mut fmt::Formatter<'_>,
    name: &str,
    value: Option<impl fmt::Display>,
) -> fmt::Result {
    if let Some(value) = value {
        writeln!(out, "{name}={value}")?;
    }
    Ok(())
}

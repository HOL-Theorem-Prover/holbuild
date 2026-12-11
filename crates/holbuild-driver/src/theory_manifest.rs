use std::collections::BTreeMap;
use std::fmt::Write as _;

use anyhow::{Result, bail};

use crate::execution_options::timeout_text;
use crate::fs_cache::require_digest;
use crate::kv;

const HEADER: &str = "holbuild-cache-action-v4";
const LOAD_METADATA: &str = "load-metadata-v1";
pub(crate) const DAT_TOKEN: &str = "__HOLBUILD_THEORY_DAT_LOAD__";

pub(crate) struct TheoryMetadata {
    pub(crate) parents: Vec<String>,
    pub(crate) mldeps: Vec<String>,
    pub(crate) proof_timeout: Option<f64>,
}

impl TheoryMetadata {
    pub(crate) fn load_names(&self) -> impl Iterator<Item = String> + '_ {
        self.parents
            .iter()
            .map(|name| format!("{name}Theory"))
            .chain(self.mldeps.iter().cloned())
    }
}

pub(crate) struct TheoryManifest {
    pub(crate) metadata: TheoryMetadata,
    pub(crate) blobs: BTreeMap<String, String>,
}

impl TheoryManifest {
    pub(crate) fn check_extra_outputs<'a>(
        &self,
        declarations: impl Iterator<Item = &'a str>,
    ) -> Result<()> {
        let expected: std::collections::BTreeSet<_> = declarations.map(extra_role).collect();
        let actual = self.blobs.keys().filter(|role| role.starts_with("extra:"));
        if !actual.eq(expected.iter()) {
            bail!("cache manifest extra outputs do not match the action declaration");
        }
        Ok(())
    }

    pub(crate) fn parse(text: &str, key: &str) -> Result<Self> {
        let mut lines = text.lines().filter(|line| !line.is_empty());
        if lines.next() != Some(HEADER) {
            bail!("cache manifest missing header");
        }
        let mut parser = Parser::default();
        for line in lines {
            parser.line(line, key)?;
        }
        parser.finish()
    }

    pub(crate) fn output_summary(&self) -> String {
        let extras = self
            .blobs
            .iter()
            .filter(|(role, _)| role.starts_with("extra:"));
        let trace = self.blobs.get("trace").map_or("none", String::as_str);
        let mut summary = format!(
            "sig={} sml={} dat={} trace={trace} extras={}",
            self.blobs["sig"],
            self.blobs["sml"],
            self.blobs["dat"],
            extras.clone().count(),
        );
        for (role, digest) in extras {
            write!(summary, " {role}={digest}").expect("writing to String");
        }
        write!(
            summary,
            " parents={} mldeps={}",
            self.metadata.parents.len(),
            self.metadata.mldeps.len()
        )
        .expect("writing to String");
        summary
    }

    pub(crate) fn render(&self, key: &str) -> String {
        let mut lines = vec![
            HEADER.to_owned(),
            format!("input_key={key}"),
            "kind=theory".to_owned(),
            format!(
                "proof-timeout={}",
                timeout_text(self.metadata.proof_timeout)
            ),
            LOAD_METADATA.to_owned(),
        ];
        lines.extend(
            self.metadata
                .parents
                .iter()
                .map(|name| format!("parent {name}")),
        );
        lines.extend(
            self.metadata
                .mldeps
                .iter()
                .map(|name| format!("mldep {name}")),
        );
        lines.extend(
            ["sig", "sml", "dat", "trace"]
                .into_iter()
                .filter_map(|role| {
                    self.blobs
                        .get(role)
                        .map(|digest| format!("blob {role} {digest}"))
                }),
        );
        lines.extend(
            self.blobs
                .iter()
                .filter(|(role, _)| role.starts_with("extra:"))
                .map(|(role, digest)| format!("blob {role} {digest}")),
        );
        kv::render(&lines)
    }
}

#[derive(Default)]
struct Parser {
    input: bool,
    kind: bool,
    marker: bool,
    timeout: Option<ProofTimeout>,
    parents: Vec<String>,
    mldeps: Vec<String>,
    blobs: BTreeMap<String, String>,
}

impl Parser {
    fn line(&mut self, line: &str, key: &str) -> Result<()> {
        if let Some(value) = line.strip_prefix("input_key=") {
            if value != key {
                bail!("cache manifest input key mismatch");
            }
            return once(&mut self.input, "input key");
        }
        if let Some(kind) = line.strip_prefix("kind=") {
            if kind != "theory" {
                bail!("cache manifest unsupported kind");
            }
            return once(&mut self.kind, "kind");
        }
        if let Some(value) = line.strip_prefix("proof-timeout=") {
            if self.timeout.is_some() {
                bail!("cache manifest duplicate proof-timeout");
            }
            self.timeout = Some(ProofTimeout::parse(value)?);
            return Ok(());
        }
        let fields: Vec<_> = line.split_ascii_whitespace().collect();
        match fields.as_slice() {
            [HEADER] => bail!("cache manifest duplicate header"),
            [LOAD_METADATA] => once(&mut self.marker, "load metadata marker"),
            ["parent", name] => add_name(name, &mut self.parents),
            ["mldep", name] => add_name(name, &mut self.mldeps),
            ["blob", role, digest] => self.blob(role, digest),
            _ => bail!("cache manifest unknown line: {line}"),
        }
    }

    fn blob(&mut self, role: &str, digest: &str) -> Result<()> {
        if !matches!(role, "sig" | "sml" | "dat" | "trace") && !role.starts_with("extra:") {
            bail!("cache manifest unknown blob role: {role}");
        }
        if require_digest(digest).is_err() {
            bail!("cache manifest invalid {role} blob hash: {digest}");
        }
        if self
            .blobs
            .insert(role.to_owned(), digest.to_owned())
            .is_some()
        {
            bail!("cache manifest duplicate blob role: {role}");
        }
        Ok(())
    }

    fn finish(self) -> Result<TheoryManifest> {
        if !self.input {
            bail!("cache manifest missing input key");
        }
        if !self.kind {
            bail!("cache manifest missing kind");
        }
        if !self.marker {
            bail!("cache manifest missing generated theory load metadata");
        }
        let proof_timeout = match self.timeout {
            Some(ProofTimeout::Unlimited) => None,
            Some(ProofTimeout::Seconds(value)) => Some(value),
            None => bail!("cache manifest missing proof-timeout"),
        };
        for role in ["sig", "sml", "dat"] {
            if !self.blobs.contains_key(role) {
                bail!("cache manifest missing blob role: {role}");
            }
        }
        Ok(TheoryManifest {
            metadata: TheoryMetadata {
                parents: self.parents,
                mldeps: self.mldeps,
                proof_timeout,
            },
            blobs: self.blobs,
        })
    }
}

pub(crate) fn transient_stage_mldep(text: &str) -> Option<&str> {
    text.lines().find_map(|line| {
        let mut fields = line.split_whitespace();
        match (fields.next(), fields.next(), fields.next()) {
            (Some("mldep"), Some(dep), None) if transient_stage_path(dep) => Some(dep),
            _ => None,
        }
    })
}

fn transient_stage_path(path: &str) -> bool {
    path.contains("/.holbuild/stage/")
}

fn add_name(name: &str, names: &mut Vec<String>) -> Result<()> {
    if transient_stage_path(name) {
        bail!("cache manifest contains transient stage mldep: {name}");
    }
    if !names.iter().any(|entry| entry == name) {
        names.push(name.to_owned());
    }
    Ok(())
}

fn once(seen: &mut bool, field: &str) -> Result<()> {
    if std::mem::replace(seen, true) {
        bail!("cache manifest duplicate {field}");
    }
    Ok(())
}

enum ProofTimeout {
    Unlimited,
    Seconds(f64),
}

impl ProofTimeout {
    fn parse(value: &str) -> Result<Self> {
        if value == "none" {
            return Ok(Self::Unlimited);
        }
        match value.parse::<f64>() {
            Ok(value) if value.is_finite() && value > 0.0 => Ok(Self::Seconds(value)),
            _ => bail!("cache manifest invalid proof-timeout"),
        }
    }
}

pub(crate) fn extra_role(declaration: &str) -> String {
    let mut role = String::from("extra:");
    for c in declaration.chars() {
        match c {
            '\\' => role.push_str("\\\\"),
            '\n' => role.push_str("\\n"),
            '\t' => role.push_str("\\t"),
            ' ' => role.push_str("\\s"),
            _ => role.push(c),
        }
    }
    role
}

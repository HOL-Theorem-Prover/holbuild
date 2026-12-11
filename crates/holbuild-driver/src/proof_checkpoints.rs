use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use holbuild_core::{file_sha256, sha256_hex};

use crate::execution_options::timeout_text;
use crate::kv;
use crate::proof_analysis::Proof;
use crate::runtime::{self, SESSION_FILES};
use crate::saved_state::resume_parent;
use crate::sources::Source;
use crate::toolchain::ANALYSER_SOURCES;

const ENGINE: &str = "proof_ir_v3";
const LOCATIONS: &str = "theorem_locations=source_pragmas_v1";
const TERMINATIONS: &str = "termination_goals=in_tactic_v1";
const HEAP_RUNTIME: [&str; 2] = [
    "sml/checkpoint_save_runtime.sml",
    "sml/ahead_load_runtime.sml",
];
const PROOF_RUNTIME: [&str; 5] = [
    "sml/proof_runtime.sml",
    "sml/termination_checkpoint_runtime.sml",
    "sml/tactic_compat_runtime.sml",
    "sml/diagnostic_limits.sml",
    "sml/deferred_proofs_runtime.sml",
];

pub(crate) struct ProofCheckpoint {
    pub(crate) context: Checkpoint,
    pub(crate) failed: Checkpoint,
}

pub(crate) struct Checkpoint {
    pub(crate) path: PathBuf,
    pub(crate) marker: String,
}

impl Checkpoint {
    pub(crate) fn usable(&self, parent: &Path) -> bool {
        self.usable_marker() && self.parent().as_deref() == Some(parent)
    }

    pub(crate) fn failed_steps(&self) -> Option<usize> {
        if !self.usable_marker() {
            return None;
        }
        let text = fs::read_to_string(self.path.with_added_extension("meta")).ok()?;
        if kv::find(&text, "proof_ir_failed_prefix_version") != Some("5")
            || ["prefix_end", "path", "focus", "history_count"]
                .iter()
                .any(|key| kv::find(&text, key).is_none())
        {
            return None;
        }
        let steps = kv::find(&text, "step_count")?.parse().ok()?;
        (steps == 0 || kv::find(&text, "prefix_signature").is_some()).then_some(steps)
    }

    pub(crate) fn parent(&self) -> Option<PathBuf> {
        resume_parent(&self.path).ok().flatten().map(|parent| {
            if parent.is_absolute() {
                parent
            } else {
                self.path.parent().unwrap_or(Path::new(".")).join(parent)
            }
        })
    }

    fn usable_marker(&self) -> bool {
        let Ok(found) = fs::read_to_string(self.path.with_added_extension("ok")) else {
            return false;
        };
        let matching = |reference: &str| {
            reference
                .lines()
                .filter(|line| !line.starts_with("proof_timeout="))
                .collect::<Vec<_>>()
                .join("\n")
        };
        if matching(&found) != matching(&self.marker) {
            return false;
        }
        let allowed = kv::find(&self.marker, "proof_timeout");
        match (allowed, kv::find(&found, "proof_timeout")) {
            (Some("none"), Some(_)) => true,
            (Some(requested), Some(built)) => requested
                .parse::<f64>()
                .ok()
                .zip(built.parse::<f64>().ok())
                .is_some_and(|(requested, built)| built > 0.0 && built <= requested),
            _ => false,
        }
    }

    pub(crate) fn prepare_for_save(&self) -> io::Result<()> {
        fs::create_dir_all(self.path.parent().unwrap_or(Path::new(".")))
    }
}

pub(crate) struct ProofCheckpoints<'a> {
    root: PathBuf,
    dependencies: &'a str,
    timeout: String,
    runtime: String,
}

impl<'a> ProofCheckpoints<'a> {
    pub(crate) fn new(
        holbuild: &Path,
        source: &Source,
        dependencies: &'a str,
        timeout: Option<f64>,
    ) -> io::Result<Self> {
        let root = holbuild
            .join("checkpoints")
            .join(&source.package.name)
            .join(format!("{}.theorems", source.relative_path))
            .join(dependencies)
            .join(ENGINE);
        Ok(Self {
            root,
            dependencies,
            timeout: timeout_text(timeout),
            runtime: runtime_identity()?,
        })
    }

    pub(crate) fn theorem(&self, proof: &Proof, pre_hash: &str, header: &str) -> ProofCheckpoint {
        let name = &proof.name;
        let safe_name = &proof.safe_name;
        let prefix = &proof.prefix_hash;
        let dependencies = self.dependencies;
        let runtime = &self.runtime;
        let key = sha256_hex(kv::render(&[
            "holbuild-theorem-checkpoint-key-v2".to_owned(),
            format!("kind={}", proof.kind),
            format!("name={name}"),
            format!("safe_name={safe_name}"),
            format!("boundary={}", proof.boundary),
            format!("deps_key={dependencies}"),
            format!("proof_engine={ENGINE}"),
            format!("prefix_key={prefix}"),
            LOCATIONS.to_owned(),
            TERMINATIONS.to_owned(),
            format!("runtime={runtime}"),
        ]));
        let context = Checkpoint {
            path: self
                .root
                .join(prefix)
                .join(format!("{safe_name}_context.save")),
            marker: self.marker(
                "theorem_context",
                [
                    format!("prefix_key={prefix}"),
                    format!("checkpoint_key={key}"),
                ],
            ),
        };
        let failed = Checkpoint {
            path: self
                .root
                .join(".failed")
                .join(format!("{safe_name}_failed_prefix.save")),
            marker: self.marker(
                "failed_prefix",
                [
                    format!("safe_name={safe_name}"),
                    format!("pre_theorem_key={pre_hash}"),
                    format!("header_key={}", sha256_hex(header)),
                    format!("failure_diagnostic_key={ENGINE}:finish_goal_state_v3"),
                    format!("resume_schema_key={ENGINE}:dependency_prefix_history_v4"),
                    LOCATIONS.to_owned(),
                    TERMINATIONS.to_owned(),
                    format!("runtime={runtime}"),
                ],
            ),
        };
        ProofCheckpoint { context, failed }
    }

    fn marker(&self, kind: &str, properties: impl IntoIterator<Item = String>) -> String {
        let mut lines = vec![
            "holbuild-checkpoint-ok-v2".to_owned(),
            format!("kind={kind}"),
            format!("deps_key={}", self.dependencies),
            format!("proof_engine={ENGINE}"),
            format!("proof_timeout={}", self.timeout),
        ];
        lines.extend(properties);
        kv::render(&lines)
    }
}

fn runtime_identity() -> io::Result<String> {
    let root = runtime::root();
    let files: BTreeSet<_> = SESSION_FILES
        .into_iter()
        .chain(HEAP_RUNTIME)
        .chain(PROOF_RUNTIME)
        .map(str::to_owned)
        .chain(ANALYSER_SOURCES.iter().map(|file| {
            file.strip_prefix("../").map_or_else(
                || format!("sml/analyser/{file}"),
                |file| format!("sml/{file}"),
            )
        }))
        .collect();
    let mut lines = vec!["holbuild-runtime-v1".to_owned()];
    for file in files {
        let hash = file_sha256(&root.join(&file))?;
        lines.push(format!("{file} {hash}"));
    }
    Ok(sha256_hex(kv::render(&lines)))
}

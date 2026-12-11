use std::collections::BTreeSet;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use holbuild_core::{file_sha256, sha256_hex};

use crate::execution_options::{timeout_satisfies, timeout_text};
use crate::files::remove_if_present;
use crate::kv;
use crate::proof_analysis::{Proof, Termination};
use crate::runtime::{self, SESSION_FILES};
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

pub(crate) fn remove_checkpoint(path: &Path) -> io::Result<()> {
    for suffix in [
        "ok.tmp",
        "tmp",
        "ok.bak",
        "bak",
        "ok",
        "meta",
        "prefix",
        "steps",
        "new",
        "new.tmp",
        "new.ok",
        "new.ok.tmp",
        "new.meta",
        "new.meta.tmp",
        "new.prefix",
        "new.prefix.tmp",
    ] {
        remove_if_present(&path.with_added_extension(suffix))?;
    }
    remove_if_present(path)
}

pub(crate) fn remove_incomplete_residue(path: &Path) -> io::Result<()> {
    let marker = path.with_added_extension("ok");
    if marker.is_file() && !path.is_file() {
        eprintln!(
            "holbuild: warning: checkpoint metadata exists without checkpoint file; discarding metadata: {}",
            path.display(),
        );
        remove_if_present(&marker)?;
        remove_if_present(&path.with_added_extension("meta"))?;
        remove_if_present(&path.with_added_extension("prefix"))?;
    }
    Ok(())
}

pub(crate) struct ProofCheckpoint {
    pub(crate) context: Checkpoint,
    pub(crate) failed: Checkpoint,
}

pub(crate) struct DefinitionCheckpoint {
    pub(crate) context: Checkpoint,
    pub(crate) failed: Option<Checkpoint>,
}

pub(crate) struct Checkpoint {
    pub(crate) path: PathBuf,
    pub(crate) marker: String,
}

impl Checkpoint {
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
        let count = kv::find(&text, "step_count")?;
        if !count.bytes().all(|byte| byte.is_ascii_digit()) {
            return None;
        }
        let steps = count.parse().ok()?;
        (steps == 0 || kv::find(&text, "prefix_signature").is_some()).then_some(steps)
    }

    pub(crate) fn usable_marker(&self) -> bool {
        if !self.path.is_file() {
            return false;
        }
        let Ok(found) = fs::read_to_string(self.path.with_added_extension("ok")) else {
            return false;
        };
        self.accepts_marker(&found)
    }

    pub(crate) fn shared_key(&self) -> String {
        sha256_hex(kv::render(
            &self
                .marker
                .lines()
                .filter(|line| !line.starts_with("proof_timeout="))
                .collect::<Vec<_>>(),
        ))
    }

    pub(crate) fn accepts_marker(&self, found: &str) -> bool {
        let matching = |reference: &str| {
            reference
                .lines()
                .filter(|line| !line.starts_with("proof_timeout="))
                .collect::<Vec<_>>()
                .join("\n")
        };
        if matching(found) != matching(&self.marker) {
            return false;
        }
        let requested = kv::find(&self.marker, "proof_timeout").and_then(|text| text.parse().ok());
        timeout_satisfies(requested, found)
    }

    pub(crate) fn prepare_for_save(&self) -> io::Result<()> {
        fs::create_dir_all(self.path.parent().unwrap_or(Path::new(".")))
    }
}

pub(crate) struct ProofCheckpoints<'a> {
    theorem_root: PathBuf,
    definition_root: PathBuf,
    dependencies: &'a str,
    inputs: Option<&'a str>,
    source_name: Option<&'a str>,
    timeout: String,
    runtime: String,
}

impl<'a> ProofCheckpoints<'a> {
    pub(crate) fn new(
        holbuild: &Path,
        source: &Source,
        dependencies: &'a str,
        inputs: Option<&'a str>,
        source_name: Option<&'a str>,
        timeout: Option<f64>,
    ) -> io::Result<Self> {
        let package_root = holbuild.join("checkpoints").join(&source.package.name);
        let family = |suffix| {
            package_root
                .join(format!("{}.{suffix}", source.relative_path))
                .join(dependencies)
                .join(ENGINE)
        };
        Ok(Self {
            theorem_root: family("theorems"),
            definition_root: family("decls"),
            dependencies,
            inputs,
            source_name,
            timeout: timeout_text(timeout),
            runtime: runtime_identity()?,
        })
    }

    pub(crate) fn theorem(&self, proof: &Proof, pre_hash: &str, header: &str) -> ProofCheckpoint {
        let context = self.context(Context::Theorem(proof), &proof.prefix_hash);
        let failed = self.failed(proof.position.safe_name.as_str(), pre_hash, header, false);
        ProofCheckpoint { context, failed }
    }

    fn failed(
        &self,
        safe_name: &str,
        pre_hash: &str,
        header: &str,
        termination: bool,
    ) -> Checkpoint {
        let stem = if termination {
            format!("termination-{safe_name}")
        } else {
            safe_name.to_owned()
        };
        let properties = [
            format!("safe_name={safe_name}"),
            format!("pre_theorem_key={}", self.prefix(pre_hash)),
            format!("header_key={}", sha256_hex(header)),
            format!("failure_diagnostic_key={ENGINE}:finish_goal_state_v3"),
            format!("resume_schema_key={ENGINE}:dependency_prefix_history_v4"),
            LOCATIONS.to_owned(),
            TERMINATIONS.to_owned(),
            format!("runtime={}", self.runtime),
        ];
        let schema =
            termination.then_some(["proof_kind=termination", "termination_resume=staged_v1"]);
        Checkpoint {
            path: self
                .theorem_root
                .join(".failed")
                .join(format!("{stem}_failed_prefix.save")),
            marker: self.marker(
                "failed_prefix",
                properties
                    .into_iter()
                    .chain(schema.into_iter().flatten().map(str::to_owned)),
            ),
        }
    }

    pub(crate) fn definition(
        &self,
        definition: &Termination,
        prefix: &str,
        staged: Option<(&str, &str)>,
    ) -> DefinitionCheckpoint {
        let context = self.context(Context::Definition(definition), prefix);
        let failed =
            staged
                .filter(|_| !definition.induction.is_empty())
                .map(|(pre_hash, header)| {
                    self.failed(&definition.position.safe_name, pre_hash, header, true)
                });
        DefinitionCheckpoint { context, failed }
    }

    fn prefix<'b>(&self, source: &'b str) -> std::borrow::Cow<'b, str> {
        if self.inputs.is_none() && self.source_name.is_none() {
            return source.into();
        }
        let mut lines = vec![
            "holbuild-script-prefix-v1".to_owned(),
            format!("source_prefix={source}"),
        ];
        lines.extend(self.inputs.map(|key| format!("extra_inputs={key}")));
        lines.extend(self.source_name.map(|name| format!("source_name={name}")));
        sha256_hex(kv::render(&lines)).into()
    }

    fn context(&self, context: Context<'_>, prefix: &str) -> Checkpoint {
        let prefix = self.prefix(prefix);
        let (root, kind, name, safe_name, boundary, mut lines) = match context {
            Context::Theorem(proof) => (
                &self.theorem_root,
                "theorem_context",
                &proof.position.name,
                &proof.position.safe_name,
                proof.position.boundary,
                vec![
                    "holbuild-theorem-checkpoint-key-v2".to_owned(),
                    format!("kind={}", proof.kind),
                ],
            ),
            Context::Definition(definition) => (
                &self.definition_root,
                "definition_context",
                &definition.position.name,
                &definition.position.safe_name,
                definition.position.boundary,
                vec!["holbuild-declaration-checkpoint-key-v1".to_owned()],
            ),
        };
        lines.extend([
            format!("name={name}"),
            format!("safe_name={safe_name}"),
            format!("boundary={boundary}"),
            format!("deps_key={}", self.dependencies),
            format!("proof_engine={ENGINE}"),
            format!("prefix_key={prefix}"),
            LOCATIONS.to_owned(),
            TERMINATIONS.to_owned(),
            format!("runtime={}", self.runtime),
        ]);
        let key = sha256_hex(kv::render(&lines));
        Checkpoint {
            path: root
                .join(prefix.as_ref())
                .join(format!("{safe_name}_context.save")),
            marker: self.marker(
                kind,
                [
                    format!("prefix_key={prefix}"),
                    format!("checkpoint_key={key}"),
                ],
            ),
        }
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

#[derive(Clone, Copy)]
enum Context<'a> {
    Theorem(&'a Proof),
    Definition(&'a Termination),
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

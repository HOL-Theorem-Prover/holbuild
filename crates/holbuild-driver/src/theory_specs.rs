use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};

use anyhow::{Context, Result, bail};
use holbuild_core::{
    ActionSpec, BatchAction, BatchEdge, BatchSubmission, LibraryObject, ReleaseVersion,
    SpecDirective, SpecFile, SpecFileRole, SpecIdentity, SpecLoad, SpecOption, SpecOutput,
    SpecSwitch, SpecTheory, SpecToolchain, file_sha256, sha256_hex,
};

use crate::execution_options::{CheckpointMode, ExecutionOptions};
use crate::files::write_atomic;
use crate::outputs::{TheoryPaths, load_stem};
use crate::plan::{Load, Node, Plan};
use crate::project::Project;
use crate::remote::{CacheClient, open_cache};
use crate::sources::{Kind, Source};

pub(crate) struct SpecExport<'a> {
    pub(crate) project: &'a Project,
    pub(crate) plan: &'a Plan<'a>,
    pub(crate) keys: &'a [String],
    pub(crate) toolchain_key: &'a str,
    pub(crate) heap_runtime: &'a str,
    pub(crate) options: &'a ExecutionOptions,
    pub(crate) named_targets: bool,
}

impl SpecExport<'_> {
    pub(crate) fn print(&self, cache_url: Option<&str>, upload: bool) -> Result<()> {
        let cache = open_cache("action-spec", cache_url)?;
        let include = self
            .plan
            .nodes
            .iter()
            .enumerate()
            .filter_map(|(index, node)| (node.source.kind == Kind::TheoryScript).then_some(index))
            .collect();
        let remote = if upload {
            if std::env::var("HOLBUILD_OFFLINE").as_deref() == Ok("1") {
                bail!("offline: cannot upload action specs");
            }
            Some(&cache)
        } else {
            None
        };
        print!("{}", self.batch(&include, remote)?);
        Ok(())
    }

    fn batch(
        &self,
        include: &BTreeSet<usize>,
        cache: Option<&CacheClient>,
    ) -> Result<BatchSubmission> {
        let runtime = crate::runtime::action_identity()?;
        let mut batch = BatchSubmission::default();
        let mut files = BTreeMap::new();
        for &index in include {
            let node = &self.plan.nodes[index];
            let name = label(node.source);
            let key = self.keys[index].clone();
            let spec = self.theory(node, &key, &runtime, &mut files)?;
            let text = spec.to_string();
            let digest = sha256_hex(&text);
            let path = self
                .project
                .holbuild_dir()
                .join("action-specs")
                .join(&digest);
            write_atomic(&path, &text)?;
            files.insert(digest.clone(), path);
            batch
                .actions
                .push(BatchAction::new(key.clone(), digest, name));
            let mut seen = BTreeSet::new();
            self.edge_parents(index, include, &mut seen, |parent| {
                batch.edges.push(BatchEdge {
                    input_key: key.clone(),
                    parent: self.keys[parent].clone(),
                });
            });
        }
        if let Some(cache) = cache {
            upload(cache, &files)?;
        }
        Ok(batch)
    }

    fn edge_parents(
        &self,
        child: usize,
        include: &BTreeSet<usize>,
        seen: &mut BTreeSet<usize>,
        mut add: impl FnMut(usize),
    ) {
        let mut ancestors: Vec<_> = self.plan.nodes[child]
            .dependencies()
            .iter()
            .rev()
            .copied()
            .collect();
        while let Some(parent) = ancestors.pop() {
            if seen.insert(parent) {
                if include.contains(&parent) {
                    add(parent);
                } else {
                    ancestors.extend(self.plan.nodes[parent].dependencies().iter().rev());
                }
            }
        }
    }

    fn theory(
        &self,
        node: &Node<'_>,
        key: &str,
        runtime: &str,
        files: &mut BTreeMap<String, PathBuf>,
    ) -> Result<ActionSpec> {
        let src = node.source;
        check_remote(node)?;
        let action_text = self
            .plan
            .render_action_text(node, self.toolchain_key, self.keys);
        let name = label(src);
        let file = take_file(&src.path, &src.relative_path, files)?;
        if file.sha256 != node.source_hash() {
            bail!(
                "source changed since the build was planned: {}",
                src.path.display()
            );
        }
        let mut directives = vec![
            SpecDirective::Target(name),
            SpecDirective::Source {
                package: src.package.name.clone(),
                file,
            },
        ];
        let deps = self.plan.dependency_order(node);
        let mut deps_lines = self.dependencies(&deps, files)?;
        deps_lines.extend(self.loads(node, false)?);
        self.bundle(deps_lines, &mut directives, files)?;
        self.outputs_and_options(node, &mut directives)?;
        Ok(ActionSpec {
            version: ReleaseVersion::CURRENT,
            runtime: runtime.to_owned(),
            toolchain: SpecToolchain {
                git: self.project.hol.git.clone(),
                rev: self.project.hol.rev.clone(),
                kernel: "stdknl".to_owned(),
            },
            identity: SpecIdentity::Theory {
                input_key: key.to_owned(),
                action_text_sha256: sha256_hex(&action_text),
                deps_key: self.plan.dependency_key(
                    node,
                    self.keys,
                    self.toolchain_key,
                    self.heap_runtime,
                ),
            },
            directives,
            key_text: action_text,
        })
    }

    fn dependencies(
        &self,
        deps: &[usize],
        files: &mut BTreeMap<String, PathBuf>,
    ) -> Result<Vec<SpecDirective>> {
        let (theories, libs): (Vec<_>, Vec<_>) = deps
            .iter()
            .copied()
            .partition(|&ix| self.plan.nodes[ix].source.kind == Kind::TheoryScript);
        let mut lines = Vec::new();
        for &ix in &libs {
            let src = self.plan.nodes[ix].source;
            let file = take_file(&src.path, &source_path(src), files)?;
            if file.sha256 != self.plan.nodes[ix].source_hash() {
                bail!(
                    "library changed since the build was planned: {}",
                    src.path.display()
                );
            }
            lines.push(SpecDirective::File(SpecFileRole::Library, file));
        }
        for ix in theories {
            lines.push(SpecDirective::Theory(self.theory_dep(ix)?));
            lines.push(order(self.plan.nodes[ix].source));
        }
        for &ix in &libs {
            self.library(&self.plan.nodes[ix], &mut lines)?;
        }
        lines.extend(libs.into_iter().map(|ix| order(self.plan.nodes[ix].source)));
        Ok(lines)
    }

    fn theory_dep(&self, index: usize) -> Result<SpecTheory> {
        let src = self.plan.nodes[index].source;
        Ok(SpecTheory {
            target: label(src),
            stem: self.relative(&load_stem(src))?,
            key: self.keys[index].clone(),
        })
    }

    fn library(&self, node: &Node<'_>, lines: &mut Vec<SpecDirective>) -> Result<()> {
        let src = node.source;
        let mut loads = self
            .loads(node, true)?
            .into_iter()
            .filter_map(|line| match line {
                SpecDirective::Load(_, name) => Some(name),
                _ => None,
            })
            .collect::<Vec<_>>();
        loads.push(source_path(src));
        let target = label(src);
        let stem = self.relative(&load_stem(src))?;
        let object = match src.kind {
            Kind::Sig => LibraryObject::Signature,
            _ => LibraryObject::Implementation,
        };
        lines.push(SpecDirective::Library {
            target: target.clone(),
            stem: stem.clone(),
            object,
            loads,
        });
        let own_signature = node.dependencies().iter().any(|&ix| {
            let candidate = self.plan.nodes[ix].source;
            candidate.kind == Kind::Sig
                && candidate.package.name == src.package.name
                && candidate.logical == src.logical
        });
        if src.kind == Kind::Sml && !own_signature {
            lines.push(SpecDirective::Library {
                target,
                stem,
                object: LibraryObject::Signature,
                loads: Vec::new(),
            });
        }
        Ok(())
    }

    fn loads(&self, node: &Node<'_>, library: bool) -> Result<Vec<SpecDirective>> {
        let mut directives = Vec::new();
        for load in &node.loads {
            let (kind, name) = match load {
                Load::Theory(name) => (SpecLoad::Theory, name.clone()),
                Load::Library(name) => (SpecLoad::Library, name.clone()),
                Load::Node(ix) => {
                    let source = self.plan.nodes[*ix].source;
                    if source.kind == Kind::Sig
                        || (!library && node.source.kind != Kind::TheoryScript)
                    {
                        continue;
                    }
                    (SpecLoad::Object, self.relative(&load_stem(source))?)
                }
            };
            directives.push(SpecDirective::Load(kind, name));
        }
        Ok(directives)
    }

    fn outputs_and_options(&self, node: &Node<'_>, lines: &mut Vec<SpecDirective>) -> Result<()> {
        let paths = TheoryPaths::new(node);
        for (role, path) in [
            (SpecOutput::Sig, paths.sig),
            (SpecOutput::Sml, paths.sml),
            (SpecOutput::Dat, paths.dat),
        ] {
            lines.push(SpecDirective::Output(role, self.relative(&path)?));
        }
        let config = self.options;
        let proof = config.proof_enabled(node);
        let timeout = config.proof_timeout(node);
        let trace = proof && config.trace_steps;
        let checkpoint = config.all_checkpoints || node.target;
        lines.extend([
            switch(SpecSwitch::ProofSteps, proof),
            SpecDirective::Option(SpecOption::TacticTimeout(timeout)),
            switch(SpecSwitch::NewIr, proof),
        ]);
        if config.heavy_tactic_timeout != timeout.map(|secs| secs * 2.0) && proof {
            lines.push(SpecDirective::Option(SpecOption::HeavyTacticTimeout(
                config.heavy_tactic_timeout,
            )));
        }
        if checkpoint {
            lines.push(switch(SpecSwitch::CheckpointTarget, true));
        }
        if matches!(config.checkpoints, CheckpointMode::Skip) {
            lines.push(switch(SpecSwitch::SkipCheckpoints, true));
        }
        if matches!(config.checkpoints, CheckpointMode::ReadOnly) {
            lines.push(switch(SpecSwitch::NoCheckpointSaves, true));
        }
        if config.checkpoint_seconds.to_bits() != 2.0f64.to_bits() {
            lines.push(SpecDirective::Option(SpecOption::CheckpointSeconds(
                config.checkpoint_seconds,
            )));
        }
        if trace {
            lines.push(switch(SpecSwitch::TraceSteps, true));
        }
        let theorem_checkpoints =
            config.includes_package(node) && !matches!(config.checkpoints, CheckpointMode::Skip);
        if !(trace || config.all_checkpoints && theorem_checkpoints)
            && std::env::var("HOLBUILD_PIPELINE").as_deref() != Ok("off")
        {
            lines.push(switch(SpecSwitch::Pipeline, true));
        }
        if checkpoint && !(self.named_targets && node.target) {
            lines.push(switch(SpecSwitch::InstallDependenciesFirst, true));
        }
        Ok(())
    }

    fn bundle(
        &self,
        deps: Vec<SpecDirective>,
        lines: &mut Vec<SpecDirective>,
        files: &mut BTreeMap<String, PathBuf>,
    ) -> Result<()> {
        let mut text = deps
            .iter()
            .map(ToString::to_string)
            .collect::<Vec<_>>()
            .join("\n");
        text.push('\n');
        let limit = std::env::var("HOLBUILD_TEST_DEPS_BUNDLE_BYTES")
            .ok()
            .and_then(|value| value.parse().ok())
            .unwrap_or(16384);
        if text.len() < limit {
            lines.extend(deps);
        } else {
            let hash = sha256_hex(&text);
            let path = self.project.holbuild_dir().join("action-deps").join(&hash);
            write_atomic(&path, &text)?;
            lines.push(SpecDirective::DepsBundle(hash.clone()));
            files.insert(hash, path);
        }
        Ok(())
    }

    fn relative(&self, path: &Path) -> Result<String> {
        let rel = path
            .strip_prefix(&self.project.artifact_root)
            .with_context(|| format!("{} lies outside the action root", path.display()))?;
        token(&rel.to_string_lossy())
    }
}

fn check_remote(node: &Node<'_>) -> Result<()> {
    let reason = if node.policy.always_reexecute {
        "it sets always_reexecute"
    } else if !node.policy.cache {
        "it sets cache = false"
    } else if node.source.relative_path.starts_with("../")
        || Path::new(&node.source.relative_path).is_absolute()
    {
        "its script lies outside its package root"
    } else {
        return Ok(());
    };
    let name = label(node.source);
    bail!("action-spec: {name} can't run remotely: {reason}")
}

fn label(src: &Source) -> String {
    format!("{}:{}", src.package.name, src.logical)
}

fn source_path(src: &Source) -> String {
    format!(
        ".holbuild/action-src/{}/{}",
        src.package.name, src.relative_path
    )
}

fn order(src: &Source) -> SpecDirective {
    let relative = Path::new(&src.relative_path);
    let dir = relative
        .parent()
        .filter(|dir| !dir.as_os_str().is_empty())
        .unwrap_or(Path::new("."));
    SpecDirective::Order {
        target: label(src),
        tier: u64::from(src.package.tier),
        package: src.package.name.clone(),
        dir: dir.display().to_string(),
    }
}

fn take_file(path: &Path, name: &str, files: &mut BTreeMap<String, PathBuf>) -> Result<SpecFile> {
    let sha256 = file_sha256(path)?;
    files
        .entry(sha256.clone())
        .or_insert_with(|| path.to_path_buf());
    Ok(SpecFile {
        path: token(name)?,
        sha256,
        size: fs::metadata(path)?.len(),
    })
}

fn upload(cache: &CacheClient, files: &BTreeMap<String, PathBuf>) -> Result<()> {
    for (digest, path) in files {
        if !cache.put_blob(digest, path)? {
            bail!("could not upload remote blob {digest}");
        }
    }
    Ok(())
}

fn token(value: &str) -> Result<String> {
    if value.is_empty() || value.chars().any(|c| c.is_whitespace() || c.is_control()) {
        bail!("action-spec: {value:?} is empty or contains whitespace");
    }
    Ok(value.to_owned())
}

fn switch(setting: SpecSwitch, value: bool) -> SpecDirective {
    SpecDirective::Option(SpecOption::Switch(setting, value))
}

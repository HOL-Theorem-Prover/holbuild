use std::collections::{BTreeMap, BTreeSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::thread;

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
use crate::project::{GitDependency, Project};
use crate::remote::{CacheClient, CacheRead, open_cache};
use crate::sources::{Kind, Source};

pub(crate) struct SpecExport<'a> {
    pub(crate) project: &'a Project,
    pub(crate) hol: &'a GitDependency,
    pub(crate) plan: &'a Plan<'a>,
    pub(crate) keys: &'a [String],
    pub(crate) toolchain_key: &'a str,
    pub(crate) heap_runtime: &'a str,
    pub(crate) options: &'a ExecutionOptions,
    pub(crate) named_targets: bool,
}

pub(crate) struct ExportOptions {
    pub(crate) cache: Option<String>,
    pub(crate) upload: bool,
    pub(crate) quiet: bool,
    pub(crate) probes: usize,
}

impl SpecExport<'_> {
    pub(crate) fn print(&self, options: &ExportOptions) -> Result<()> {
        let cache = open_cache("action-spec", options.cache.as_deref())?;
        if options.upload && std::env::var("HOLBUILD_OFFLINE").as_deref() == Ok("1") {
            bail!("offline: cannot upload action specs");
        }
        let include = self.uncached(&cache, options.probes, options.quiet, &BTreeSet::new())?;
        print!(
            "{}",
            self.batch(&include, options.upload.then_some(&cache))?
        );
        Ok(())
    }

    fn uncached(
        &self,
        cache: &CacheClient,
        probes: usize,
        quiet: bool,
        forced: &BTreeSet<String>,
    ) -> Result<BTreeSet<usize>> {
        let mut theories = Vec::new();
        for (index, node) in self.plan.nodes.iter().enumerate() {
            if node.source.kind == Kind::TheoryScript {
                check_remote(node)?;
                theories.push(index);
            }
        }
        if theories.is_empty() || std::env::var("HOLBUILD_OFFLINE").as_deref() == Ok("1") {
            return Ok(theories.into_iter().collect());
        }
        let total = theories.len();
        if !quiet {
            eprintln!("checking remote cache: 0/{total} theories");
        }
        let width = total.min(probes);
        let include = thread::scope(|scope| {
            let workers: Vec<_> = (0..width)
                .map(|offset| {
                    let theories = &theories;
                    scope.spawn(move || {
                        theories.iter().skip(offset).step_by(width).try_fold(
                            Vec::new(),
                            |mut missing, &index| {
                                if forced.contains(&self.keys[index])
                                    || !self.cached(cache, index)?
                                {
                                    missing.push(index);
                                }
                                Ok::<_, anyhow::Error>(missing)
                            },
                        )
                    })
                })
                .collect();
            let mut include = BTreeSet::new();
            for worker in workers {
                include.extend(
                    worker
                        .join()
                        .map_err(|_| anyhow::anyhow!("remote cache check thread panicked"))??,
                );
            }
            Ok::<_, anyhow::Error>(include)
        })?;
        if !quiet {
            eprintln!("checking remote cache: {total}/{total} theories");
        }
        Ok(include)
    }

    fn cached(&self, cache: &CacheClient, index: usize) -> Result<bool> {
        let key = &self.keys[index];
        let node = &self.plan.nodes[index];
        if self.options.trace_steps {
            return Ok(false);
        }
        let timeout = self.options.proof_timeout(node);
        let policy = CacheRead {
            required: true,
            revalidate: false,
        };
        let Some(entry) = cache.get_action(key, policy, |entry| {
            let text = &entry.manifest;
            text.starts_with("holbuild-cache-action-v4\n")
                && crate::kv::find(text, "kind") == Some("theory")
                && crate::kv::find(text, "input_key") == Some(key)
                && crate::kv::find(text, "proof-timeout").is_some_and(|built| {
                    timeout.is_none_or(|seconds| {
                        built.parse::<f64>().is_ok_and(|value| {
                            value.is_finite() && value >= 0.0 && value <= seconds
                        })
                    })
                })
                && !text
                    .lines()
                    .any(|line| line.starts_with("blob sml-template "))
                && ["sig", "sml", "dat"].iter().all(|role| {
                    let prefix = format!("blob {role} ");
                    text.lines().any(|line| line.starts_with(&prefix))
                })
        })?
        else {
            return Ok(false);
        };
        for blob in entry.blobs {
            if !cache.head_blob(blob.digest(), policy)? {
                return Ok(false);
            }
        }
        Ok(true)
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
        for input in &node.extra_inputs {
            let file = take_file(&input.path, &input.target, files)?;
            if file.sha256 != input.sha256 {
                bail!(
                    "extra input files changed since the build was planned: {}",
                    input.path.display()
                );
            }
            directives.push(SpecDirective::File(SpecFileRole::Input, file));
        }
        let deps = self.plan.dependency_order(node);
        let mut deps_lines = self.dependencies(&deps, files)?;
        deps_lines.extend(self.loads(node, false)?);
        self.bundle(deps_lines, &mut directives, files)?;
        self.outputs_and_options(node, &mut directives)?;
        Ok(ActionSpec {
            version: ReleaseVersion::CURRENT,
            runtime: runtime.to_owned(),
            toolchain: SpecToolchain {
                git: self.hol.git.clone(),
                rev: self.hol.rev.clone(),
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
        lines.extend(
            node.extra_outputs
                .iter()
                .cloned()
                .map(|path| SpecDirective::Output(SpecOutput::Extra, path)),
        );
        let config = self.options.for_node(node);
        let proof = config.proof_enabled(node);
        let timeout = config.tactic_timeout;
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
        if config.forces(node) {
            lines.push(switch(SpecSwitch::Force, true));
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
        return check_remote_loads(node);
    };
    let name = label(node.source);
    bail!("action-spec: {name} can't run remotely: {reason}")
}

fn check_remote_loads(node: &Node<'_>) -> Result<()> {
    for input in &node.extra_inputs {
        if escapes_package(&input.target) {
            bail!(
                "action-spec: {} can't run remotely: its extra input {} lies outside its package root",
                label(node.source),
                input.target
            );
        }
    }
    for load in &node.loads {
        if let Load::Theory(name) | Load::Library(name) = load
            && name.contains('/')
        {
            bail!(
                "action-spec: {} can't run remotely: it loads {name} by path",
                label(node.source)
            );
        }
    }
    Ok(())
}

fn escapes_package(path: &str) -> bool {
    let path = Path::new(path);
    path.is_absolute()
        || path
            .components()
            .any(|component| component == std::path::Component::ParentDir)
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
        tier: src.package.tier as u64,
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
